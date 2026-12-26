import Foundation
import ImageIO
import CoreGraphics
import Testing
import GRDB
@testable import FolderLensCore

struct SliceSevenTests {
    typealias Tree = DirectoryScannerTests.TempTree

    func file(_ root: URL, _ name: String, _ size: Int64?) -> ScannedFile {
        let url = root.appendingPathComponent(name,isDirectory:false)
        return ScannedFile(url:url,relativePath:name,name:url.lastPathComponent,kind:.of(fileName:name),byteSize:size,modified:Date())
    }

    @Test func lateGBFallbackKeepsExclusiveEnd() throws {
        let tree = try Tree()
        let f = file(tree.root,"late.txt",nil)
        let prefix = Data(repeating:65,count:65536)
        for (bytes,marker,shift) in [([UInt8(0xd6),0xd0],"中",1),([0x94,0x39,0xfc,0x36],"😀",3)] {
            for search in [false,true] {
                // “!” 的反向查找额外读 12 字节。起点分别落在双、四字节字符的末字节。
                let width = 32768 + (search ? 12 : 0)
                var data = prefix + Data(bytes) + Data([0xd6,0xd0])
                data += Data(repeating:65,count:prefix.count+shift+width-data.count-1)
                data.append(33)
                let end = Int64(data.count)
                data.append(66)
                try data.write(to:f.url)
                let reader = try TextSource(f)
                #expect(reader.codec == .utf8)
                if search {
                    let hit = try reader.find("!",from:end,backward:true,exact:true)
                    #expect(hit?.start == end-1)
                    #expect(hit?.hitEnd == end)
                } else {
                    let page = try reader.previous(before:end)
                    #expect(page.start == 65536 && page.end == end)
                    #expect(page.text.hasPrefix(marker+"中") && page.text.hasSuffix("!"))
                }
                #expect(reader.codec == .gb)
            }
        }
    }

    @Test func stopSkipsMetadataButPublishesKnownRows() throws {
        let tree = try Tree()
        let db = try Catalog(root:tree.root,directory:tree.root)
        try db.store((0..<257).map { file(tree.root,"\($0).mov",1) },generation:1)
        try db.pool.write { try $0.execute(sql:"UPDATE files SET rate=24,ready=2 WHERE id=1") }
        var q = FileQuery(category:.videos)
        q.filter.advanced = [.fps:Bounds(24,24)]
        let scan = CancellationFlag()
        let query = ScanQuery(QueryRequest(q,revision:1))
        let result = try query.build(scan:scan) { spec, child in
            scan.set()
            #expect(child.isSet && !child.abandoned)
            return try db.snapshot(query:spec,cancellation:child)
        }
        #expect(result?.0.count == 1)
        #expect(result?.0.counts.unknownMetadata == 256)
        func pending() throws -> Int? {
            try db.pool.read { try Int.fetchOne($0,sql:"SELECT count(*) FROM files WHERE ready=0 AND rate IS NULL") }
        }
        #expect(try pending() == 256)
        _ = try db.snapshot(query:q)
        #expect(try pending() == 0)
        try db.close()
    }

    @Test func stopDuringFilteredScanPublishesIncompleteSummary() throws {
        let tree = try Tree(), cache = try Tree()
        try tree.file("first.jpg")
        try tree.file("deep/next.jpg")
        let db = try Catalog(root:tree.root,directory:cache.root)
        let stop = CancellationFlag(), query = ScanQuery()
        var q = FileQuery(category:.images)
        q.filter.advanced = [.width:Bounds(100)]
        var final: Publication?
        try IndexService.run(catalog:db,generation:1,flag:stop,query:query) { update in
            if update.summary == nil {
                query.set(QueryRequest(q,revision:1))
                stop.set()
            } else { final = update }
        }
        let result = try #require(final)
        #expect(result.revision == 1 && result.summary?.cancelled == true)
        #expect(result.snapshot.counts.unknownMetadata == 1)
        #expect(try db.pool.read { try Int.fetchOne($0,sql:"SELECT ready FROM files WHERE present=1") } == 0)
        try db.close()
    }

    @Test func advancedPredicates() throws {
        let tree = try Tree()
        let db = try Catalog(root:tree.root,directory:tree.root)
        try db.store((1...5).map { file(tree.root,"\($0).jpg",10) },generation:1)
        try db.pool.write { sql in
            try sql.execute(sql:"""
                UPDATE files SET ready=2;
                UPDATE files SET mw=CASE id WHEN 1 THEN 98 WHEN 2 THEN 102 WHEN 3 THEN 97 ELSE 103 END,
                    mh=100,rate=24,milliseconds=8000,created=100,shot=199.999,vcodec='H.264',acodec='AAC' WHERE id<5
                """)
        }
        var query = FileQuery()
        func check(_ filters: [FilterField:Bounds], _ expected: [Int64]) throws {
            query.filter.advanced = filters
            let result = try db.snapshot(query:query)
            #expect(Array(result.ids(in:0..<5)) == expected)
            #expect(result.counts.unknownMetadata == 1)
        }
        try check([.width:Bounds(98,102),.height:Bounds(100,100)], [1,2])
        try check([.short:Bounds(98,98),.long:Bounds(100,100)],[1])
        try check([.pixels:Bounds(10200,10200)], [2])
        try check([.ratio:Bounds(0.98,1.02)], [1,2])
        try check([.ratio:Bounds(choices:["正方形"])],[1,2])
        try check([.ratio:Bounds(choices:["横向","竖向"])],[3,4])
        try check([.duration:Bounds(8000,8000),.fps:Bounds(24,24),.video:Bounds(choices:["HEVC","h.264"]),
                   .audio:Bounds(choices:["aac"])],[1,2,3,4])
        try check([.shot:Bounds(100,200),.created:Bounds(100,200)],[1,2,3,4])
        try check([.created:Bounds(0,100)],[])
        try check([.shot:Bounds(200,nil)],[])
        try check([.fps:Bounds(0,0)],[])
        #expect(throws:ReadingError.self) { try Bounds(8,1).validate(.fps) }
        #expect(throws:ReadingError.self) { try Bounds(.nan).validate(.width) }
        try db.close()
    }

    @Test func realExifAndPlaceholder() throws {
        let tree = try Tree()
        let db = try Catalog(root:tree.root,directory:tree.root)
        let photo = file(tree.root,"photo.jpg",nil)
        var online = file(tree.root,"online.jpg",nil)
        let context = try #require(CGContext(data:nil,width:102,height:100,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let target = try #require(CGImageDestinationCreateWithURL(photo.url as CFURL,"public.jpeg" as CFString,1,nil))
        let metadata = [kCGImagePropertyExifDictionary:[kCGImagePropertyExifDateTimeOriginal:"2024:05:31 23:59:59"]]
        CGImageDestinationAddImage(target,image,metadata as CFDictionary)
        #expect(CGImageDestinationFinalize(target))
        try FileManager.default.copyItem(at:photo.url,to:online.url)
        online.placeholder = true
        try db.store([photo,online],generation:1)
        let day = try #require(Calendar.current.date(from:DateComponents(year:2024,month:5,day:31)))
        let range = try #require(Calendar.current.dateInterval(of:.day,for:day))
        var q = FileQuery(category:.images)
        q.filter.advanced = [.shot:Bounds(range.start.timeIntervalSince1970,range.end.timeIntervalSince1970),
                             .ratio:Bounds(choices:["正方形"])]
        let matches = try db.snapshot(query:q)
        #expect(matches.count == 1)
        #expect(matches.id(at:0) == 1)
        #expect(matches.counts.unknownMetadata == 1)
        try db.close()
    }

    /// 原版“查找下一处”到文末后从开头继续；整个文档都没有时才报告未找到。
    @Test func findNextWrapsToTheStart() throws {
        let tree = try Tree()
        let f = file(tree.root,"wrap.txt",nil)
        let body = "Alpha " + String(repeating:"x",count:70000) + " beta ALPHA end"
        try Data(body.utf8).write(to:f.url)
        let reader = try TextSource(f)
        let tail = Int64(body.utf8.count) - 4
        let wrapped = try #require(try reader.findNext("Alpha",from:tail,exact:true))
        #expect(wrapped.wrapped && wrapped.page.start == 0 && wrapped.page.hitEnd == 5)
        let later = try #require(try reader.findNext("alpha",from:5,exact:false))
        #expect(!later.wrapped && later.page.start == Int64(body.utf8.count) - 9)
        #expect(try reader.findNext("gamma",from:100,exact:true) == nil)
        // 起点之后没有、起点之前也没有时，第二轮只查到起点为止。
        #expect(try reader.find("beta",from:0,backward:false,exact:true,until:6) == nil)
    }

    /// 原版“查找全部”：列出全部匹配（含重叠），跨窗口不重复不遗漏，字节位置按文件编码计算，到上限即止。
    @Test func findAllListsEveryMatchOnce() throws {
        let tree = try Tree()
        let f = file(tree.root,"all.txt",nil)
        let filler = String(repeating:"y",count:65530)
        let body = "aaaa 中文Key " + filler + "KEYkey" + String(repeating:"z",count:70000) + "key"
        try Data(body.utf8).write(to:f.url)
        let reader = try TextSource(f)
        func all(_ term: String, exact: Bool, limit: Int = 10_000) throws -> [TextMatch] {
            var cursor: Int64 = 0, found: [TextMatch] = []
            while cursor < reader.size && found.count < limit {
                let (more,next) = try reader.matches(term,from:cursor,exact:exact,room:limit-found.count)
                found += more
                cursor = next
            }
            return found
        }
        #expect(try all("aa",exact:true).map(\.offset) == [0,1,2])
        let keys = try all("key",exact:false)
        let start = Int64("aaaa 中文Key ".utf8.count + filler.utf8.count)
        #expect(keys.map(\.offset) == [Int64("aaaa 中文".utf8.count),start,start+3,Int64(body.utf8.count)-3])
        #expect(keys.allSatisfy { $0.length == 3 && $0.units == 3 })
        #expect(keys[0].preview.hasPrefix("Key y") && keys[0].preview.count == 120)
        #expect(try all("key",exact:true).count == 2)
        #expect(try all("key",exact:false,limit:2).count == 2)
        let gb = file(tree.root,"gb.txt",nil)
        let encoding = TextCodec.gb.encoding
        try #require(("前言 中文 文中中文" as String).data(using:encoding)).write(to:gb.url)
        let gbReader = try TextSource(gb,.gb)
        let (gbHits,_) = try gbReader.matches("中文",from:0,exact:true,room:10)
        // 前言(0–3) 空格(4) 中文(5–8) 空格(9) 文(10) 中(12) 中(14) 文(16)
        #expect(gbHits.map(\.offset) == [5,14] && gbHits.allSatisfy { $0.length == 4 },"\(gbHits)")
    }

    /// 原版全选文档后拷贝：读出整个文档，超过上限时说明原因。
    @Test func wholeDocumentReadHasALimit() throws {
        let tree = try Tree()
        let f = file(tree.root,"doc.txt",nil)
        let body = String(repeating:"行一\n",count:400_000)
        try Data(body.utf8).write(to:f.url)
        var progress: [Int64] = []
        let text = try TextSource(f).document { progress.append($0) }
        #expect(text == body && progress.last == Int64(body.utf8.count) && progress.count > 1)
        #expect(throws: ReadingError.self) { try TextSource(f).document(limit:1000) }
    }

    @Test func incrementalIndexAndShortReverseSearch() throws {
        let tree = try Tree()
        let f = file(tree.root,"lines.txt",nil)
        try Data(("aab"+String(repeating:"x\r\n",count:9000)+"end").utf8).write(to:f.url)
        let reader = try TextSource(f)
        #expect(try reader.find("b",from:2,backward:true,exact:true) == nil)
        let offsets = LineOffsets()
        #expect(try reader.line(9001,offsets:offsets).text == "end")
        #expect(try reader.line(8192,offsets:offsets).start == 3+8191*3)
        #expect(try reader.previous(before:2).text == "aa")
    }

    @Test func groupedRangesAndSizes() throws {
        let tree = try Tree()
        let db = try Catalog(root:tree.root,directory:tree.root)
        try db.store([file(tree.root,"a.jpg",1),file(tree.root,"A/z.jpg",2),file(tree.root,"A/c.jpg",3),
                      file(tree.root,"A/B/b.jpg",10),file(tree.root,"A/d.txt",50),file(tree.root,"C/y.jpg",nil)],generation:1)
        var q = FileQuery(category:.images)
        q.sort = .size
        q.grouping = FolderGrouping()
        let s = try db.snapshot(query:q)
        #expect(s.folders.map(\.path) == ["A","A/B","","C"])
        #expect(s.folders.map(\.bytes) == [65,10,1,nil])
        #expect(Array(s.ids(in:s.sections[0])) == [2,3])
        q.grouping?.matchingOnly = true
        let matches = try db.snapshot(query:q)
        #expect(matches.folders.map(\.bytes) == [10,5,1,nil])
        q.grouping?.nextOnly = true
        q.grouping?.sort = .count
        let merged = try db.snapshot(query:q)
        #expect(merged.folders.count == 3)
        #expect(merged.folders.first?.range.count == 3)
        #expect(merged.folders.first?.bytes == 15)
        q.grouping?.sort = .name
        q.grouping?.ascending = true
        #expect(try db.snapshot(query:q).folders.map(\.path) == ["","A","C"])
        try db.close()
    }

    @Test func boundariesAndCancellation() throws {
        let tree = try Tree()
        var f = file(tree.root,"sample.txt",nil)
        try Data(("甲😀\r\n乙\r丙\n"+String(repeating:"x",count:1100000)).utf8).write(to:f.url)
        let source = try TextSource(f)
        #expect(try source.page(at:6).start == 3)
        #expect(try source.page(count:Int.max).end == 1048576)
        #expect(try source.line(2).start == 9)
        #expect(try source.line(3).start == 13)
        #expect(try source.line(4).start == 17)
        #expect(throws:ReadingError.self) { try source.line(5) }
        #expect(throws:CancellationError.self) { try TextSource(f,cancelled:{ true }) }
        f.placeholder = true
        #expect(throws:ImageDecodeError.self) { try TextSource(f) }
    }
}

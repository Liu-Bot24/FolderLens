import AppKit
import FolderLensCore
import ImageIO

/// 在后台生成不可变富文本。只有本地栅格图能产生附件，不创建网页或执行 HTML。
struct MarkdownLayout: @unchecked Sendable {
    // 解析结果保留制表符，TextKit 的每个表格单元格则要独占一个段落。
    let content: NSAttributedString
    let displayContent: NSAttributedString
    let localImages: [Int: CGImage]
    let blockedImages: Int

    static func external(_ value: String) -> URL? {
        guard let url = URL(string:value), ["http","https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    // 从根目录描述符逐级打开。禁止符号链接、跨卷、绝对路径及远程地址。
    private static func image(_ src: String, file: ScannedFile, root: URL) -> CGImage? {
        guard root.isFileURL, let path = src.removingPercentEncoding, !path.hasPrefix("/"),
              !path.contains(":"), !path.contains("\0"), !path.contains("\\"),
              ["png","jpg","jpeg","webp","gif","bmp"].contains((path as NSString).pathExtension.lowercased()) else { return nil }
        var parts = file.relativeDirectory.split(separator:"/").map(String.init)
        for part in path.split(separator:"/") {
            if part == "." { continue }
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else { parts.append(String(part)) }
        }
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        var fd = open(root.path,O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0 else { return nil }
        let device = info.st_dev
        var url = root
        for (i,name) in parts.enumerated() {
            let last = i == parts.count-1
            url.appendPathComponent(name,isDirectory:!last)
            guard fstatat(fd,name,&info,AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == device, info.st_mode & S_IFMT == (last ? S_IFREG : S_IFDIR),
                  !CloudFile.check(url,flags:info.st_flags) else { return nil }
            let child = openat(fd,name,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (last ? 0 : O_DIRECTORY))
            guard child >= 0 else { return nil }
            close(fd)
            fd = child
            guard fstat(fd,&info) == 0, info.st_dev == device else { return nil }
        }
        guard info.st_size > 0, info.st_size <= 16*1048576,
              let data = try? FileHandle(fileDescriptor:fd,closeOnDealloc:false).read(upToCount:16*1048576),
              let source = CGImageSourceCreateWithData(data as CFData,nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.jpeg","public.png","com.compuserve.gif","org.webmproject.webp","com.microsoft.bmp"].contains(type) else { return nil }
        let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceThumbnailMaxPixelSize:800,kCGImageSourceShouldCacheImmediately:true,
            kCGImageSourceCreateThumbnailWithTransform:true]
        return CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary)
    }

    init(_ source: String, file: ScannedFile, root: URL, size: CGFloat) throws {
        let output = NSMutableAttributedString()
        var attachments = [Int:CGImage](), blocked = 0
        let inline = try NSRegularExpression(pattern:#"(!?)\[([^\]]*)\]\(([^()\s]+)\)|`([^`]+)`|\*\*([^*]+)\*\*"#)
        let mono = NSFont.monospacedSystemFont(ofSize:size-1,weight:.regular)
        let body = NSFont.systemFont(ofSize:size)
        var code: NSTextBlock?
        let blockGap = max(14,round(size*0.9))
        var afterBlock = false
        func spacing(_ block: NSTextBlock) {
            for edge in [NSRectEdge.minY, .maxY] {
                block.setWidth(blockGap,type:.absoluteValueType,for:.margin,edge:edge)
            }
        }
        let lines = source.split(omittingEmptySubsequences:false,whereSeparator:\.isNewline)
        var table: NSTextTable?
        var row = 0
        var dividers = [Int]()
        func columns(_ line: Substring) -> [String]? {
            guard line.contains("|") else { return nil }
            var text = line.trimmingCharacters(in:.whitespaces)
            if text.first == "|" { text.removeFirst() }
            if text.last == "|" { text.removeLast() }
            let cells = text.split(separator:"|",maxSplits:64,omittingEmptySubsequences:false)
            guard (2...64).contains(cells.count) else { return nil }
            return cells.map { $0.trimmingCharacters(in:.whitespaces).replacingOccurrences(of:"\t",with:" ") }
        }
        func divider(_ line: Substring, count: Int) -> Bool {
            guard let cells = columns(line), cells.count == count else { return false }
            return cells.allSatisfy { cell in
                let dash = cell.trimmingCharacters(in:CharacterSet(charactersIn:":"))
                return !dash.isEmpty && dash.allSatisfy { $0 == "-" }
            }
        }
        for (i,raw) in lines.enumerated() {
            try Task.checkCancellation()
            var line = String(raw)
            if line.hasPrefix("\u{60}\u{60}\u{60}") || line.hasPrefix("~~~") {
                table = nil
                if code != nil { code = nil }
                else {
                    let box = NSTextTable()
                    box.numberOfColumns = 1
                    box.setContentWidth(100,type:.percentageValueType)
                    spacing(box)
                    let block = NSTextTableBlock(table:box,startingRow:0,rowSpan:1,startingColumn:0,columnSpan:1)
                    block.backgroundColor = .quaternarySystemFill
                    block.setWidth(10,type:.absoluteValueType,for:.padding)
                    code = block
                }
                continue
            }
            let fence = code != nil
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4
            paragraph.paragraphSpacing = fence ? 1 : 6
            var attrs: [NSAttributedString.Key:Any] = [.font:body,.foregroundColor:NSColor.labelColor,.paragraphStyle:paragraph]
            let cells = fence ? nil : columns(raw)
            if cells?.count != table?.numberOfColumns { table = nil }
            if let cells, table == nil, i+1 < lines.count, divider(lines[i+1],count:cells.count) {
                let grid = NSTextTable()
                grid.numberOfColumns = cells.count
                grid.collapsesBorders = true
                grid.layoutAlgorithm = .automatic
                spacing(grid)
                grid.setContentWidth(100,type:.percentageValueType)
                table = grid
                row = 0
            }
            // TextKit 会折叠相邻表格外边距，表格后的普通段落需要单独设置段前距。
            if afterBlock && !fence && table == nil { paragraph.paragraphSpacingBefore = blockGap }
            afterBlock = fence || table != nil
            let start = output.length
            if let code {
                attrs[.font] = mono
                paragraph.textBlocks = [code]
            } else if let table, let cells {
                if row == 1 && divider(raw,count:table.numberOfColumns) { continue }
                line = cells.joined(separator:"\t")
                if row == 0 { attrs[.font] = NSFont.systemFont(ofSize:size,weight:.semibold) }
            } else {
                let level = line.prefix(while:{ $0 == "#" }).count
                if (1...6).contains(level), line.dropFirst(level).first == " " {
                    line.removeFirst(level+1)
                    attrs[.font] = NSFont.systemFont(ofSize:size+CGFloat(7-level)*2,weight:.bold)
                    paragraph.paragraphSpacingBefore = 14
                } else if line.hasPrefix(">") {
                    line = "▎ " + line.dropFirst()
                    attrs[.foregroundColor] = NSColor.secondaryLabelColor
                    paragraph.headIndent = 20
                } else if ["- ","* ","+ "].contains(String(line.prefix(2))) {
                    line.removeFirst(2)
                    if line.lowercased().hasPrefix("[x] ") { line = "☑  " + line.dropFirst(4) }
                    else if line.hasPrefix("[ ] ") { line = "☐  " + line.dropFirst(4) }
                    else { line = "•  " + line }
                    paragraph.headIndent = 20
                }
            }
            let ns = line as NSString
            var cursor = 0
            if !fence && ns.length <= 65536 {
                for match in inline.matches(in:line,range:NSRange(location:0,length:ns.length)) {
                    if table != nil && ns.substring(with:match.range).contains("\t") { continue }
                    output.append(NSAttributedString(string:ns.substring(with:NSRange(location:cursor,length:match.range.location-cursor)),attributes:attrs))
                    var style = attrs
                    var label: String
                    if match.range(at:4).location != NSNotFound {
                        label = ns.substring(with:match.range(at:4))
                        style[.font] = mono
                        style[.backgroundColor] = NSColor.quaternaryLabelColor
                    } else if match.range(at:5).location != NSNotFound {
                        label = ns.substring(with:match.range(at:5))
                        style[.font] = NSFont.boldSystemFont(ofSize:size)
                    } else {
                        label = ns.substring(with:match.range(at:2))
                        let src = ns.substring(with:match.range(at:3))
                        if match.range(at:1).length == 1 {
                            if attachments.count < 16, let picture = Self.image(src,file:file,root:root) {
                                attachments[output.length] = picture
                                label = "\u{fffc}"
                            } else {
                                blocked += 1
                                label = "〔未加载图片 · \(label)〕"
                                style[.foregroundColor] = NSColor.secondaryLabelColor
                            }
                        } else if let url = Self.external(src) { style[.link] = url }
                    }
                    output.append(NSAttributedString(string:label,attributes:style))
                    cursor = NSMaxRange(match.range)
                }
            }
            output.append(NSAttributedString(string:ns.substring(from:cursor)+"\n",attributes:attrs))
            if let table, !fence {
                let end = output.length
                var lower = start
                for column in 0..<table.numberOfColumns {
                    let block = NSTextTableBlock(table:table,startingRow:row,rowSpan:1,startingColumn:column,columnSpan:1)
                    block.setWidth(8,type:.absoluteValueType,for:.padding)
                    block.setWidth(0.5,type:.absoluteValueType,for:.border)
                    block.setBorderColor(.separatorColor)
                    if row == 0 { block.backgroundColor = .quaternarySystemFill }
                    let style = NSMutableParagraphStyle()
                    style.lineSpacing = 2
                    style.textBlocks = [block]
                    let next = output.mutableString.range(of:"\t",options:[],range:NSRange(location:lower,length:end-lower)).location
                    let upper = next == NSNotFound ? end : next+1
                    output.addAttribute(.paragraphStyle,value:style,range:NSRange(location:lower,length:upper-lower))
                    if next == NSNotFound { break }
                    dividers.append(next)
                    lower = upper
                }
                row += 1
            }
        }
        content = NSAttributedString(attributedString:output)
        for index in dividers { output.replaceCharacters(in:NSRange(location:index,length:1),with:"\n") }
        displayContent = dividers.isEmpty ? content : NSAttributedString(attributedString:output)
        localImages = attachments
        blockedImages = blocked
    }
}

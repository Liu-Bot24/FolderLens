import AppKit
import ApplicationServices
import FolderLensCore

enum FinderAccess {
    static let target = "com.apple.finder"
    static let key = "FolderLensAccessSetup1"

    // Request consent only from the installed application during setup.
    static func permission(ask: Bool) -> OSStatus {
        let finder = NSAppleEventDescriptor(bundleIdentifier: target)
        return AEDeterminePermissionToAutomateTarget(finder.aeDesc, typeWildCard, typeWildCard, ask)
    }

    static func setup() {
        func report(_ label: String, _ value: String) {
            FileHandle.standardOutput.write(Data("\(label) \(value)\n".utf8))
        }
        func probe(_ url: URL) -> Bool {
            // Opening the directory checks TCC without enumerating user content.
            guard let handle = opendir(url.path) else { return false }
            closedir(handle)
            return true
        }
        report("finder", String(permission(ask:true)))
        let fm = FileManager.default
        for (name,kind) in [("desktop", FileManager.SearchPathDirectory.desktopDirectory),
                            ("documents", .documentDirectory), ("downloads", .downloadsDirectory)] {
            let ok = fm.urls(for:kind,in:.userDomainMask).first.map(probe) ?? false
            report(name, ok ? "allowed" : "unavailable")
        }
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey,.volumeIsInternalKey,.volumeIsRemovableKey]
        let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys:Array(keys),options:.skipHiddenVolumes) ?? []
        var network = [URL](), external = [URL]()
        for url in volumes where url.path.hasPrefix("/Volumes/") {
            guard let v = try? url.resourceValues(forKeys:keys) else { continue }
            if v.volumeIsLocal == false { network.append(url) }
            else if v.volumeIsRemovable == true || v.volumeIsInternal == false { external.append(url) }
        }
        for (name,urls) in [("external",external),("network",network)] {
            guard !urls.isEmpty else { report(name,"not-mounted"); continue }
            let ok = urls.map(probe)
            report(name,"\(ok.filter { $0 }.count)/\(ok.count)")
        }
        UserDefaults.standard.set(true,forKey:key)
        report("setup","complete")
    }

    // Read only the source view and its selection. Never interpolate a path
    // into script source. Missing permission, grouping or ambiguity falls back.
    private static let script = """
    tell application "Finder"
        with timeout of 1 second
            if (count Finder windows) = 0 then return {}
            set w to front Finder window
            set picked to get selection
            if (count picked) is not 1 then return {}
            set folderPath to POSIX path of ((target of w) as alias)
            set filePath to POSIX path of ((item 1 of picked) as alias)
            set fieldName to ""
            set isForwardOrder to true
            if current view of w is list view then
                set col to sort column of list view options of w
                set k to name of col
                if k is name column then set fieldName to "name"
                if k is size column then set fieldName to "size"
                if k is modification date column then set fieldName to "modified"
                set isForwardOrder to (sort direction of col is normal)
            else if current view of w is icon view then
                set k to arrangement of icon view options of w
                if k is arranged by name then set fieldName to "name"
                if k is arranged by modification date then set fieldName to "modified"
                if k is arranged by size then set fieldName to "size"
            end if
            return {folderPath, filePath, fieldName, isForwardOrder}
        end timeout
    end tell
    """

    static func validScript() -> Bool {
        var error: NSDictionary?
        return NSAppleScript(source:script)?.compileAndReturnError(&error) == true
    }

    static func order(for file: URL) -> FinderOrder {
        guard permission(ask:false) == noErr else { return FinderOrder() }
        var error: NSDictionary?
        guard let result = NSAppleScript(source:script)?.executeAndReturnError(&error), error == nil,
              result.numberOfItems == 4,
              let parent = result.atIndex(1)?.stringValue,
              let selected = result.atIndex(2)?.stringValue,
              let field = result.atIndex(3)?.stringValue else { return FinderOrder() }
        return FinderOrder.match(file,parent:parent,selected:selected,field:field,ascending:result.atIndex(4)?.booleanValue == true)
    }
}

struct FinderOrder: Equatable, Sendable {
    var sort: Catalog.Sort = .name
    var ascending = true

    static func match(_ file:URL,parent:String,selected:String,field:String,ascending:Bool) -> Self {
        guard file.standardizedFileURL.path == URL(fileURLWithPath:selected,isDirectory:false).standardizedFileURL.path,
              file.deletingLastPathComponent().standardizedFileURL.path == URL(fileURLWithPath:parent,isDirectory:true).standardizedFileURL.path else { return Self() }
        switch field {
        case "name": return Self(sort:.name,ascending:ascending)
        case "modified": return Self(sort:.modified,ascending:ascending)
        case "size": return Self(sort:.size,ascending:ascending)
        default: return Self()
        }
    }
}


extension FinderOrder {
    /// Keep a bounded window even while a very large folder is still being indexed.
    func neighbors(of file:URL,hidden:Bool,cancel:CancellationFlag) -> [URL] {
        let parent = file.deletingLastPathComponent()
        guard let values = try? file.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey]) else { return [] }
        let anchor = ScannedFile(url:file,relativePath:file.lastPathComponent,name:file.lastPathComponent,
            kind:.image,byteSize:values.fileSize.map(Int64.init),modified:values.contentModificationDate)
        func before(_ a:ScannedFile,_ b:ScannedFile) -> Bool {
            if sort == .size && a.byteSize != b.byteSize {
                guard let x = a.byteSize, let y = b.byteSize else { return a.byteSize != nil }
                return ascending ? x < y : x > y
            }
            if sort == .modified && a.modified != b.modified {
                guard let x = a.modified, let y = b.modified else { return a.modified != nil }
                return ascending ? x < y : x > y
            }
            let order = a.name.localizedStandardCompare(b.name)
            let less = order == .orderedSame ? a.name.utf8.lexicographicallyPrecedes(b.name.utf8) : order == .orderedAscending
            return sort == .name && !ascending ? a.name != b.name && !less : less
        }
        var left = [ScannedFile](),right = [ScannedFile]()
        var scope = ScanScope(hidden:hidden)
        scope.direct = true
        DirectoryScanner.run(root:parent,batchSize:256,flushInterval:.milliseconds(100),
            isCancelled:{ cancel.isSet },emit:{ event in
                guard case .files(let batch) = event else { return }
                for row in batch where row.name != anchor.name && Category.media.includes(row.kind) {
                    if before(row,anchor) { left.append(row) } else { right.append(row) }
                }
                left = Array(left.sorted(by:before).suffix(32))
                right = Array(right.sorted(by:before).prefix(32))
            },sortEntries:false,scope:scope)
        return (left+[anchor]+right).map { parent.appendingPathComponent($0.name,isDirectory:false) }
    }
}

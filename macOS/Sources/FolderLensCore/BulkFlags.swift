import Foundation

/// Foundation prefetches package, volume and iCloud metadata but not
/// SF_DATALESS. Pair its stream with a bounded, name-keyed Darwin cursor.
/// Never assume both cursors have the same order or even the same entries.
final class BulkFlags {
    private let fd: Int32
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    struct Entry {
        let flags: UInt32
        let device: dev_t
        let inode: UInt64
    }
    private var flags: [Data: Entry] = [:]
    private var ended = false

    init?(_ directory: URL) {
        fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0 { return nil }
    }

    deinit { close(fd) }

    func take(_ name: String) -> UInt32? { entry(name)?.flags }

    func entry(_ name: String) -> Entry? {
        let key = Data(name.utf8)
        if let value = flags.removeValue(forKey: key) { return value }
        guard !ended else { return nil }
        // Bound memory even if directory order differs across the two APIs.
        if flags.count > 4096 { flags.removeAll(keepingCapacity: true) }
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        let wanted = UInt32(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
        list.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | wanted
        buffer.withUnsafeMutableBytes { bytes in
            let count = getattrlistbulk(fd, &list, bytes.baseAddress!, bytes.count, 0)
            guard count > 0 else { ended = true; return }
            // Fixed fields are packed on 4-byte boundaries, followed by
            // the variable NUL-terminated name referenced from attrreference_t.
            let refOffset = 4 + MemoryLayout<attribute_set_t>.size
            let deviceOffset = refOffset + MemoryLayout<attrreference_t>.size
            let flagOffset = deviceOffset + 4
            var pos = 0
            for _ in 0..<count {
                guard pos + 4 <= bytes.count else { break }
                let length = Int(bytes.loadUnaligned(fromByteOffset: pos, as: UInt32.self))
                guard length >= refOffset, pos + length <= bytes.count else { break }
                defer { pos += length }
                let mask = bytes.loadUnaligned(fromByteOffset: pos + 4, as: UInt32.self)
                guard mask & wanted == wanted, length >= flagOffset + 12 else { continue }
                let ref = bytes.loadUnaligned(fromByteOffset: pos + refOffset, as: attrreference_t.self)
                let start = refOffset + Int(ref.attr_dataoffset)
                let size = Int(ref.attr_length)
                guard start >= flagOffset + 12, size > 1, start + size <= length else { continue }
                let name = Data(bytes[(pos + start)..<(pos + start + size - 1)])
                flags[name] = Entry(flags: bytes.loadUnaligned(fromByteOffset: pos + flagOffset, as: UInt32.self),
                    device: bytes.loadUnaligned(fromByteOffset: pos + deviceOffset, as: dev_t.self),
                    inode: bytes.loadUnaligned(fromByteOffset: pos + flagOffset + 4, as: UInt64.self))
            }
        }
        return flags.removeValue(forKey: key)
    }
}

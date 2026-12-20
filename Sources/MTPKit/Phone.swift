import Foundation
import os

/// Timings for folder listings, in the system log: `log show --last 10m --predicate 'subsystem == "io.github.mtpdroid.MTPdroid"'`
let listingLog = Logger(subsystem: "io.github.mtpdroid.MTPdroid", category: "listing")

public struct Entry: Hashable, Identifiable, Sendable {
    public var id: UInt32
    public var name: String
    public var size: UInt64
    public var isFolder: Bool
    public var storage: UInt32
    public var modified: Date?

    public init(id: UInt32, name: String, size: UInt64, isFolder: Bool, storage: UInt32 = 0, modified: Date? = nil) {
        self.id = id
        self.name = name
        self.size = size
        self.isFolder = isFolder
        self.storage = storage
        self.modified = modified
    }
}

extension [Entry] {
    /// Finder's order with "Keep folders on top": folders first, then by "name", "size" or "modified"
    /// (the table's sort keys), with the name breaking ties. Entries without a date count as oldest.
    public func sorted(by key: String, ascending: Bool) -> [Entry] {
        sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            var order = ComparisonResult.orderedSame
            if key == "size", a.size != b.size { order = a.size < b.size ? .orderedAscending : .orderedDescending }
            if key == "modified" { order = (a.modified ?? .distantPast).compare(b.modified ?? .distantPast) }
            if order == .orderedSame { order = a.name.localizedStandardCompare(b.name) }
            return order == (ascending ? .orderedAscending : .orderedDescending)
        }
    }
}

public struct Storage: Hashable, Identifiable, Sendable {
    public let id: UInt32
    public let name: String
    public let free: UInt64
    public let capacity: UInt64
}

/// Where a copy of one or more files stands: the file being copied now and bytes for the whole copy.
public struct TransferProgress: Equatable, Sendable {
    public var item: String
    public var done: UInt64
    public var total: UInt64
}

/// An upload's top-level file or folder carries this until it's complete, so a copy cut off midway is never
/// mistaken for a finished one, and can be found and deleted later.
let partSuffix = ".mtpdroid-part"

/// Holds the phone path of the upload in progress, so a copy cut off by a force quit, crash or unplug is
/// deleted on the next connection. Shared by the app and the command-line tool.
let unfinishedUploadNote: String = {
    let support = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first ?? NSTemporaryDirectory()
    let folder = (support as NSString).appendingPathComponent("MTPdroid")
    try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    return (folder as NSString).appendingPathComponent("unfinished-upload")
}()

/// MTP's handle for "the top level of a storage".
public let rootID: UInt32 = 0xFFFF_FFFF

public let connectHint = """
    Unlock the phone, then pick "File transfer" in its USB notification.
    Quit Android File Transfer, OpenMTP, Image Capture and Photos: only one app can talk to the phone at a time.
    """

/// Makes a name from the phone safe to use as one path component on this Mac: the phone isn't trusted,
/// and a name like "../../x" must not escape the destination folder.
public func safeFileName(_ name: String) -> String {
    let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\0", with: "")
    return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "unnamed" : cleaned
}

/// Follows `parts` down from the storage root. Returns nil if a part is missing or sits under a file.
func walk(_ parts: some Sequence<String>, children: (UInt32) throws -> [Entry]) rethrows -> Entry? {
    var current = Entry(id: rootID, name: "", size: 0, isFolder: true)
    for part in parts {
        guard current.isFolder, let next = try children(current.id).first(where: { $0.name == part }) else { return nil }
        current = next
    }
    return current
}

/// The 32-bit low and high halves of a 64-bit offset, as MTP's partial-object operations take them.
func split(_ offset: UInt64) -> [UInt32] { [UInt32(truncatingIfNeeded: offset), UInt32(offset >> 32)] }

public final class Phone {
    /// Bytes per partial transfer: a cancel takes effect within one chunk (well under a second over USB).
    static let chunk: UInt64 = 16 << 20
    private let session: MTPSession
    /// Android's partial-object operations (GetPartialObject64, SendPartialObject, Begin/EndEditObject).
    private let hasPartialTransfers: Bool

    /// Whether the phone this was opened on is still there: false once it's unplugged or switched to Charging only.
    public var isAttached: Bool { session.isAttached }

    /// Whether this phone is the device `usb` was found on.
    public func isOn(_ usb: USBCandidate) -> Bool { session.isOn(usb) }

    /// Opens the first phone found, for the CLI; the app opens each phone it finds with `init(_:)`.
    public convenience init() throws {
        guard let usb = try USBCandidate.all().first else { throw MTPError("No phone found.\n" + connectHint, reason: .noPhone) }
        try self.init(usb)
    }

    public init(_ usb: USBCandidate) throws {
        session = try MTPSession(usb, busyHint: connectHint)
        var info = Reader(bytes: try session.data(0x1001, []))  // GetDeviceInfo
        _ = try info.take(8)     // standard version, vendor extension id and version
        _ = try info.string()    // vendor extension description
        _ = try info.take(2)     // functional mode
        let operations = Set(try (0..<(try info.u32())).map { _ in try info.u16() })
        hasPartialTransfers = [0x95C1, 0x95C2, 0x95C4, 0x95C5].allSatisfy(operations.contains)
        removeUnfinishedUpload()
    }

    /// Deletes the partial copy left by an upload that was cut off before it could clean up after itself.
    private func removeUnfinishedUpload() {
        guard let path = try? String(contentsOfFile: unfinishedUploadNote, encoding: .utf8) else { return }
        if path.hasSuffix(partSuffix), let (_, entry) = try? locate(path) { try? delete(entry.id) }
        try? FileManager.default.removeItem(atPath: unfinishedUploadNote)
    }

    public var name: String {
        let friendly = try? session.data(0x1015, [0xD402])  // GetDevicePropValue: DeviceFriendlyName
        var reader = Reader(bytes: friendly ?? [])
        let text = (try? reader.string()) ?? ""
        return text.isEmpty ? "Android phone" : text
    }

    public func storages() throws -> [Storage] {
        var ids = Reader(bytes: try session.data(0x1004, []))  // GetStorageIDs
        let storages = try (0..<(try ids.u32())).map { _ in
            let id = try ids.u32()
            var info = Reader(bytes: try session.data(0x1005, [id]))  // GetStorageInfo
            _ = try info.take(6)  // storage type, filesystem type, access capability
            let capacity = try info.uint(8), free = try info.uint(8)
            _ = try info.take(4)  // free space in objects
            let name = try info.string()
            return Storage(id: id, name: name.isEmpty ? "Storage \(id)" : name, free: free, capacity: capacity)
        }
        if storages.isEmpty { throw MTPError("The phone shows no storage.\n" + connectHint, reason: .noStorage) }
        return storages
    }

    /// Lists a folder's names, sizes and types, plus modification dates if asked: only the file list shows them,
    /// and on a Galaxy S23 they cost as much as the other three together (1.4 s of 3.1 s for 11,208 files).
    public func children(of folder: UInt32, storage: UInt32, withDates: Bool = false) throws -> [Entry] {
        try list(folder, storage: storage, [0xDC07, 0xDC04, 0xDC02] + (withDates ? [0xDC09] : []))  // name, size, format, date
    }

    /// Lists a folder with one GetObjectPropList request per property, instead of a request per file:
    /// on a Galaxy S23, 11,208 files take 1.7 s this way for name, size and type, versus 128 s file by file.
    // shortcut: needs GetObjectPropList (every Android since 4.0); add a GetObjectInfo fallback if a device lacks it.
    func list(_ folder: UInt32, storage: UInt32, _ wanted: [UInt32]) throws -> [Entry] {
        // Android lists a storage's top level with handle 0; 0xFFFFFFFF makes it scan the whole phone first.
        let handle = folder == rootID ? 0 : folder
        // One property per request: asking for all at once (0xFFFFFFFF) failed on big folders with 0xA801.
        var properties = wanted
        if folder == rootID { properties.append(0xDC01) }   // handle 0 returns every storage's top level
        var entries: [UInt32: Entry] = [:]
        for property in properties {
            let start = ContinuousClock.now
            let data = try session.data(0x9805, [handle, 0, property, 0, 1])
            listingLog.notice("Folder \(handle) property \(String(format: "0x%04X", property), privacy: .public): \(Int((.now - start) / .milliseconds(1))) ms, \(data.count) bytes")
            try parsePropList(data, into: &entries)
        }
        entries[handle] = nil  // Android includes the folder itself at depth 1
        return entries.values.filter { folder != rootID || $0.storage == storage }
    }

    /// A phone folder's path as `locate` takes it: "/Internal storage/DCIM".
    func path(of folder: UInt32, storage: UInt32) throws -> String {
        var names: [String] = []
        var current = folder
        while current != rootID, current != 0, names.count < 64 {  // Android's top-level items have parent 0
            var name = Reader(bytes: try session.data(0x9803, [current, 0xDC07]))  // GetObjectPropValue: ObjectFileName
            names.insert(try name.string(), at: 0)
            var parent = Reader(bytes: try session.data(0x9803, [current, 0xDC0B]))  // ParentObject
            current = try parent.u32()
        }
        guard let storageName = try storages().first(where: { $0.id == storage })?.name else {
            throw MTPError("Lost track of the phone's storage.")
        }
        return "/" + ([storageName] + names).joined(separator: "/")
    }

    /// "/Internal storage/DCIM" -> that storage's id and the DCIM entry.
    public func locate(_ path: String) throws -> (storage: UInt32, entry: Entry) {
        let parts = path.split(separator: "/").map(String.init)
        guard let first = parts.first else { throw MTPError("Start the path with a storage name. See `mtpdroid ls /`.") }
        guard let storage = try storages().first(where: { $0.name == first }) else {
            throw MTPError("No storage named \"\(first)\". See `mtpdroid ls /`.")
        }
        guard let entry = try walk(parts.dropFirst(), children: { try children(of: $0, storage: storage.id) }) else {
            throw MTPError("Not on the phone: \(path)")
        }
        return (storage.id, entry)
    }

    /// Copies a phone file, or a folder with everything in it, to the path `destination`, which must not exist yet.
    /// On an error or a cancel (`CancellationError`) nothing is left at `destination`. Returns the bytes copied.
    /// Paths are strings, not URLs: file URLs turn "ü" into "u" + "¨", and names should arrive as the phone has them.
    @discardableResult
    public func download(_ item: Entry, storage: UInt32, to destination: String,
                         progress: @escaping (TransferProgress) -> Void, isCancelled: @escaping () -> Bool) throws -> UInt64 {
        guard !FileManager.default.fileExists(atPath: destination) else {
            throw MTPError("Already exists, not overwriting: \(destination)")
        }
        // List everything first, so progress covers the whole copy. Folders come before what's in them.
        var folders: [(entry: Entry, path: String)] = []
        var files: [(entry: Entry, path: String)] = []
        func plan(_ entry: Entry, at path: String) throws {
            if isCancelled() { throw CancellationError() }
            guard entry.isFolder else { return files.append((entry, path)) }
            folders.append((entry, path))
            for child in try children(of: entry.id, storage: storage, withDates: true) {
                try plan(child, at: (path as NSString).appendingPathComponent(safeFileName(child.name)))
            }
        }
        var top = item
        if top.modified == nil {  // the CLI finds its item by path, without dates
            var value = Reader(bytes: try session.data(0x9803, [item.id, 0xDC09]))  // GetObjectPropValue: DateModified
            top.modified = mtpDate(try value.string())
        }
        try plan(top, at: destination)
        let total = files.reduce(0) { $0 + $1.entry.size }
        progress(TransferProgress(item: item.name, done: 0, total: total))
        do {
            for (_, folder) in folders where mkdir(folder, 0o755) != 0 {  // not FileManager: it decomposes names too
                throw MTPError("Could not create \(folder): \(String(cString: strerror(errno)))")
            }
            var done: UInt64 = 0
            for (entry, path) in files {
                let before = done
                try receiveFile(entry, to: path, isCancelled: isCancelled) { n in
                    progress(TransferProgress(item: entry.name, done: before + n, total: total))
                }
                setModified(path, entry.modified)
                done += entry.size
            }
            // Innermost first: writing into a folder changes its date.
            for (entry, path) in folders.reversed() { setModified(path, entry.modified) }
        } catch {
            try? FileManager.default.removeItem(atPath: destination)  // never leave a partial copy behind
            throw error
        }
        return total
    }

    /// Copies a Mac file, or a folder with everything in it, into a phone folder. Fails if the name is taken there.
    /// On an error or a cancel (`CancellationError`) whatever was created on the phone is deleted again; if this
    /// process dies first, the next connection deletes it (see `unfinishedUploadNote`).
    /// Returns the bytes copied.
    @discardableResult
    public func upload(_ source: URL, into folder: UInt32, storage: UInt32,
                       progress: @escaping (TransferProgress) -> Void, isCancelled: @escaping () -> Bool) throws -> UInt64 {
        let name = source.lastPathComponent, partName = name + partSuffix
        let existing = try list(folder, storage: storage, [0xDC07])  // names only: 0.2 s for 11,208 files, not 1.7 s
        guard !existing.contains(where: { $0.name == name }) else {
            throw MTPError("“\(name)” is already on the phone here. Delete or rename it first.")
        }
        if let leftover = existing.first(where: { $0.name == partName }) { try delete(leftover.id) }  // from an earlier cut-off copy
        // List everything first, so progress covers the whole copy. Folders come before what's in them.
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        var items: [(url: URL, isFolder: Bool, size: UInt64)] = []
        let top = try source.resourceValues(forKeys: keys)
        if top.isDirectory == true {
            items.append((source, true, 0))
            // shortcut: skips hidden files (.DS_Store and the like) and symbolic links.
            let walker = FileManager.default.enumerator(at: source, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            while let url = walker?.nextObject() as? URL {
                let values = try url.resourceValues(forKeys: keys)
                if values.isDirectory == true { items.append((url, true, 0)) }
                else if values.isRegularFile == true { items.append((url, false, UInt64(values.fileSize ?? 0))) }
            }
        } else if top.isRegularFile == true {
            items.append((source, false, UInt64(top.fileSize ?? 0)))
        } else {
            throw MTPError("“\(name)” isn't a file or folder that can be copied.")
        }
        let total = items.reduce(0) { $0 + $1.size }
        progress(TransferProgress(item: name, done: 0, total: total))

        // Mac folder -> its copy on the phone. Keys are normalized: URLs may spell "ü" either way.
        func key(_ url: URL) -> String { url.path.precomposedStringWithCanonicalMapping }
        var handles = [key(source.deletingLastPathComponent()): folder]
        var created: UInt32?  // the top-level copy, deleted again if anything fails
        var done: UInt64 = 0
        try (path(of: folder, storage: storage) + "/" + partName).write(toFile: unfinishedUploadNote, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: unfinishedUploadNote) }
        do {
            for (index, item) in items.enumerated() {
                if isCancelled() { throw CancellationError() }
                guard let parent = handles[key(item.url.deletingLastPathComponent())] else {
                    throw MTPError("Lost track of the folder for \(item.url.path).")
                }
                let itemName = item.url.lastPathComponent
                let phoneName = index == 0 ? partName : itemName  // the top level gets its real name once complete
                let handle: UInt32
                if item.isFolder {
                    handle = try sendObjectInfo(name: phoneName, format: 0x3001, size: 0, into: parent, storage: storage)
                    handles[key(item.url)] = handle
                } else {
                    let before = done
                    handle = try sendFile(item.url.path, as: phoneName, size: item.size, into: parent, storage: storage,
                                          isCancelled: isCancelled) { n in
                        progress(TransferProgress(item: itemName, done: before + n, total: total))
                    }
                    done += item.size
                }
                if created == nil { created = handle }
            }
            if let created { try rename(created, to: name) }
        } catch {
            if let created { _ = try? session.run(0x100B, [created, 0]) }  // DeleteObject: remove the partial copy
            throw error
        }
        return total
    }

    public func makeFolder(_ name: String, in folder: UInt32, storage: UInt32) throws {
        try sendObjectInfo(name: name, format: 0x3001, size: 0, into: folder, storage: storage)  // format "association"
    }

    public func rename(_ id: UInt32, to name: String) throws {
        try session.run(0x9804, [id, 0xDC07], send: .bytes(try mtpString(name)))  // SetObjectPropValue: ObjectFileName
    }

    /// Deletes a file, or a folder with everything in it (Android deletes folders recursively).
    public func delete(_ id: UInt32) throws {
        try session.run(0x100B, [id, 0])  // DeleteObject
    }

    // MARK: One file

    private func receiveFile(_ file: Entry, to path: String, isCancelled: () -> Bool,
                             progress: @escaping (UInt64) -> Void) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)  // O_EXCL: never overwrite
        guard fd >= 0 else { throw MTPError("Could not create \(path): \(String(cString: strerror(errno)))") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var done: UInt64 = 0
        let write: (UnsafeRawBufferPointer) throws -> Void = { chunk in
            try output.write(contentsOf: chunk)
            done += UInt64(chunk.count)
            progress(done)
        }
        if hasPartialTransfers {
            while done < file.size {
                if isCancelled() { throw CancellationError() }
                let before = done
                let length = UInt32(min(Self.chunk, file.size - done))
                try session.run(0x95C1, [file.id] + split(done) + [length], receive: write)  // GetPartialObject64
                guard done > before else { throw MTPError("\(file.name) changed on the phone during the copy.") }
            }
        } else {
            if isCancelled() { throw CancellationError() }
            try session.run(0x1009, [file.id], receive: write)  // GetObject: all at once, can't stop midway
        }
        guard done == file.size else { throw MTPError("\(file.name): got \(done) of \(file.size) bytes.") }
    }

    /// Gives a downloaded file or folder the phone's modification date, as Finder keeps dates when it copies.
    private func setModified(_ path: String, _ date: Date?) {
        guard let date else { return }
        let time = timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)
        utimes(path, [time, time])  // access and modification; a file without the date is still a good copy
    }

    /// Sends one Mac file into a phone folder and returns the new file's handle.
    private func sendFile(_ path: String, as name: String, size: UInt64, into folder: UInt32, storage: UInt32,
                          isCancelled: () -> Bool, progress: @escaping (UInt64) -> Void) throws -> UInt32 {
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? input.close() }
        var done: UInt64 = 0
        func reader(_ length: UInt64) -> Outgoing {
            Outgoing(length: length) { buffer in
                let n = Darwin.read(input.fileDescriptor, buffer.baseAddress, buffer.count)
                guard n >= 0 else { throw MTPError("Could not read \(path): \(String(cString: strerror(errno)))") }
                done += UInt64(n)
                progress(done)
                return n
            }
        }
        guard hasPartialTransfers else {
            // ObjectInfo's size field is 32 bits, so without partial transfers 4 GB is the limit.
            guard size < 0xFFFF_FFFF else { throw MTPError("This phone can't take files of 4 GB or more.") }
            if isCancelled() { throw CancellationError() }
            let handle = try sendObjectInfo(name: name, format: 0x3000, size: size, into: folder, storage: storage)
            try session.run(0x100D, [], send: reader(size))  // SendObject: all at once, can't stop midway
            return handle
        }
        // Create an empty file, then fill it in chunks with SendPartialObject. Chunks make cancel work,
        // and their 64-bit offsets make files of 4 GB or more work.
        let handle = try sendObjectInfo(name: name, format: 0x3000, size: 0, into: folder, storage: storage)
        do {
            try session.run(0x100D, [], send: .bytes([]))  // SendObject: the empty file
            try session.run(0x95C4, [handle])  // BeginEditObject
            defer { _ = try? session.run(0x95C5, [handle]) }  // EndEditObject
            while done < size {
                if isCancelled() { throw CancellationError() }
                let length = min(Self.chunk, size - done)
                try session.run(0x95C2, [handle] + split(done) + [UInt32(length)], send: reader(length))  // SendPartialObject
            }
        } catch {
            _ = try? session.run(0x100B, [handle, 0])  // DeleteObject: no partial file left on the phone
            throw error
        }
        return handle
    }

    /// Announces a new file or folder and returns its handle.
    @discardableResult
    private func sendObjectInfo(name: String, format: UInt16, size: UInt64, into folder: UInt32, storage: UInt32) throws -> UInt32 {
        var info = le(storage) + le16(format) + le16(0) + le(UInt32(size))  // storage, format, protection, size
        info += le16(0) + [UInt8](repeating: 0, count: 24)                  // thumbnail and image fields: none
        info += le(folder) + le16(format == 0x3001 ? 1 : 0) + le(0) + le(0)  // parent, association type (1 = folder), desc, sequence
        info += try mtpString(name) + mtpString("") + mtpString("") + mtpString("")  // name, created, modified, keywords
        let response = try session.run(0x100C, [storage, folder], send: .bytes(info))  // SendObjectInfo
        guard response.count >= 3 else { throw MTPError("The phone didn't say where it put \(name).") }
        return response[2]  // storage, parent, new handle
    }
}

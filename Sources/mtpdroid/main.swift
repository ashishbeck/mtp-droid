import Foundation
import MTPKit
import os

let usage = """
    usage: mtpdroid devices
           mtpdroid ls [-l] [/storage/folder]           -l shows sizes in bytes
           mtpdroid get /storage/path [local-path]    copies a file or a whole folder from the phone
           mtpdroid put local-path /storage/folder    copies a file or a whole folder to the phone
           mtpdroid rm [-r] /storage/path...          deletes from the phone; -r is needed for folders
    Paths on the phone start with a storage name, e.g. "/Internal storage/DCIM". `mtpdroid ls /` lists them.
    Ctrl-C stops a copy and removes the partial copy.
    """

/// Set by Ctrl-C; transfers check it between chunks and clean up after themselves.
let cancelled = OSAllocatedUnfairLock(initialState: false)
signal(SIGINT, SIG_IGN)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
// @Sendable keeps it off the main actor that top-level code belongs to: it runs on a global queue.
interrupt.setEventHandler { @Sendable in cancelled.withLock { $0 = true } }
interrupt.resume()

func bytes(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file) }

func showProgress(_ p: TransferProgress) {
    let percent = p.total > 0 ? Double(p.done) * 100 / Double(p.total) : 100
    FileHandle.standardError.write(Data(String(format: "\r%5.1f%%", percent).utf8))
}

func report(_ action: String, _ size: UInt64, _ time: Duration) {
    let seconds = Double(time.components.seconds) + Double(time.components.attoseconds) / 1e18
    let rate = seconds > 0 ? bytes(UInt64(Double(size) / seconds)) + "/s" : "-"
    print("\r\(action) \(bytes(size)) in \(String(format: "%.2f", seconds)) s (\(rate))")
}

func listDevices() throws {
    let found = try USBCandidate.all()
    if found.isEmpty { print("No phone found.\n" + connectHint) }
    for usb in found { print(usb.label) }
}

func list(_ path: String, exact: Bool) throws {
    let phone = try Phone()
    if path.split(separator: "/").isEmpty {
        print(phone.name)
        for s in try phone.storages() { print("  \(s.name)  (\(bytes(s.free)) free of \(bytes(s.capacity)))") }
        return
    }
    let clock = ContinuousClock()
    let start = clock.now
    let (storage, folder) = try phone.locate(path)
    guard folder.isFolder else { throw MTPError("Not a folder: \(path)") }
    let entries = try phone.children(of: folder.id, storage: storage)
    let took = clock.now - start
    for e in entries.sorted(by: { ($0.isFolder ? 0 : 1, $0.name) < ($1.isFolder ? 0 : 1, $1.name) }) {
        print(e.isFolder ? "  \(e.name)/" : "  \(e.name)  \(exact ? "\(e.size) bytes" : bytes(e.size))")
    }
    print("\(entries.count) items, listed in \(took)")
}

func get(_ remote: String, to local: String?) throws {
    let phone = try Phone()
    let (storage, item) = try phone.locate(remote)
    let target = local ?? safeFileName(item.name)
    var size: UInt64 = 0
    let took = try ContinuousClock().measure {
        size = try phone.download(item, storage: storage, to: target, progress: showProgress,
                                  isCancelled: { cancelled.withLock { $0 } })
    }
    report("Downloaded", size, took)
}

func put(_ local: String, into remote: String) throws {
    let phone = try Phone()
    let (storage, folder) = try phone.locate(remote)
    guard folder.isFolder else { throw MTPError("Not a folder on the phone: \(remote)") }
    var size: UInt64 = 0
    let took = try ContinuousClock().measure {
        size = try phone.upload(URL(fileURLWithPath: local), into: folder.id, storage: storage, progress: showProgress,
                                isCancelled: { cancelled.withLock { $0 } })
    }
    report("Uploaded", size, took)
}

/// Deletes each path, listing each parent folder once: deleting 5,000 files one connection at a time would take hours.
/// Keeps going past paths it can't delete, and fails at the end if there were any.
func remove(_ paths: [String], recursive: Bool) throws {
    let phone = try Phone()
    var folders: [String: (storage: UInt32, items: [String: Entry])] = [:]
    var failed = 0
    for path in paths {
        do {
            let parent = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
            guard parent != "/", !name.isEmpty else { throw MTPError("Won't delete a whole storage: \(path)") }
            if folders[parent] == nil {
                let (storage, folder) = try phone.locate(parent)
                let items = try phone.children(of: folder.id, storage: storage)
                folders[parent] = (storage, Dictionary(items.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }))
            }
            guard let item = folders[parent]?.items[name] else { throw MTPError("Not on the phone: \(path)") }
            guard !item.isFolder || recursive else { throw MTPError("\(path) is a folder. Use `rm -r` to delete it with everything in it.") }
            try phone.delete(item.id)
            print("Deleted \(path)")
        } catch {
            failed += 1
            FileHandle.standardError.write(Data((((error as? MTPError)?.description ?? "\(error)") + "\n").utf8))
        }
    }
    if failed > 0 { throw MTPError("\(failed) of \(paths.count) not deleted.") }
}

let args = Array(CommandLine.arguments.dropFirst())
do {
    switch (args.first, args.count) {
    case ("devices", 1): try listDevices()
    case ("ls", _) where args.count <= 3:
        let exact = args.dropFirst().first == "-l"
        try list(args.dropFirst(exact ? 2 : 1).first ?? "/", exact: exact)
    case ("get", 2...3): try get(args[1], to: args.count == 3 ? args[2] : nil)
    case ("put", 3): try put(args[1], into: args[2])
    case ("rm", 2...) where args[1] != "-r": try remove(Array(args.dropFirst()), recursive: false)
    case ("rm", 3...) where args[1] == "-r": try remove(Array(args.dropFirst(2)), recursive: true)
    default:
        print(usage)
        exit(2)
    }
} catch is CancellationError {
    FileHandle.standardError.write(Data("\rCancelled. The partial copy was removed.\n".utf8))
    exit(130)
} catch {
    let message = (error as? MTPError)?.description ?? error.localizedDescription
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

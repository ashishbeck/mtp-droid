import Foundation
import MTPKit
import Observation
import os

/// Owns the phone connection. Its blocking USB calls run on this actor's own serial queue,
/// so a 30-second transfer never ties up Swift's shared threads.
actor PhoneService {
    private let queue = DispatchSerialQueue(label: "MTPdroid.phone")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var phone: Phone?

    func connect() throws -> (name: String, storages: [Storage]) {
        phone = nil  // close a stale session before opening a new one
        let phone = try Phone()
        let storages = try phone.storages()
        self.phone = phone
        return (phone.name, storages)
    }

    func disconnect() { phone = nil }

    /// True while a phone is plugged in, whether or not we're connected to it.
    func isAttached() -> Bool { (try? USBCandidate.all().isEmpty) == false }

    func run<T: Sendable>(_ work: @Sendable (Phone) throws -> T) throws -> T {
        guard let phone else { throw MTPError("The phone is disconnected.") }
        return try work(phone)
    }
}

@MainActor @Observable
final class BrowserModel {
    private let service = PhoneService()
    /// Set by Cancel; transfers check it between 16 MB chunks and remove their partial copy.
    private let cancelRequested = OSAllocatedUnfairLock(initialState: false)
    private(set) var phoneName = ""
    private(set) var storages: [Storage] = []
    private(set) var storageID: UInt32?
    private(set) var path: [Entry] = []  // folders from the storage's top level down
    private(set) var entries: [Entry] = []
    private(set) var problem: String? = "Looking for a phone…"  // why no phone is shown
    private(set) var loading = false
    private(set) var transfer: TransferProgress?
    var error: String?

    var storage: Storage? { storages.first { $0.id == storageID } }
    private var folderID: UInt32 { path.last?.id ?? rootID }

    // shortcut: polls USB every 2 s; switch to IOKit or libusb hotplug notifications if it shows up in battery use.
    func watchForPhone() async {
        while !Task.isCancelled {
            if storages.isEmpty {
                await connect()
            } else if await !service.isAttached() {
                await service.disconnect()
                storages = []
                storageID = nil
                path = []
                entries = []
                problem = "The phone was unplugged.\n" + connectHint
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func connect() async {
        do {
            let (name, found) = try await service.connect()
            phoneName = name
            storages = found
            problem = nil
            select(found.first?.id)
        } catch {
            problem = Self.message(error)
        }
    }

    func select(_ id: UInt32?) {
        guard id != storageID else { return }
        storageID = id
        path = []
        reload()
    }

    func open(_ folder: Entry) {
        guard folder.isFolder else { return }
        path.append(folder)
        reload()
    }

    /// Goes back up to `depth` folders below the storage's top level (0 = the top level).
    func goTo(depth: Int) {
        guard depth >= 0, depth < path.count else { return }
        path = Array(path.prefix(depth))
        reload()
    }

    private func reload() {
        entries = []
        Task { await refresh() }
    }

    func refresh() async {
        guard let storage else { return }
        let folder = folderID
        loading = true
        defer { loading = false }
        do {
            let list = try await service.run { try $0.children(of: folder, storage: storage.id) }
            guard folder == folderID else { return }  // the user moved on while this was loading
            entries = list.sorted { $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            self.error = Self.message(error)
        }
    }

    // MARK: Transfers

    func cancelTransfer() { cancelRequested.withLock { $0 = true } }

    /// Copies the selected files and folders into ~/Downloads, never overwriting what's there.
    func download(_ ids: Set<UInt32>) {
        guard let storage, let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let items = entries.filter { ids.contains($0.id) }
        Task {
            for item in items {
                do {
                    try await receive(item, storage: storage.id, to: Self.unusedPath(in: downloads.path, for: safeFileName(item.name)))
                } catch {
                    report(error)
                    break
                }
            }
        }
    }

    /// Copies a file or folder dragged out of the window into a temporary folder; the drop target copies it from there.
    // shortcut: these copies stay in the temporary folder until macOS clears it; delete them after the drop if disk use matters.
    func exportForDrag(_ item: Entry) async throws -> URL {
        guard let storage else { throw MTPError("The phone is disconnected.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MTPdroid-drag/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = (folder.path as NSString).appendingPathComponent(safeFileName(item.name))
        do {
            try await receive(item, storage: storage.id, to: path)
        } catch {
            report(error)
            throw error
        }
        return URL(fileURLWithPath: path)
    }

    private func receive(_ item: Entry, storage: UInt32, to path: String) async throws {
        defer { transfer = nil }
        let cancel = cancelRequested
        try await service.run { phone in
            cancel.withLock { $0 = false }
            try phone.download(item, storage: storage, to: path, progress: { progress in
                Task { @MainActor in self.transfer = progress }
            }, isCancelled: { cancel.withLock { $0 } })
        }
    }

    /// Copies files and folders dropped on the window, or picked with Upload, into the folder being shown.
    func upload(_ urls: [URL]) {
        guard let storage else { return }
        let folder = folderID
        let cancel = cancelRequested
        Task {
            for url in urls {
                do {
                    try await service.run { phone in
                        cancel.withLock { $0 = false }
                        try phone.upload(url, into: folder, storage: storage.id, progress: { progress in
                            Task { @MainActor in self.transfer = progress }
                        }, isCancelled: { cancel.withLock { $0 } })
                    }
                } catch {
                    report(error)
                    break
                }
            }
            transfer = nil
            if folder == folderID { await refresh() }
        }
    }

    // MARK: Changes on the phone

    func makeFolder(named name: String) {
        guard let storage else { return }
        guard let name = Self.validName(name) else { error = Self.badName; return }
        let folder = folderID
        change { try $0.makeFolder(name, in: folder, storage: storage.id) }
    }

    func rename(_ entry: Entry, to name: String) {
        guard let name = Self.validName(name) else { error = Self.badName; return }
        guard name != entry.name else { return }
        change { try $0.rename(entry.id, to: name) }
    }

    func delete(_ ids: Set<UInt32>) {
        let doomed = entries.filter { ids.contains($0.id) }.map(\.id)
        change { phone in for id in doomed { try phone.delete(id) } }
    }

    private func change(_ work: @escaping @Sendable (Phone) throws -> Void) {
        Task {
            do { try await service.run(work) } catch { report(error) }
            await refresh()
        }
    }

    // MARK: Helpers

    /// Shows an error, except a cancel: the user asked for that one.
    private func report(_ error: Error) {
        if !(error is CancellationError) { self.error = Self.message(error) }
    }

    private static let badName = "Names can't be empty, contain “/”, or be “.” or “..”."

    private static func validName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.contains("/") || name == "." || name == ".." ? nil : name
    }

    static func message(_ error: Error) -> String { (error as? MTPError)?.description ?? error.localizedDescription }

    /// "photo.jpg", then "photo 2.jpg", "photo 3.jpg"... whichever doesn't exist yet in `folder`.
    static func unusedPath(in folder: String, for name: String) -> String {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var path = (folder as NSString).appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: path) {
            path = (folder as NSString).appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return path
    }
}

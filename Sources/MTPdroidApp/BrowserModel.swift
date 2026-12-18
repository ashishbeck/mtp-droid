import Foundation
import MTPKit
import Observation
import os

let listingLog = Logger(subsystem: "io.github.mtpdroid.MTPdroid", category: "listing")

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

    /// True while the phone we have open is still on USB.
    func isAttached() -> Bool { phone?.isAttached ?? false }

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
    private(set) var problem: (any Error)?  // why no phone is shown; nil while looking for the first time
    private(set) var loading = false
    private(set) var transfer: TransferProgress?
    var error: String?

    var storage: Storage? { storages.first { $0.id == storageID } }
    private var folderID: UInt32 { path.last?.id ?? rootID }

    /// Connects when a phone shows up and notices when it goes. USB plug events trigger a check at once; while
    /// there's no usable phone, a check every 2 s also catches what USB doesn't announce: an unlock, another app quitting.
    func watchForPhone() async {
        await withDiscardingTaskGroup { group in
            group.addTask {
                for await _ in usbChanges() {
                    listingLog.notice("USB change")
                    // libusb learns of the change on its own thread, so look again shortly after too.
                    for delay in [0.0, 0.5, 2.0] {
                        try? await Task.sleep(for: .seconds(delay))
                        await self.check()
                    }
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    if await self.storages.isEmpty { await self.check() }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    private var checking = false
    private var checkAgain = false

    /// One check at a time: one asked for while another runs makes that one go around again.
    private func check() async {
        if checking { return checkAgain = true }
        checking = true
        defer { checking = false }
        repeat {
            checkAgain = false
            if storages.isEmpty {
                await connect()
            } else if await !service.isAttached() {
                await lose(MTPError("The phone was unplugged or switched to Charging only.", reason: .noPhone))
            }
        } while checkAgain
    }

    private func connect() async {
        do {
            let (name, found) = try await service.connect()
            phoneName = name
            storages = found
            problem = nil
            listingLog.notice("Connected to \(name, privacy: .public)")
            select(found.first?.id)
        } catch {
            problem = error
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
        let name = path.last?.name ?? storage.name
        let asked = ContinuousClock.now
        loading = true
        defer { loading = false }
        do {
            let (list, started, fetched) = try await service.run { phone in
                let started = ContinuousClock.now
                return (try phone.children(of: folder, storage: storage.id, withDates: true), started, ContinuousClock.now)
            }
            guard folder == folderID else { return }  // the user moved on while this was loading
            let back = ContinuousClock.now
            entries = list.sorted(by: "name", ascending: true)  // the table re-sorts by whichever column is chosen
            func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Int { Int((to - from) / .milliseconds(1)) }
            listingLog.notice("Listed \(name, privacy: .public), \(list.count) items: waited \(ms(asked, started)) ms for the phone, fetched in \(ms(started, fetched)) ms, back on the main thread after \(ms(fetched, back)) ms, sorted in \(ms(back, .now)) ms")
        } catch {
            report(error)
        }
    }

    /// Back to the connect screen, because the phone went away or a request hit something those screens explain.
    private func lose(_ problem: any Error) async {
        listingLog.notice("Lost the phone: \(Self.message(problem), privacy: .public)")
        await service.disconnect()
        storages = []
        storageID = nil
        path = []
        entries = []
        self.problem = problem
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

    /// Copies a file or folder dragged out of the window to where the drop target asked for it.
    func export(_ item: Entry, to path: String) async throws {
        guard let storage else { throw MTPError("The phone is disconnected.") }
        do {
            try await receive(item, storage: storage.id, to: path)
        } catch {
            report(error)
            throw error
        }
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
        if (error as? MTPError)?.reason != nil {
            Task { await lose(error) }  // e.g. the phone was switched to Charging only mid-request: no alert, the connect screen
        } else if !(error is CancellationError) {
            self.error = Self.message(error)
        }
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

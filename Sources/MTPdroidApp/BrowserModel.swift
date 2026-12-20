import Foundation
import MTPKit
import Observation
import os

let listingLog = Logger(subsystem: "io.github.mtpdroid.MTPdroid", category: "listing")

/// A phone that's open, as the sidebar lists it. `id` is the app's own key for it.
struct ConnectedPhone: Identifiable, Sendable {
    let id: Int
    let name: String
    let storages: [Storage]
}

/// One storage on one phone: storage IDs repeat across phones.
struct StorageRef: Hashable {
    let phone: Int
    let storage: UInt32
}

/// Owns the phone connections. Their blocking USB calls run on this actor's own serial queue,
/// so a 30-second transfer never ties up Swift's shared threads.
// shortcut: one queue for every phone, so browsing one waits for a copy on another; give each its own if that matters.
actor PhoneService {
    private let queue = DispatchSerialQueue(label: "MTPdroid.phone")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var phones: [Int: Phone] = [:]
    private var nextKey = 1

    /// Opens every phone on USB that isn't open yet. Returns the ones that opened, and why any others didn't.
    func connectNew() -> (opened: [ConnectedPhone], failures: [any Error]) {
        let found: [USBCandidate]
        do { found = try USBCandidate.all() } catch { return ([], [error]) }
        var tried: [USBCandidate] = []
        var opened: [ConnectedPhone] = []
        var failures: [any Error] = []
        for usb in found where !phones.values.contains(where: { $0.isOn(usb) }) && !tried.contains(where: { $0.isSameDevice(as: usb) }) {
            tried.append(usb)
            do {
                let phone = try Phone(usb)
                let storages = try phone.storages()
                phones[nextKey] = phone
                opened.append(ConnectedPhone(id: nextKey, name: phone.name, storages: storages))
                nextKey += 1
            } catch {
                failures.append(error)
            }
        }
        return (opened, failures)
    }

    func disconnect(_ key: Int) { phones[key] = nil }

    /// The open phones that have left USB: unplugged, or switched to Charging only.
    func gone() -> [Int] { phones.filter { !$0.value.isAttached }.map(\.key) }

    func run<T: Sendable>(_ key: Int, _ work: @Sendable (Phone) throws -> T) throws -> T {
        guard let phone = phones[key] else { throw MTPError("The phone is disconnected.", reason: .noPhone) }
        return try work(phone)
    }
}

@MainActor @Observable
final class BrowserModel {
    private let service = PhoneService()
    /// Set by Cancel; transfers check it between 16 MB chunks and remove their partial copy.
    private let cancelRequested = OSAllocatedUnfairLock(initialState: false)
    private(set) var phones: [ConnectedPhone] = []
    private(set) var selected: StorageRef?  // the storage being browsed
    private(set) var path: [Entry] = []  // folders from the storage's top level down
    /// The folder each storage was left in, so switching back returns there. Memory only, and dropped when its
    /// phone goes: folder IDs last only as long as the phone's connection.
    private var paths: [StorageRef: [Entry]] = [:]
    private(set) var entries: [Entry] = []
    /// Why a phone on USB can't be used; the window shows it while no phone is open. Nil while looking for the first time.
    private(set) var problem: (any Error)?
    private(set) var loading = false
    private(set) var transfer: TransferProgress?
    var error: String?

    var storage: Storage? { phones.first { $0.id == selected?.phone }?.storages.first { $0.id == selected?.storage } }
    private var folderID: UInt32 { path.last?.id ?? rootID }

    /// Connects to phones as they show up and notices when they go. USB plug events trigger a check at once; while
    /// a phone can't be used, a check every 2 s also catches what USB doesn't announce: an unlock, another app quitting.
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
                    if await self.waiting { await self.check() }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    private var checking = false
    private var checkAgain = false
    private var waiting: Bool { phones.isEmpty || problem != nil }

    /// One check at a time: one asked for while another runs makes that one go around again.
    private func check() async {
        if checking { return checkAgain = true }
        checking = true
        defer { checking = false }
        repeat {
            checkAgain = false
            for key in await service.gone() {
                await lose(key, MTPError("The phone was unplugged or switched to Charging only.", reason: .noPhone))
            }
            await connect()
        } while checkAgain
    }

    private func connect() async {
        let (opened, failures) = await service.connectNew()
        for phone in opened { listingLog.notice("Connected to \(phone.name, privacy: .public)") }
        phones += opened
        problem = failures.first ?? (phones.isEmpty ? MTPError("No phone found.", reason: .noPhone) : nil)
        if selected == nil, let phone = phones.first, let storage = phone.storages.first {
            select(StorageRef(phone: phone.id, storage: storage.id))
        }
    }

    func select(_ ref: StorageRef?) {
        guard ref != selected else { return }
        if let selected { paths[selected] = path }
        selected = ref
        path = ref.flatMap { paths[$0] } ?? []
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
        guard let ref = selected, let storage else { return }
        let folder = folderID
        let name = path.last?.name ?? storage.name
        let asked = ContinuousClock.now
        loading = true
        defer { loading = false }
        do {
            let (list, started, fetched) = try await service.run(ref.phone) { phone in
                let started = ContinuousClock.now
                return (try phone.children(of: folder, storage: ref.storage, withDates: true), started, ContinuousClock.now)
            }
            guard ref == selected, folder == folderID else { return }  // the user moved on while this was loading
            let back = ContinuousClock.now
            entries = list.sorted(by: "name", ascending: true)  // the table re-sorts by whichever column is chosen
            func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Int { Int((to - from) / .milliseconds(1)) }
            listingLog.notice("Listed \(name, privacy: .public), \(list.count) items: waited \(ms(asked, started)) ms for the phone, fetched in \(ms(started, fetched)) ms, back on the main thread after \(ms(fetched, back)) ms, sorted in \(ms(back, .now)) ms")
        } catch {
            report(error, on: ref.phone)
        }
    }

    /// Drops a phone that went away, or hit something the connect screens explain, and browses another if there is one.
    private func lose(_ key: Int, _ problem: any Error) async {
        guard let phone = phones.first(where: { $0.id == key }) else { return }  // already dropped
        listingLog.notice("Lost \(phone.name, privacy: .public): \(Self.message(problem), privacy: .public)")
        await service.disconnect(key)
        phones.removeAll { $0.id == key }
        paths = paths.filter { $0.key.phone != key }
        self.problem = problem
        guard selected?.phone == key else { return }
        selected = nil
        path = []
        entries = []
        if let next = phones.first, let storage = next.storages.first { select(StorageRef(phone: next.id, storage: storage.id)) }
    }

    // MARK: Transfers

    func cancelTransfer() { cancelRequested.withLock { $0 = true } }

    /// Copies the selected files and folders into ~/Downloads, never overwriting what's there.
    func download(_ ids: Set<UInt32>) {
        guard let ref = selected, let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let items = entries.filter { ids.contains($0.id) }
        Task {
            for item in items {
                do {
                    try await receive(item, from: ref, to: Self.unusedPath(in: downloads.path, for: safeFileName(item.name)))
                } catch {
                    report(error, on: ref.phone)
                    break
                }
            }
        }
    }

    /// Copies a file or folder dragged out of the window to where the drop target asked for it.
    func export(_ item: Entry, to path: String) async throws {
        guard let ref = selected else { throw MTPError("The phone is disconnected.") }
        do {
            try await receive(item, from: ref, to: path)
        } catch {
            report(error, on: ref.phone)
            throw error
        }
    }

    private func receive(_ item: Entry, from ref: StorageRef, to path: String) async throws {
        defer { transfer = nil }
        let cancel = cancelRequested
        try await service.run(ref.phone) { phone in
            cancel.withLock { $0 = false }
            try phone.download(item, storage: ref.storage, to: path, progress: { progress in
                Task { @MainActor in self.transfer = progress }
            }, isCancelled: { cancel.withLock { $0 } })
        }
    }

    /// Copies files and folders dropped on the window, or picked with Upload, into the folder being shown.
    func upload(_ urls: [URL]) {
        guard let ref = selected else { return }
        let folder = folderID
        let cancel = cancelRequested
        Task {
            for url in urls {
                do {
                    try await service.run(ref.phone) { phone in
                        cancel.withLock { $0 = false }
                        try phone.upload(url, into: folder, storage: ref.storage, progress: { progress in
                            Task { @MainActor in self.transfer = progress }
                        }, isCancelled: { cancel.withLock { $0 } })
                    }
                } catch {
                    report(error, on: ref.phone)
                    break
                }
            }
            transfer = nil
            if ref == selected, folder == folderID { await refresh() }
        }
    }

    // MARK: Changes on the phone

    func makeFolder(named name: String) {
        guard let ref = selected else { return }
        guard let name = Self.validName(name) else { error = Self.badName; return }
        let folder = folderID
        change { try $0.makeFolder(name, in: folder, storage: ref.storage) }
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
        guard let key = selected?.phone else { return }
        Task {
            do { try await service.run(key, work) } catch { report(error, on: key) }
            await refresh()
        }
    }

    // MARK: Helpers

    /// Shows an error, except a cancel: the user asked for that one.
    private func report(_ error: Error, on key: Int) {
        if (error as? MTPError)?.reason != nil {
            Task { await lose(key, error) }  // e.g. the phone was switched to Charging only mid-request: no alert, it leaves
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

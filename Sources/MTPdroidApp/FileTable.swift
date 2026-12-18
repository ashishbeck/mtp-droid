import AppKit
import MTPKit
import SwiftUI
import UniformTypeIdentifiers

/// The phone's file list. It's an AppKit table so rows can be dragged out as file promises: Finder picks
/// the destination and the copy is written straight there. SwiftUI's drag-out leaves the file under a
/// hidden temporary name on macOS 26 and earlier.
struct FileTable: NSViewRepresentable {
    let entries: [Entry]
    let model: BrowserModel
    @Binding var selection: Set<UInt32>
    let rename: (Entry) -> Void
    let delete: (Set<UInt32>) -> Void
    let newFolder: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = KeyTable()
        let name = NSTableColumn(identifier: .init("name"))
        name.title = "Name"
        let modified = NSTableColumn(identifier: .init("modified"))
        modified.title = "Date Modified"
        modified.minWidth = 100
        modified.width = 170
        modified.maxWidth = 220
        let size = NSTableColumn(identifier: .init("size"))
        size.title = "Size"
        size.minWidth = 70
        size.width = 90
        size.maxWidth = 130
        // Clicking a header sorts by it and clicking again reverses, as in Finder, where dates and sizes start newest and largest first.
        name.sortDescriptorPrototype = NSSortDescriptor(key: "name", ascending: true)
        modified.sortDescriptorPrototype = NSSortDescriptor(key: "modified", ascending: false)
        size.sortDescriptorPrototype = NSSortDescriptor(key: "size", ascending: false)
        for column in [name, modified, size] { table.addTableColumn(column) }
        // AppKit saves the sort order and column widths in the app's preferences and restores them here.
        table.autosaveTableColumns = true
        table.autosaveName = "Files"
        if table.sortDescriptors.isEmpty { table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)] }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openClicked)
        table.menu = NSMenu()
        table.menu?.delegate = context.coordinator
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)  // dropping a row back on the list would re-upload it
        table.registerForDraggedTypes([.fileURL])
        table.keyHandler = context.coordinator
        context.coordinator.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let table = coordinator.table else { return }
        coordinator.updating = true
        defer { coordinator.updating = false }
        if coordinator.source != entries {
            coordinator.source = entries
            coordinator.sortAndReload()
        }
        let shown = coordinator.entries
        let rows = IndexSet(shown.indices.filter { selection.contains(shown[$0].id) })
        if table.selectedRowIndexes != rows { table.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSFilePromiseProviderDelegate {
        var parent: FileTable
        var source: [Entry] = []  // as the model lists them
        var entries: [Entry] = []  // as shown, in the order the column headers ask for
        weak var table: NSTableView?
        var updating = false

        init(_ parent: FileTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            sortAndReload()
        }

        /// Re-sorts by the chosen column and keeps the same items selected, now at their new rows.
        func sortAndReload() {
            guard let table else { return }
            let start = ContinuousClock.now
            defer { listingLog.notice("Table: sorted and reloaded \(self.entries.count) rows in \(Int((.now - start) / .milliseconds(1))) ms") }
            let sort = table.sortDescriptors.first
            entries = source.sorted(by: sort?.key ?? "name", ascending: sort?.ascending ?? true)
            let wasUpdating = updating
            updating = true
            defer { updating = wasUpdating }
            table.reloadData()
            let selected = parent.selection
            table.selectRowIndexes(IndexSet(entries.indices.filter { selected.contains(entries[$0].id) }), byExtendingSelection: false)
        }

        private static let dateFormat: DateFormatter = {
            let format = DateFormatter()
            format.dateStyle = .medium
            format.timeStyle = .short
            format.doesRelativeDateFormatting = true  // "Today at 15:21", as Finder shows it
            return format
        }()

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column else { return nil }
            let entry = entries[row]
            let isName = column.identifier.rawValue == "name"
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView
                ?? Self.makeCell(column.identifier, withIcon: isName)
            switch column.identifier.rawValue {
            case "name":
                cell.textField?.stringValue = entry.name
                cell.imageView?.image = NSImage(systemSymbolName: entry.isFolder ? "folder.fill" : "doc",
                                                accessibilityDescription: entry.isFolder ? "Folder" : "File")
            case "size":
                cell.textField?.stringValue = entry.isFolder ? "—" : bytes(entry.size)
            default:
                cell.textField?.stringValue = entry.modified.map(Self.dateFormat.string) ?? "—"
            }
            return cell
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier, withIcon: Bool) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingMiddle
            cell.textField = label
            var views: [NSView] = [label]
            if withIcon {
                let icon = NSImageView()
                cell.imageView = icon
                views.insert(icon, at: 0)
            } else {
                label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                label.textColor = .secondaryLabelColor
            }
            let stack = NSStackView(views: views)
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
                stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            parent.selection = Set(table.selectedRowIndexes.map { entries[$0].id })
        }

        @objc func openClicked(_ sender: NSTableView) {
            if sender.clickedRow >= 0 { parent.model.open(entries[sender.clickedRow]) }
        }

        func openSelected() {
            if let table, table.selectedRowIndexes.count == 1 { parent.model.open(entries[table.selectedRow]) }
        }

        func deleteSelected() {
            if !parent.selection.isEmpty { parent.delete(parent.selection) }
        }

        // MARK: Context menu: the clicked row, or the whole selection if the clicked row is part of it.

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let row = table.clickedRow
            let ids: Set<UInt32> = row < 0 ? [] : table.selectedRowIndexes.contains(row) ? parent.selection : [entries[row].id]
            let parent = parent
            guard !ids.isEmpty else {
                add("New Folder…", to: menu) { parent.newFolder() }
                return
            }
            add("Download to Downloads", to: menu) { parent.model.download(ids) }
            if ids.count == 1, let entry = entries.first(where: { ids.contains($0.id) }) {
                add("Rename…", to: menu) { parent.rename(entry) }
            }
            menu.addItem(.separator())
            add("Delete…", to: menu) { parent.delete(ids) }
        }

        private func add(_ title: String, to menu: NSMenu, action: @escaping () -> Void) {
            let item = menu.addItem(withTitle: title, action: #selector(runMenuItem), keyEquivalent: "")
            item.target = self
            item.representedObject = action
        }

        @objc private func runMenuItem(_ item: NSMenuItem) { (item.representedObject as? () -> Void)?() }

        // MARK: Dragging out, as file promises that Finder fills in once the copy finishes.

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            let entry = entries[row]
            let type = entry.isFolder ? .folder : UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = entry
            return provider
        }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            safeFileName((provider.userInfo as? Entry)?.name ?? "")
        }

        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                             completionHandler: @escaping (Error?) -> Void) {
            guard let entry = provider.userInfo as? Entry else { return completionHandler(CocoaError(.fileWriteUnknown)) }
            nonisolated(unsafe) let done = completionHandler  // AppKit lets it be called from any thread
            // AppKit calls this on the main queue, the default operationQueue(for:).
            MainActor.assumeIsolated {
                let model = parent.model
                Task {
                    do {
                        try await model.export(entry, to: url.path)
                        done(nil)
                    } catch {
                        done(error)
                    }
                }
            }
        }

        // MARK: Dropping Mac files in, to upload them to the folder being shown.

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation: NSTableView.DropOperation) -> NSDragOperation {
            tableView.setDropRow(-1, dropOperation: .on)  // the folder being shown, not a row
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            parent.model.upload(urls)
            return !urls.isEmpty
        }
    }
}

/// Return opens the selected folder and Delete asks to delete the selection, as in Finder.
final class KeyTable: NSTableView {
    weak var keyHandler: FileTable.Coordinator?

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .carriageReturn?, .enter?: keyHandler?.openSelected()
        case .delete?, .deleteForward?: keyHandler?.deleteSelected()
        default: super.keyDown(with: event)
        }
    }
}

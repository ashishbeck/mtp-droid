import MTPKit
import SwiftUI
import UniformTypeIdentifiers

func bytes(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file) }

/// A phone file being dragged out: the drop target gets it once it has been downloaded.
struct PhoneFile: Transferable, Sendable {
    let entry: Entry
    let model: BrowserModel

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { file in
            SentTransferredFile(try await file.model.exportForDrag(file.entry))
        }
        .suggestedFileName { $0.entry.name }
    }
}

struct ContentView: View {
    let model: BrowserModel
    @State private var selection = Set<UInt32>()
    @State private var importing = false
    @State private var confirmingDelete = false
    @State private var prompt: NamePrompt?
    @State private var typedName = ""

    enum NamePrompt { case newFolder, rename(Entry) }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.storageID }, set: { model.select($0) })) {
                if !model.storages.isEmpty {
                    Section(model.phoneName) {
                        ForEach(model.storages) { storage in
                            VStack(alignment: .leading) {
                                Text(storage.name)
                                Text("\(bytes(storage.free)) free of \(bytes(storage.capacity))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .tag(storage.id)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210)
        } detail: {
            if let problem = model.problem {
                ContentUnavailableView {
                    Label("No phone connected", systemImage: "iphone.slash")
                } description: {
                    Text(problem)
                }
            } else {
                browser
            }
        }
        .alert("Something went wrong", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var browser: some View {
        Table(of: Entry.self, selection: $selection) {
            TableColumn("Name") { entry in
                Label(entry.name, systemImage: entry.isFolder ? "folder.fill" : "doc")
            }
            TableColumn("Size") { entry in
                Text(entry.isFolder ? "—" : bytes(entry.size))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90, max: 130)
        } rows: {
            ForEach(model.entries) { entry in
                TableRow(entry).draggable(PhoneFile(entry: entry, model: model))
            }
        }
        .contextMenu(forSelectionType: UInt32.self) { ids in
            if ids.isEmpty {
                Button("New Folder…") { ask(.newFolder) }
            } else {
                Button("Download to Downloads") { model.download(ids) }
                if ids.count == 1, let entry = model.entries.first(where: { ids.contains($0.id) }) {
                    Button("Rename…") { ask(.rename(entry)) }
                }
                Divider()
                Button("Delete…", role: .destructive) {
                    selection = ids
                    confirmingDelete = true
                }
            }
        } primaryAction: { ids in
            if ids.count == 1, let entry = model.entries.first(where: { ids.contains($0.id) }) { model.open(entry) }
        }
        .onDeleteCommand { if !selection.isEmpty { confirmingDelete = true } }
        .dropDestination(for: URL.self) { urls, _ in
            model.upload(urls)
            return true
        }
        .overlay {
            if model.loading && model.entries.isEmpty {
                ProgressView("Reading the folder…")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let transfer = model.transfer {
                TransferBar(transfer: transfer, cancel: model.cancelTransfer)
            }
        }
        .onChange(of: model.path) { selection = [] }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { model.goTo(depth: model.path.count - 1) } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(model.path.isEmpty)
                    .keyboardShortcut("[", modifiers: .command)
            }
            ToolbarItem(placement: .principal) { breadcrumb }
            ToolbarItemGroup {
                Button { ask(.newFolder) } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                Button { importing = true } label: { Label("Upload", systemImage: "square.and.arrow.up") }
                Button { model.download(selection) } label: { Label("Download", systemImage: "square.and.arrow.down") }
                    .disabled(selection.isEmpty)
                Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { model.upload(urls) }
        }
        .confirmationDialog(deleteTitle, isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { model.delete(selection) }
        } message: {
            Text("This can't be undone. Folders are deleted with everything in them.")
        }
        .alert(promptTitle, isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField("Name", text: $typedName)
            Button("Cancel", role: .cancel) {}
            Button(promptAction) { commitPrompt() }
        }
    }

    private var breadcrumb: some View {
        HStack(spacing: 4) {
            Button(model.storage?.name ?? "") { model.goTo(depth: 0) }
            ForEach(Array(model.path.enumerated()), id: \.element.id) { index, folder in
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Button(folder.name) { model.goTo(depth: index + 1) }
            }
        }
        .buttonStyle(.plain)
        .lineLimit(1)
    }

    private var deleteTitle: String {
        let doomed = model.entries.filter { selection.contains($0.id) }
        return doomed.count == 1 ? "Delete “\(doomed[0].name)” from the phone?" : "Delete \(doomed.count) items from the phone?"
    }

    private var promptTitle: String {
        if case .rename(let entry) = prompt { return "Rename “\(entry.name)”" }
        return "New Folder"
    }

    private var promptAction: String {
        if case .rename = prompt { return "Rename" }
        return "Create"
    }

    private func ask(_ newPrompt: NamePrompt) {
        if case .rename(let entry) = newPrompt { typedName = entry.name } else { typedName = "untitled folder" }
        prompt = newPrompt
    }

    private func commitPrompt() {
        switch prompt {
        case .newFolder: model.makeFolder(named: typedName)
        case .rename(let entry): model.rename(entry, to: typedName)
        case nil: break
        }
        prompt = nil
    }
}

struct TransferBar: View {
    let transfer: TransferProgress
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(transfer.item)
                .lineLimit(1)
                .truncationMode(.middle)
            ProgressView(value: Double(min(transfer.done, transfer.total)), total: Double(max(transfer.total, 1)))
            Text("\(bytes(transfer.done)) of \(bytes(transfer.total))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Button(action: cancel) { Label("Cancel", systemImage: "xmark.circle.fill") }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Stop the copy and remove what was copied so far")
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

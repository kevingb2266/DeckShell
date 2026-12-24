import AppKit
import DeckShellCore
import DeckShellFileTransfer
import SwiftUI
import UniformTypeIdentifiers

/// An SFTP / FTP tab: toolbar, breadcrumb, file list, and the transfer queue at the bottom.
struct FileBrowserView: View {
    @ObservedObject var controller: FileBrowserController
    @State private var dropTargeted = false
    @State private var draggingOver: String?
    @State private var choosingFolder = false

    var body: some View {
        VStack(spacing: 0) {
            PaneTitle(text: RemoteFolderPicker.title(for: controller.host), symbol: "externaldrive")
            toolbar
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            ZStack {
                fileList
                if case .connecting = controller.state {
                    SessionStateOverlay(state: .connecting("Connecting to \(controller.host.endpointDescription)…"), onRetry: {}, onClose: {})
                        .background(.ultraThinMaterial)
                } else if case .failed(let message) = controller.state {
                    SessionStateOverlay(state: .failed(message), onRetry: {}, onClose: {})
                        .background(.ultraThinMaterial)
                }
            }
            TransferQueueView(queue: controller.queue, isExpanded: $controller.queueExpanded)
        }
        .sheet(isPresented: $choosingFolder) {
            RemoteFolderPicker(controller: controller, start: controller.path)
        }
        .sheet(item: Binding(get: { controller.deleteReport }, set: { controller.deleteReport = $0 })) { _ in
            DeleteReportView(controller: controller)
        }
        .onAppear { controller.start() }
        .alert("Operation Failed", isPresented: Binding(get: { controller.error != nil }, set: { if !$0 { controller.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(controller.error ?? "")
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 4) {
            Group {
                Button { controller.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!controller.canGoBack)
                    .help("Back")
                Button { controller.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!controller.canGoForward)
                    .help("Forward")
                Button { controller.goUp() } label: { Image(systemName: "arrow.up") }
                    .help("Parent Folder")
                Button { controller.goHome() } label: { Image(systemName: "house") }
                    .help("Home")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)

            PathBar(
                path: controller.path,
                symbol: "externaldrive",
                go: { target in Task { await controller.navigate(to: target) } },
                choose: { choosingFolder = true }
            )
            .frame(maxWidth: .infinity)

            Button { controller.showHidden.toggle() } label: {
                Image(systemName: controller.showHidden ? "eye" : "eye.slash")
            }
            .help("Show or hide hidden files")
            Button { Task { await controller.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh ⌘R")
            if controller.isDeleting {
                ProgressView()
                    .controlSize(.small)
                    .help("Deleting…")
            }
            Menu {
                Button("Rename…") { renameSelected() }
                    .disabled(controller.selectedEntries.count != 1)
                Button("Change Permissions…") { chmodSelected() }
                    .disabled(controller.selectedEntries.count != 1)
                Button("Copy Remote Path") {
                    NSPasteboard.general.setString(controller.selectedEntries.map(\.path).joined(separator: "\n"), forType: .string)
                }
                .disabled(controller.selectedEntries.isEmpty)
                Divider()
                Button("Delete…", role: .destructive) { deleteSelected() }
                    .disabled(controller.selectedEntries.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)
            .disabled(controller.selectedEntries.isEmpty)
            .help("More")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - File list

    private var fileList: some View {
        VStack(spacing: 0) {
            FileListHeader(sortBy: $controller.sortBy, ascending: $controller.sortAscending)
            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
            if controller.visibleEntries.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(controller.visibleEntries) { entry in
                            FileRow(entry: entry, isSelected: controller.selection.contains(entry.path))
                                .onTapGesture(count: 2) { controller.open(entry) }
                                .onTapGesture {
                                    select(entry, adding: NSEvent.modifierFlags.contains(.command),
                                           extending: NSEvent.modifierFlags.contains(.shift))
                                }
                                .onDrag { controller.dragProvider(for: entry) }
                                .onDrop(of: [.fileURL], isTargeted: Binding(
                                    get: { draggingOver == entry.path },
                                    set: { draggingOver = $0 ? entry.path : (draggingOver == entry.path ? nil : draggingOver) }
                                )) { providers in
                                    // A folder takes the drop into itself, a file means the folder shown.
                                    upload(providers, into: entry.isDirectory ? entry.path : controller.path)
                                    return true
                                }
                                .contextMenu { rowMenu(for: entry) }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            upload(providers, into: controller.path)
            return true
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(DeckShellTheme.accent.opacity(dropTargeted ? 0.8 : 0), lineWidth: 2)
                .background(dropTargeted ? DeckShellTheme.accent.opacity(0.05) : .clear)
                .padding(6)
                .allowsHitTesting(false)
        )
        .contextMenu {
            Button("New Folder…") { createFolder() }
            Button("Upload Files…") { controller.chooseUploadFiles() }
            Divider()
            Button("Refresh") { Task { await controller.refresh() } }
            Button(controller.showHidden ? "Hide Hidden Files" : "Show Hidden Files") { controller.showHidden.toggle() }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("This folder is empty")
                .font(.system(size: 13, weight: .medium))
            Text("Drag files here from the Finder to upload them")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions

    /// Right-click menu of one remote entry.
    private func rowMenu(for entry: RemoteFileEntry) -> some View {
        Group {
            Button("Download") { act(on: entry, downloadToLocalFolder) }
            if entry.isDirectory {
                Button("Enter Directory") { act(on: entry) { controller.open(entry) } }
            }
            Divider()
            Button("New Folder…") { act(on: entry, createFolder) }
            Button("Rename…") { act(on: entry, renameSelected) }
            Button("Change Permissions…") { act(on: entry, chmodSelected) }
            Divider()
            Button("Copy Remote Path") { NSPasteboard.general.setString(entry.path, forType: .string) }
            Button("Download To…") { act(on: entry) { controller.downloadToChosenFolder(entries: controller.selectedEntries) } }
            Divider()
            Button("Delete", role: .destructive) { act(on: entry, deleteSelected) }
        }
    }

    /// The commands work on the selection, so the entry that was right-clicked becomes it,
    /// unless it is part of it already.
    private func act(on entry: RemoteFileEntry, _ action: () -> Void) {
        if !controller.selection.contains(entry.path) { controller.selectOnly(entry) }
        action()
    }

    /// Puts the selection into the folder the local pane is showing.
    private func downloadToLocalFolder() {
        let entries = controller.selectedEntries
        guard !entries.isEmpty else { return }
        controller.download(entries: entries, to: controller.localDirectory)
    }

    private func select(_ entry: RemoteFileEntry, adding: Bool, extending: Bool = false) {
        if extending {
            controller.selectThrough(entry)
        } else if adding {
            controller.toggleSelection(entry)
        } else {
            controller.selectOnly(entry)
        }
    }

    /// Reads the file URLs out of a Finder drop.
    private func upload(_ providers: [NSItemProvider], into directory: String) {
        var urls: [URL] = []
        let group = DispatchGroup()
        let lock = NSLock()
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                let url: URL?
                if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                else { url = item as? URL }
                guard let url else { return }
                lock.lock(); urls.append(url); lock.unlock()
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            let title = urls.count == 1 ? "Upload “\(urls[0].lastPathComponent)”?" : "Upload \(urls.count) items?"
            guard Prompt.confirm(title: title, message: "To \(directory)\nFiles with the same name are replaced.", destructive: false, action: "Upload")
            else { return }
            controller.upload(urls, to: directory)
        }
    }

    private func createFolder() {
        guard let name = Prompt.text(title: "New Folder", message: "Create in \(controller.path)", defaultValue: "Untitled Folder") else { return }
        Task { await controller.createDirectory(named: name) }
    }

    private func renameSelected() {
        guard let entry = controller.selectedEntries.first,
              let name = Prompt.text(title: "Rename", message: entry.path, defaultValue: entry.name), name != entry.name else { return }
        Task { await controller.rename(entry, to: name) }
    }

    private func chmodSelected() {
        guard let entry = controller.selectedEntries.first else { return }
        let current = entry.octalMode
        guard let input = Prompt.text(title: "Change Permissions", message: "\(entry.path)\nEnter permissions in octal, for example 644 or 755", defaultValue: current),
              input != current else { return }
        guard let value = UInt32(input, radix: 8) else {
            controller.error = "“\(input)” is not a valid octal permission"
            return
        }
        Task { await controller.setPermissions(entry, mode: value) }
    }

    private func deleteSelected() {
        let targets = controller.selectedEntries
        guard !targets.isEmpty else { return }
        let names = targets.map(\.name).joined(separator: ", ")
        guard Prompt.confirm(
            title: "Delete \(targets.count) items?",
            message: "\(names) will be deleted.\nThis cannot be undone.",
            destructive: true
        ) else { return }
        Task { await controller.delete(targets) }
    }

    private func downloadSelected() {
        let entries = controller.selectedEntries
        guard !entries.isEmpty else { return }
        if entries.count == 1, !entries[0].isDirectory {
            // Single files go straight to Downloads; use "Download To…" from the menu to choose a folder.
            controller.download(entries: entries, to: nil)
        } else {
            controller.downloadToChosenFolder(entries: entries)
        }
    }
}

/// Column titles; clicking toggles the sort.
private struct FileListHeader: View {
    @Binding var sortBy: FileBrowserController.SortField
    @Binding var ascending: Bool

    var body: some View {
        HStack(spacing: 0) {
            column("Name", field: .name, alignment: .leading)
            column("Size", field: .size, alignment: .trailing).frame(width: 96)
            column("Permissions", field: nil, alignment: .leading).frame(width: 100)
            column("Modified", field: .modified, alignment: .leading).frame(width: 146)
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
        .textCase(nil)
    }

    private func column(_ title: String, field: FileBrowserController.SortField?, alignment: Alignment) -> some View {
        HStack(spacing: 3) {
            if alignment == .trailing { Spacer(minLength: 0) }
            Button {
                guard let field else { return }
                if sortBy == field { ascending.toggle() } else { sortBy = field; ascending = true }
            } label: {
                HStack(spacing: 3) {
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                    if let field, sortBy == field {
                        Image(systemName: ascending ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7, weight: .bold))
                    }
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(field == nil)
            if alignment == .leading { Spacer(minLength: 0) }
        }
    }
}

/// One file or folder.
private struct FileRow: View {
    let entry: RemoteFileEntry
    let isSelected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: entry.symbolName)
                    .font(.system(size: 14))
                    .foregroundStyle(entry.isDirectory ? DeckShellTheme.accent : Color.secondary)
                    .frame(width: 18)
                Text(entry.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if entry.isSymbolicLink {
                    Text("Link")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 4)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
            }
            Spacer(minLength: 8)
            Text(entry.formattedSize)
                .font(.system(size: 11).monospacedDigit())
                .frame(width: 96, alignment: .trailing)
            Text(entry.permissionString)
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 100, alignment: .leading)
                .padding(.leading, 12)
            Text(entry.modified.map(FileRow.dateFormatter.string(from:)) ?? "—")
                .font(.system(size: 11).monospacedDigit())
                .frame(width: 146, alignment: .leading)
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .padding(.vertical, 5)
        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.9))
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isSelected ? DeckShellTheme.accent.opacity(0.18) : (hovering ? Color.primary.opacity(0.045) : Color.clear))
        )
        .padding(.horizontal, 6)
        .onHover { hovering = $0 }
        .help(entry.path)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

/// Bottom panel listing uploads and downloads with live progress.
struct TransferQueueView: View {
    @ObservedObject var queue: TransferQueue
    @Binding var isExpanded: Bool

    private var active: Int { queue.activeCount }
    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            Button {
                withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Image(systemName: "arrow.up.arrow.down.circle")
                        .font(.system(size: 11))
                    Text("Transfers")
                        .font(.system(size: 11, weight: .semibold))
                    if active > 0 {
                        Text("\(active) in progress")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isExpanded {
                        Button("Clear Finished") { queue.removeFinished() }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                            .disabled(!queue.jobs.contains { !$0.isActive })
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            if isExpanded {
                if queue.jobs.isEmpty {
                    Text("No transfers in progress")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 30)
                        .padding(.bottom, 10)
                } else {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(queue.jobs.reversed()) { job in
                                TransferJobRow(job: job, queue: queue)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                    }
                    .frame(maxHeight: 190)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// One job in the list: its name, how far the whole job is, and what went wrong.
private struct TransferJobRow: View {
    @ObservedObject var job: TransferJob
    @ObservedObject var queue: TransferQueue

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: job.direction.symbolName)
                .font(.system(size: 13))
                .foregroundStyle(tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(job.name)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(status)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(job.isFailed ? Color.red : Color.secondary)
                        .lineLimit(1)
                }
                ProgressView(value: job.progressFraction ?? (job.isActive ? nil : 1))
                    .controlSize(.small)
                    .tint(tint)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }
            if job.isActive {
                Button { queue.cancel(job) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Cancel")
            } else if !job.failedTasks.isEmpty {
                Button("Retry") { queue.retryFailures(in: job) }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .help("Try the files that failed again")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }

    private var tint: Color {
        if job.isFailed { return .red }
        if job.isCancelled { return .orange }
        return job.isActive ? DeckShellTheme.accent : .green
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private var status: String {
        if job.isActive {
            if job.tasks.isEmpty { return "Preparing…" }
            var parts = ["\(job.finishedCount) of \(job.tasks.count) files"]
            if let total = job.totalBytes, total > 0 {
                parts.append(Self.bytes(job.transferredBytes) + " / " + Self.bytes(total))
            } else if job.transferredBytes > 0 {
                parts.append(Self.bytes(job.transferredBytes))
            }
            if job.speed > 0 { parts.append(Self.bytes(Int64(job.speed)) + "/s") }
            return parts.joined(separator: "   ")
        }
        if job.isCancelled { return "Canceled" }
        if job.failedTasks.isEmpty && job.notes.isEmpty { return "Done" }
        if job.failedTasks.isEmpty { return "Incomplete" }
        return "\(job.failedTasks.count) of \(job.tasks.count) files failed"
    }

    /// What went wrong: whole folders first, then the files that failed.
    private var detail: String {
        var lines = job.notes
        let failed = job.failedTasks.map(\.fileName)
        if !failed.isEmpty {
            let shown = failed.prefix(3).joined(separator: ", ")
            lines.append("Failed: " + shown + (failed.count > 3 ? ", and \(failed.count - 3) more" : ""))
        }
        return lines.joined(separator: "\n")
    }
}

/// Simple text prompts backed by `NSAlert`, since they are modal by nature.
enum Prompt {
    /// Returns the typed text, or `nil` when cancelled.
    static func text(title: String, message: String, defaultValue: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        field.stringValue = defaultValue
        field.placeholderString = defaultValue
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// Asks what to do with a file that is on the server already, and whether that answer
    /// should count for every file left in this upload.
    static func overwrite(name: String, in directory: String, remote: Bool, isFolder: Bool = false) -> (choice: OverwriteChoice, forAll: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = remote ? "“\(name)” already exists on the server." : "“\(name)” already exists on this Mac."
        alert.informativeText = isFolder
            ? "A folder with this name is in \(directory).\nOverwriting replaces the folder and everything inside it. This cannot be undone."
            : "A file with this name is in \(directory).\nOverwriting replaces it and cannot be undone."
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = remote ? "Do this for all files in this upload" : "Do this for all files in this download"
        // The first button is the one Return presses: Skip when a folder would be replaced.
        if isFolder { alert.addButton(withTitle: "Skip") }
        alert.addButton(withTitle: "Overwrite")
        if !isFolder { alert.addButton(withTitle: "Skip") }
        let response = alert.runModal()
        let overwriteButton: NSApplication.ModalResponse = isFolder ? .alertSecondButtonReturn : .alertFirstButtonReturn
        let choice: OverwriteChoice = response == overwriteButton ? .overwrite : .skip
        return (choice, alert.suppressionButton?.state == .on)
    }

    /// Returns `true` when the user confirmed.
    static func confirm(title: String, message: String, destructive: Bool, action: String? = nil) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = destructive ? .warning : .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action ?? (destructive ? "Delete" : "OK"))
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Shown after a delete that the server partly refused.
private struct DeleteReportView: View {
    @ObservedObject var controller: FileBrowserController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let items = controller.deleteReport?.failures ?? []
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(items.count) \(items.count == 1 ? "Item" : "Items") Not Deleted")
                    .font(.system(size: 15, weight: .semibold))
                Text("Everything else was deleted. These are still on the server.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(16)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.entry.path)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(item.reason)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                }
            }
            .frame(height: min(CGFloat(items.count) * 54 + 8, 270))
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Retry") { retry(items) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 500)
    }

    private func retry(_ items: [DeleteFailure]) {
        let targets = items.map(\.entry)
        controller.deleteReport = nil
        Task { await controller.delete(targets) }
    }
}

import AppKit
import DeckShellCore
import DeckShellFileTransfer
import SwiftUI
import UniformTypeIdentifiers

/// The local side of the SFTP window: the files on this Mac. Drag them onto the remote side
/// to upload; drop remote files here to download them into the folder shown.
struct LocalBrowserView: View {
    @ObservedObject var controller: FileBrowserController
    @State private var url = FileManager.default.homeDirectoryForCurrentUser
    @State private var entries: [URL] = []
    @State private var backStack: [URL] = []
    @State private var forwardStack: [URL] = []
    @State private var dropTargeted = false
    @State private var selection: Set<URL> = []
    @State private var selectionAnchor: URL?
    @State private var showHidden = false
    @State private var lastTap: (url: URL, at: Date)?

    var body: some View {
        VStack(spacing: 0) {
            PaneTitle(text: "Local", symbol: "folder")
            toolbar
            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
            HStack {
                Text("Name")
                Spacer()
                Text("Size")
                    .frame(width: 84, alignment: .trailing)
                Text("Modified")
                    .frame(width: 100, alignment: .leading)
                    .padding(.leading, 12)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            if entries.isEmpty {
                Text("This folder is empty")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries, id: \.self) { entry in
                            LocalFileRow(url: entry, selected: selection.contains(entry))
                                .onTapGesture { tap(entry) }
                                .onDrag { NSItemProvider(contentsOf: entry) ?? NSItemProvider() }
                                .contextMenu { rowMenu(for: entry) }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(DeckShellTheme.accent.opacity(dropTargeted ? 0.8 : 0), lineWidth: 2)
                .background(dropTargeted ? DeckShellTheme.accent.opacity(0.05) : .clear)
                .padding(6)
                .allowsHitTesting(false)
        )
        .onDrop(of: [UTType.data], isTargeted: $dropTargeted) { _ in
            // A file or folder dragged over from the remote side of the window.
            guard let entry = controller.draggedEntry else { return false }
            controller.download(entries: [entry], to: url)
            return true
        }
        .contextMenu {
            Button("Upload Files…") { controller.chooseUploadFiles() }
            Divider()
            Button("New Folder") { createFolder(enterIt: false) }
            Button("New Folder and Enter It") { createFolder(enterIt: true) }
            Divider()
            Button("Refresh") { reload() }
        }
        // Downloads and other changes show up without a manual refresh.
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in reload() }
        .onAppear(perform: reload)
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Group {
                Button { goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(backStack.isEmpty)
                    .help("Back")
                Button { goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(forwardStack.isEmpty)
                    .help("Forward")
                Button { goUp() } label: { Image(systemName: "arrow.up") }
                    .disabled(url.path == "/")
                    .help("Parent Folder")
                Button { navigate(to: FileManager.default.homeDirectoryForCurrentUser) } label: { Image(systemName: "house") }
                    .help("Home")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)

            PathBar(
                path: url.path,
                symbol: "folder",
                go: { target in navigate(to: URL(fileURLWithPath: (target as NSString).expandingTildeInPath)) },
                choose: chooseFolder
            )
            .frame(maxWidth: .infinity)

            Button { showHidden.toggle() } label: {
                Image(systemName: showHidden ? "eye" : "eye.slash")
            }
            .help("Show or hide hidden files")
            .onChange(of: showHidden) { _, _ in reload() }
            Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh")

            Menu {
                Button("New Folder") { createFolder(enterIt: false) }
                Divider()
                Button("Open") { openSelection() }
                    .disabled(selection.count != 1)
                Button("Rename") { if let item = selection.first { rename(item) } }
                    .disabled(selection.count != 1)
                Divider()
                Button("Delete", role: .destructive) { if let item = selection.first { delete(item) } }
                    .disabled(selection.count != 1)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Acts on the highlighted row: a folder opens, a file opens in its default app.
    private func openSelection() {
        guard selection.count == 1, let item = selection.first else { return }
        if item.hasDirectoryPath { navigate(to: item) } else { NSWorkspace.shared.open(item) }
    }

    /// One click highlights the row, Command-click adds or removes it, Shift-click takes the
    /// rows from the last one clicked. A quick second click on the same folder enters it.
    private func tap(_ entry: URL) {
        if let last = lastTap, last.url == entry, Date().timeIntervalSince(last.at) < NSEvent.doubleClickInterval {
            lastTap = nil
            if entry.hasDirectoryPath { navigate(to: entry) }
            return
        }
        lastTap = (entry, Date())
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = selectionAnchor,
           let from = entries.firstIndex(of: anchor), let to = entries.firstIndex(of: entry) {
            selection.formUnion(entries[min(from, to)...max(from, to)])
        } else if flags.contains(.command) {
            if selection.contains(entry) { selection.remove(entry) } else { selection.insert(entry) }
        } else {
            selection = [entry]
        }
        selectionAnchor = entry
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = url
        if panel.runModal() == .OK, let target = panel.url { navigate(to: target) }
    }

    // MARK: - Right-click menu

    private func rowMenu(for entry: URL) -> some View {
        Group {
            Button("Upload") { controller.upload(selection.contains(entry) ? Array(selection) : [entry]) }
            if entry.hasDirectoryPath {
                Button("Enter Directory") { navigate(to: entry) }
            } else {
                Button("Open") { NSWorkspace.shared.open(entry) }
            }
            Divider()
            Button("Rename") { rename(entry) }
            Divider()
            Button("Delete", role: .destructive) { delete(entry) }
        }
    }

    private func createFolder(enterIt: Bool) {
        guard let name = Prompt.text(title: "New Folder", message: "Create in \(url.path)", defaultValue: "Untitled Folder"),
              Self.isValid(name) else { return }
        let folder = url.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            controller.error = error.localizedDescription
            return
        }
        if enterIt { navigate(to: folder) } else { reload() }
    }

    private func rename(_ target: URL) {
        guard let name = Prompt.text(title: "Rename", message: target.path, defaultValue: target.lastPathComponent),
              name != target.lastPathComponent, Self.isValid(name) else { return }
        do {
            try FileManager.default.moveItem(at: target, to: url.appendingPathComponent(name))
        } catch {
            controller.error = error.localizedDescription
        }
        reload()
    }

    private func delete(_ target: URL) {
        guard Prompt.confirm(title: "Delete “\(target.lastPathComponent)”?",
                             message: "The item will be moved to the Trash.", destructive: true) else { return }
        do {
            try FileManager.default.trashItem(at: target, resultingItemURL: nil)
        } catch {
            controller.error = error.localizedDescription
        }
        reload()
    }

    /// A name is a single path component: no separators, nothing empty.
    private static func isValid(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".."
    }

    // MARK: - Navigation

    private func navigate(to target: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        if target.path != url.path {
            backStack.append(url)
            forwardStack.removeAll()
            url = target
        }
        reload()
    }

    private func goUp() {
        let parent = url.deletingLastPathComponent()
        if parent.path != url.path { navigate(to: parent) }
    }

    private func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(url)
        url = previous
        selection.removeAll()
        reload()
    }

    private func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(url)
        url = next
        selection.removeAll()
        reload()
    }

    /// Folders first, then files, both by name.
    private func reload() {
        let listed = (try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: showHidden ? [] : [.skipsHiddenFiles]
        )) ?? []
        controller.localDirectory = url
        entries = listed.sorted { lhs, rhs in
            if lhs.hasDirectoryPath != rhs.hasDirectoryPath { return lhs.hasDirectoryPath }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }
        // Keep the highlight only while the item is still listed.
        selection = selection.filter(entries.contains)
    }
}

/// One line above a file list: the full path of the folder shown. The path can be edited
/// (Return jumps to it) or picked with the button on the left.
struct PathBar: View {
    let path: String
    let symbol: String
    let go: (String) -> Void
    let choose: () -> Void
    @State private var text = ""

    var body: some View {
        HStack(spacing: 6) {
            Button(action: choose) {
                Image(systemName: symbol)
                    .foregroundStyle(DeckShellTheme.accent)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose a folder")
            TextField("Path", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .onSubmit {
                    go(text)
                    text = path
                }
                .onChange(of: path) { _, shown in text = shown }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.10)))
        .onAppear { text = path }
    }
}

/// One line above a file pane: whether it shows this Mac or a server, and which one.
struct PaneTitle: View {
    let text: String
    let symbol: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .frame(height: 24)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Walks through the remote folders and hands back the one that was chosen.
struct RemoteFolderPicker: View {
    @ObservedObject var controller: FileBrowserController
    @Environment(\.dismiss) private var dismiss
    @State private var path: String
    @State private var folders: [RemoteFileEntry] = []
    @State private var message: String?
    @State private var selection: String?
    @State private var backStack: [String] = []

    init(controller: FileBrowserController, start: String) {
        self.controller = controller
        _path = State(initialValue: start)
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneTitle(text: Self.title(for: controller.host), symbol: "externaldrive")
            // Same top bar as the two file lists: navigation buttons, then the path in a box.
            HStack(spacing: 4) {
                Group {
                    Button { goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(backStack.isEmpty)
                        .help("Back")
                    Button { goUp() } label: { Image(systemName: "arrow.up") }
                        .disabled(parentPath(of: path) == nil)
                        .help("Parent Folder")
                    Button { Task { await loadHome() } } label: { Image(systemName: "house") }
                        .help("Home")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)

                HStack(spacing: 6) {
                    Image(systemName: "externaldrive")
                        .foregroundStyle(DeckShellTheme.accent)
                    Text(path)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.10)))
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(Color(nsColor: .windowBackgroundColor))

            ZStack {
                Color(nsColor: .controlBackgroundColor)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(folders, id: \.path) { folder in
                            PickerRow(name: folder.name, selected: folder.path == selection)
                                .onTapGesture { selection = folder.path }
                                .onTapGesture(count: 2) { enter(folder.path) }
                        }
                    }
                    .padding(4)
                }
                if let message {
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Choose") {
                    Task { await controller.navigate(to: path) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(DeckShellTheme.accent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 560, height: 440)
        .task { await load(path) }
    }

    /// "Remote" plus the server, as named in the sidebar.
    static func title(for host: HostConfig) -> String {
        let server = host.name.isEmpty ? "\(host.username)@\(host.address)" : host.name
        return "Remote · \(server)"
    }

    private func enter(_ target: String) {
        backStack.append(path)
        selection = nil
        Task { await load(target) }
    }

    private func goBack() {
        guard !backStack.isEmpty else { return }
        selection = nil
        Task { await load(backStack.removeLast()) }
    }

    private func goUp() {
        guard let parent = parentPath(of: path) else { return }
        enter(parent)
    }

    private func load(_ target: String) async {
        do {
            folders = try await controller.folders(in: target)
            path = target
            message = folders.isEmpty ? "This folder has no subfolders" : nil
        } catch {
            message = (error as? FileTransferError)?.message ?? error.localizedDescription
        }
    }

    private func loadHome() async {
        if let home = await controller.remoteHome { await load(home) }
    }
}

/// One folder in the remote folder chooser.
private struct PickerRow: View {
    let name: String
    var selected = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .foregroundStyle(DeckShellTheme.accent)
                .frame(width: 16)
            Text(name)
                .lineLimit(1)
            Spacer()
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? DeckShellTheme.accent.opacity(0.22) : Color.clear)
        )
        .contentShape(Rectangle())
    }
}

/// One line of the local list.
private struct LocalFileRow: View {
    let url: URL
    var selected = false

    private var isFolder: Bool { url.hasDirectoryPath }

    private var modified: String {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return Self.dateFormatter.string(from: date)
    }

    private var size: String {
        guard !isFolder else { return "" }
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isFolder ? "folder.fill" : "doc")
                .foregroundStyle(isFolder ? DeckShellTheme.accent : Color.secondary)
                .frame(width: 16)
            Text(url.lastPathComponent)
                .lineLimit(1)
            Spacer()
            Text(size)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
            Text(modified)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
                .padding(.leading, 12)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? DeckShellTheme.accent.opacity(0.22) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yy-MM-dd HH:mm"
        return formatter
    }()
}

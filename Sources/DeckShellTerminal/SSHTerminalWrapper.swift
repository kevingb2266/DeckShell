import AppKit
import SwiftUI
import SwiftTerm

/// Bridges SwiftUI and SwiftTerm's AppKit `TerminalView` for one SSH session.
///
/// - Keyboard input typed into the view is forwarded to the SSH shell.
/// - Output read from the shell is fed back into the view on the main thread.
/// - Font size (`font`) and `theme` are applied whenever they change, which is what
///   Cmd+ / Cmd- and the theme picker drive.
public struct SSHTerminalWrapper: NSViewRepresentable {
    @ObservedObject var session: TerminalSessionController
    var fontSize: Double
    var theme: TerminalTheme

    public init(session: TerminalSessionController, fontSize: Double, theme: TerminalTheme) {
        self.session = session
        self.fontSize = fontSize
        self.theme = theme
    }

    /// The monospaced font every terminal in DeckShell uses.
    public static func font(for size: Double) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    public func makeNSView(context: Context) -> TerminalView {
        // One view per session: switching tabs or hiding the pane keeps the scrollback.
        if let existing = context.coordinator.view {
            updateNSView(existing, context: context)
            return existing
        }
        var options = TerminalOptions()
        options.scrollback = 10_000

        let view = ShellTerminalView(frame: .zero, font: Self.font(for: fontSize), options: options)
        view.terminalDelegate = context.coordinator
        view.optionAsMetaKey = true
        view.caretViewTracksFocus = true
        Self.apply(theme: theme, to: view)
        context.coordinator.appliedTheme = theme
        context.coordinator.view = view
        session.attach(view)
        // Nothing else starts the session: this is where the SSH connection begins.
        session.start()
        // The view is not in a window yet, so the keyboard focus is set on the next pass.
        Task { @MainActor in view.window?.makeFirstResponder(view) }
        return view
    }

    public func updateNSView(_ view: TerminalView, context: Context) {
        if abs(view.font.pointSize - fontSize) > 0.01 {
            view.font = Self.font(for: fontSize)
        }
        if context.coordinator.appliedTheme != theme {
            Self.apply(theme: theme, to: view)
            context.coordinator.appliedTheme = theme
        }
    }

    private static func apply(theme: TerminalTheme, to view: TerminalView) {
        let palette = theme.palette
        view.nativeBackgroundColor = palette.background
        view.nativeForegroundColor = palette.foreground
        view.caretColor = palette.caret
        view.selectedTextBackgroundColor = palette.selection
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    /// Receives SwiftTerm callbacks and routes them to the session controller.
    @MainActor
    public final class Coordinator: NSObject, TerminalViewDelegate {
        let session: TerminalSessionController
        var appliedTheme: TerminalTheme?
        weak var view: TerminalView?

        init(session: TerminalSessionController) {
            self.session = session
        }

        public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            let cell = source.cellSizeInPixels(source: source.terminal) ?? (width: 8, height: 16)
            session.terminalDidResize(cols: newCols, rows: newRows, pixelWidth: newCols * cell.width, pixelHeight: newRows * cell.height)
        }

        public func setTerminalTitle(source: TerminalView, title: String) {
            session.setRemoteTitle(title)
        }

        public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        public func send(source: TerminalView, data: ArraySlice<UInt8>) {
            session.send(Data(data))
        }

        public func scrolled(source: TerminalView, position: Double) {}

        public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link) else { return }
            NSWorkspace.shared.open(url)
        }

        public func bell(source: TerminalView) {
            NSSound.beep()
        }

        /// The remote side asked for the clipboard (OSC 52 paste).
        public func clipboardRead(source: TerminalView) -> Data? {
            guard let string = NSPasteboard.general.string(forType: .string) else { return nil }
            return Data(string.utf8)
        }

        /// The remote side pushed to the clipboard (OSC 52 copy).
        public func clipboardCopy(source: TerminalView, content: Data) {
            guard let string = String(data: content, encoding: .utf8) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(string, forType: .string)
        }

        public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

extension TerminalView: TerminalViewView {
    public func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        feed(byteArray: Array(data)[...])
    }

    public func takeFocus() {
        window?.makeFirstResponder(self)
    }

    public var diagnosticState: String {
        "size \(terminal.cols)x\(terminal.rows), caret \(terminal.buffer.x),\(terminal.buffer.y), "
            + "frame \(Int(frame.width))x\(Int(frame.height)), in window: \(window != nil), hidden: \(isHiddenOrHasHiddenAncestor)"
    }

    public func terminalSize() -> (cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int)? {
        let cell = cellSizeInPixels(source: terminal) ?? (width: 8, height: 16)
        return (terminal.cols, terminal.rows, terminal.cols * cell.width, terminal.rows * cell.height)
    }
}

/// The terminal view with a right-click menu: Copy and Paste.
final class ShellTerminalView: TerminalView, NSMenuItemValidation {
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for (title, action) in [("Copy", #selector(copySelection)), ("Paste", #selector(pasteText))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// Puts the selected text on the clipboard.
    @objc private func copySelection() {
        guard let text = getSelection(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The terminal's own paste sends the start marker, the text and the end marker as three
    /// separate writes. When the last one arrives late, zsh has already stopped waiting for it
    /// and shows a stray "~" that Backspace cannot remove. One write always arrives together.
    override func paste(_ sender: Any) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        var data = Data()
        if terminal.bracketedPasteMode { data.append(contentsOf: [0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e]) }
        data.append(Data(text.utf8))
        if terminal.bracketedPasteMode { data.append(contentsOf: [0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]) }
        guard !data.isEmpty else { return }
        send(data: Array(data)[...])
    }

    @objc private func pasteText() {
        paste(self)
    }

    /// Copy needs a selection; Paste needs text on the clipboard.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copySelection) { return !(getSelection() ?? "").isEmpty }
        return NSPasteboard.general.string(forType: .string) != nil
    }
}

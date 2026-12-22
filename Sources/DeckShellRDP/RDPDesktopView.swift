import AppKit
import SwiftUI

/// Keyboard translation between macOS and the PS/2 scan codes RDP servers expect.
///
/// Printable characters are sent as Unicode, so typing works with any server layout.
/// Everything else (navigation, function keys, and any character key held together with
/// Ctrl / Option / Command) goes by scan code, which is what Windows shortcuts are bound to.
enum RDPKeyboard {
    // Pointer flags from freerdp/input.h.
    static let ptrMove: UInt = 0x0800
    static let ptrDown: UInt = 0x8000
    static let ptrButton1: UInt = 0x1000
    static let ptrButton2: UInt = 0x2000
    static let ptrButton3: UInt = 0x4000
    static let ptrWheel: UInt = 0x0200
    static let ptrWheelNegative: UInt = 0x0100
    static let ptrHWheel: UInt = 0x0400

    /// A key on the remote keyboard.
    struct ScanCode: Hashable {
        let code: UInt
        let extended: Bool

        static let leftCtrl = ScanCode(code: 0x1D, extended: false)
        static let rightCtrl = ScanCode(code: 0x9D, extended: true)
        static let leftAlt = ScanCode(code: 0x38, extended: false)
        static let leftWindows = ScanCode(code: 0x5B, extended: true)
        static let rightWindows = ScanCode(code: 0x5C, extended: true)
        static let delete = ScanCode(code: 0x53, extended: true)
    }

    /// macOS virtual key -> scan code for keys that never produce a character.
    static let specialKeys: [UInt16: ScanCode] = [
        0x24: .init(code: 0x1C, extended: false), // return
        0x30: .init(code: 0x0F, extended: false), // tab
        0x31: .init(code: 0x39, extended: false), // space
        0x33: .delete,                            // forward delete
        0x35: .init(code: 0x01, extended: false), // escape
        0x7A: .init(code: 0x3B, extended: false), // F1
        0x78: .init(code: 0x3C, extended: false), // F2
        0x63: .init(code: 0x3D, extended: false), // F3
        0x76: .init(code: 0x3E, extended: false), // F4
        0x60: .init(code: 0x3F, extended: false), // F5
        0x61: .init(code: 0x40, extended: false), // F6
        0x62: .init(code: 0x41, extended: false), // F7
        0x64: .init(code: 0x42, extended: false), // F8
        0x65: .init(code: 0x43, extended: false), // F9
        0x6D: .init(code: 0x44, extended: false), // F10
        0x67: .init(code: 0x57, extended: false), // F11
        0x6F: .init(code: 0x58, extended: false), // F12
        0x73: .init(code: 0x47, extended: true),  // home
        0x77: .init(code: 0x4F, extended: true),  // end
        0x74: .init(code: 0x49, extended: true),  // page up
        0x79: .init(code: 0x51, extended: true),  // page down
        0x7B: .init(code: 0x4B, extended: true),  // left
        0x7C: .init(code: 0x4D, extended: true),  // right
        0x7D: .init(code: 0x50, extended: true),  // down
        0x7E: .init(code: 0x48, extended: true),  // up
        0x72: .init(code: 0x52, extended: true),  // insert / help
        0x52: .init(code: 0x47, extended: true),  // keypad 7 / home
        0x53: .init(code: 0x48, extended: true),  // keypad 8 / up
        0x54: .init(code: 0x49, extended: true),  // keypad 9 / page up
        0x55: .init(code: 0x4B, extended: true),  // keypad 4 / left
        0x56: .init(code: 0x4C, extended: false), // keypad 5
        0x57: .init(code: 0x4D, extended: true),  // keypad 6 / right
        0x58: .init(code: 0x4F, extended: true),  // keypad 1 / end
        0x59: .init(code: 0x50, extended: true),  // keypad 2 / down
        0x5B: .init(code: 0x51, extended: true),  // keypad 3 / page down
        0x5C: .init(code: 0x53, extended: true),  // keypad 0 / insert
        0x4C: .init(code: 0x1C, extended: true),  // keypad enter
        0x41: .init(code: 0x35, extended: true),  // keypad divide
        0x43: .init(code: 0x37, extended: false), // keypad multiply
        0x4E: .init(code: 0x4A, extended: false), // keypad minus
        0x45: .init(code: 0x4E, extended: false), // keypad plus
    ]

    /// US layout character -> scan code, including shifted symbols.
    static let characterCodes: [Character: ScanCode] = {
        var table: [Character: ScanCode] = [:]
        let rows: [(letters: String, codes: [UInt])] = [
            ("qwertyuiop", [0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19]),
            ("asdfghjkl", [0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26]),
            ("zxcvbnm", [0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32]),
        ]
        for row in rows {
            for (letter, code) in zip(row.letters, row.codes) {
                table[letter] = ScanCode(code: code, extended: false)
            }
        }
        for (index, digit) in "1234567890".enumerated() {
            table[digit] = ScanCode(code: UInt(0x02 + index), extended: false)
        }
        let symbols: [(base: Character, shifted: Character, code: UInt)] = [
            ("`", "~", 0x29), ("-", "_", 0x0C), ("=", "+", 0x0D), ("[", "{", 0x1A), ("]", "}", 0x1B),
            ("\\", "|", 0x2B), (";", ":", 0x27), ("'", "\"", 0x28), (",", "<", 0x33), (".", ">", 0x34), ("/", "?", 0x35),
        ]
        for symbol in symbols {
            table[symbol.base] = ScanCode(code: symbol.code, extended: false)
            table[symbol.shifted] = ScanCode(code: symbol.code, extended: false)
        }
        return table
    }()

    /// macOS virtual key codes of modifier keys.
    enum MacKeyCode {
        static let shiftLeft: UInt16 = 0x38
        static let capsLock: UInt16 = 0x39
        static let optionLeft: UInt16 = 0x3A
        static let controlLeft: UInt16 = 0x3B
        static let shiftRight: UInt16 = 0x3C
        static let optionRight: UInt16 = 0x3D
        static let controlRight: UInt16 = 0x3E
        static let function: UInt16 = 0x3F
        static let commandLeft: UInt16 = 0x37
        static let commandRight: UInt16 = 0x36
    }

    /// Scan code for a modifier key, or `nil` when the key has no remote counterpart.
    static func scanCode(forModifier keyCode: UInt16, commandIsWindows: Bool) -> ScanCode? {
        switch keyCode {
        case MacKeyCode.shiftLeft: return .init(code: 0x2A, extended: false)
        case MacKeyCode.shiftRight: return .init(code: 0x36, extended: false)
        case MacKeyCode.controlLeft: return .leftCtrl
        case MacKeyCode.controlRight: return .rightCtrl
        case MacKeyCode.optionLeft: return .leftAlt
        case MacKeyCode.optionRight: return .init(code: 0xB8, extended: true)
        case MacKeyCode.commandLeft: return commandIsWindows ? .leftWindows : .rightCtrl
        case MacKeyCode.commandRight: return commandIsWindows ? .rightWindows : .rightCtrl
        default: return nil
        }
    }

    /// Command shortcuts DeckShell keeps for itself instead of forwarding.
    static let reservedCommandKeys: Set<UInt16> = [
        0x0C, // Q
        0x0D, // W
        0x2C, // N
        0x11, // T
        0x2B, // ,
        0x04, // H
        0x2E, // M
        0x32, // `
    ]

    static func isTabSwitch(_ event: NSEvent) -> Bool {
        (0x12 ... 0x1C).contains(event.keyCode) // 1-9
    }
}

/// The AppKit view that shows the remote desktop and turns input into RDP events.
public final class RDPDesktopNSView: NSView {
    weak var controller: RDPSessionController?

    private let imageLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var pressedButtons: UInt = 0
    private var image: CGImage?
    private var imageFrame: CGRect = .zero

    private var physicalModifiersDown: Set<UInt16> = []
    private var remoteModifiersDown: Set<RDPKeyboard.ScanCode> = []
    /// Command combos swallowed by `performKeyEquivalent` need a matching key up.
    private var pendingEquivalent: (keyCode: UInt16, scanCode: RDPKeyboard.ScanCode)?

    public init(controller: RDPSessionController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.minificationFilter = .linear
        layer?.magnificationFilter = .linear
        imageLayer.contentsGravity = .resize
        imageLayer.isOpaque = true
        layer?.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override var acceptsFirstResponder: Bool { true }
    public override var canBecomeKeyView: Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    // MARK: - Frame

    func show(_ newImage: CGImage) {
        image = newImage
        imageLayer.contents = newImage
        layoutImage()
    }

    public override func layout() {
        super.layout()
        layoutImage()
        // Opening here means the session starts with the real view size.
        if bounds.width > 0, bounds.height > 0 {
            if controller?.phase == .idle { controller?.start(viewSize: bounds.size) }
            controller?.viewDidChangeSize(bounds.size)
        }
    }

    private func layoutImage() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image, bounds.width > 0, bounds.height > 0 {
            // Letterbox: keep the desktop's aspect ratio, centred.
            let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            imageFrame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                width: size.width, height: size.height)
        } else {
            imageFrame = bounds
        }
        imageLayer.frame = imageFrame
        CATransaction.commit()
    }

    // MARK: - Mouse

    private func remotePoint(_ event: NSEvent) -> (UInt, UInt) {
        let point = convert(event.locationInWindow, from: nil)
        guard let image, imageFrame.width > 0, imageFrame.height > 0 else { return (0, 0) }
        let x = (point.x - imageFrame.minX) / imageFrame.width * CGFloat(image.width)
        // AppKit's y axis points up; RDP's points down.
        let y = (imageFrame.maxY - point.y) / imageFrame.height * CGFloat(image.height)
        return (UInt(max(0, min(CGFloat(image.width) - 1, x))), UInt(max(0, min(CGFloat(image.height) - 1, y))))
    }

    private func buttonFlag(_ number: Int) -> UInt {
        switch number {
        case 0: return RDPKeyboard.ptrButton1
        case 1: return RDPKeyboard.ptrButton2
        case 2: return RDPKeyboard.ptrButton3
        default: return 0
        }
    }

    private func send(_ flags: UInt, _ event: NSEvent) {
        let point = remotePoint(event)
        controller?.sendMouse(flags: flags, x: point.0, y: point.1)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        press(event)
    }
    public override func rightMouseDown(with event: NSEvent) { press(event) }
    public override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { press(event) } }

    public override func mouseUp(with event: NSEvent) { release(event) }
    public override func rightMouseUp(with event: NSEvent) { release(event) }
    public override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { release(event) } }

    public override func mouseDragged(with event: NSEvent) { drag(event) }
    public override func rightMouseDragged(with event: NSEvent) { drag(event) }
    public override func otherMouseDragged(with event: NSEvent) { if event.buttonNumber == 2 { drag(event) } }

    public override func mouseMoved(with event: NSEvent) { send(RDPKeyboard.ptrMove, event) }

    private func press(_ event: NSEvent) {
        pressedButtons |= buttonFlag(event.buttonNumber)
        send(RDPKeyboard.ptrMove | RDPKeyboard.ptrDown | pressedButtons, event)
    }

    private func release(_ event: NSEvent) {
        var flags = RDPKeyboard.ptrMove | buttonFlag(event.buttonNumber)
        pressedButtons &= ~buttonFlag(event.buttonNumber)
        if pressedButtons != 0 { flags |= RDPKeyboard.ptrDown | pressedButtons }
        send(flags, event)
    }

    private func drag(_ event: NSEvent) {
        send(RDPKeyboard.ptrMove | RDPKeyboard.ptrDown | pressedButtons, event)
    }

    public override func scrollWheel(with event: NSEvent) {
        let precise = event.hasPreciseScrollingDeltas
        let vertical = precise ? event.scrollingDeltaY / 120 : event.scrollingDeltaY
        let horizontal = precise ? event.scrollingDeltaX / 120 : event.scrollingDeltaX
        var flags = RDPKeyboard.ptrMove
        if vertical != 0 {
            // 120 units per notch; scrolling up is positive.
            flags |= RDPKeyboard.ptrWheel | UInt(min(abs(vertical) * 120, 0x1FF))
            if vertical < 0 { flags |= RDPKeyboard.ptrWheelNegative }
        } else if horizontal != 0 {
            flags |= RDPKeyboard.ptrHWheel | UInt(min(abs(horizontal) * 120, 0x1FF))
            if horizontal > 0 { flags |= RDPKeyboard.ptrWheelNegative }
        } else {
            return
        }
        send(flags, event)
    }

    // MARK: - Keyboard

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { controller?.synchronizeToggles() }
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        releaseModifiers()
        controller?.releaseAllKeys()
        pendingEquivalent = nil
        return super.resignFirstResponder()
    }

    /// Command shortcuts would otherwise be eaten by the app menu, so take them here.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self,
              event.modifierFlags.contains(.command), !event.modifierFlags.contains(.option),
              !RDPKeyboard.reservedCommandKeys.contains(event.keyCode),
              !RDPKeyboard.isTabSwitch(event) else {
            return super.performKeyEquivalent(with: event)
        }
        if let scanCode = scanCode(for: event) {
            controller?.sendScanCode(scanCode.code, extended: scanCode.extended, down: true)
            pendingEquivalent = (event.keyCode, scanCode)
        }
        return true
    }

    /// The scan code a character key stands for when used in a shortcut.
    private func scanCode(for event: NSEvent) -> RDPKeyboard.ScanCode? {
        if let special = RDPKeyboard.specialKeys[event.keyCode] { return special }
        guard let character = event.charactersIgnoringModifiers?.lowercased().first else { return nil }
        return RDPKeyboard.characterCodes[character]
    }

    public override func keyDown(with event: NSEvent) {
        handle(event, down: true)
    }

    public override func keyUp(with event: NSEvent) {
        handle(event, down: false)
    }

    private func handle(_ event: NSEvent, down: Bool) {
        let flags = event.modifierFlags
        if let (keyCode, scanCode) = pendingEquivalent, !down, keyCode == event.keyCode {
            pendingEquivalent = nil
            controller?.sendScanCode(scanCode.code, extended: scanCode.extended, down: false)
            return
        }
        if let special = RDPKeyboard.specialKeys[event.keyCode] {
            controller?.sendScanCode(special.code, extended: special.extended, down: down)
            return
        }
        // In a shortcut the physical key matters; plain typing is sent as text.
        if flags.contains(.control) || flags.contains(.option) || flags.contains(.command) {
            if let scanCode = scanCode(for: event) {
                controller?.sendScanCode(scanCode.code, extended: scanCode.extended, down: down)
            }
            return
        }
        if let scalar = event.characters?.unicodeScalars.first, scalar.value > 0, scalar.value < 0xFFFF {
            controller?.sendUnicode(scalar, down: down)
        }
    }

    /// Modifiers arrive as flag changes rather than key events. Track the physical keys and
    /// send only the difference to the remote modifier set they imply.
    public override func flagsChanged(with event: NSEvent) {
        let keyCode = event.keyCode
        if keyCode == RDPKeyboard.MacKeyCode.capsLock {
            // Caps lock toggles on the server with a press and release, like a real keyboard.
            controller?.sendScanCode(0x3A, extended: false, down: true)
            controller?.sendScanCode(0x3A, extended: false, down: false)
            return
        }
        let flags = event.modifierFlags
        guard RDPKeyboard.scanCode(forModifier: keyCode, commandIsWindows: controller?.commandKeyIsWindows ?? false) != nil else {
            return
        }
        let isDown: Bool
        switch keyCode {
        case RDPKeyboard.MacKeyCode.shiftLeft, RDPKeyboard.MacKeyCode.shiftRight: isDown = flags.contains(.shift)
        case RDPKeyboard.MacKeyCode.controlLeft, RDPKeyboard.MacKeyCode.controlRight: isDown = flags.contains(.control)
        case RDPKeyboard.MacKeyCode.optionLeft, RDPKeyboard.MacKeyCode.optionRight: isDown = flags.contains(.option)
        default: isDown = flags.contains(.command)
        }
        if isDown { physicalModifiersDown.insert(keyCode) } else { physicalModifiersDown.remove(keyCode) }
        updateRemoteModifiers()
    }

    private func releaseModifiers() {
        physicalModifiersDown.removeAll()
        updateRemoteModifiers()
    }

    private func updateRemoteModifiers() {
        let commandIsWindows = controller?.commandKeyIsWindows ?? false
        var wanted: Set<RDPKeyboard.ScanCode> = []
        for keyCode in physicalModifiersDown {
            if let scanCode = RDPKeyboard.scanCode(forModifier: keyCode, commandIsWindows: commandIsWindows) {
                wanted.insert(scanCode)
            }
        }
        for scanCode in remoteModifiersDown.subtracting(wanted) {
            controller?.sendScanCode(scanCode.code, extended: scanCode.extended, down: false)
        }
        for scanCode in wanted.subtracting(remoteModifiersDown) {
            controller?.sendScanCode(scanCode.code, extended: scanCode.extended, down: true)
        }
        remoteModifiersDown = wanted
    }
}

/// Shows the remote desktop and forwards input. `session.commandKeyIsWindows` is read live.
public struct RDPDesktopView: NSViewRepresentable {
    @ObservedObject var session: RDPSessionController

    public init(session: RDPSessionController) {
        self.session = session
    }

    public func makeNSView(context: Context) -> RDPDesktopNSView {
        let view = RDPDesktopNSView(controller: session)
        session.onFrame = { [weak view] image, _ in view?.show(image) }
        return view
    }

    public func updateNSView(_ view: RDPDesktopNSView, context: Context) {}

}

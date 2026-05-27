import SwiftUI
import AppKit
import SwiftTerm

/// SwiftUI wrapper around SwiftTerm's NSView-based xterm-compatible TerminalView.
///
/// To survive tab switches with scrollback intact, the SwiftTerm view itself
/// is owned by ``ExecTabState`` and *embedded inside a fresh outer NSView*
/// each time SwiftUI rebuilds. This is the canonical "preserve heavy NSView
/// across SwiftUI rebuilds" pattern — SwiftUI is happy with a fresh container
/// view to manage; AppKit re-parents the inner terminal cleanly; the
/// responder chain stays intact so keyboard input works after re-mount.
struct TerminalRepresentable: NSViewRepresentable {
    let state: ExecTabState
    let onInput: (Data) -> Void
    let onResize: (_ cols: Int, _ rows: Int) -> Void

    func makeNSView(context: Context) -> TerminalHostView {
        let terminal: SwiftTerm.TerminalView
        if let wrapper = state.terminal as? TerminalWrapper {
            terminal = wrapper.view
        } else {
            terminal = SwiftTerm.TerminalView()
            terminal.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            state.terminal = TerminalWrapper(view: terminal)
        }
        terminal.terminalDelegate = context.coordinator
        return TerminalHostView(terminal: terminal)
    }

    func updateNSView(_ nsView: TerminalHostView, context: Context) {
        // Re-pin the delegate — SwiftUI may have created a new coordinator
        // when this representable was re-mounted.
        nsView.terminal.terminalDelegate = context.coordinator
        // If for some reason the host lost its inner terminal (e.g. moved
        // out by another representable), put it back.
        if nsView.terminal.superview !== nsView {
            nsView.attach()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onInput: onInput, onResize: onResize)
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let onInput: (Data) -> Void
        let onResize: (_ cols: Int, _ rows: Int) -> Void

        init(onInput: @escaping (Data) -> Void,
             onResize: @escaping (Int, Int) -> Void) {
            self.onInput = onInput
            self.onResize = onResize
        }

        func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
            onInput(Data(data))
        }
        func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
            onResize(newCols, newRows)
        }
        func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
        func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
        func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
            NSPasteboard.general.clearContents()
            if let s = String(data: content, encoding: .utf8) {
                NSPasteboard.general.setString(s, forType: .string)
            }
        }
        func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
        func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String : String]) {
            if let url = URL(string: link) { NSWorkspace.shared.open(url) }
        }
        func bell(source: SwiftTerm.TerminalView) {
            NSSound.beep()
        }
        func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}
    }
}

/// Outer NSView returned to SwiftUI. Owns layout; the actual `SwiftTerm.TerminalView`
/// inside is shared across rebuilds via ``ExecTabState.terminal``.
final class TerminalHostView: NSView {
    let terminal: SwiftTerm.TerminalView

    init(terminal: SwiftTerm.TerminalView) {
        self.terminal = terminal
        super.init(frame: .zero)
        attach()
    }

    required init?(coder: NSCoder) { fatalError() }

    func attach() {
        terminal.removeFromSuperview()
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.topAnchor.constraint(equalTo: topAnchor),
            terminal.bottomAnchor.constraint(equalTo: bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    /// When the host becomes first responder (e.g. user clicks the host
    /// background), forward focus to the inner terminal so keystrokes land.
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        window?.makeFirstResponder(terminal) ?? false
    }

    /// First mouse-down should focus the terminal even when our window isn't
    /// the key window yet (helpful in popped-out terminal windows).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// When attached to a new window, make sure the terminal becomes first
    /// responder so typing works right after a tab switch.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if window.firstResponder == window || window.firstResponder == nil {
                    window.makeFirstResponder(self.terminal)
                }
            }
        }
    }
}

/// Persistent holder for the terminal NSView. Owned by `ExecTabState.terminal`.
@MainActor
final class TerminalWrapper: SwiftTermTerminalProxy {
    let view: SwiftTerm.TerminalView

    init(view: SwiftTerm.TerminalView) {
        self.view = view
    }

    func feed(data: Data) {
        view.feed(byteArray: ArraySlice(data))
    }

    func feed(text: String) {
        view.feed(text: text)
    }
}


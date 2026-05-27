import SwiftUI
import AppKit

/// NSTextView wrapped for SwiftUI, with live YAML syntax highlighting.
///
/// The persistent NSScrollView (and its NSTextView) is owned by the caller
/// via ``EditorHolder``. SwiftUI gets a fresh wrapper NSView on each rebuild;
/// AppKit re-parents the persistent scroll view inside. Result: typing in a
/// 2 000-line YAML stays smooth and tab switches don't re-tokenize.
struct CodeEditorView: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool = true
    var fontSize: CGFloat = 12
    /// Optional holder so the underlying scroll view persists across rebuilds.
    let holder: EditorHolder?

    init(text: Binding<String>, isEditable: Bool = true, fontSize: CGFloat = 12, holder: EditorHolder? = nil) {
        self._text = text
        self.isEditable = isEditable
        self.fontSize = fontSize
        self.holder = holder
    }

    func makeNSView(context: Context) -> EditorHostView {
        let scrollView: NSScrollView

        if let existing = holder?.scrollView {
            scrollView = existing
        } else {
            scrollView = Self.makeFreshScroll(fontSize: fontSize)
            holder?.scrollView = scrollView
        }

        // (Re)wire delegates to the freshly-created coordinator.
        if let textView = scrollView.documentView as? NSTextView {
            textView.delegate = context.coordinator
            textView.textStorage?.delegate = context.coordinator
            context.coordinator.textView = textView
            context.coordinator.parent = self

            // If the holder is new (no text yet), prime the buffer.
            if textView.string.isEmpty && !text.isEmpty {
                context.coordinator.replaceText(text)
            } else if textView.string != text {
                // Out-of-band binding change (e.g. switched to a different
                // object's YAML view).
                context.coordinator.replaceText(text)
            }
            textView.isEditable = isEditable
        }

        return EditorHostView(scrollView: scrollView)
    }

    func updateNSView(_ host: EditorHostView, context: Context) {
        guard let textView = host.scrollView.documentView as? NSTextView else { return }
        // Make sure the persistent scroll view is mounted inside the current host.
        if host.scrollView.superview !== host {
            host.attach()
        }
        textView.isEditable = isEditable
        // Re-wire delegate (coordinator may have been recreated).
        textView.delegate = context.coordinator
        textView.textStorage?.delegate = context.coordinator
        context.coordinator.textView = textView
        context.coordinator.parent = self

        if textView.string != text {
            context.coordinator.replaceText(text)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    // MARK: - Fresh-scroll factory

    private static func makeFreshScroll(fontSize: CGFloat) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.borderType = .noBorder

        let textView = scrollView.documentView as! NSTextView
        textView.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isRichText = false
        textView.smartInsertDeleteEnabled = false
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.drawsBackground = true

        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        if let container = textView.textContainer {
            container.widthTracksTextView = false
            container.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude)
            container.lineFragmentPadding = 8
        }
        textView.textContainerInset = NSSize(width: 0, height: 8)

        return scrollView
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var parent: CodeEditorView
        weak var textView: NSTextView?
        private var settingProgrammatically = false

        init(parent: CodeEditorView) { self.parent = parent }

        func replaceText(_ newText: String) {
            guard let textView, let storage = textView.textStorage else { return }
            settingProgrammatically = true
            let attr = NSMutableAttributedString(string: newText, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: parent.fontSize, weight: .regular),
                .foregroundColor: NSColor.labelColor
            ])
            YAMLHighlighter.apply(to: attr)
            storage.setAttributedString(attr)
            settingProgrammatically = false
        }

        func textDidChange(_ notification: Notification) {
            guard !settingProgrammatically,
                  let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }

        func textStorage(_ textStorage: NSTextStorage,
                         didProcessEditing editedMask: NSTextStorageEditActions,
                         range editedRange: NSRange,
                         changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            guard !settingProgrammatically else { return }
            let storage = textStorage
            DispatchQueue.main.async {
                YAMLHighlighter.reapply(in: storage, editedRange: editedRange)
            }
        }
    }
}

/// Outer NSView returned to SwiftUI. Hosts the persistent scroll view inside.
final class EditorHostView: NSView {
    let scrollView: NSScrollView

    init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        super.init(frame: .zero)
        attach()
    }
    required init?(coder: NSCoder) { fatalError() }

    func attach() {
        scrollView.removeFromSuperview()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        if let textView = scrollView.documentView as? NSTextView {
            return window?.makeFirstResponder(textView) ?? false
        }
        return false
    }
}

/// Per-tab persistence handle. The owning state holds one of these so the
/// NSScrollView survives across SwiftUI view rebuilds.
@MainActor
final class EditorHolder {
    var scrollView: NSScrollView?
}

import SwiftUI
import AppKit

// MARK: - Persistent log buffer holder

/// Owns the NSScrollView+NSTextView that backs a tab's log buffer. Lives on
/// ``LogsTabState`` so the SwiftUI view tree can rebuild without losing the
/// scrollback. Append-only API.
///
/// This file deliberately does **not** import KubeClient: combining
/// `import KubeClient` (which transitively pulls in AsyncHTTPClient/NIO with
/// their `@preconcurrency` declarations) with `NSViewRepresentable` in the
/// same file currently confuses Swift's protocol-conformance check. Keeping
/// the representable in its own KubeClient-free file is the workaround.
@MainActor
final class LogsHolder {
    private(set) var scrollView: NSScrollView?
    var stayAtBottom: Bool = true
    private(set) var hasContent: Bool = false
    private var observer: NSObjectProtocol?

    func ensureScrollView() -> NSScrollView {
        if let s = scrollView { return s }
        let s = Self.makeLogsScroll()
        scrollView = s
        installScrollTracking(s)
        return s
    }

    func setSnapshot(_ text: String) {
        let scroll = ensureScrollView()
        guard let tv = scroll.documentView as? NSTextView,
              let storage = tv.textStorage else { return }
        storage.setAttributedString(NSAttributedString(string: text, attributes: Self.attrs))
        hasContent = !text.isEmpty
        stayAtBottom = true
        DispatchQueue.main.async { tv.scrollToEndOfDocument(nil) }
    }

    func append(_ text: String) {
        guard !text.isEmpty else { return }
        let scroll = ensureScrollView()
        guard let tv = scroll.documentView as? NSTextView,
              let storage = tv.textStorage else { return }
        storage.append(NSAttributedString(string: text, attributes: Self.attrs))
        hasContent = true
        if stayAtBottom { tv.scrollToEndOfDocument(nil) }
    }

    func clear() {
        guard let storage = (scrollView?.documentView as? NSTextView)?.textStorage else { return }
        storage.setAttributedString(NSAttributedString(string: "", attributes: Self.attrs))
        hasContent = false
    }

    func jumpToTail() {
        guard let tv = scrollView?.documentView as? NSTextView else { return }
        stayAtBottom = true
        tv.scrollToEndOfDocument(nil)
    }

    private func installScrollTracking(_ scroll: NSScrollView) {
        scroll.contentView.postsBoundsChangedNotifications = true
        observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self,
                      let scroll = self.scrollView,
                      let tv = scroll.documentView as? NSTextView else { return }
                let visibleMax = scroll.contentView.documentVisibleRect.maxY
                let docHeight = tv.bounds.height
                self.stayAtBottom = visibleMax >= docHeight - 24
            }
        }
    }

    private static func makeLogsScroll() -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = false
        scroll.borderType = .noBorder

        let tv = scroll.documentView as! NSTextView
        tv.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.isEditable = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.usesFindBar = true
        tv.backgroundColor = NSColor.textBackgroundColor
        tv.drawsBackground = true
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        if let container = tv.textContainer {
            container.widthTracksTextView = false
            container.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude)
            container.lineFragmentPadding = 8
        }
        tv.textContainerInset = NSSize(width: 0, height: 8)
        return scroll
    }

    private static var attrs: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.labelColor,
        ]
    }
}

// MARK: - Outer NSView (fresh each rebuild; re-parents the persistent scroll view)

final class LogsHostNSView: NSView {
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
}

// MARK: - SwiftUI wrapper

struct LogsScrollRepresentable: NSViewRepresentable {
    let holder: LogsHolder

    func makeNSView(context: Context) -> LogsHostNSView {
        LogsHostNSView(scrollView: holder.ensureScrollView())
    }

    func updateNSView(_ nsView: LogsHostNSView, context: Context) {
        if nsView.scrollView.superview !== nsView {
            nsView.attach()
        }
    }
}

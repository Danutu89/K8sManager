import SwiftUI
import KubeClient

struct TabStripView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var store = store

        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(store.tabs.enumerated()), id: \.element.id) { idx, tab in
                        TabChip(
                            tab: tab,
                            isActive: tab.id == store.activeTabID,
                            isFirst: idx == 0
                        )
                        .id(tab.id)
                        .onTapGesture { store.activeTabID = tab.id }
                        .contextMenu {
                            Button("Pin") { store.promote(tab: tab) }
                                .disabled(!tab.isPreview)
                            Button("Open in New Window") {
                                openWindow(
                                    id: "popped-tab",
                                    value: PoppedTabID(
                                        contextName: store.client.contextName,
                                        tabID: tab.id))
                            }
                            Divider()
                            Button("Close", role: .destructive) {
                                store.closeTab(id: tab.id)
                            }
                            Button("Close Others", role: .destructive) {
                                for other in store.tabs where other.id != tab.id {
                                    store.closeTab(id: other.id)
                                }
                            }
                            Button("Close All", role: .destructive) {
                                for t in store.tabs { store.closeTab(id: t.id) }
                            }
                        }
                    }
                }
            }
            .frame(height: 30)
            .background(stripBackground)
            .overlay(alignment: .bottom) {
                Divider()
            }
            .onChange(of: store.activeTabID) { _, newValue in
                if let id = newValue {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
    }

    private var stripBackground: some View {
        // Slightly recessed bar so the active tab can sit "raised."
        Color(NSColor.windowBackgroundColor).opacity(0.6)
    }
}

private struct TabChip: View {
    let tab: TabSession
    let isActive: Bool
    let isFirst: Bool

    @Environment(ClusterStore.self) private var store
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            // Vertical divider between tabs (skipped on first tab).
            if !isFirst && !isActive {
                Rectangle()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(width: 1, height: 14)
            } else {
                Color.clear.frame(width: 1)
            }

            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .frame(width: 13)

                Text(tab.name)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .italic(tab.isPreview)
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if tab.underlyingDeleted {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 9))
                        .help("Underlying object was deleted")
                }

                // Close button — only visible on hover or when active.
                Button {
                    store.closeTab(id: tab.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                        .background(
                            Circle()
                                .fill(hovering ? Color.secondary.opacity(0.18) : .clear))
                }
                .buttonStyle(.plain)
                .opacity(hovering || isActive ? 1 : 0)
                .animation(.easeOut(duration: 0.1), value: hovering)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: 200)
            .background(tabBackground)
            .overlay(alignment: .bottom) {
                // Accent underline for the active tab.
                if isActive {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(height: 2)
                }
            }
        }
        .onHover { hovering = $0 }
        .help(tab.subtitle)
    }

    private var tabBackground: some View {
        Group {
            if isActive {
                Color(NSColor.windowBackgroundColor)
            } else if hovering {
                Color.secondary.opacity(0.08)
            } else {
                Color.clear
            }
        }
    }

    private var icon: String {
        switch tab.view {
        case .exec: return "terminal"
        case .logs: return "text.alignleft"
        case .data: return "key.horizontal"
        case .describe: return "list.bullet.rectangle"
        case .metrics: return "chart.line.uptrend.xyaxis"
        case .yaml:
            switch tab.kind {
            case "Pod": return "shippingbox"
            case "Deployment", "ReplicaSet", "StatefulSet", "DaemonSet": return "square.stack.3d.up"
            case "Service": return "network"
            case "ConfigMap": return "doc.text"
            case "Secret": return "lock"
            default: return "doc.text"
            }
        }
    }
}

/// Identity passed to ``WindowGroup(for:)`` for popped-out tab windows.
struct PoppedTabID: Codable, Hashable {
    let contextName: String
    let tabID: UUID
}

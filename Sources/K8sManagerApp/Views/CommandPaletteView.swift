import SwiftUI
import KubeClient

/// ⌘K palette. Fuzzy-matches across contexts, namespaces, resource types,
/// and live objects in the current cluster — Enter executes.
struct CommandPaletteView: View {
    @Environment(AppSession.self) private var session
    let onClose: () -> Void
    @FocusState private var queryFocused: Bool

    @State private var query: String = ""
    @State private var highlighted: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Type a context, namespace, resource, or object…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($queryFocused)
                    .font(.title3)
                    .onSubmit { execute() }
                    .onChange(of: query) { _, _ in highlighted = 0 }
                Text("esc")
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()

            let results = match()
            if results.isEmpty {
                Text("No matches")
                    .foregroundStyle(.secondary)
                    .padding(24)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(results.enumerated()), id: \.offset) { idx, item in
                                CommandRow(item: item, highlighted: idx == highlighted)
                                    .id(idx)
                                    .onHover { if $0 { highlighted = idx } }
                                    .onTapGesture { highlighted = idx; execute() }
                            }
                        }
                    }
                    .onChange(of: highlighted) { _, idx in
                        proxy.scrollTo(idx, anchor: .center)
                    }
                }
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 620)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 30)
        .onAppear { queryFocused = true }
        .onKeyPress(.escape) {
            onClose(); return .handled
        }
        .onKeyPress(.downArrow) {
            let n = match().count
            if n > 0 { highlighted = (highlighted + 1) % n }
            return .handled
        }
        .onKeyPress(.upArrow) {
            let n = match().count
            if n > 0 { highlighted = (highlighted - 1 + n) % n }
            return .handled
        }
    }

    // MARK: - Matching

    private func match() -> [PaletteItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var items: [PaletteItem] = []

        // Contexts.
        for ctx in session.availableContexts {
            items.append(.context(ctx))
        }

        if let store = session.store {
            // Namespaces — "ns <name>" or just the name.
            for ns in store.namespaces {
                items.append(.namespace(ns))
            }
            // Resource types.
            for r in store.resources {
                items.append(.resourceType(r))
            }
            // Pinned + recent — quick jumps.
            for ref in store.pinned { items.append(.savedObject(ref, fromPinned: true)) }
            for ref in store.recent { items.append(.savedObject(ref, fromPinned: false)) }
            // Live objects (only currently watched ones).
            for (_, objs) in store.objects {
                for obj in objs.prefix(200) {  // cap to keep matching cheap
                    guard let resource = store.resources.first(where: { gvrKey($0) == matchingKey(for: obj, in: store) }) else { continue }
                    items.append(.liveObject(obj, resource))
                }
            }
        }

        guard !q.isEmpty else { return Array(items.prefix(40)) }
        // Cheap fuzzy: substring + score on prefix bonus.
        let scored: [(Int, PaletteItem)] = items.compactMap { item in
            let hay = item.searchText.lowercased()
            guard hay.contains(q) else { return nil }
            var score = 0
            if hay.hasPrefix(q) { score -= 100 }
            score += hay.count
            return (score, item)
        }
        return scored.sorted { $0.0 < $1.0 }.prefix(40).map { $0.1 }
    }

    private func matchingKey(for obj: KubernetesObject, in store: ClusterStore) -> String {
        // Try to find which (gvr) bucket this object lives under by checking
        // the object's apiVersion + kind. Falls back to a best-effort scan.
        if let apiVersion = obj.apiVersion {
            let parts = apiVersion.split(separator: "/")
            let group = parts.count == 2 ? String(parts[0]) : ""
            let version = parts.count == 2 ? String(parts[1]) : String(parts[0])
            if let r = store.resources.first(where: {
                $0.group == group && $0.version == version && $0.kind == (obj.kind ?? "")
            }) {
                return gvrKey(r)
            }
        }
        return ""
    }

    private func execute() {
        let results = match()
        guard highlighted < results.count else { return }
        let item = results[highlighted]
        item.execute(session: session)
        onClose()
    }
}

// MARK: - Items

enum PaletteItem {
    case context(String)
    case namespace(String)
    case resourceType(APIResource)
    case savedObject(ObjectRef, fromPinned: Bool)
    case liveObject(KubernetesObject, APIResource)

    var searchText: String {
        switch self {
        case .context(let c): return "ctx \(c)"
        case .namespace(let n): return "ns \(n)"
        case .resourceType(let r): return "\(r.kind) \(r.name) \(r.groupVersion)"
        case .savedObject(let ref, _): return "\(ref.kind) \(ref.name) \(ref.namespace ?? "")"
        case .liveObject(let obj, let r):
            return "\(obj.kind ?? r.kind) \(obj.name ?? "") \(obj.namespace ?? "")"
        }
    }

    @MainActor
    func execute(session: AppSession) {
        switch self {
        case .context(let c):
            session.connect(contextName: c)
        case .namespace(let n):
            if let store = session.store {
                if store.selectedNamespaces.contains(n) {
                    store.selectedNamespaces.remove(n)
                } else {
                    store.selectedNamespaces.insert(n)
                }
            }
        case .resourceType(let r):
            session.store?.select(resource: r)
        case .savedObject(let ref, _):
            session.store?.open(ref, preview: false)
        case .liveObject(let obj, let r):
            session.store?.openTab(for: obj, resource: r, view: .yaml, preview: false)
        }
    }
}

private struct CommandRow: View {
    let item: PaletteItem
    let highlighted: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading) {
                Text(title)
                    .font(.system(.body, design: .default).weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(kindLabel)
                .font(.caption.monospaced())
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(highlighted ? Color.accentColor.opacity(0.20) : .clear)
    }

    private var icon: String {
        switch item {
        case .context: return "server.rack"
        case .namespace: return "folder"
        case .resourceType: return "tablecells"
        case .savedObject(_, let pinned): return pinned ? "pin.fill" : "clock.arrow.circlepath"
        case .liveObject: return "doc"
        }
    }
    private var title: String {
        switch item {
        case .context(let c): return c
        case .namespace(let n): return n
        case .resourceType(let r): return r.kind
        case .savedObject(let ref, _): return ref.name
        case .liveObject(let obj, _): return obj.name ?? "—"
        }
    }
    private var subtitle: String {
        switch item {
        case .context: return "Switch context"
        case .namespace: return "Toggle namespace filter"
        case .resourceType(let r): return r.groupVersion
        case .savedObject(let ref, _): return "\(ref.kind) · \(ref.namespace ?? "cluster")"
        case .liveObject(let obj, let r): return "\(r.kind) · \(obj.namespace ?? "cluster")"
        }
    }
    private var kindLabel: String {
        switch item {
        case .context: return "context"
        case .namespace: return "ns"
        case .resourceType: return "type"
        case .savedObject(_, let pinned): return pinned ? "pinned" : "recent"
        case .liveObject: return "object"
        }
    }
}

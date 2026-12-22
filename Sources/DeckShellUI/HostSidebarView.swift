import DeckShellCore
import SwiftUI

/// Server list: an add button, a search field and the hosts by group. Double-click opens a host.
struct HostSidebarView: View {
    @EnvironmentObject private var model: AppModel
    @State private var query = ""
    @State private var collapsedGroups: Set<String> = []
    @State private var selectedHostID: UUID?

    private var filteredHosts: [HostConfig] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return model.hostStore.hosts }
        return model.hostStore.hosts.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed)
                || $0.address.localizedCaseInsensitiveContains(trimmed)
                || $0.group.localizedCaseInsensitiveContains(trimmed)
                || $0.username.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Hosts grouped by their group name, with ungrouped hosts under an empty title.
    private var sections: [(title: String, hosts: [HostConfig])] {
        var buckets: [String: [HostConfig]] = [:]
        for host in filteredHosts { buckets[host.group, default: []].append(host) }
        return buckets.keys.sorted { lhs, rhs in
            if lhs.isEmpty != rhs.isEmpty { return lhs.isEmpty }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }.map { ($0, buckets[$0]!.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                    if sections.isEmpty {
                        emptyState
                    } else {
                        ForEach(sections, id: \.title) { section in
                            Section {
                                if !collapsedGroups.contains(section.title) {
                                    ForEach(section.hosts) { host in
                                        HostRow(host: host, isSelected: selectedHostID == host.id)
                                            .onTapGesture(count: 2) { open(host) }
                                            .onTapGesture { selectedHostID = host.id }
                                    }
                                }
                            } header: {
                                // With nothing grouped there is no point in a "servers" heading.
                                if !(section.title.isEmpty && sections.count == 1) {
                                    SectionHeader(
                                        title: section.title.isEmpty ? "Ungrouped" : section.title,
                                        isCollapsed: collapsedGroups.contains(section.title)
                                    ) {
                                        withAnimation(.easeOut(duration: 0.15)) {
                                            if collapsedGroups.contains(section.title) {
                                                collapsedGroups.remove(section.title)
                                            } else {
                                                collapsedGroups.insert(section.title)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
        }
        .onChange(of: model.selectedTabID) { _, id in
            if let id, let tab = model.tabs.first(where: { $0.id == id }) { selectedHostID = tab.host.id }
        }
    }

    private func open(_ host: HostConfig) {
        selectedHostID = host.id
        model.open(host: host, protocolType: host.protocolType)
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Servers")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { model.presentNewHost = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(DeckShellTheme.accent))
                }
                .buttonStyle(.plain)
                .help("Add Server")
            }
            .padding(.top, 38)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .controlBackgroundColor).opacity(0.7)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.06)))
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "server.rack")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text(query.isEmpty ? "No servers yet" : "No matching servers")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            if query.isEmpty {
                Button("Add Server") { model.presentNewHost = true }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}

private struct SectionHeader: View {
    let title: String
    let isCollapsed: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer()
            }
            .contentShape(Rectangle())
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(SidebarBackground())
    }
}

/// One server line in the sidebar, with its context menu.
struct HostRow: View {
    @EnvironmentObject private var model: AppModel
    let host: HostConfig
    let isSelected: Bool

    private var openTab: SessionTab? {
        model.tabs.first { $0.host.id == host.id }
    }

    var body: some View {
        HStack(spacing: 8) {
            icon
            Text(host.name.isEmpty ? host.address : host.name)
                .font(.system(size: 13))
                .lineLimit(1)
            Spacer(minLength: 0)
            if let tab = openTab {
                Circle()
                    .fill(tab.status.color)
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? DeckShellTheme.accent.opacity(0.16) : Color.clear)
        )
        .contentShape(Rectangle())
        .help("\(host.protocolType.displayName) · \(host.endpointDescription)")
        .contextMenu { contextMenu }
    }

    private var icon: some View {
        let tint = DeckShellTheme.color(for: host.tagColor) ?? DeckShellTheme.accent
        return Image(systemName: host.protocolType.symbolName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 22, height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.14)))
    }

    @ViewBuilder
    private var contextMenu: some View {
        Button("Connect") { model.open(host: host, protocolType: host.protocolType) }
        Divider()
        Button("Edit…") { model.editingHost = host }
        Button("Duplicate") { _ = model.hostStore.duplicate(host) }
        Divider()
        Button("Delete", role: .destructive) {
            model.hostStore.remove(host)
            model.show("Deleted server “\(host.shortLabel)”")
        }
    }
}

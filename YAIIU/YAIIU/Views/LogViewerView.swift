import SwiftUI

// MARK: - Log Viewer View

struct LogViewerView: View {
    @StateObject private var viewModel = LogViewerViewModel()
    @State private var minimumLevel: LogLevel = .info
    @State private var selectedCategory: LogCategory?
    @State private var searchText = ""
    
    var body: some View {
        let logs = filteredLogs
        
        VStack(spacing: 0) {
            levelBar(matchCount: logs.count)
            Divider()
            
            if !logs.isEmpty {
                LogList(logs: logs)
                    // A new filter starts at the newest match.
                    .id([minimumLevel.rawValue, selectedCategory?.rawValue, searchText])
            } else if viewModel.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyState
            }
        }
        .navigationTitle(L10n.Settings.viewLogs)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(L10n.Settings.searchLogs)
        )
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Picker(L10n.Settings.logCategory, selection: $selectedCategory) {
                        Text(L10n.Settings.filterAll).tag(LogCategory?.none)
                        ForEach(LogCategory.allCases, id: \.self) { category in
                            Text(category.rawValue).tag(LogCategory?.some(category))
                        }
                    }
                } label: {
                    Label(
                        L10n.Settings.logCategory,
                        systemImage: selectedCategory == nil
                            ? "line.3.horizontal.decrease.circle"
                            : "line.3.horizontal.decrease.circle.fill"
                    )
                }
            }
        }
        .task(id: minimumLevel) {
            await viewModel.follow(minimumLevel: minimumLevel)
        }
    }
    
    // MARK: - Level Bar
    
    private func levelBar(matchCount: Int) -> some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LogLevel.allCases, id: \.self) { level in
                        // The selection is a threshold, so every level it lets through lights up.
                        FilterChip(
                            title: level.rawValue,
                            isSelected: level >= minimumLevel,
                            color: level.color
                        ) {
                            minimumLevel = level
                        }
                    }
                }
                .padding(.leading)
            }
            
            Text([selectedCategory?.rawValue, "\(matchCount)"].compactMap { $0 }.joined(separator: " · "))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .padding(.trailing)
        }
        .padding(.vertical, 8)
    }
    
    // MARK: - Empty State
    
    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text")
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text(L10n.Settings.noLogsAvailable)
                .font(.headline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - Filtered Logs
    
    private var filteredLogs: [LogEntry] {
        viewModel.logEntries.filter { entry in
            if let selectedCategory, entry.category != selectedCategory.rawValue {
                return false
            }
            return searchText.isEmpty
                || entry.message.localizedCaseInsensitiveContains(searchText)
                || entry.category.localizedCaseInsensitiveContains(searchText)
        }
    }
}

// MARK: - Log List

/// Newest first. Follows new entries while at the top; otherwise the entry being
/// read stays in place.
private struct LogList: View {
    let logs: [LogEntry]
    @State private var topEntryID: UUID?
    
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(logs) { entry in
                    VStack(spacing: 0) {
                        LogEntryRow(entry: entry)
                        Divider()
                    }
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition(id: $topEntryID, anchor: .top)
        .onChange(of: logs.first?.id) { previousNewest, newest in
            if topEntryID == nil || topEntryID == previousNewest {
                topEntryID = newest
            }
        }
        .overlay(alignment: .bottomTrailing) {
            ScrollToNewestButton(newestID: logs.first?.id, topEntryID: $topEntryID)
        }
    }
}

/// Separate view so scrolling re-evaluates only the button, not the whole list.
private struct ScrollToNewestButton: View {
    let newestID: UUID?
    @Binding var topEntryID: UUID?
    
    var body: some View {
        if topEntryID != nil, topEntryID != newestID {
            Button {
                withAnimation { topEntryID = newestID }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.headline)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }
            .accessibilityLabel(L10n.Settings.scrollToNewest)
            .padding()
        }
    }
}

// MARK: - Level Color

private extension LogLevel {
    var color: Color {
        switch self {
        case .debug: return .gray
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }
}

// MARK: - Log Entry Row

struct LogEntryRow: View {
    let entry: LogEntry
    @State private var isExpanded = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(entry.level.rawValue)
                    .font(.system(.caption2, design: .monospaced))
                    .fontWeight(.bold)
                    .foregroundColor(entry.level.color)
                
                Text(entry.category)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                
                Spacer(minLength: 4)
                
                // Drop the year: "MM-dd HH:mm:ss.SSS".
                Text(entry.formattedTimestamp.dropFirst(5))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            
            Text(entry.message)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(entry.level == .debug ? .secondary : .primary)
                .lineLimit(isExpanded ? nil : 3)
        }
        .padding(.vertical, 6)
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowTint)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(entry.level.color)
                .frame(width: 3)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) {
                isExpanded.toggle()
            }
        }
    }
    
    private var rowTint: Color {
        switch entry.level {
        case .error: return Color.red.opacity(0.08)
        case .warning: return Color.orange.opacity(0.08)
        case .debug, .info: return .clear
        }
    }
}

// MARK: - Filter Chip

struct FilterChip: View {
    let title: String
    let isSelected: Bool
    var color: Color = .blue
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .fontWeight(isSelected ? .semibold : .regular)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? color.opacity(0.2) : Color(.systemGray6))
                .foregroundColor(isSelected ? color : .secondary)
                .cornerRadius(16)
                .overlay(
                    // Inset stroke: a centered one overflows the chip and the scroll view clips it.
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(isSelected ? color : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - View Model

@MainActor
final class LogViewerViewModel: ObservableObject {
    /// Newest first.
    @Published private(set) var logEntries: [LogEntry] = []
    @Published private(set) var isLoading = true
    
    private nonisolated static let maxEntries = 5000
    
    /// Loads the newest entries at or above `minimumLevel` (app + background upload),
    /// then adds new ones every second until the task is cancelled.
    /// Filtering at load keeps lower levels from crowding matches out of the limit.
    func follow(minimumLevel: LogLevel) async {
        isLoading = true
        var (entries, cursor) = await Self.load(after: LogCursor(), level: minimumLevel)
        guard !Task.isCancelled else { return }
        logEntries = entries.reversed()
        isLoading = false
        
        while (try? await Task.sleep(for: .seconds(1))) != nil {
            (entries, cursor) = await Self.load(after: cursor, level: minimumLevel)
            guard !Task.isCancelled else { return }
            if !entries.isEmpty {
                logEntries = Self.merge(entries, into: logEntries)
            }
        }
    }
    
    private static func load(after cursor: LogCursor, level: LogLevel) async -> ([LogEntry], LogCursor) {
        await Task.detached(priority: .userInitiated) {
            var cursor = cursor
            let entries = LogService.shared.mergedLogEntries(after: &cursor, level: level, limit: maxEntries)
            return (entries, cursor)
        }.value
    }
    
    /// Puts chronological `added` entries in front of the newest-first `current` ones.
    nonisolated static func merge(_ added: [LogEntry], into current: [LogEntry]) -> [LogEntry] {
        var merged = added.reversed() + current
        // The two logs are read separately, so one can deliver an entry late.
        if let oldest = added.first, let newest = current.first, oldest.timestamp < newest.timestamp {
            merged.sort { $0.timestamp > $1.timestamp }
        }
        return Array(merged.prefix(maxEntries))
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        LogViewerView()
    }
}

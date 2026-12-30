import Combine
import Foundation

/// The server and login used by requests of the server library.
struct RemoteConnection: Equatable {
    let serverURL: String
    let accessToken: String
}

/// The server library: month sizes for all of it, assets only for viewed months.
@MainActor
final class RemoteTimeline: ObservableObject {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    /// Applied to the grid right after the data changed, so its item counts
    /// never disagree with the timeline.
    enum Change {
        case reload
        case month(Int)
        case reveal(IndexPath)
    }

    typealias BucketLoader = (RemoteConnection) async throws -> [RemoteTimelineBucket]
    typealias AssetLoader = (String, RemoteConnection) async throws -> [RemoteAsset]

    @Published private(set) var phase = Phase.loading
    /// What failed while the library is already on screen. A failure lasts until
    /// its own request succeeds: a loaded month must not hide that another is missing.
    var refreshError: String? { refreshFailure ?? monthFailures.values.first }
    @Published private var refreshFailure: String?
    @Published private var monthFailures: [String: String] = [:]
    let changes = PassthroughSubject<Change, Never>()

    private(set) var months: [RemoteTimelineBucket] = []
    private var assetsByMonth: [String: [RemoteAsset]] = [:]
    private var monthTasks: [String: Task<Void, Never>] = [:]
    /// Only the latest refresh may publish its result.
    private var generation = 0
    private var connection: () -> RemoteConnection
    private let loadBuckets: BucketLoader
    private let loadAssets: AssetLoader

    init(
        loadBuckets: @escaping BucketLoader = {
            try await ImmichAPIService.shared.fetchTimelineBuckets(serverURL: $0.serverURL, apiKey: $0.accessToken)
        },
        loadAssets: @escaping AssetLoader = {
            try await ImmichAPIService.shared.fetchTimelineAssets(
                timeBucket: $0, serverURL: $1.serverURL, apiKey: $1.accessToken
            )
        }
    ) {
        connection = { RemoteConnection(serverURL: "", accessToken: "") }
        self.loadBuckets = loadBuckets
        self.loadAssets = loadAssets
    }

    /// Resolved per request: the address changes with the Wi-Fi network.
    var currentConnection: RemoteConnection { connection() }

    func connect(_ connection: @escaping () -> RemoteConnection) {
        self.connection = connection
    }

    // MARK: - Loading

    /// `keepingUnchangedMonths` skips the visible reload when nothing was added or
    /// deleted. Edits that keep a month's size need a full refresh.
    func refresh(keepingUnchangedMonths: Bool = false) async {
        generation += 1
        let requested = generation
        if months.isEmpty { phase = .loading }
        do {
            let buckets = try await loadBuckets(connection()).filter { $0.count > 0 }
            guard requested == generation else { return }
            refreshFailure = nil
            phase = .loaded
            // The grid asks for a failed month again only when it reloads.
            if keepingUnchangedMonths, buckets == months, monthFailures.isEmpty { return }

            let unchanged = keepingUnchangedMonths
                ? Set(months.filter(buckets.contains).map(\.timeBucket)) : []
            monthTasks.values.forEach { $0.cancel() }
            monthTasks.removeAll()
            monthFailures.removeAll()
            assetsByMonth = assetsByMonth.filter { unchanged.contains($0.key) }
            months = buckets
            changes.send(.reload)
        } catch {
            guard requested == generation, !Self.isCancellation(error) else { return }
            logError("Server library failed to load: \(error.localizedDescription)", category: .api)
            let message = UserFacingError.message(for: error, context: .browse)
            if months.isEmpty { phase = .failed(message) } else { refreshFailure = message }
        }
    }

    /// Joins a load of the same month that is already running.
    func loadMonth(_ index: Int) async {
        guard months.indices.contains(index) else { return }
        let key = months[index].timeBucket
        guard assetsByMonth[key] == nil else { return }
        let task = monthTasks[key] ?? Task { await fetchMonth(key) }
        monthTasks[key] = task
        await task.value
    }

    /// Cancelled when a refresh replaces the months.
    private func fetchMonth(_ key: String) async {
        do {
            let assets = try await loadAssets(key, connection())
            guard !Task.isCancelled, let index = months.firstIndex(where: { $0.timeBucket == key }) else { return }
            monthTasks[key] = nil
            assetsByMonth[key] = assets
            // Photos can be added or deleted between the two requests.
            months[index] = RemoteTimelineBucket(timeBucket: key, count: assets.count)
            monthFailures[key] = nil
            changes.send(.month(index))
        } catch {
            guard !Task.isCancelled else { return }
            monthTasks[key] = nil
            guard !Self.isCancellation(error) else { return }
            logError("Month \(key) of the server library failed to load: \(error.localizedDescription)", category: .api)
            monthFailures[key] = UserFacingError.message(for: error, context: .browse)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    // MARK: - Positions

    /// Scrolls the grid to a photo that was opened by swiping.
    func reveal(_ position: IndexPath) {
        changes.send(.reveal(nearestPosition(to: position)))
    }

    /// Nil while the month is not loaded. A position past the end of a month
    /// that turned out smaller means its last asset.
    func asset(at position: IndexPath) -> RemoteAsset? {
        let position = nearestPosition(to: position)
        guard months.indices.contains(position.section),
              let assets = assetsByMonth[months[position.section].timeBucket],
              assets.indices.contains(position.item) else { return nil }
        return assets[position.item]
    }

    func isLoaded(month index: Int) -> Bool {
        months.indices.contains(index) && assetsByMonth[months[index].timeBucket] != nil
    }

    /// A month can turn out smaller than announced once its assets are loaded.
    private func nearestPosition(to position: IndexPath) -> IndexPath {
        guard months.indices.contains(position.section) else { return position }
        let last = max(0, months[position.section].count - 1)
        return IndexPath(item: min(position.item, last), section: position.section)
    }

    /// The next position in `step` direction (1 is older, -1 is newer), skipping
    /// months that turned out to be empty.
    func position(from position: IndexPath, step: Int) -> IndexPath? {
        guard months.indices.contains(position.section) else { return nil }
        let item = nearestPosition(to: position).item + step
        if item >= 0, item < months[position.section].count {
            return IndexPath(item: item, section: position.section)
        }
        var section = position.section + step
        while months.indices.contains(section) {
            if months[section].count > 0 {
                return IndexPath(item: step > 0 ? 0 : months[section].count - 1, section: section)
            }
            section += step
        }
        return nil
    }
}

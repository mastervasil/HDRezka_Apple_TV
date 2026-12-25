import SwiftUI

/// Loads the site's dated series-update feed together with the user's Continue Watching and Bookmarks
/// sets so the view can filter to "Только важное". Loaded on demand when the tab opens.
/// Adapted from sl18/rezka-tv (MIT).
@MainActor
@Observable
final class UpdatesModel {
    private(set) var days: [SeriesUpdateDay] = []
    private(set) var isLoading = false
    private(set) var error: Error?
    private(set) var isLoadingImportant = false
    private(set) var importantError: Error?

    private var continueTitleIDs: Set<String> = []
    private var bookmarkTitleIDs: Set<String> = []
    private var continueMirror: URL?
    private var bookmarksMirror: URL?
    private var loadedMirror: URL?
    private var feedGeneration = 0
    private var continueGeneration = 0
    private var bookmarksGeneration = 0

    var hasImportantData: Bool {
        let mirror = Mirror.current
        return loadedMirror == mirror && continueMirror == mirror && bookmarksMirror == mirror
    }

    var todayImportantCount: Int {
        guard hasImportantData, let today = days.first(where: \.isToday) else { return 0 }
        return Set(today.updates.lazy
            .filter { ParentalControl.shared.allows($0.item) && self.isImportant($0.item) }
            .map { Self.titleID($0.item.path) }).count
    }

    func isImportant(_ item: MediaItem) -> Bool {
        isInContinueWatching(item) || isBookmarked(item)
    }

    func isInContinueWatching(_ item: MediaItem) -> Bool {
        continueMirror == Mirror.current && continueTitleIDs.contains(Self.titleID(item.path))
    }

    func isBookmarked(_ item: MediaItem) -> Bool {
        bookmarksMirror == Mirror.current && bookmarkTitleIDs.contains(Self.titleID(item.path))
    }

    func loadIfNeeded() async {
        if loadedMirror != Mirror.current || days.isEmpty {
            await reload()
        }
    }

    func reload() async {
        async let feed: Void = load()
        async let watching: Void = refreshContinue()
        async let bookmarks: Void = refreshBookmarks()
        _ = await (feed, watching, bookmarks)
    }

    func load() async {
        feedGeneration += 1
        let generation = feedGeneration
        let mirror = Mirror.current
        isLoading = true
        error = nil
        defer {
            if generation == feedGeneration { isLoading = false }
        }
        do {
            let result = try await RezkaClient.shared.seriesUpdates()
            try Task.checkCancellation()
            guard generation == feedGeneration, mirror == Mirror.current else { return }
            days = result
            loadedMirror = mirror
        } catch where !error.isCancellation {
            guard !Task.isCancelled, generation == feedGeneration, mirror == Mirror.current else { return }
            self.error = error
            AuthSession.shared.handle(error)
        } catch {}
    }

    func refreshContinue() async {
        continueGeneration += 1
        let generation = continueGeneration
        let mirror = Mirror.current
        isLoadingImportant = true
        importantError = nil
        defer {
            if generation == continueGeneration { isLoadingImportant = false }
        }
        do {
            let items = try await RezkaClient.shared.continueWatching()
            try Task.checkCancellation()
            guard generation == continueGeneration, mirror == Mirror.current else { return }
            continueTitleIDs = Set(items.map { Self.titleID($0.path) })
            continueMirror = mirror
        } catch where !error.isCancellation {
            guard !Task.isCancelled, generation == continueGeneration, mirror == Mirror.current else { return }
            importantError = error
            AuthSession.shared.handle(error)
        } catch {}
    }

    func refreshBookmarks() async {
        bookmarksGeneration += 1
        let generation = bookmarksGeneration
        let mirror = Mirror.current
        do {
            let folders = try await RezkaClient.shared.bookmarkFolders()
            var ids: Set<String> = []
            for folder in folders where folder.count != 0 {
                var page = 1
                while true {
                    try Task.checkCancellation()
                    guard generation == bookmarksGeneration, mirror == Mirror.current else { return }
                    let result = try await RezkaClient.shared.bookmarks(folder: folder.id, page: page)
                    ids.formUnion(result.items.map { Self.titleID($0.path) })
                    guard result.hasMore else { break }
                    page += 1
                }
            }
            try Task.checkCancellation()
            guard generation == bookmarksGeneration, mirror == Mirror.current else { return }
            bookmarkTitleIDs = ids
            bookmarksMirror = mirror
        } catch where !error.isCancellation {
            guard !Task.isCancelled, generation == bookmarksGeneration, mirror == Mirror.current else { return }
            bookmarksMirror = nil
            importantError = importantError ?? error
        } catch {}
    }

    func counts(for dayID: SeriesUpdateDay.ID) -> (watching: Int, bookmarked: Int) {
        let mirror = Mirror.current
        guard loadedMirror == mirror, let day = days.first(where: { $0.id == dayID }) else { return (0, 0) }
        let titleIDs = Set(day.updates.lazy.filter { ParentalControl.shared.allows($0.item) }
            .map { Self.titleID($0.item.path) })
        return (
            continueMirror == mirror ? titleIDs.intersection(continueTitleIDs).count : 0,
            bookmarksMirror == mirror ? titleIDs.intersection(bookmarkTitleIDs).count : 0
        )
    }

    /// Match the title, not a dub-specific player page such as `/1733-title/84-sts.html`.
    static func titleID(_ path: String) -> String {
        for component in path.split(separator: "/") {
            let digits = component.prefix { $0.isNumber }
            if !digits.isEmpty, component.dropFirst(digits.count).hasPrefix("-") {
                return "post:" + String(digits)
            }
        }
        return "path:" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

struct UpdatesView: View {
    @Bindable var model: UpdatesModel
    @State private var expandedByDay: [SeriesUpdateDay.ID: Bool] = [:]
    @AppStorage("updatesOnlyImportant") private var onlyImportant = false

    private var visibleDays: [SeriesUpdateDay] {
        let filtered: [SeriesUpdateDay] = model.days.compactMap { day in
            let updates = day.updates.filter { update in
                ParentalControl.shared.allows(update.item) && (!onlyImportant || model.isImportant(update.item))
            }
            return updates.isEmpty ? nil : SeriesUpdateDay(dateLabel: day.dateLabel, updates: updates)
        }
        return filtered
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                header
                content
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 40)
        }
        .task { await model.loadIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: .watchHistoryChanged)) { _ in
            Task { await model.refreshContinue() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookmarksChanged)) { _ in
            Task { await model.refreshBookmarks() }
        }
    }

    private var header: some View {
        HStack(spacing: 24) {
            Button {
                onlyImportant.toggle()
            } label: {
                HStack(spacing: 16) {
                    Image(systemName: onlyImportant ? "star.fill" : "star")
                        .foregroundStyle(onlyImportant ? Brand.gold : .secondary)
                    Text("Только важное")
                    Text(onlyImportant ? "Вкл." : "Выкл.")
                        .foregroundStyle(.secondary)
                }
            }
            Button {
                Task { await model.reload() }
            } label: {
                Label("Обновить", systemImage: "arrow.clockwise")
            }
            .disabled(model.isLoading)

            if model.isLoading || model.isLoadingImportant {
                ProgressView()
            }
            Spacer()
        }
        .focusSection()
    }

    @ViewBuilder
    private var content: some View {
        let days = visibleDays
        if model.days.isEmpty {
            if let error = model.error {
                ErrorStateView(error: error) { await model.reload() }
            } else if model.isLoading {
                LoadingPage()
                    .frame(minHeight: 400)
            } else {
                EmptyStateView(text: String(localized: "Обновлений серий пока нет."), icon: "tv")
            }
        } else if days.isEmpty {
            if onlyImportant {
                EmptyStateView(
                    text: String(localized: "Среди ваших закладок и «Продолжить просмотр» новых серий пока нет."),
                    icon: "star"
                )
            } else if ParentalControl.shared.isOn {
                KidModeEmptyView()
            } else {
                EmptyStateView(text: String(localized: "Обновлений серий пока нет."), icon: "tv")
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 36) {
                ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                    daySection(day, defaultExpanded: index < 2 || onlyImportant)
                }
            }
        }
    }

    private func daySection(_ day: SeriesUpdateDay, defaultExpanded: Bool) -> some View {
        let isExpanded = expandedByDay[day.id] ?? defaultExpanded
        let counts = model.counts(for: day.id)
        return VStack(alignment: .leading, spacing: 18) {
            Button {
                expandedByDay[day.id] = !isExpanded
            } label: {
                HStack(spacing: 16) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.callout.bold())
                        .foregroundStyle(.secondary)
                    Text(day.title)
                        .font(.title3.bold())
                    Text(verbatim: "(\(day.updates.count))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !onlyImportant, counts.watching + counts.bookmarked > 0 {
                        Label("\(counts.watching + counts.bookmarked)", systemImage: "star.fill")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Brand.gold)
                    }
                    Spacer()
                }
            }
            .buttonStyle(RowButtonStyle())

            if isExpanded {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(day.updates) { update in
                        NavigationLink(value: update.item) {
                            HStack(spacing: 20) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 12) {
                                        Text(update.item.title)
                                            .font(.callout.weight(.semibold))
                                            .lineLimit(1)
                                        if model.isInContinueWatching(update.item) {
                                            Image(systemName: "play.circle.fill")
                                                .foregroundStyle(Brand.gold)
                                        } else if model.isBookmarked(update.item) {
                                            Image(systemName: "bookmark.fill")
                                                .foregroundStyle(Brand.gold)
                                        }
                                    }
                                    if !update.summary.isEmpty {
                                        Text(update.summary)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(RowButtonStyle())
                    }
                }
            }
        }
    }
}

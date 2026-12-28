import SwiftUI

/// What the "Новые фильмы, сериалы, мультфильмы и аниме" shelf shows; its title picks one section, as
/// on the site. The raw values are the site's own ids for its slider.
enum NewestSection: Int, CaseIterable, Identifiable {
    case all = 0
    case films = 1
    case series = 2
    case cartoons = 3
    case anime = 82

    var id: Int { rawValue }

    /// In the menu.
    var title: String {
        switch self {
        case .all: String(localized: "Все новинки")
        case .films: String(localized: "Фильмы")
        case .series: String(localized: "Сериалы")
        case .cartoons: String(localized: "Мультфильмы")
        case .anime: String(localized: "Аниме")
        }
    }

    /// Over the shelf.
    var shelfTitle: String {
        switch self {
        case .all: HomeModel.newestTitle
        case .films: String(localized: "Новые фильмы")
        case .series: String(localized: "Новые сериалы")
        case .cartoons: String(localized: "Новые мультфильмы")
        case .anime: String(localized: "Новые аниме")
        }
    }

    private static let key = "newestSection"

    /// Kept between launches, as the site keeps it in a cookie.
    static var saved: NewestSection {
        get { NewestSection(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .all }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

@MainActor
@Observable
final class HomeModel {
    struct Shelf: Identifiable {
        let title: String
        let items: [MediaItem]
        var id: String { title }
        var isContinue: Bool { title == HomeModel.continueTitle }
        var isNewest: Bool { title == HomeModel.newestTitle }
    }

    private(set) var shelves: [Shelf] = []
    private(set) var error: Error?
    var removalError: String?
    private(set) var newestSection = NewestSection.saved
    private(set) var isLoadingNewest = false
    /// The load on its way, in a task of its own: a view cancels its tasks as it goes, and Home would
    /// be left with half of its shelves.
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// When all the shelves came; nil until they have.
    @ObservationIgnored private var loadedAt: Date?
    /// What has come so far, by shelf title.
    @ObservationIgnored private var loaded: [String: [MediaItem]] = [:]
    @ObservationIgnored private var firstError: Error?
    /// The section the current load asked for the newest shelf.
    @ObservationIgnored private var loadingSection = NewestSection.all
    /// Unfiltered Continue Watching items from the site so hidden series can reappear once a new episode drops.
    @ObservationIgnored private var rawContinue: [MediaItem]?
    @ObservationIgnored private var checkedSeriesAt: [String: Date] = [:]
    @ObservationIgnored private var seriesCheckTask: Task<Void, Never>?

    private enum Source {
        /// The site's home page slider of recently added titles and episodes.
        case newest
        case catalog(CatalogSection?, CatalogFilter)

        func items(newest section: NewestSection) async throws -> [MediaItem] {
            switch self {
            case .newest: try await RezkaClient.shared.newest(section: section.rawValue)
            case let .catalog(section, filter): try await RezkaClient.shared.catalog(section, filter: filter).items
            }
        }
    }

    nonisolated static let continueTitle = String(localized: "Продолжить просмотр")
    nonisolated static let newestTitle = String(localized: "Новые фильмы, сериалы, мультфильмы и аниме")
    private static let sources: [(String, Source)] = [
        (newestTitle, .newest),
        (String(localized: "Новинки"), .catalog(nil, .last)),
        (String(localized: "Популярные фильмы"), .catalog(.films, .popular)),
        (String(localized: "Популярные сериалы"), .catalog(.series, .popular)),
        (String(localized: "Сейчас смотрят"), .catalog(.films, .watching)),
        (String(localized: "Мультфильмы"), .catalog(.cartoons, .popular)),
        (String(localized: "Аниме"), .catalog(.animation, .popular)),
    ]

    func loadIfNeeded() async {
        if shelves.isEmpty { await load() }
    }

    /// What was watched elsewhere meanwhile, or every shelf once they have been here for long.
    func refresh() async {
        if loadedAt == nil || SectionStates.isOld(loadedAt) {
            await load()
        } else {
            await refreshContinue()
        }
    }

    /// Loads every shelf, or waits for the load already on its way.
    func load() async {
        if loading == nil {
            loading = Task {
                await loadShelves()
                loading = nil
            }
        }
        await loading?.value
    }

    private func loadShelves() async {
        error = nil
        firstError = nil
        let newest = newestSection
        loadingSection = newest

        // Shelves appear as they arrive, each in place of the one before; RezkaClient limits how many
        // requests run at once.
        // Each result goes through `receive` on the model: collected in locals captured by the group's
        // closure instead, results got lost in optimized (Release) builds and the home stayed empty.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.receive(Self.continueTitle) { try await RezkaClient.shared.continueWatching() }
            }
            for (title, source) in Self.sources {
                group.addTask {
                    await self.receive(title) { try await source.items(newest: newest) }
                }
            }
        }

        if let firstError {
            if shelves.isEmpty { error = firstError }
            AuthSession.shared.handle(firstError)
        } else {
            loadedAt = Date()
        }
        if let rawContinue {
            scheduleSeriesCompletionCheck(for: rawContinue)
        }
    }

    /// Fetches one shelf and puts it in place, keeping the shelves in their fixed order.
    private func receive(_ title: String, _ fetch: @Sendable () async throws -> [MediaItem]) async {
        let result: Result<[MediaItem], Error>
        do { result = .success(try await fetch()) } catch { result = .failure(error) }
        switch result {
        case let .success(items):
            // Another section was picked meanwhile and is in already: this answer is for the one before.
            if title == Self.newestTitle, loadingSection != newestSection, loaded[title] != nil { return }
            if title == Self.continueTitle {
                rawContinue = items
                loaded[title] = visibleContinue(items)
                arrangeShelves()
                publishTopShelf()
            } else {
                loaded[title] = items
                arrangeShelves()
                publishTopShelf()
            }
        case let .failure(error) where !error.isCancellation && title != Self.continueTitle:
            firstError = firstError ?? error
        default:
            break
        }
    }

    /// The loaded shelves in their fixed order. An empty shelf is left out, except the newest one:
    /// its title is where the section is picked, so it has to stay to pick another.
    private func arrangeShelves() {
        shelves = ([Self.continueTitle] + Self.sources.map(\.0)).compactMap { title in
            loaded[title].flatMap { $0.isEmpty && title != Self.newestTitle ? nil : Shelf(title: title, items: $0) }
        }
    }

    /// Shows one section in the newest shelf, or all of them again; only that shelf reloads.
    func showNewest(_ section: NewestSection) async {
        guard section != newestSection, !isLoadingNewest else { return }
        let previous = newestSection
        newestSection = section
        isLoadingNewest = true
        defer { isLoadingNewest = false }
        do {
            loaded[Self.newestTitle] = try await RezkaClient.shared.newest(section: section.rawValue)
            NewestSection.saved = section
            arrangeShelves()
        } catch {
            newestSection = previous
            if !error.isCancellation { AuthSession.shared.handle(error) }
        }
    }

    // Keep the site's history intact. Hide locally completed movies and series finished to their last episode.
    private func visibleContinue(_ items: [MediaItem]) -> [MediaItem] {
        items.filter { item in
            guard let id = RezkaParser.idFromPath(item.path) else { return true }
            return !WatchProgressStore.shared.shouldHideFromContinue(postId: id)
        }
    }

    func reconcileContinue() {
        let source = rawContinue ?? loaded[Self.continueTitle]
        guard let source else { return }
        let visible = visibleContinue(source)
        if visible != loaded[Self.continueTitle] {
            setContinue(visible)
        } else {
            publishTopShelf()
        }
    }

    /// Re-reads only "continue watching", e.g. after the player closed.
    func refreshContinue() async {
        guard !shelves.isEmpty, let items = try? await RezkaClient.shared.continueWatching() else { return }
        rawContinue = items
        setContinue(visibleContinue(items))
        scheduleSeriesCompletionCheck(for: items)
    }

    /// Checks series in Continue Watching for new episodes or site-watched completion (and backfills legacy entries).
    /// Runs sequentially in the background with a 15-minute cooldown per title so Home stays responsive.
    private func scheduleSeriesCompletionCheck(for items: [MediaItem]) {
        let candidates = WatchProgressStore.shared.seriesCompletionCheckCandidates(
            from: items,
            checkedAt: checkedSeriesAt,
            idFromPath: RezkaParser.idFromPath
        )
        guard !candidates.isEmpty else { return }
        seriesCheckTask?.cancel()
        seriesCheckTask = Task { [weak self] in
            for (index, candidate) in candidates.enumerated() {
                if index > 0 {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard !Task.isCancelled, let self else { return }
                do {
                    let details = try await RezkaClient.shared.details(path: candidate.item.path)
                    guard !Task.isCancelled else { return }
                    guard details.isSeries else {
                        self.checkedSeriesAt[candidate.postId] = Date()
                        continue
                    }
                    let preferredTranslatorId = WatchProgressStore.shared.preferredTranslatorId(postId: candidate.postId)
                    let resolvedTranslatorId: String?
                    let seasons: [Season]
                    if let tid = preferredTranslatorId, tid != details.activeTranslatorId,
                       details.translators.contains(where: { $0.id == tid }) {
                        resolvedTranslatorId = tid
                        seasons = try await RezkaClient.shared.seasons(
                            postId: details.postId,
                            translatorId: tid,
                            favs: details.favs
                        )
                    } else if !details.seasons.isEmpty {
                        resolvedTranslatorId = details.activeTranslatorId
                        seasons = details.seasons
                    } else if let tid = details.activeTranslatorId ?? details.translators.first?.id {
                        resolvedTranslatorId = tid
                        seasons = try await RezkaClient.shared.seasons(
                            postId: details.postId,
                            translatorId: tid,
                            favs: details.favs
                        )
                    } else {
                        resolvedTranslatorId = nil
                        seasons = []
                    }
                    guard !Task.isCancelled else { return }
                    self.checkedSeriesAt[candidate.postId] = Date()
                    let watchedIds = Set(details.schedule.flatMap(\.episodes).filter(\.isWatched).map(\.id))
                    if WatchProgressStore.shared.reconcileSeriesCompletion(
                        postId: candidate.postId,
                        episodes: seasons.flatMap(\.episodes),
                        schedule: details.schedule,
                        watchedIds: watchedIds,
                        translatorId: resolvedTranslatorId
                    ) {
                        self.reconcileContinue()
                    }
                } catch {
                    if error.isCancellation { return }
                    if case RezkaError.loginRequired = error { return }
                }
            }
        }
    }

    func removeFromContinue(_ item: MediaItem) async {
        guard let id = item.continueId else { return }
        do {
            try await RezkaClient.shared.removeFromContinue(id: id)
            rawContinue?.removeAll { $0.id == item.id }
            let remaining = shelves.first(where: \.isContinue)?.items.filter { $0.id != item.id } ?? []
            setContinue(remaining)
            // Without this the details screen would still offer to resume the title.
            if let postId = RezkaParser.idFromPath(item.path) {
                WatchProgressStore.shared.remove(postId: postId)
            }
        } catch {
            removalError = error.localizedDescription
            AuthSession.shared.handle(error)
        }
    }

    private func setContinue(_ items: [MediaItem]) {
        loaded[Self.continueTitle] = items
        shelves.removeAll(where: \.isContinue)
        if !items.isEmpty {
            shelves.insert(Shelf(title: Self.continueTitle, items: items), at: 0)
        }
        publishTopShelf()
    }

    private func publishTopShelf() {
        if let cont = loaded[Self.continueTitle], !cont.isEmpty {
            TopShelfBridge.publish(items: cont, sectionTitle: Self.continueTitle)
        } else if let popular = loaded[String(localized: "Популярные фильмы")], !popular.isEmpty {
            TopShelfBridge.publish(items: popular, sectionTitle: String(localized: "Популярные фильмы"))
        } else if let newest = loaded[Self.newestTitle], !newest.isEmpty {
            TopShelfBridge.publish(items: newest, sectionTitle: newestSection.shelfTitle)
        }
    }
}

struct HomeView: View {
    @Bindable var model: HomeModel
    /// The section has just been opened from the menu: the time to bring it up to date.
    @State private var isOpening = true
    @State private var wasAway = false
    @FocusState private var focused: String?
    /// The card that had the focus last: the one a page over Home was opened from.
    @State private var place: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 60) {
                ForEach(model.shelves) { shelf in
                    if shelf.isContinue {
                        MediaRow(title: shelf.title, items: shelf.items, shelf: shelf.id, focus: $focused) { item in
                            [CardAction(title: String(localized: "Убрать из «Продолжить просмотр»"), systemImage: "trash", isDestructive: true) {
                                Task { await model.removeFromContinue(item) }
                            }]
                        }
                    } else if shelf.isNewest {
                        NewestRow(model: model, shelf: shelf, focus: $focused)
                    } else {
                        MediaRow(title: shelf.title, items: shelf.items, shelf: shelf.id, focus: $focused)
                    }
                }
            }
            .padding(.vertical, 40)
        }
        .overlay {
            if model.shelves.isEmpty {
                if let error = model.error {
                    ErrorStateView(error: error) { await model.load() }
                } else {
                    ProgressView()
                }
            } else if ParentalControl.shared.isOn, !model.shelves.contains(where: { $0.items.contains(where: ParentalControl.shared.allows) }) {
                KidModeEmptyView()
            }
        }
        .onAppear { model.reconcileContinue() }
        .task {
            let isOpening = isOpening
            self.isOpening = false
            if isOpening { await model.refresh() } else { await model.loadIfNeeded() }
        }
        .onChange(of: focused) { if let focused { place = focused } }
        .onPageClosed(perform: refocus)
        .onChange(of: scenePhase) {
            if scenePhase == .background {
                wasAway = true
            } else if scenePhase == .active, wasAway {
                wasAway = false
                Task { await model.refresh() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .localProgressChanged)) { _ in
            model.reconcileContinue()
        }
        .onReceive(NotificationCenter.default.publisher(for: .watchHistoryChanged)) { _ in
            Task { await model.refreshContinue() }
        }
        .alert("Не удалось убрать", isPresented: Binding(
            get: { model.removalError != nil },
            set: { if !$0 { model.removalError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.removalError ?? "")
        }
    }

    /// Finds the focus another card when the one it comes back to from a title page is gone, as a film
    /// watched to the end is from Continue Watching. tvOS would leave it on the missing card.
    private func refocus() async {
        // Long enough for the page to slide away.
        try? await Task.sleep(for: .milliseconds(500))
        let cards = model.shelves.map { shelf in
            shelf.items.filter(ParentalControl.shared.allows).map { MediaRow.cardID($0, on: shelf.id) }
        }
        guard let place, !cards.joined().contains(place) else { return }
        let shelf = model.shelves.firstIndex { place.hasPrefix($0.id + "|") }.flatMap { cards[$0].first }
        focused = shelf ?? cards.joined().first
    }
}

/// The newest shelf: its title opens a menu with the sections, and names the one shown.
private struct NewestRow: View {
    let model: HomeModel
    let shelf: HomeModel.Shelf
    let focus: FocusState<String?>.Binding

    private var isEmpty: Bool { !shelf.items.contains(where: ParentalControl.shared.allows) }

    var body: some View {
        // Kid mode can empty the whole of it: then it goes away like any other shelf.
        if !isEmpty || model.newestSection != .all {
            VStack(alignment: .leading, spacing: 24) {
                title
                    .padding(.horizontal, 80)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // The full width, so "up" from any poster of the shelf finds the title.
                    .focusSection()
                if isEmpty {
                    Text("Здесь пока ничего нет.")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 80)
                        .opacity(model.isLoadingNewest ? 0 : 1)
                } else {
                    MediaRow(items: shelf.items, shelf: shelf.id, focus: focus)
                        .opacity(model.isLoadingNewest ? 0.4 : 1)
                }
            }
        }
    }

    private var title: some View {
        HStack(spacing: 24) {
            Menu {
                ForEach(NewestSection.allCases) { section in
                    Button {
                        Task { await model.showNewest(section) }
                    } label: {
                        if section == model.newestSection {
                            Label(section.title, systemImage: "checkmark")
                        } else {
                            Text(section.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 14) {
                    Text(model.newestSection.shelfTitle)
                        .font(.title3.bold())
                    Image(systemName: "chevron.down")
                        .font(.callout.bold())
                        .foregroundStyle(.secondary)
                }
            }
            .menuStyle(.button)
            .buttonStyle(RowButtonStyle())
            // The words stay in line with the other shelves' titles.
            .padding(.leading, -18)
            if model.isLoadingNewest { ProgressView() }
        }
    }
}

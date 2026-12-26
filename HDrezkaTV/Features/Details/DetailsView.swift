import SwiftUI

struct DetailsView: View {
    let item: MediaItem

    @Environment(\.dismiss) private var dismiss
    @State private var model: DetailsModel
    @Environment(WatchProgressStore.self) private var progress
    @Environment(AuthSession.self) private var auth
    @FocusState private var isPlayFocused: Bool
    @State private var didFocusPlay = false
    @State private var isCreatingFolder = false
    @State private var newFolderName = ""
    @State private var revealedSpoilers: Set<String> = []
    @State private var scheduleSeasonId: String?
    @State private var isRatingShown = false
    @State private var isPopularityShown = false

    init(item: MediaItem) {
        self.item = item
        _model = State(initialValue: DetailsModel(item: item))
    }

    var body: some View {
        ZStack {
            switch model.state {
            case .loading:
                ProgressView()
                    .focusable()
            case let .failed(error):
                ErrorStateView(error: error) { await model.load() }
            case let .loaded(details):
                content(details)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A background never affects layout; inside the ZStack the aspect-fill poster made the
        // screen ~2900pt tall and pushed the top of the scroll view off screen.
        .background { backdrop }
        // Consume Menu in the destination, including while the first buttons are loading.
        .onExitCommand { dismiss() }
        .task { await model.loadIfNeeded() }
        // Move focus from the loading state to Play once the button exists.
        .onChange(of: isPlayReady) { _, ready in
            guard ready, !didFocusPlay else { return }
            didFocusPlay = true
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                isPlayFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dubChangedInPlayer)) { note in
            Task { await model.dubChanged(note) }
        }
        .sheet(isPresented: $isRatingShown) {
            RatingSheet(title: model.details?.title ?? item.title) { score in
                Task { await model.rate(score) }
            }
        }
        .sheet(isPresented: $isPopularityShown) {
            if let details = model.details, let popularity = details.dubPopularity {
                DubPopularitySheet(popularity: popularity, translators: details.translators, current: model.translator) { translator in
                    Task { await model.select(translator) }
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.trailerPage != nil }, set: { if !$0 { model.trailerPage = nil } })) {
            if let page = model.trailerPage { TrailerCodeView(page: page) }
        }
        .alert("Новая папка закладок", isPresented: $isCreatingFolder) {
            TextField("Название", text: $newFolderName)
            Button("Создать и добавить") {
                let name = newFolderName
                Task { await model.createBookmarkFolder(named: name) }
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Не получилось", isPresented: Binding(
            get: { model.actionError != nil },
            set: { if !$0 { model.actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.actionError ?? "")
        }
    }

    private var backdrop: some View {
        Color.black
            .overlay {
                PosterImage(url: model.details?.posterURL ?? item.posterURL)
                    .blur(radius: 80)
                    .opacity(0.35)
            }
            .overlay(LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom))
            .clipped()
            .ignoresSafeArea()
    }

    private func content(_ details: MediaDetails) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 60) {
                HStack(alignment: .top, spacing: 60) {
                    PosterImage(url: details.posterURL ?? item.posterURL)
                        .frame(width: 380, height: 570)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .shadow(radius: 30)

                    VStack(alignment: .leading, spacing: 22) {
                        Text(details.title)
                            .font(.title2.bold())
                            .lineLimit(2)
                        if !details.originalTitle.isEmpty {
                            Text(details.originalTitle)
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                        metaLine(details)
                        if let ratings = details.info("Рейтинги") {
                            Label(ratings, systemImage: "star.fill")
                                .font(.callout)
                                .foregroundStyle(.yellow)
                        }
                        if let rating = model.siteRating {
                            SiteRatingRow(rating: rating, myRating: model.myRating, isRating: model.isRating)
                        }
                        actions(details)
                            .padding(.top, 10)
                            .focusSection()
                        // Here too: the episodes themselves, with the same words, are far down the page.
                        if let error = model.episodesError, model.seasons.isEmpty {
                            Text(error.localizedDescription)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        extras(details)
                            .focusSection()
                        if model.translator?.isPremium == true, !auth.isPremium {
                            Label("Эта озвучка только для HDrezka Premium. Без подписки покажут короткое превью, выберите озвучку без короны.",
                                  systemImage: "crown.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if !details.description.isEmpty {
                            Text(details.description)
                                .font(.callout)
                                .lineLimit(6)
                        }
                        if details.cast.isEmpty, let cast = details.info("В ролях") {
                            Text("В ролях: \(cast)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.horizontal, 80)
                // Full-width section so "up" from the episode row reaches the buttons beside the poster.
                .focusSection()

                if !details.directors.isEmpty || !details.cast.isEmpty {
                    people(details)
                }

                if !details.rankings.isEmpty || !details.collections.isEmpty {
                    lists(details)
                }

                if details.isSeries {
                    episodes(details)
                }

                if !details.schedule.isEmpty {
                    schedule(details.schedule)
                }

                if let franchise = details.franchise {
                    franchiseRow(franchise)
                }

                if !details.related.isEmpty {
                    MediaRow(title: String(localized: "Смотрите также"), items: details.related)
                }

                if details.commentsCount > 0 || !model.comments.isEmpty, !ParentalControl.shared.isOn {
                    comments(details)
                }
            }
            .padding(.vertical, 50)
        }
    }

    /// True once the main play button exists (for series it waits for the episode list).
    private var isPlayReady: Bool {
        guard let details = model.details, details.upcomingStatus == nil, details.restriction == nil, model.isAllowed else { return false }
        return !details.isSeries || model.resumeEpisode(progress: progress) != nil
    }

    private func metaLine(_ details: MediaDetails) -> some View {
        let parts = [
            details.info("Дата выхода") ?? details.info("Год"),
            details.info("Страна"),
            details.info("Жанр"),
            details.info("Время"),
            details.info("Возраст"),
        ].compactMap { $0 }
        return Text(parts.joined(separator: "  ·  "))
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(2)
    }

    /// Directors, then the cast, each opening their page with all their titles.
    private func people(_ details: MediaDetails) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("Режиссёр и актёры")
                .font(.title3.bold())
                .padding(.horizontal, 80)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 40) {
                    ForEach(details.directors) { PersonCard(person: $0, role: String(localized: "Режиссёр")) }
                    ForEach(details.cast) { PersonCard(person: $0) }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 20)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }

    /// The site's best-of lists with the title's place in them, and the "Из серии" collections.
    private func lists(_ details: MediaDetails) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("Входит в списки")
                .font(.title3.bold())
                .padding(.horizontal, 80)
            ScrollView(.horizontal) {
                HStack(spacing: 24) {
                    ForEach(details.rankings) { ranked in
                        NavigationLink(value: ranked.listing) {
                            HStack(spacing: 12) {
                                Image(systemName: "trophy.fill")
                                    .foregroundStyle(ranked.place.map { $0 <= 10 } == true ? Brand.gold : .secondary)
                                Text(ranked.listing.title)
                                if let place = ranked.place {
                                    Text("\(place) место")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption)
                        }
                    }
                    ForEach(details.collections) { listing in
                        NavigationLink(value: listing) {
                            Label(listing.title, systemImage: "square.stack")
                                .font(.caption)
                        }
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 12)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }

    /// The trailer, a vote on the site and the dubs viewers pick: a row of their own under the main
    /// buttons, which already fill the width beside the poster.
    @ViewBuilder
    private func extras(_ details: MediaDetails) -> some View {
        let canRate = model.isAllowed && (model.siteRating.map { $0.canVote && model.myRating == nil } ?? false)
        let hasTrailer = details.hasTrailer && model.isAllowed
        let hasPopularity = details.translators.count > 1 && details.dubPopularity != nil
        if canRate || hasTrailer || hasPopularity {
            HStack(spacing: 30) {
                if hasTrailer {
                    Button {
                        Task { await model.openTrailer() }
                    } label: {
                        Label("Трейлер", systemImage: "play.rectangle")
                    }
                    .disabled(model.isOpeningTrailer)
                }
                if canRate {
                    Button {
                        isRatingShown = true
                    } label: {
                        Label("Оценить", systemImage: "star")
                    }
                }
                if hasPopularity {
                    Button {
                        isPopularityShown = true
                    } label: {
                        Label("Какую озвучку выбирают", systemImage: "chart.bar.xaxis")
                    }
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder
    private func actions(_ details: MediaDetails) -> some View {
        HStack(spacing: 30) {
            if !model.isAllowed {
                Label("Недоступно в детском режиме", systemImage: "lock.fill")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 30)
                    .padding(.vertical, 16)
                    .background(Brand.panel, in: Capsule())
            } else if details.restriction != nil {
                Label("Недоступно в вашем регионе", systemImage: "globe")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 30)
                    .padding(.vertical, 16)
                    .background(Brand.panel, in: Capsule())
            } else if details.upcomingStatus != nil {
                upcoming
            } else if details.isSeries {
                if let target = model.resumeEpisode(progress: progress) {
                    let season = model.seasons.first { $0.id == target.episode.seasonId }?.title ?? ""
                    Button {
                        model.play(episode: target.episode)
                    } label: {
                        Label(target.entry == nil ? "Смотреть: \(season), \(target.episode.title)" : "Продолжить: \(season), \(target.episode.title)",
                              systemImage: "play.fill")
                    }
                    .focused($isPlayFocused)
                } else if model.isLoadingEpisodes {
                    ProgressView()
                } else if model.episodesError != nil {
                    Button {
                        Task { await model.retryEpisodes() }
                    } label: {
                        Label("Повторить", systemImage: "arrow.clockwise")
                    }
                }
            } else {
                let entry = progress.entry(postId: details.postId, seasonId: nil, episodeId: nil)
                if let entry, entry.canResume {
                    Button {
                        model.play()
                    } label: {
                        Label("Продолжить с \(entry.position.playbackTime)", systemImage: "play.fill")
                    }
                    .focused($isPlayFocused)
                    Button {
                        model.play(fromStart: true)
                    } label: {
                        Label("Сначала", systemImage: "backward.end.fill")
                    }
                } else {
                    Button {
                        model.play()
                    } label: {
                        Label("Смотреть", systemImage: "play.fill")
                    }
                    .focused($isPlayFocused)
                }
            }

            if details.translators.count > 1 {
                Menu {
                    // Grouped by the season on screen once some dubs lack it.
                    if let groups = model.translatorsBySelectedSeason {
                        let number = groups.season.id
                        Section("Есть сезон \(number)") {
                            ForEach(groups.with) { translatorButton($0) }
                        }
                        Section("Нет сезона \(number)") {
                            ForEach(groups.without) { translatorButton($0) }
                        }
                    } else {
                        ForEach(details.translators) { translatorButton($0) }
                    }
                } label: {
                    Label(model.translator?.name ?? String(localized: "Озвучка"), systemImage: model.translator?.isPremium == true ? "crown.fill" : "waveform")
                        .lineLimit(1)
                }
            } else if let translator = model.translator {
                Label(translator.name, systemImage: "waveform")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let folders = model.bookmarkFolders {
                bookmarkMenu(folders)
            }
        }
    }

    /// A dub in the menu: its name, Premium, and its seasons once the dubs are known to differ.
    private func translatorButton(_ translator: Translator) -> some View {
        Button {
            Task { await model.select(translator) }
        } label: {
            let title = [translator.name, translator.isPremium ? "Premium" : nil, model.seasonsHint(for: translator)]
                .compactMap { $0 }
                .joined(separator: " · ")
            if translator == model.translator {
                Label(title, systemImage: "checkmark")
            } else if translator.isPremium {
                Label(title, systemImage: "crown.fill")
            } else {
                Text(title)
            }
        }
    }

    /// Shown instead of "Смотреть" for a title the site has not got yet.
    private var upcoming: some View {
        Label("В ожидании", systemImage: "clock.fill")
            .font(.headline)
            .padding(.horizontal, 30)
            .padding(.vertical, 16)
            .background(.white.opacity(0.1), in: Capsule())
    }

    /// Folders with a checkmark where the title is; picking one adds or removes it there.
    private func bookmarkMenu(_ folders: [BookmarkFolder]) -> some View {
        Menu {
            ForEach(folders) { folder in
                Button {
                    Task { await model.toggleBookmark(in: folder) }
                } label: {
                    if model.bookmarkedIn.contains(folder.id) {
                        Label(folder.name, systemImage: "checkmark")
                    } else {
                        Text(folder.name)
                    }
                }
            }
            Button {
                newFolderName = ""
                isCreatingFolder = true
            } label: {
                Label("Новая папка…", systemImage: "folder.badge.plus")
            }
        } label: {
            Label(model.bookmarkedIn.isEmpty ? "В закладки" : "В закладках",
                  systemImage: model.bookmarkedIn.isEmpty ? "bookmark" : "bookmark.fill")
                .lineLimit(1)
        }
    }

    // MARK: Schedule & franchise

    /// The site's air-date table: a button per season, then that season's episodes as focusable rows.
    private func schedule(_ seasons: [ScheduleSeason]) -> some View {
        let season = seasons.first { $0.id == scheduleSeasonId } ?? seasons[0]
        return VStack(alignment: .leading, spacing: 24) {
            Text("График выхода серий")
                .font(.title3.bold())
                .padding(.horizontal, 80)
            if seasons.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 20) {
                        ForEach(seasons) { item in
                            let key = "schedule:\(item.id)"
                            let state = model.seasonWatchedState(for: item.episodes, onlyReleased: true)
                            seasonWatchedMenu(
                                canMarkAll: state.canMarkAll,
                                canUnmarkAll: state.canUnmarkAll,
                                onMarkAll: { Task { await model.setSeasonWatched(item.episodes, watched: true, seasonKey: key, onlyReleased: true) } },
                                onUnmarkAll: { Task { await model.setSeasonWatched(item.episodes, watched: false, seasonKey: key, onlyReleased: true) } }
                            ) {
                                Button {
                                    scheduleSeasonId = item.id
                                } label: {
                                    HStack(spacing: 10) {
                                        if model.updatingWatchedSeasons.contains(key) {
                                            ProgressView()
                                        } else if item.id == season.id {
                                            Image(systemName: "checkmark")
                                        }
                                        Text(item.title)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 80)
                    .padding(.vertical, 16)
                }
                .scrollClipDisabled()
                .focusSection()
            }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(season.episodes) { episode in
                    ScheduleRow(episode: episode, isWatched: model.watchedEpisodes.contains(episode.id)) {
                        Task { await model.toggleWatched(episode) }
                    }
                }
            }
            .padding(.horizontal, 80)
            .focusSection()
        }
    }

    private func franchiseRow(_ franchise: Franchise) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(franchise.title)
                .font(.title3.bold())
                .padding(.horizontal, 80)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 36) {
                    ForEach(franchise.parts) { part in
                        FranchiseCard(part: part)
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 20)
            }
            .scrollClipDisabled()
            .focusSection()
        }
    }

    // MARK: Comments

    private func comments(_ details: MediaDetails) -> some View {
        VStack(alignment: .leading, spacing: 30) {
            Text("Отзывы (\(max(details.commentsCount, model.comments.count)))")
                .font(.title3.bold())

            // Not lazy: below the fold a lazy stack has no cards yet, so focus could not move down into it.
            VStack(alignment: .leading, spacing: 28) {
                ForEach(model.comments) { comment in
                    CommentCard(comment: comment, isRevealed: revealedSpoilers.contains(comment.id), isLiking: model.likingComments.contains(comment.id),
                                like: { Task { await model.toggleLike(comment) } }) {
                        guard comment.hasSpoiler else { return }
                        if revealedSpoilers.contains(comment.id) {
                            revealedSpoilers.remove(comment.id)
                        } else {
                            revealedSpoilers.insert(comment.id)
                        }
                    }
                }
            }

            if let error = model.commentsError {
                Text(error.localizedDescription)
                    .foregroundStyle(.secondary)
            }
            if model.commentsError != nil || model.hasMoreComments {
                // Stays on screen while loading so focus does not jump away from it.
                Button {
                    Task { await model.loadMoreComments() }
                } label: {
                    HStack(spacing: 16) {
                        if model.isLoadingComments { ProgressView() }
                        Text(model.commentsError != nil ? "Повторить" : "Показать ещё отзывы")
                    }
                }
            } else if model.isLoadingComments {
                ProgressView()
            }
        }
        .padding(.horizontal, 80)
        .focusSection()
    }

    // MARK: Episodes

    private func episodes(_ details: MediaDetails) -> some View {
        VStack(alignment: .leading, spacing: 30) {
            if model.seasons.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 20) {
                        ForEach(model.seasons) { season in
                            let scheduled = model.scheduleEpisodes(for: season)
                            let state = model.seasonWatchedState(for: scheduled)
                            seasonWatchedMenu(
                                canMarkAll: state.canMarkAll,
                                canUnmarkAll: state.canUnmarkAll,
                                onMarkAll: { Task { await model.setSeasonWatched(scheduled, watched: true, seasonKey: season.id) } },
                                onUnmarkAll: { Task { await model.setSeasonWatched(scheduled, watched: false, seasonKey: season.id) } }
                            ) {
                                Button {
                                    model.selectedSeasonId = season.id
                                } label: {
                                    HStack(spacing: 10) {
                                        if model.updatingWatchedSeasons.contains(season.id) {
                                            ProgressView()
                                        } else if season.id == model.selectedSeason?.id {
                                            Image(systemName: "checkmark")
                                        }
                                        Text(season.title)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 80)
                    .padding(.vertical, 16)
                }
                .scrollClipDisabled()
                .focusSection()
            } else if let season = model.selectedSeason {
                let scheduled = model.scheduleEpisodes(for: season)
                let state = model.seasonWatchedState(for: scheduled)
                if state.canMarkAll || state.canUnmarkAll {
                    HStack {
                        seasonWatchedMenu(
                            canMarkAll: state.canMarkAll,
                            canUnmarkAll: state.canUnmarkAll,
                            onMarkAll: { Task { await model.setSeasonWatched(scheduled, watched: true, seasonKey: season.id) } },
                            onUnmarkAll: { Task { await model.setSeasonWatched(scheduled, watched: false, seasonKey: season.id) } }
                        ) {
                            Button {} label: {
                                HStack(spacing: 10) {
                                    if model.updatingWatchedSeasons.contains(season.id) {
                                        ProgressView()
                                    }
                                    Text(season.title)
                                }
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 80)
                    .padding(.vertical, 8)
                    .focusSection()
                } else {
                    Text(season.title)
                        .font(.title3.bold())
                        .padding(.horizontal, 80)
                }
            }

            if model.isLoadingEpisodes {
                ProgressView().padding(.horizontal, 80)
            } else if let error = model.episodesError {
                VStack(alignment: .leading, spacing: 24) {
                    Text(error.localizedDescription)
                        .foregroundStyle(.secondary)
                    Button("Повторить") { Task { await model.retryEpisodes() } }
                }
                .padding(.horizontal, 80)
                .focusSection()
            } else if let season = model.selectedSeason {
                let seasonScheduled = model.scheduleEpisodes(for: season)
                let seasonState = model.seasonWatchedState(for: seasonScheduled)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 36) {
                        ForEach(season.episodes) { episode in
                            let scheduled = model.scheduleEpisode(for: episode)
                            EpisodeCard(
                                episode: episode,
                                entry: progress.entry(postId: details.postId, seasonId: episode.seasonId, episodeId: episode.id),
                                isWatched: scheduled.map { model.watchedEpisodes.contains($0.id) } ?? false,
                                onToggleWatched: scheduled.map { scheduled in { Task { await model.toggleWatched(scheduled) } } },
                                onMarkSeasonWatched: seasonState.canMarkAll ? { Task { await model.setSeasonWatched(seasonScheduled, watched: true, seasonKey: season.id) } } : nil,
                                onUnmarkSeasonWatched: seasonState.canUnmarkAll ? { Task { await model.setSeasonWatched(seasonScheduled, watched: false, seasonKey: season.id) } } : nil
                            ) {
                                model.play(episode: episode)
                            }
                        }
                    }
                    .padding(.horizontal, 80)
                    .padding(.vertical, 20)
                }
                .scrollClipDisabled()
                .focusSection()
            }
        }
    }

    @ViewBuilder
    private func seasonWatchedMenu<Content: View>(
        canMarkAll: Bool,
        canUnmarkAll: Bool,
        onMarkAll: @escaping () -> Void,
        onUnmarkAll: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if canMarkAll || canUnmarkAll {
            content().contextMenu {
                if canMarkAll {
                    Button(action: onMarkAll) {
                        Label("Отметить сезон просмотренным", systemImage: "eye")
                    }
                }
                if canUnmarkAll {
                    Button(action: onUnmarkAll) {
                        Label("Снять отметку с сезона", systemImage: "eye.slash")
                    }
                }
            }
        } else {
            content()
        }
    }
}

/// One line of the air-date table; pressing it flips the episode's "просмотрено" mark on the site.
private struct ScheduleRow: View {
    let episode: ScheduleEpisode
    let isWatched: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 30) {
                Text(episode.label)
                    .font(.headline)
                    .frame(width: 170, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    Text(episode.title.isEmpty ? String(localized: "Без названия") : episode.title)
                        .lineLimit(1)
                    if let original = episode.originalTitle {
                        Text(original)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Text(episode.date)
                    .foregroundStyle(.secondary)
                Label(episode.isReleased ? "Вышла" : "Ожидается",
                      systemImage: episode.isReleased ? "checkmark.circle.fill" : "clock")
                    .font(.caption)
                    .foregroundStyle(episode.isReleased ? .green : .orange)
                    .frame(width: 190, alignment: .leading)
                Label(isWatched ? "Просмотрено" : "Не просмотрено", systemImage: isWatched ? "eye.fill" : "eye.slash")
                    .font(.caption)
                    .foregroundStyle(isWatched ? Color.accentColor : .secondary)
                    .frame(width: 270, alignment: .leading)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 16)
            .frame(maxWidth: 1600, alignment: .leading)
            .background(Color.white.opacity(0.06))
        }
        .buttonStyle(.card)
    }
}

/// A part of the franchise; the one being viewed is marked and not a link.
private struct FranchiseCard: View {
    let part: FranchisePart

    var body: some View {
        if let path = part.path {
            NavigationLink(value: MediaItem(path: path, title: part.title, subtitle: part.year, posterURL: nil, kind: .unknown, badge: nil)) {
                content
            }
            .buttonStyle(.card)
        } else {
            content
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 3))
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Часть \(part.number)")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                if part.isCurrent {
                    Text("Сейчас")
                        .font(.caption.bold())
                        .foregroundStyle(Color.accentColor)
                } else if let rating = part.rating {
                    Label(rating, systemImage: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
            }
            Text(part.title)
                .font(.headline)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            Spacer(minLength: 0)
            Text(part.year)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(width: 360, height: 190, alignment: .topLeading)
        .background(Color.white.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// A comment as a focusable card, so the list scrolls with the remote; pressing it shows a hidden spoiler.
private struct CommentCard: View {
    let comment: Comment
    let isRevealed: Bool
    let isLiking: Bool
    /// The site's "Поддерживаю!", from the menu a long press opens; again takes the like back.
    let like: () -> Void
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 18) {
                    Text(comment.author)
                        .font(.headline)
                        .lineLimit(1)
                    Text(comment.date)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if isLiking {
                        ProgressView()
                    } else if comment.likes > 0 || comment.isLiked {
                        Label("\(comment.likes)", systemImage: comment.isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                            .font(.caption)
                            .foregroundStyle(comment.isLiked ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    }
                }
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if comment.hasSpoiler {
                    Text(isRevealed ? "Нажмите, чтобы скрыть спойлер" : "Спойлер скрыт. Нажмите, чтобы показать.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.06))
        }
        .buttonStyle(.card)
        .contextMenu {
            if comment.canLike {
                Button(action: like) {
                    Label(comment.isLiked ? "Убрать лайк" : "Поддерживаю!", systemImage: comment.isLiked ? "hand.thumbsup.slash" : "hand.thumbsup")
                }
            }
        }
        // Long lines are hard to read across a TV; replies step in under their parent.
        .frame(maxWidth: 1400, alignment: .leading)
        .padding(.leading, CGFloat(min(comment.depth, 4)) * 60)
    }

    private var text: AttributedString {
        var result = AttributedString()
        for part in comment.parts {
            var piece = AttributedString(part.isSpoiler && !isRevealed ? String(localized: "[спойлер]") : part.text)
            if part.isSpoiler { piece.foregroundColor = .orange }
            result += piece
        }
        return result
    }
}

private struct EpisodeCard: View {
    let episode: Episode
    let entry: WatchProgressStore.Entry?
    /// Marked "просмотрено" on the site.
    var isWatched = false
    /// Set when the episode is in the site's schedule, so its mark can be changed with a long press.
    var onToggleWatched: (() -> Void)? = nil
    var onMarkSeasonWatched: (() -> Void)? = nil
    var onUnmarkSeasonWatched: (() -> Void)? = nil
    let action: () -> Void

    var body: some View {
        if onToggleWatched != nil || onMarkSeasonWatched != nil || onUnmarkSeasonWatched != nil {
            card.contextMenu {
                if let onToggleWatched {
                    Button(action: onToggleWatched) {
                        Label(isWatched ? "Снять отметку «просмотрено»" : "Отметить просмотренной",
                              systemImage: isWatched ? "eye.slash" : "eye")
                    }
                }
                if let onMarkSeasonWatched {
                    Button(action: onMarkSeasonWatched) {
                        Label("Отметить сезон просмотренным", systemImage: "checkmark.circle")
                    }
                }
                if let onUnmarkSeasonWatched {
                    Button(action: onUnmarkSeasonWatched) {
                        Label("Снять отметку с сезона", systemImage: "xmark.circle")
                    }
                }
            }
        } else {
            card
        }
    }

    private var card: some View {
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [Color(white: 0.24), Color(white: 0.14)], startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(episode.title)
                            .font(.headline)
                            .lineLimit(2)
                        Spacer()
                        if entry?.isFinished == true || isWatched {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                    if let entry, !entry.isFinished, !isWatched {
                        ProgressView(value: entry.fraction)
                            .tint(.accentColor)
                    }
                }
                .padding(20)
            }
            .frame(width: 320, height: 180)
        }
        .buttonStyle(.card)
    }
}

import SwiftUI

@main
struct HDrezkaTVApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        URLCache.shared = URLCache(memoryCapacity: 80 * 1024 * 1024, diskCapacity: 400 * 1024 * 1024)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(AuthSession.shared)
                .environment(WatchProgressStore.shared)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                PlayerPresenter.currentPlayer?.checkRelayAfterWake()
            } else {
                CookieVault.save()
                PlayerPresenter.currentPlayer?.captureProgress()
                WatchProgressStore.shared.persist()
                WatchStats.shared.persist()
            }
        }
    }
}

struct RootView: View {
    @Environment(AuthSession.self) private var auth

    var body: some View {
        if auth.isLoggedIn {
            MainTabView()
                .task { AchievementTracker.shared.start() }
        } else {
            LoginView()
        }
    }
}

struct MainTabView: View {
    @AppStorage("onboardingSeen") private var onboardingSeen = false
    @State private var showsTour = false
    @State private var sections = SectionStates()
    @State private var selectedTab = "home"
    @State private var homePath = NavigationPath()
    @State private var release: UpdateCheck.Release?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Главная", systemImage: "house", value: "home") {
                NavigationStack(path: $homePath) { HomeView(model: sections.home).mediaDestinations() }
            }
            Tab("Новые серии", systemImage: "sparkles.tv", value: "updates") {
                NavigationStack { UpdatesView(model: sections.updates).mediaDestinations() }
            }
            Tab("Поиск", systemImage: "magnifyingglass", value: "search", role: .search) {
                NavigationStack { SearchView(model: sections.search).mediaDestinations() }
                    // The search field starts in the corner, under the name of the section.
                    .padding(.top, 60)
            }
            Tab("Что посмотреть?", systemImage: "dice", value: "roulette") {
                NavigationStack { RouletteView(model: sections.roulette).mediaDestinations() }
            }
            ForEach(CatalogSection.allCases) { section in
                Tab(section.title, systemImage: section.systemImage, value: section.rawValue) {
                    NavigationStack { CatalogView(model: sections.catalog(section)).mediaDestinations() }
                }
            }
            Tab("Подборки", systemImage: "square.stack", value: "collections") {
                NavigationStack { CollectionsView(loader: sections.collections).mediaDestinations() }
            }
            Tab("Закладки", systemImage: "bookmark", value: "bookmarks") {
                NavigationStack { BookmarksView(model: sections.bookmarks).mediaDestinations() }
            }
            Tab("Итоги", systemImage: "chart.bar.fill", value: "stats") {
                NavigationStack { StatsView(period: sections.stats).mediaDestinations() }
            }
            Tab("Настройки", systemImage: "gearshape", value: "settings") {
                NavigationStack { SettingsView() }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        // The tour, once after signing in; Settings opens it again.
        .fullScreenCover(isPresented: $showsTour) { OnboardingView() }
        .onAppear { if !onboardingSeen { showsTour = true } }
        .sheet(item: $release) { UpdateView(release: $0) }
        .task(id: scenePhase) { await announceUpdate() }
        .onReceive(NotificationCenter.default.publisher(for: .mirrorChanged)) { _ in
            sections = SectionStates()
            homePath = NavigationPath()
        }
        .onOpenURL { url in
            guard let item = TopShelfBridge.mediaItem(from: url) else { return }
            selectedTab = "home"
            homePath = NavigationPath()
            homePath.append(item)
        }
    }

    /// Tells of a new version once, when REZKA is opened or comes back; never over the player or
    /// anything else that is open.
    private func announceUpdate() async {
        guard scenePhase == .active, onboardingSeen else { return }
        // Home's own requests go first.
        try? await Task.sleep(for: .seconds(4))
        guard !Task.isCancelled, let found = await UpdateCheck.shared.newRelease(),
              !Task.isCancelled, !PlayerPresenter.isCovered else { return }
        UpdateCheck.shared.noteAnnounced(found)
        release = found
    }
}

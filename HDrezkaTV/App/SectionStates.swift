import SwiftUI

/// What the sections of the menu have loaded and chosen. tvOS builds a section anew every time the menu
/// opens it, so all that a section should come back with is kept here, above the menu.
/// Adapted from mrgsdev/HDRezka_Apple_TV (7eb21f3, ca29fd1, MIT).
@MainActor
final class SectionStates {
    let home = HomeModel()
    let updates = UpdatesModel()
    let search = SearchModel()
    let roulette = RouletteModel()
    let collections = PagedLoader<MediaCollection>()
    let bookmarks = BookmarksModel()
    let stats = StatsPeriod()

    private var catalogs: [CatalogSection: CatalogModel] = [:]

    func catalog(_ section: CatalogSection) -> CatalogModel {
        if let model = catalogs[section] { return model }
        let model = CatalogModel(section: section)
        catalogs[section] = model
        return model
    }

    /// Whether something loaded then has had time to change on the site.
    nonisolated static func isOld(_ date: Date?) -> Bool {
        date.map { Date().timeIntervalSince($0) > 30 * 60 } ?? false
    }
}

/// The page of a section, opened at the card that had the focus when the section was left, with the focus
/// on it again.
struct SectionScrollView<Content: View>: View {
    /// The card's id, kept with the section.
    @Binding var place: String?
    /// Takes the focus of the cards, for each to say which one it is.
    @ViewBuilder let content: (FocusState<String?>.Binding) -> Content

    @State private var isPlaced = false
    @FocusState private var focused: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { content($focused) }
                .task {
                    guard !isPlaced else { return }
                    isPlaced = true
                    guard let place else { return }
                    proxy.scrollTo(place, anchor: .center)
                    // The card is there to take the focus only once the list has been laid out around it.
                    try? await Task.sleep(for: .milliseconds(50))
                    focused = place
                }
        }
        .onChange(of: focused) { if let focused { place = focused } }
    }
}

extension View {
    /// When a page over the section closes. The section itself is never told: it stays in place under the
    /// page, so neither `onAppear` nor `task` runs again.
    func onPageClosed(perform action: @escaping @MainActor () async -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: .pageClosed)) { _ in
            Task { await action() }
        }
    }
}

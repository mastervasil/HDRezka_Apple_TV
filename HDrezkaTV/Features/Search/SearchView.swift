import SwiftUI

@MainActor
@Observable
final class SearchModel {
    var query = ""
    let loader = PagedLoader<MediaItem>()
}

struct SearchView: View {
    @Bindable var model: SearchModel

    var body: some View {
        @Bindable var loader = model.loader
        SectionScrollView(place: $loader.place) { focus in
            VStack(alignment: .leading, spacing: 40) {
                MediaGrid(items: loader.items, focus: focus) { await loader.loadMore() }
                if loader.key != nil {
                    PagedFooter(loader: loader, emptyText: String(localized: "По запросу «\(loader.key ?? "")» ничего не найдено"))
                }
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 40)
        }
        // The section starts lower than others (see MainTabView): titles scroll up past its edge.
        .scrollClipDisabled()
        .searchable(text: $model.query, prompt: "Фильмы, сериалы, мультфильмы")
        .task(id: model.query) {
            let text = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else {
                loader.clear()
                return
            }
            guard loader.needs(text) else { return }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            loader.reset(key: text) { page in
                try await RezkaClient.shared.search(text, page: page)
            }
            await loader.loadMore()
        }
    }
}

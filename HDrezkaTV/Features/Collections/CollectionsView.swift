import SwiftUI

/// The site's collections ("Фильмы Netflix", "Сериалы 2024 года"…), with announcements first.
struct CollectionsView: View {
    @Bindable var loader: PagedLoader<MediaCollection>
    /// The section has just been opened from the menu: the time to bring an old list up to date.
    @State private var isOpening = true

    private let columns = Array(repeating: GridItem(.fixed(380), spacing: 48, alignment: .top), count: 4)

    var body: some View {
        SectionScrollView(place: $loader.place) { focus in
            VStack(alignment: .leading, spacing: 40) {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 60) {
                    CollectionCard(listing: .announcements, coverURL: nil, count: nil, icon: "megaphone")
                    ForEach(loader.items) { collection in
                        CollectionCard(listing: collection.listing, coverURL: collection.coverURL, count: collection.count, focus: focus)
                            .onAppear {
                                if collection.id == loader.items.last?.id {
                                    Task { await loader.loadMore() }
                                }
                            }
                    }
                }

                PagedFooter(loader: loader)
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 40)
        }
        .task {
            let isOpening = isOpening
            self.isOpening = false
            guard loader.needs("collections") || (isOpening && loader.isOld) else { return }
            loader.reset(key: "collections") { try await RezkaClient.shared.collections(page: $0) }
            await loader.loadMore()
        }
    }
}

private struct CollectionCard: View {
    let listing: Listing
    let coverURL: URL?
    let count: Int?
    /// Drawn instead of a cover, for entries the site shows without one.
    var icon: String? = nil
    var focus: FocusState<String?>.Binding?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            NavigationLink(value: listing) {
                Group {
                    if let icon {
                        ZStack {
                            LinearGradient(colors: [Color(white: 0.24), Color(white: 0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: icon).font(.system(size: 70)).foregroundStyle(.secondary)
                        }
                    } else {
                        PosterImage(url: coverURL)
                    }
                }
                .frame(width: 380, height: 220)
                .overlay(alignment: .bottomTrailing) {
                    if let count {
                        Text("\(count)")
                            .font(.system(size: 20, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.75), in: Capsule())
                            .padding(10)
                    }
                }
            }
            .buttonStyle(.card)
            .place(listing.id, in: focus)

            Text(listing.title)
                .font(.system(size: 24, weight: .medium))
                .lineLimit(2)
                .frame(width: 380, alignment: .leading)
        }
    }
}

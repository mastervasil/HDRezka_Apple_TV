import SwiftUI

@MainActor
@Observable
final class BookmarksModel {
    private(set) var folders: [BookmarkFolder] = []
    var selectedFolderId: String?
    private(set) var isLoadingFolders = false
    private(set) var foldersError: Error?
    var actionError: String?
    /// Set when bookmarks changed on a title page; the list reloads once the page closes.
    var isStale = false
    let loader = PagedLoader<MediaItem>()

    var selectedFolder: BookmarkFolder? {
        folders.first { $0.id == selectedFolderId }
    }

    func loadFolders() async {
        isLoadingFolders = true
        foldersError = nil
        do {
            folders = try await RezkaClient.shared.bookmarkFolders()
            // Apart from the screen: counting may open the folders one by one.
            Task { [folders] in await AchievementTracker.shared.noteBookmarks(in: folders) }
            if selectedFolder == nil { selectedFolderId = folders.first?.id }
        } catch where !error.isCancellation {
            foldersError = error
            AuthSession.shared.handle(error)
        } catch {}
        isLoadingFolders = false
    }

    func showSelectedFolder() async {
        guard let folder = selectedFolderId else {
            loader.clear()
            return
        }
        guard loader.key != folder else { return }
        loader.reset(key: folder) { page in
            try await RezkaClient.shared.bookmarks(folder: folder, page: page)
        }
        await loader.loadMore()
    }

    func reload() async {
        isStale = false
        await loadFolders()
        // Another folder on screen by now loads on its own.
        guard loader.key == selectedFolderId else { return }
        // The old list stays if the site did not answer: ask again next time.
        if await !loader.reload() { isStale = true }
    }

    // MARK: Folders

    func createFolder(named name: String) async {
        guard let name = name.nonEmpty else { return }
        do {
            let folder = try await RezkaClient.shared.createBookmarkFolder(name: name)
            // Reload so the folder lands where the site sorts it.
            await loadFolders()
            if !folders.contains(where: { $0.id == folder.id }) { folders.insert(folder, at: 0) }
            selectedFolderId = folder.id
        } catch {
            report(error)
        }
    }

    func renameSelectedFolder(to name: String) async {
        guard let folder = selectedFolder, let name = name.nonEmpty, name != folder.name else { return }
        do {
            try await RezkaClient.shared.renameBookmarkFolder(id: folder.id, name: name)
            update(folder.id) { BookmarkFolder(id: $0.id, name: name, count: $0.count) }
        } catch {
            report(error)
        }
    }

    func deleteSelectedFolder() async {
        guard let folder = selectedFolder else { return }
        do {
            try await RezkaClient.shared.deleteBookmarkFolder(id: folder.id)
            folders.removeAll { $0.id == folder.id }
            selectedFolderId = folders.first?.id
        } catch {
            report(error)
        }
    }

    // MARK: Titles

    func remove(_ item: MediaItem) async {
        guard let folder = selectedFolder, let postId = RezkaParser.idFromPath(item.path) else { return }
        do {
            try await RezkaClient.shared.removeBookmark(postId: postId, folder: folder.id)
            loader.remove(id: item.id)
            update(folder.id) { BookmarkFolder(id: $0.id, name: $0.name, count: $0.count.map { max($0 - 1, 0) }) }
        } catch {
            report(error)
        }
    }

    func move(_ item: MediaItem, to target: BookmarkFolder) async {
        guard let folder = selectedFolder, let postId = RezkaParser.idFromPath(item.path) else { return }
        do {
            try await RezkaClient.shared.moveBookmark(postId: postId, from: folder.id, to: target.id)
            loader.remove(id: item.id)
            // Counts change on both sides; a title already in the target is not duplicated, so ask the site.
            folders = (try? await RezkaClient.shared.bookmarkFolders()) ?? folders
        } catch {
            report(error)
        }
    }

    private func update(_ id: String, _ change: (BookmarkFolder) -> BookmarkFolder) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index] = change(folders[index])
    }

    private func report(_ error: Error) {
        guard !error.isCancellation else { return }
        actionError = error.localizedDescription
        AuthSession.shared.handle(error)
    }
}

struct BookmarksView: View {
    private enum Editor {
        case create, rename
    }

    @Bindable var model: BookmarksModel
    /// The section has just been opened from the menu: the time to bring an old list up to date.
    @State private var isOpening = true
    @State private var editor: Editor?
    @State private var folderName = ""
    @State private var confirmDelete = false
    @FocusState private var focused: String?

    var body: some View {
        @Bindable var loader = model.loader
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 50) {
                    if !model.folders.isEmpty {
                        folderBar
                    }

                    MediaGrid(items: loader.items, focus: $focused, onReachEnd: { await loader.loadMore() }, actions: actions(for:))
                    if model.selectedFolderId != nil {
                        PagedFooter(loader: loader, emptyText: String(localized: "В этой папке пока пусто. Добавляйте сюда фильмы и сериалы кнопкой «В закладки» в их карточке."))
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 40)
            }
            .task {
                if let place = loader.place {
                    proxy.scrollTo(place, anchor: .center)
                    try? await Task.sleep(for: .milliseconds(50))
                    focused = place
                }
            }
        }
        .overlay {
            if model.folders.isEmpty {
                if model.isLoadingFolders {
                    ProgressView()
                } else if let error = model.foldersError {
                    ErrorStateView(error: error) { await model.loadFolders() }
                } else {
                    VStack(spacing: 10) {
                        EmptyStateView(text: String(localized: "Закладок пока нет. Создайте папку и добавляйте в неё фильмы и сериалы кнопкой «В закладки» в их карточке."),
                                       icon: "bookmark")
                        Button("Создать папку") { startEditing(.create) }
                    }
                }
            }
        }
        .task {
            if model.folders.isEmpty { await model.loadFolders() }
        }
        .task(id: model.selectedFolderId) {
            await model.showSelectedFolder()
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookmarksChanged)) { _ in
            model.isStale = true
        }
        .onAppear {
            let isOpening = isOpening
            self.isOpening = false
            guard model.isStale || (isOpening && model.loader.isOld) else { return }
            Task { await model.reload() }
        }
        .onChange(of: focused) { if let focused { model.loader.place = focused } }
        .refocuses($focused, from: model.loader.place, after: { if model.isStale { await model.reload() } }, to: card(after:))
        .alert(editor == .rename ? "Переименовать папку" : "Новая папка", isPresented: Binding(
            get: { editor != nil },
            set: { if !$0 { editor = nil } }
        )) {
            TextField("Название", text: $folderName)
            Button(editor == .rename ? "Сохранить" : "Создать") {
                // The alert resets `editor` as it closes, so read it now.
                let mode = editor, name = folderName
                Task {
                    if mode == .rename {
                        await model.renameSelectedFolder(to: name)
                    } else {
                        await model.createFolder(named: name)
                    }
                }
            }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog(
            "Удалить папку «\(model.selectedFolder?.name ?? "")»?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) { Task { await model.deleteSelectedFolder() } }
        } message: {
            if let count = model.selectedFolder?.count, count > 0 {
                Text("Закладки в ней (\(count)) тоже удалятся.")
            }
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

    private var folderBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 24) {
                ForEach(model.folders) { folder in
                    Button {
                        model.selectedFolderId = folder.id
                    } label: {
                        HStack(spacing: 12) {
                            if folder.id == model.selectedFolderId {
                                Image(systemName: "checkmark")
                            }
                            Text(folder.name)
                            if let count = folder.count {
                                Text("\(count)").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .place(folder.id, in: $focused)
                }

                if let folder = model.selectedFolder {
                    Menu {
                        Button {
                            startEditing(.rename, name: folder.name)
                        } label: {
                            Label("Переименовать", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("Удалить папку", systemImage: "trash")
                        }
                    } label: {
                        Label("Изменить", systemImage: "ellipsis.circle")
                    }
                }

                Button {
                    startEditing(.create)
                } label: {
                    Label("Новая папка", systemImage: "plus")
                }
            }
            .padding(.vertical, 20)
        }
        .scrollClipDisabled()
        .focusSection()
    }

    /// The first title of the folder once this one is gone from it, or the folder itself when it is empty.
    private func card(after place: String) -> String? {
        let titles = model.loader.items.filter(ParentalControl.shared.allows).map(\.id)
        guard !titles.contains(place), !model.folders.contains(where: { $0.id == place }) else { return nil }
        return titles.first ?? model.selectedFolderId
    }

    /// Long-press menu on a poster: remove it from the folder or move it to another one.
    private func actions(for item: MediaItem) -> [CardAction] {
        guard let folder = model.selectedFolder else { return [] }
        let remove = CardAction(title: String(localized: "Убрать из «\(folder.name)»"), systemImage: "trash", isDestructive: true) {
            Task { await model.remove(item) }
        }
        let moves = model.folders.filter { $0.id != folder.id }.map { target in
            CardAction(title: String(localized: "Перенести в «\(target.name)»"), systemImage: "folder") {
                Task { await model.move(item, to: target) }
            }
        }
        return [remove] + moves
    }

    private func startEditing(_ mode: Editor, name: String = "") {
        folderName = name
        editor = mode
    }
}

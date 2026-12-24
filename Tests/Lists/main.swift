import Foundation

// The loader only reports errors to the session; the real one needs the network and the keychain.
@MainActor
final class AuthSession {
    static let shared = AuthSession()
    private(set) var errors = 0
    func handle(_ error: Error) { errors += 1 }
}

struct Card: Identifiable, Sendable { let id: String }

/// A site whose pages a test can change, and which counts the requests.
@MainActor
final class Site {
    var pages: [[String]]
    var fails = false
    var delay = Duration.zero
    private(set) var asked: [Int] = []

    init(_ pages: [[String]]) { self.pages = pages }

    func page(_ number: Int) async throws -> Page<Card> {
        asked.append(number)
        if delay > .zero { try await Task.sleep(for: delay) }
        if fails { throw URLError(.timedOut) }
        return Page(items: pages[number - 1].map(Card.init), hasMore: number < pages.count)
    }
}

@MainActor
func ids(_ loader: PagedLoader<Card>) -> [String] { loader.items.map(\.id) }

// Repeats, across pages and inside one, are dropped; a page of repeats alone does not end the list.
do {
    let site = Site([["a", "b", "b"], ["b", "a"], ["c"]])
    let loader = PagedLoader<Card>()
    loader.reset(key: "k", fetch: site.page)
    await loader.loadMore()
    precondition(ids(loader) == ["a", "b"] && loader.hasMore)
    await loader.loadMore()
    precondition(ids(loader) == ["a", "b", "c"] && !loader.hasMore && site.asked == [1, 2, 3])
}

// A site that repeats itself forever is not asked forever.
do {
    let site = Site(Array(repeating: ["a"], count: 50))
    let loader = PagedLoader<Card>()
    loader.reset(key: "k", fetch: site.page)
    await loader.loadMore()
    await loader.loadMore()
    precondition(ids(loader) == ["a"] && !loader.hasMore && !loader.isLoading && site.asked.count == 6)
}

// A view that goes away while its list loads does not leave it blank for the next one.
do {
    let site = Site([["a"]])
    site.delay = .milliseconds(80)
    let loader = PagedLoader<Card>()
    loader.reset(key: "k", fetch: site.page)
    let view = Task { await loader.loadMore() }
    try await Task.sleep(for: .milliseconds(20))
    view.cancel()
    precondition(!loader.needs("k") && loader.needs("other"))
    await loader.loadMore()
    precondition(ids(loader) == ["a"] && site.asked == [1])
}

// A late answer for the list before does not reach the new one.
do {
    let slow = Site([["old"]]), quick = Site([["new"]])
    slow.delay = .milliseconds(80)
    let loader = PagedLoader<Card>()
    loader.reset(key: "old", fetch: slow.page)
    let before = Task { await loader.loadMore() }
    try await Task.sleep(for: .milliseconds(20))
    loader.reset(key: "new", fetch: quick.page)
    await loader.loadMore()
    await before.value
    try await Task.sleep(for: .milliseconds(100))
    precondition(ids(loader) == ["new"] && loader.error == nil && !loader.isLoading)
}

// Bookmarks reload: every page seen so far, swapped at once; the old list stays when the site fails.
do {
    let site = Site([["a", "b"], ["c"], ["d"]])
    let loader = PagedLoader<Card>()
    loader.reset(key: "folder", fetch: site.page)
    await loader.loadMore()
    await loader.loadMore()
    site.pages = [["b", "c"], ["d"]]
    let reloaded = await loader.reload()
    precondition(reloaded && ids(loader) == ["b", "c", "d"] && !loader.hasMore && loader.key == "folder")
    site.fails = true
    let failed = await !loader.reload()
    precondition(failed && ids(loader) == ["b", "c", "d"] && loader.error == nil && AuthSession.shared.errors == 1)
    site.fails = false
    site.pages = [[]]
    let emptied = await loader.reload()
    precondition(emptied && loader.items.isEmpty && !loader.hasMore)
}

// An error is shown, and «Повторить» asks for the same page.
do {
    let site = Site([["a"]])
    site.fails = true
    let loader = PagedLoader<Card>()
    loader.reset(key: "k", fetch: site.page)
    await loader.loadMore()
    precondition(loader.error != nil && loader.items.isEmpty && !loader.isLoading && !loader.needs("k"))
    site.fails = false
    await loader.loadMore()
    precondition(loader.error == nil && ids(loader) == ["a"] && site.asked == [1, 1])
}
print("Lists: repeats, cancelled views, late answers, reload and retry OK")

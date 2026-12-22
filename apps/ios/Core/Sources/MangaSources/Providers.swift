import Foundation
import KitHTML
import KitNet

// MARK: - What the sites give (the saved chapter files keep the web version's format)

public struct ChapterImage: Codable, Sendable, Equatable {
    public var url: String
    public var width: Double?
    public var height: Double?
    public var dimensionsMeasured: Bool? = nil

    public init(url: String, width: Double? = nil, height: Double? = nil, dimensionsMeasured: Bool? = nil) {
        self.url = url; self.width = width; self.height = height; self.dimensionsMeasured = dimensionsMeasured
    }

    public var hasMeasuredDimensions: Bool {
        dimensionsMeasured == true && width.map { $0.isFinite && $0 > 0 } == true
            && height.map { $0.isFinite && $0 > 0 } == true
    }
}

public struct ChapterData: Codable, Sendable, Equatable {
    public var chapterId: String
    // The slug the chapter was requested with (Asura's carries its rotating suffix).
    public var seriesSlug: String
    public var historyId: String?
    public var seriesTitle: String
    public var images: [ChapterImage]

    public init(chapterId: String, seriesSlug: String, historyId: String? = nil, seriesTitle: String, images: [ChapterImage]) {
        self.chapterId = chapterId; self.seriesSlug = seriesSlug; self.historyId = historyId
        self.seriesTitle = seriesTitle; self.images = images
    }
}

public struct HomeChapter: Codable, Sendable, Equatable {
    public var chapterId: String
    public var label: String
    // An ISO date or the site's own words ("2 days ago", "October 5, 2026").
    public var uploadedAt: String?
    public var locked: Bool
    public var unlockAt: String?
}

public struct HomeSeries: Codable, Sendable, Equatable {
    public var slug: String
    public var historyId: String?
    public var title: String
    public var coverUrl: String
    public var chapters: [HomeChapter]

    public init(slug: String, historyId: String? = nil, title: String, coverUrl: String, chapters: [HomeChapter]) {
        self.slug = slug; self.historyId = historyId; self.title = title; self.coverUrl = coverUrl; self.chapters = chapters
    }
}

public struct HomePage: Sendable {
    public var series: [HomeSeries]
    // The next catalog page, opaque to the app (nil: the catalog is complete).
    public var nextCursor: String?
    // Later pages that may be fetched ahead, in order.
    public var prefetchCursors: [String] = []
    public var total: Int?

    public init(series: [HomeSeries], nextCursor: String? = nil, prefetchCursors: [String] = [], total: Int? = nil) {
        self.series = series; self.nextCursor = nextCursor; self.prefetchCursors = prefetchCursors; self.total = total
    }
}

public enum ProviderError: LocalizedError {
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let text) = self { return text }; return nil }
}

// One site. Identities: `key` names the site in reading progress and PC saves; a series is
// known by `identity(slug)` (Asura drops the suffix its URLs rotate); chapter IDs are the
// site's own (a number, or a slug).
public protocol MangaProvider: Sendable {
    var key: String { get }
    var origin: URL { get }
    func identity(_ slug: String) -> String
    func home(_ cursor: String?) async throws -> HomePage
    // nil: the chapter is unavailable (missing, locked or paid).
    func chapter(_ slug: String, _ chapterId: String) async throws -> ChapterData?
    func chaptersNewestFirst(_ slug: String) async throws -> [String]
    // The series' first chapter (opening a series never started), without the whole list
    // where the site can say; nil when it has none.
    func oldestChapter(_ slug: String) async throws -> String?
}

extension MangaProvider {
    public func identity(_ slug: String) -> String { slug }
    public func oldestChapter(_ slug: String) async throws -> String? { try await chaptersNewestFirst(slug).last }
}

public enum Providers {
    // By site key (Info.plist's ReaderProvider; providers.json).
    public static func make(_ key: String, http client: HTTPClient, limiter: RequestLimiter) -> any MangaProvider {
        let http = SiteClient(http: client, limiter: limiter)
        return switch key {
        case "asurascans": Asura(http: http)
        case "scythescans": Scythe(http: http)
        case "yakshacomics": Yaksha(http: http)
        case "luacomic": Lua(http: http)
        case "violetscans": Violet(http: http)
        case "qimanga": Angular(key: "qimanga", domain: "qimanga.com", api: "https://api.qimanga.com/api/v1", http: http)
        default: Angular(key: "ezmanga", domain: "ezmanga.org", api: "https://vapi.ezmanga.org/api/v1", http: http)
        }
    }
}

// MARK: - Shared helpers

enum Web {
    // A chapter page: nil when it is missing (404) or the site sent another page instead
    // (a redirect); other failures throw.
    static func chapterPage(_ http: SiteClient, _ url: URL) async throws -> HTTPResponse? {
        let response = try await http.send(HTTPRequest(url, accept: [404]))
        if response.status == 404 { return nil }
        let trimmed = { (url: URL) in url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path }
        if response.url.host != url.host || trimmed(response.url) != trimmed(url) { return nil }
        return response
    }

    static func json(_ http: SiteClient, _ url: URL) async throws -> Data {
        try await http.send(HTTPRequest(url)).data
    }

    // Pages of a list, in order: four at a time for the screen, one at a time in the
    // background (sites slow down for everyone under many requests at once).
    static func pages<T: Sendable>(_ numbers: ClosedRange<Int>, _ fetch: @escaping @Sendable (Int) async throws -> T) async throws -> [T] {
        let width = SiteClient.urgency?.value == true ? 4 : 1
        return try await withThrowingTaskGroup(of: (Int, T).self) { group in
            var results: [Int: T] = [:], next = numbers.lowerBound
            func start() {
                let number = next
                group.addTask { (number, try await fetch(number)) }
                next += 1
            }
            while next <= numbers.upperBound && next - numbers.lowerBound < width { start() }
            while let (number, value) = try await group.next() {
                results[number] = value
                if next <= numbers.upperBound { start() }
            }
            return numbers.compactMap { results[$0] }
        }
    }

    // URLSearchParams' encoding.
    static func query(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "*-._"))
        let encode = { (text: String) in text.addingPercentEncoding(withAllowedCharacters: allowed)?.replacingOccurrences(of: "%20", with: "+") ?? text }
        return pairs.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
    }

    // Inline `<script>` blocks (attributes and body), scanned without turning the page into
    // HTMLNode text (libxml2's HTML mode drops script bodies on Linux). A WordPress
    // MangaReader-theme chapter page's `ts_reader.run({...})` data can be inline (Violet/Scythe
    // now) or in a base64 data: URI script (Scythe before November 2026).
    struct ScriptBlock { let attributes: String; let body: String }

    static func scripts(_ html: String) -> [ScriptBlock] {
        var blocks: [ScriptBlock] = []
        var search = html.startIndex..<html.endIndex
        while let open = html.range(of: "<script", options: .caseInsensitive, range: search) {
            guard let tagEnd = html[open.upperBound...].firstIndex(of: ">"),
                  let close = html.range(of: "</script>", options: .caseInsensitive,
                                         range: html.index(after: tagEnd)..<html.endIndex) else { break }
            blocks.append(ScriptBlock(attributes: String(html[open.upperBound..<tagEnd]),
                                      body: String(html[html.index(after: tagEnd)..<close.lowerBound])))
            search = close.upperBound..<html.endIndex
        }
        return blocks
    }

    static func attributeValue(_ name: String, in attributes: String) -> String? {
        let wanted = name.lowercased()
        var index = attributes.startIndex
        while index < attributes.endIndex {
            while index < attributes.endIndex, attributes[index].isWhitespace { index = attributes.index(after: index) }
            guard index < attributes.endIndex else { break }
            let keyStart = index
            while index < attributes.endIndex, !attributes[index].isWhitespace, attributes[index] != "=" { index = attributes.index(after: index) }
            let key = String(attributes[keyStart..<index]).lowercased()
            while index < attributes.endIndex, attributes[index].isWhitespace { index = attributes.index(after: index) }
            guard index < attributes.endIndex, attributes[index] == "=" else { continue }
            index = attributes.index(after: index)
            while index < attributes.endIndex, attributes[index].isWhitespace { index = attributes.index(after: index) }
            guard index < attributes.endIndex else { break }
            let quote = attributes[index]
            let value: String
            if quote == "\"" || quote == "'" {
                index = attributes.index(after: index)
                let start = index
                while index < attributes.endIndex, attributes[index] != quote { index = attributes.index(after: index) }
                value = String(attributes[start..<index])
                if index < attributes.endIndex { index = attributes.index(after: index) }
            } else {
                let start = index
                while index < attributes.endIndex, !attributes[index].isWhitespace { index = attributes.index(after: index) }
                value = String(attributes[start..<index])
            }
            if key == wanted { return value }
        }
        return nil
    }

    // The first JSON object after `marker` in `text`, finding its closing brace with a small
    // string/escape-aware scanner instead of a regex (JSON strings may contain `})`).
    static func jsonObject(after marker: String, in text: String) -> [String: Any]? {
        guard let found = text.range(of: marker), let start = text[found.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0, inString = false, escaped = false, index = start
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
            } else if character == "\"" { inString = true }
            else if character == "{" { depth += 1 }
            else if character == "}" {
                depth -= 1
                if depth == 0 {
                    let end = text.index(after: index)
                    let json = String(text[start..<end])
                    return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    static func scriptJSON(in html: String, after marker: String) -> [String: Any]? {
        for script in scripts(html) {
            if let object = jsonObject(after: marker, in: script.body) { return object }
            guard let src = attributeValue("src", in: script.attributes) else { continue }
            let prefix = "data:text/javascript;base64,"
            if src.lowercased().hasPrefix(prefix),
               let data = Data(base64Encoded: String(src.dropFirst(prefix.count)), options: [.ignoreUnknownCharacters]),
               let code = String(data: data, encoding: .utf8),
               let object = jsonObject(after: marker, in: code) { return object }
        }
        return nil
    }

    static func readerData(_ html: String) throws -> [String: Any] {
        guard let object = scriptJSON(in: html, after: "ts_reader.run(") else {
            throw ProviderError.invalid("Chapter page did not contain ts_reader.run reader data")
        }
        return object
    }

    static func resolve(_ href: String, _ base: URL) -> URL? { URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL }

    // JavaScript's String(number).
    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func matches(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [[String?]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : ns.substring(with: range)
            }
        }
    }

    static func first(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [String?]? {
        matches(pattern, in: text, options: options).first
    }

    static func prefetch(_ page: Int, pages: Int, _ cursor: (Int) -> String) -> [String] {
        let count = max(0, min(3, pages - page))
        return count == 0 ? [] : (1...count).map { cursor(page + $0) }
    }
}

// A page's entries without those the site sent incomplete (one QiScans series without a cover
// once failed the whole catalog); a page with entries but none readable is still an error.
struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

extension Array {
    func readable<T>() throws -> [T] where Element == Lenient<T> {
        let values = compactMap(\.value)
        if values.isEmpty && !isEmpty { throw ProviderError.invalid("The site's page had no readable entries") }
        return values
    }
}

// Dates as the sites write them (ISO with any fraction, "October 5, 2026"); nil otherwise.
// Home shows these for every chapter of every card as it scrolls: each text is read once
// (formatters are costly to make), and the answers are kept.
public enum SiteDate {
    public static func parse(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        return cache.withLock { cache in
            if let known = cache.dates[text] { return known }
            let date = read(text, cache)
            if cache.dates.count > 20_000 { cache.dates.removeAll() }
            cache.dates[text] = .some(date)
            return date
        }
    }

    private final class Cache: @unchecked Sendable {
        var dates: [String: Date?] = [:]
        let iso = ISO8601DateFormatter()
        let isoFraction: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        let others: [DateFormatter] = ["MMMM d, yyyy", "MMM d, yyyy", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"].map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            return formatter
        }
        private let lock = NSLock()
        func withLock<T>(_ work: (Cache) -> T) -> T { lock.withLock { work(self) } }
    }

    private static let cache = Cache()

    private static func read(_ text: String, _ cache: Cache) -> Date? {
        // ISO8601DateFormatter reads at most milliseconds.
        var iso = text
        if let match = iso.range(of: #"\.(\d{3})\d+"#, options: .regularExpression) {
            iso.replaceSubrange(match, with: String(iso[match].prefix(4)))
        }
        if let date = cache.isoFraction.date(from: iso) ?? cache.iso.date(from: iso) { return date }
        for formatter in cache.others { if let date = formatter.date(from: text) { return date } }
        return nil
    }
}

// MARK: - Asura (JSON API)

public struct Asura: MangaProvider {
    public let key = "asurascans"
    public let origin = URL(string: "https://asurascans.com")!
    static let api = "https://api.asurascans.com/api"
    let http: SiteClient

    // The site rotates a hex suffix on its URL slugs; the API slug (the identity) lacks it.
    public static func historyId(_ slug: String) -> String {
        slug.replacingOccurrences(of: "-[0-9a-f]{8}$", with: "", options: [.regularExpression, .caseInsensitive])
    }

    public func identity(_ slug: String) -> String { Self.historyId(slug) }

    public func home(_ cursor: String?) async throws -> HomePage {
        let page = cursor.map { Int($0) ?? 0 } ?? 1
        guard page >= 1 else { throw ProviderError.invalid("Invalid Asura home cursor: \(cursor ?? "")") }
        let query = Web.query([("sort", "latest"), ("order", "desc"), ("limit", "50"), ("offset", String((page - 1) * 50))])
        return try Self.parseHome(try await Web.json(http, URL(string: "\(Self.api)/series?\(query)")!), page: page, now: Date())
    }

    private struct HomeResponse: Decodable {
        struct Series: Decodable {
            struct Chapter: Decodable { var number: Double; var is_premium: Bool; var early_access_until: String?; var published_at: String? }
            var slug: String; var title: String; var cover: String; var public_url: String; var latest_chapters: [Chapter]?
        }
        struct Meta: Decodable { var total: Int; var has_more: Bool? }
        var data: [Lenient<Series>]
        var meta: Meta
    }

    static func parseHome(_ data: Data, page: Int, now: Date) throws -> HomePage {
        let response = try JSONDecoder().decode(HomeResponse.self, from: data)
        let origin = URL(string: "https://asurascans.com")!
        let series = try response.data.readable().compactMap { series -> HomeSeries? in
            guard let parts = Web.resolve(series.public_url, origin)?.path.split(separator: "/").map(String.init),
                  parts.count == 2, parts[0] == "comics" else { return nil }
            let slug = parts[1]
            let chapters = (series.latest_chapters ?? []).prefix(5).map { chapter -> HomeChapter in
                let unlock = SiteDate.parse(chapter.early_access_until)
                let locked = chapter.is_premium && (chapter.early_access_until == nil || unlock.map { $0 > now } ?? true)
                return HomeChapter(chapterId: Web.number(chapter.number), label: "Chapter \(Web.number(chapter.number))",
                                   uploadedAt: chapter.published_at, locked: locked, unlockAt: locked ? chapter.early_access_until : nil)
            }
            return HomeSeries(slug: slug, historyId: historyId(series.slug), title: series.title, coverUrl: cover(series.cover), chapters: Array(chapters))
        }
        let pages = Int((Double(response.meta.total) / 50).rounded(.up))
        return HomePage(series: series, nextCursor: response.meta.has_more == true ? String(page + 1) : nil,
                        prefetchCursors: Web.prefetch(page, pages: pages) { String($0) }, total: response.meta.total)
    }

    // Covers in their 400-pixel version.
    static func cover(_ raw: String) -> String {
        guard let url = Web.resolve(raw, URL(string: "https://asurascans.com")!), var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.path.contains("/covers/"), components.path.hasSuffix(".webp") else { return raw }
        components.path = String(components.path.dropLast(5)) + "-400.webp"
        return components.url?.absoluteString ?? raw
    }

    public func chapter(_ slug: String, _ chapterId: String) async throws -> ChapterData? {
        guard let response = try await Web.chapterPage(http, URL(string: "\(Self.api)/series/\(slug)/chapters/\(chapterId)")!) else { return nil }
        return try Self.parseChapter(response.data, slug: slug, chapterId: chapterId)
    }

    private struct ChapterResponse: Decodable {
        struct Body: Decodable {
            struct Chapter: Decodable { var pages: [ChapterImage] }
            struct Series: Decodable { var title: String }
            var chapter: Chapter; var series: Series; var is_locked: Bool?
        }
        var data: Body
    }

    static func parseChapter(_ data: Data, slug: String, chapterId: String) throws -> ChapterData? {
        let body = try JSONDecoder().decode(ChapterResponse.self, from: data).data
        if body.is_locked == true { return nil }
        guard !body.chapter.pages.isEmpty else { throw ProviderError.invalid("Chapter response contained no images") }
        return ChapterData(chapterId: chapterId, seriesSlug: slug, historyId: historyId(slug), seriesTitle: body.series.title, images: body.chapter.pages)
    }

    // The list is edge-cached for an hour while the catalog refreshes every 5 minutes; a
    // unique query misses that cache, so a new chapter is never missing.
    public func chaptersNewestFirst(_ slug: String) async throws -> [String] {
        let millis = Int(Date().timeIntervalSince1970 * 1000)
        return try Self.parseList(try await Web.json(http, URL(string: "\(Self.api)/series/\(slug)/chapters?nocache=\(millis)")!))
    }

    static func parseList(_ data: Data) throws -> [String] {
        struct List: Decodable { struct Item: Decodable { var number: Double }; var data: [Item] }
        return try JSONDecoder().decode(List.self, from: data).data.map { Web.number($0.number) }
    }
}

// MARK: - EzScans and QiScans (one JSON API)

struct Angular: MangaProvider {
    let key: String
    let origin: URL
    let api: String
    let http: SiteClient

    init(key: String, domain: String, api: String, http: SiteClient) {
        self.key = key
        origin = URL(string: "https://\(domain)")!
        self.api = api
        self.http = http
    }

    struct SeriesItem: Decodable {
        struct Chapter: Decodable { var slug: String; var number: Double; var price: Double; var becameFreeAt: String?; var createdAt: String }
        var slug: String; var title: String; var cover: String?; var chapters: [Chapter]?
    }

    struct Listing: Decodable {
        var data: [Lenient<SeriesItem>]
        var totalItems: Int
        var totalPages: Int
        var next: Int?
    }

    // The latest updates first ("latest:N"), then the whole catalog ("catalog:N").
    func home(_ cursor: String?) async throws -> HomePage {
        var latest = true, page = 1
        if let cursor {
            guard let match = Web.first(#"^(latest|catalog):(\d+)$"#, in: cursor), let number = Int(match[2] ?? ""), number >= 1 else {
                throw ProviderError.invalid("Invalid home cursor: \(cursor)")
            }
            latest = match[1] == "latest"
            page = number
        }
        let url = latest ? "\(api)/home/latest?page=\(page)&perPage=50" : "\(api)/series?perPage=100&page=\(page)"
        return try Self.parseHome(try await Web.json(http, URL(string: url)!), latest: latest, page: page, now: Date())
    }

    static func parseHome(_ data: Data, latest: Bool, page: Int, now: Date) throws -> HomePage {
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        let more = listing.next != nil || page < listing.totalPages
        let name = latest ? "latest" : "catalog"
        return HomePage(series: try listing.data.readable().map { series(from: $0, now: now) },
                        nextCursor: more ? "\(name):\(page + 1)" : latest ? "catalog:1" : nil,
                        prefetchCursors: Web.prefetch(page, pages: listing.totalPages) { "\(name):\($0)" }, total: listing.totalItems)
    }

    static func series(from item: SeriesItem, now: Date) -> HomeSeries {
        let chapters = (item.chapters ?? []).prefix(5).map { chapter -> HomeChapter in
            let free = SiteDate.parse(chapter.becameFreeAt)
            let locked = chapter.price > 0 && (free.map { $0 > now } ?? true)
            return HomeChapter(chapterId: chapter.slug, label: "Chapter \(Web.number(chapter.number))",
                               uploadedAt: locked ? chapter.createdAt : chapter.becameFreeAt ?? chapter.createdAt,
                               locked: locked, unlockAt: locked && free != nil ? chapter.becameFreeAt : nil)
        }
        return HomeSeries(slug: item.slug, title: item.title.trimmingCharacters(in: .whitespacesAndNewlines), coverUrl: item.cover ?? "", chapters: Array(chapters))
    }

    func chapter(_ slug: String, _ chapterId: String) async throws -> ChapterData? {
        guard let response = try await Web.chapterPage(http, URL(string: "\(api)/series/\(slug)/chapters/\(chapterId)")!) else { return nil }
        return try Self.parseChapter(response.data, slug: slug, chapterId: chapterId)
    }

    static func parseChapter(_ data: Data, slug: String, chapterId: String) throws -> ChapterData? {
        struct Body: Decodable {
            struct Series: Decodable { var title: String }
            var isFree: Bool; var requiresPurchase: Bool; var images: [ChapterImage]?; var series: Series
        }
        let body = try JSONDecoder().decode(Body.self, from: data)
        if !body.isFree || body.requiresPurchase { return nil }
        guard let images = body.images, !images.isEmpty else { throw ProviderError.invalid("Chapter response contained no images") }
        return ChapterData(chapterId: chapterId, seriesSlug: slug, seriesTitle: body.series.title, images: images)
    }

    // The first page says how many there are; the rest come together.
    func chaptersNewestFirst(_ slug: String) async throws -> [String] {
        let api = api, http = http
        let page = { @Sendable (number: Int) async throws -> (chapters: [String], pages: Int, more: Bool) in
            try Self.parseListPage(try await Web.json(http, URL(string: "\(api)/series/\(slug)/chapters?perPage=100&page=\(number)")!), page: number)
        }
        let first = try await page(1)
        var chapters = first.chapters, last = first
        var number = 1
        if first.pages > 1 {
            let rest = try await Web.pages(2...first.pages, page)
            chapters += rest.flatMap(\.chapters)
            last = rest.last ?? first
            number = first.pages
        }
        // A list that grew while it was read: the pages after the count, one by one.
        while last.more {
            number += 1
            last = try await page(number)
            chapters += last.chapters
        }
        return chapters
    }

    static func parseListPage(_ data: Data, page: Int) throws -> (chapters: [String], pages: Int, more: Bool) {
        struct List: Decodable { struct Item: Decodable { var slug: String }; var data: [Item]; var totalPages: Int; var next: Int? }
        let list = try JSONDecoder().decode(List.self, from: data)
        return (list.data.map(\.slug), list.totalPages, list.next != nil || page < list.totalPages)
    }

    // The API sorts by chapter number on request (one request however long the series).
    func oldestChapter(_ slug: String) async throws -> String? {
        struct List: Decodable { struct Item: Decodable { var slug: String }; var data: [Item] }
        return try JSONDecoder().decode(List.self, from: try await Web.json(http, URL(string: "\(api)/series/\(slug)/chapters?perPage=1&page=1&sort=asc")!)).data.first?.slug
    }
}

// MARK: - Lua (JSON API; chapters from the website's pages)

struct Lua: MangaProvider {
    let key = "luacomic"
    let origin = URL(string: "https://luacomic.org")!
    static let api = "https://api.luacomic.org"
    let http: SiteClient

    // The newest 100 at once, then the whole catalog in one answer ("all:N"): offset pages
    // repeat and skip series (many share a sort key) and Lua answers large queries slowly.
    func home(_ cursor: String?) async throws -> HomePage {
        var page = 1
        if let cursor {
            guard let match = Web.first(#"^all:(\d+)$"#, in: cursor), let number = Int(match[1] ?? ""), number >= 1 else {
                throw ProviderError.invalid("Invalid Lua home cursor: \(cursor)")
            }
            page = number
        }
        let query = Web.query([("page", String(page)), ("perPage", cursor == nil ? "100" : "1000"), ("series_type", "Comic"), ("query_string", ""),
                               ("orderBy", "latest"), ("adult", "true"), ("status", "All"), ("tags_ids", "[]")])
        return try Self.parseHome(try await Web.json(http, URL(string: "\(Self.api)/query?\(query)")!), cursor: cursor, page: page)
    }

    static func parseHome(_ data: Data, cursor: String?, page: Int) throws -> HomePage {
        struct Response: Decodable {
            struct Meta: Decodable { var total: Int; var last_page: Int }
            struct Series: Decodable {
                struct Chapter: Decodable { var chapter_name: String; var chapter_slug: String; var created_at: String?; var index: String? }
                var title: String; var series_slug: String; var thumbnail: String; var paid_chapters: [Chapter]?; var free_chapters: [Chapter]?
            }
            var meta: Meta; var data: [Lenient<Series>]
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        func number(_ chapter: Response.Series.Chapter) -> Double {
            let text = chapter.index ?? Web.first(#"[\d.]+"#, in: chapter.chapter_name)?[0] ?? ""
            return Double(text) ?? -.infinity
        }
        let series = try response.data.readable().map { series -> HomeSeries in
            let all = (series.paid_chapters ?? []).map { ($0, true) } + (series.free_chapters ?? []).map { ($0, false) }
            let sorted = all.enumerated().sorted { left, right in
                let a = number(left.element.0), b = number(right.element.0)
                return a != b ? a > b : left.offset < right.offset
            }.map(\.element)
            return HomeSeries(slug: series.series_slug, title: series.title, coverUrl: series.thumbnail, chapters: sorted.prefix(5).map { chapter, locked in
                HomeChapter(chapterId: chapter.chapter_slug, label: Web.collapse(chapter.chapter_name), uploadedAt: chapter.created_at, locked: locked, unlockAt: nil)
            })
        }
        let next = cursor == nil ? (response.meta.total > series.count ? "all:1" : nil) : (page < response.meta.last_page ? "all:\(page + 1)" : nil)
        return HomePage(series: series, nextCursor: next, total: response.meta.total)
    }

    func chapter(_ slug: String, _ chapterId: String) async throws -> ChapterData? {
        guard let response = try await Web.chapterPage(http, URL(string: "https://luacomic.org/series/\(slug)/\(chapterId)")!) else { return nil }
        return try Self.parseChapter(response.text, slug: slug, chapterId: chapterId)
    }

    static func parseChapter(_ html: String, slug: String, chapterId: String) throws -> ChapterData {
        guard let chapter = flightChapter(html) else {
            throw ProviderError.invalid("Chapter page did not contain the site's chapter data")
        }
        guard !chapter.images.isEmpty else { throw ProviderError.invalid("Chapter page's chapter data had no images") }
        return ChapterData(chapterId: chapterId, seriesSlug: slug, seriesTitle: chapter.title, images: chapter.images.map { ChapterImage(url: $0) })
    }

    struct FlightChapter { let title: String; let images: [String] }

    // Lua's pages are Next.js: the real chapter data is the React Server Components payload in
    // the `self.__next_f.push` scripts (`chapter_data.images`, `series.title`), not the rendered
    // markup. Decode the flight stream, resolve its `$row` references and read that JSON.
    static func flightChapter(_ html: String) -> FlightChapter? {
        var stream = ""
        for script in Web.scripts(html) {
            let text = script.body.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "self.__next_f.push(", suffix = ")"
            guard text.hasPrefix(prefix), text.hasSuffix(suffix) else { continue }
            let argument = text[text.index(text.startIndex, offsetBy: prefix.count)..<text.index(before: text.endIndex)]
            guard let array = try? JSONSerialization.jsonObject(with: Data(argument.utf8)) as? [Any],
                  array.count >= 2, let chunk = array[1] as? String else { continue }
            stream += chunk
        }
        guard !stream.isEmpty else { return nil }
        var rows: [String: Any] = [:]
        for line in stream.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let id = String(line[..<colon])
            guard !id.isEmpty, id.allSatisfy(\.isHexDigit) else { continue }
            let payload = line[line.index(after: colon)...]
            if let value = try? JSONSerialization.jsonObject(with: Data(payload.utf8), options: [.fragmentsAllowed]) { rows[id] = value }
        }
        guard !rows.isEmpty else { return nil }
        for value in rows.values {
            if let data = chapterData(in: value, rows: rows) { return data }
        }
        return nil
    }

    private static func chapterData(in value: Any, rows: [String: Any], depth: Int = 0) -> FlightChapter? {
        guard depth < 20 else { return nil }
        if let dict = value as? [String: Any] {
            if let rawChapter = dict["chapter_data"], let chapterData = resolve(rawChapter, rows: rows) as? [String: Any],
               let rawImages = resolve(chapterData["images"], rows: rows) as? [Any],
               let rawSeries = dict["series"], let series = resolve(rawSeries, rows: rows) as? [String: Any],
               let title = (series["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                let images = rawImages.compactMap { $0 as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.hasPrefix("https://") }
                return FlightChapter(title: title, images: images)
            }
            for child in dict.values { if let found = chapterData(in: child, rows: rows, depth: depth + 1) { return found } }
        } else if let array = value as? [Any] {
            for child in array { if let found = chapterData(in: child, rows: rows, depth: depth + 1) { return found } }
        }
        return nil
    }

    private static func resolve(_ value: Any?, rows: [String: Any], depth: Int = 0) -> Any? {
        guard depth < 16, let value else { return nil }
        if let text = value as? String {
            if text.hasPrefix("$"), let target = rows[String(text.dropFirst())] { return resolve(target, rows: rows, depth: depth + 1) }
            return text
        }
        if let dict = value as? [String: Any] {
            var resolved: [String: Any] = [:]
            for (key, child) in dict { resolved[key] = resolve(child, rows: rows, depth: depth + 1) ?? NSNull() }
            return resolved
        }
        if let array = value as? [Any] { return array.map { resolve($0, rows: rows, depth: depth + 1) ?? NSNull() } }
        return value
    }

    // One list representation, one request per page. Racing the warm 30-row API
    // against the 1000-row API duplicated work whenever a reader opened.
    func chaptersNewestFirst(_ slug: String) async throws -> [String] {
        struct Series: Decodable { var id: Int }
        let id = try JSONDecoder().decode(Series.self, from: try await Web.json(http, URL(string: "\(Self.api)/series/\(slug)")!)).id
        let http = http
        let page = { @Sendable (number: Int) async throws -> (last: Int, chapters: [String]) in
            let query = Web.query([("page", String(number)), ("perPage", "1000"), ("query", ""), ("order", "desc"), ("series_id", String(id))])
            return try Self.parseListPage(try await Web.json(http, URL(string: "\(Self.api)/chapter/query?\(query)")!))
        }
        let first = try await page(1)
        guard first.last > 1 else { return first.chapters }
        return first.chapters + (try await Web.pages(2...first.last) { try await page($0).chapters }).flatMap { $0 }
    }

    static func parseListPage(_ data: Data) throws -> (last: Int, chapters: [String]) {
        struct List: Decodable { struct Meta: Decodable { var last_page: Int }; struct Item: Decodable { var chapter_slug: String }; var meta: Meta; var data: [Item] }
        let list = try JSONDecoder().decode(List.self, from: data)
        return (list.meta.last_page, list.data.map(\.chapter_slug))
    }
}

// MARK: - Scythe (WordPress, MangaReader theme)

struct Scythe: MangaProvider {
    let key = "scythescans"
    let origin = URL(string: "https://scythescans.com")!
    let http: SiteClient

    // /<series>-chapter-<n>[.m][-k]/ (WordPress may add a collision suffix: -chapter-194-2 is 194).
    static func route(_ path: String) -> (slug: String, chapterId: String, number: String)? {
        let segments = path.split(separator: "/").map(String.init)
        guard segments.count == 1, let chapterId = segments.first,
              let match = chapterId.range(of: #"-chapter-(\d+(?:\.\d+)?)(?:-\d+)?$"#, options: .regularExpression),
              match.lowerBound != chapterId.startIndex,
              let number = Web.first(#"-chapter-(\d+(?:\.\d+)?)(?:-\d+)?$"#, in: chapterId)?[1] else { return nil }
        return (String(chapterId[..<match.lowerBound]), chapterId, number)
    }

    // Latest updates ("home:N"), then the catalog by update ("catalog:N").
    func home(_ cursor: String?) async throws -> HomePage {
        var home = true, page = 1
        if let cursor {
            guard let match = Web.first(#"^(home|catalog):(\d+)$"#, in: cursor), let number = Int(match[2] ?? ""), number >= 1 else {
                throw ProviderError.invalid("Invalid Scythe home cursor: \(cursor)")
            }
            home = match[1] == "home"
            page = number
        }
        if home {
            let url = page == 1 ? "https://scythescans.com/" : "https://scythescans.com/page/\(page)/"
            return try Self.parseHome(try await http.send(HTTPRequest(URL(string: url)!)).data, page: page)
        }
        let html = try await http.send(HTTPRequest(URL(string: "https://scythescans.com/manga/?status&type&order=update&page=\(page)")!)).data
        return try Self.parseCatalog(html, page: page)
    }

    static func parseHome(_ data: Data, page: Int) throws -> HomePage {
        let document = try HTMLDocument(data: data)
        return HomePage(series: try latestUpdate(document), nextCursor: try document.first(".pagination a.next") != nil ? "home:\(page + 1)" : "catalog:1")
    }

    static func parseCatalog(_ data: Data, page: Int) throws -> HomePage {
        let document = try HTMLDocument(data: data)
        let series = try document.select(".listupd .bs").map { card -> HomeSeries in
            var entry = try identity(of: card)
            if let number = Web.first(#"^Chapter\s+(\d+(?:\.\d+)?)"#, in: try card.first(".epxs")?.normalizedText ?? "", options: .caseInsensitive)?[1] {
                entry.chapters = [HomeChapter(chapterId: "\(entry.slug)-chapter-\(number)", label: "Chapter \(number)", uploadedAt: nil, locked: false, unlockAt: nil)]
            }
            return entry
        }
        return HomePage(series: series, nextCursor: try document.first("a.next") != nil && !series.isEmpty ? "catalog:\(page + 1)" : nil)
    }

    private static func identity(of card: HTMLNode) throws -> HomeSeries {
        let origin = URL(string: "https://scythescans.com")!
        guard let link = try card.first(".bsx > a[href*=\"/manga/\"]")?["href"], let cover = try card.first("img"),
              let title = try card.first(".tt")?.normalizedText, !title.isEmpty else { throw ProviderError.invalid("Scythe catalog card is incomplete") }
        guard let path = Web.resolve(link, origin)?.path, let slug = Web.first(#"^/manga/([^/]+)/?$"#, in: path)?[1] else {
            throw ProviderError.invalid("Invalid Scythe series URL: \(link)")
        }
        return HomeSeries(slug: slug, title: title, coverUrl: Web.resolve(cover["src"] ?? "", origin)?.absoluteString ?? "", chapters: [])
    }

    private static func latestUpdate(_ document: HTMLDocument) throws -> [HomeSeries] {
        guard let box = try document.select(".bixbox").first(where: { (try? $0.first(".releases h2")?.normalizedText) == "Latest Update" }) else {
            throw ProviderError.invalid("Scythe home did not contain Latest Update")
        }
        let origin = URL(string: "https://scythescans.com")!
        let series = try box.select(".listupd .bs").map { card -> HomeSeries in
            var entry = try identity(of: card)
            entry.chapters = try card.select("ul.chfiv > li > a").prefix(5).map { link in
                guard let href = link["href"], let path = Web.resolve(href, origin)?.path, let route = route(path), route.slug == entry.slug else {
                    throw ProviderError.invalid("Invalid Scythe home chapter URL: \(link["href"] ?? "")")
                }
                let time = try link.first(".fivtime")?.normalizedText ?? ""
                let relative = time.range(of: #"^\d+\s+(?:minute|hour|day|week|month|year|second)s?$"#, options: [.regularExpression, .caseInsensitive]) != nil
                // Coin-locked chapters are marked on their list item.
                let locked = (link.parent?["class"] ?? "").split(separator: " ").contains("center-lock")
                return HomeChapter(chapterId: route.chapterId, label: "Chapter \(route.number)", uploadedAt: time.isEmpty ? nil : relative ? time + " ago" : time,
                                   locked: locked, unlockAt: nil)
            }
            guard !entry.chapters.isEmpty else { throw ProviderError.invalid("Scythe home card \(entry.slug) has no chapters") }
            return entry
        }
        guard !series.isEmpty else { throw ProviderError.invalid("Scythe Latest Update is empty") }
        return series
    }

    // The page's `ts_reader.run({...})` data (see Web.readerData).
    static func readerData(_ html: String) throws -> [String: Any] { try Web.readerData(html) }

    static func images(_ data: [String: Any]) throws -> [String] {
        guard let source = data["defaultSource"] as? String, !source.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ProviderError.invalid("Reader data has no default source")
        }
        guard let sources = data["sources"] as? [[String: Any]] else { throw ProviderError.invalid("Reader sources are not an array") }
        let chosen = sources.filter { $0["source"] as? String == source }
        guard chosen.count == 1 else { throw ProviderError.invalid("Reader default source \(source) matched \(chosen.count) sources") }
        guard let images = chosen[0]["images"] as? [String], !images.isEmpty, images.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            throw ProviderError.invalid("Reader default source has invalid images")
        }
        return images
    }

    func chapter(_ slug: String, _ chapterId: String) async throws -> ChapterData? {
        guard let response = try await Web.chapterPage(http, URL(string: "https://scythescans.com/\(chapterId)/")!) else { return nil }
        return try Self.parseChapter(response.text, slug: slug, chapterId: chapterId)
    }

    static func parseChapter(_ html: String, slug: String, chapterId: String) throws -> ChapterData {
        let sources = try images(try readerData(html))
        let document = try HTMLDocument(data: Data(html.utf8))
        guard let title = try document.first(".allc a")?.normalizedText, !title.isEmpty else {
            throw ProviderError.invalid("Chapter page did not contain the series title (.allc link)")
        }
        return ChapterData(chapterId: chapterId, seriesSlug: slug, seriesTitle: title, images: sources.map { ChapterImage(url: $0) })
    }

    static func parseListed(_ data: Data, slug: String) throws -> [String] {
        let origin = URL(string: "https://scythescans.com")!
        var chapters: [String] = [], seen = Set<String>()
        for link in try HTMLDocument(data: data).select("#chapterlist a[href]") {
            guard let href = link["href"], let path = Web.resolve(href, origin)?.path, let route = route(path), route.slug == slug else {
                throw ProviderError.invalid("Invalid Scythe chapter-list URL: \(link["href"] ?? "")")
            }
            if seen.insert(route.chapterId).inserted { chapters.append(route.chapterId) }
        }
        guard !chapters.isEmpty else { throw ProviderError.invalid("Scythe chapter list is empty") }
        return chapters
    }

    private func previous(_ slug: String, before chapterId: String) async throws -> String? {
        guard let response = try await Web.chapterPage(http, URL(string: "https://scythescans.com/\(chapterId)/")!) else { return nil }
        guard let previous = try Self.readerData(response.text)["prevUrl"] as? String, !previous.isEmpty,
              let path = Web.resolve(previous, origin)?.path, let route = Self.route(path), route.slug == slug else { return nil }
        return route.chapterId
    }

    // Scythe renders an uncached page slowly (6 to 85 s), so only Cloudflare-cached pages are
    // read. The cached series page can omit the newest chapters; the first Latest Update page
    // is current, so the series' chapters there go in front, joined through each chapter
    // page's previous link when the cached list is further behind (at most 10 steps or 10 s).
    // A list with a hole is never returned: the cached list is, and the next refresh retries.
    func chaptersNewestFirst(_ slug: String) async throws -> [String] {
        async let listedData = http.send(HTTPRequest(URL(string: "https://scythescans.com/manga/\(slug)/")!)).data
        async let latestData = try? http.send(HTTPRequest(URL(string: "https://scythescans.com/")!)).data
        let listed = try Self.parseListed(try await listedData, slug: slug)
        let latest = (await latestData).flatMap { try? Self.latestUpdate(HTMLDocument(data: $0)) }?
            .first { $0.slug == slug }?.chapters.map(\.chapterId) ?? []
        let known = Set(listed)
        var newer: [String] = []
        for chapter in latest {
            if known.contains(chapter) { return newer + listed }
            newer.append(chapter)
        }
        guard let start = newer.last else { return listed }
        let joined = await withTaskGroup(of: [String]?.self) { group in
            group.addTask {
                var oldest = start, steps: [String] = []
                for _ in 0..<10 {
                    guard let previous = try? await self.previous(slug, before: oldest) else { return nil }
                    if known.contains(previous) { return steps }
                    steps.append(previous)
                    oldest = previous
                }
                return nil
            }
            group.addTask { try? await Task.sleep(for: .seconds(10)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return joined.map { newer + $0 + listed } ?? listed
    }
}

// MARK: - Violet (WordPress, MangaReader theme; violetscans.org moved to violetmanga.com)

// Every page is sent `no-store` (which is what kept the Safari version from working); the app
// reads pages itself, so that changes nothing here. A chapter is known by its address's own
// path part (`<series>-chapter-<n>`), which then opens it whatever slug it starts with.
struct Violet: MangaProvider {
    let key = "violetscans"
    let origin = URL(string: "https://violetmanga.com")!
    let http: SiteClient
    static let base = URL(string: "https://violetmanga.com")!

    // /<series>-chapter-<n>/
    static func route(_ path: String) -> (chapterId: String, number: String)? {
        let segments = path.split(separator: "/").map(String.init)
        guard segments.count == 1, let chapterId = segments.first,
              let match = Web.first(#"^(.+)-chapter-([^/]+)$"#, in: chapterId), let number = match[2] else { return nil }
        return (chapterId, number)
    }

    static func seriesSlug(_ href: String) -> String? {
        Web.resolve(href, base).flatMap { Web.first(#"^/comics/([^/]+)/?$"#, in: $0.path)?[1] }
    }

    // The home page's Latest Comics (pinned series, then the 25 newest), then the same list's
    // "load more" pages from 2 on (12 series each, comics only; page 1 repeats page 2). Past the last page the site answers
    // {"success":false,"data":"No more posts"}: that, or a short page, ends the catalog. A
    // failure throws (ending the walk on one would drop every series not yet read).
    func home(_ cursor: String?) async throws -> HomePage {
        guard let cursor else {
            return try Self.parseHome(try await http.send(HTTPRequest(origin)).data)
        }
        guard let match = Web.first(#"^ajax:(\d+)$"#, in: cursor), let page = Int(match[1] ?? ""), page >= 2 else {
            throw ProviderError.invalid("Invalid Violet home cursor: \(cursor)")
        }
        let request = HTTPRequest(URL(string: "https://violetmanga.com/wp-admin/admin-ajax.php")!, method: "POST",
                                  headers: ["Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"],
                                  body: Data(Web.query([("action", "load_more_manga_posts"), ("page", String(page))]).utf8),
                                  retry: .reads)
        return try Self.parseMore(try await http.send(request).data, page: page)
    }

    static let pageSize = 12

    static func parseHome(_ data: Data) throws -> HomePage {
        let cards = try HTMLDocument(data: data).select(".violet-latest-comics .latest-updates .bs")
        let series = try readable(cards)
        guard !series.isEmpty else { throw ProviderError.invalid("Violet Latest Comics is empty") }
        return HomePage(series: series, nextCursor: "ajax:2")
    }

    static func parseMore(_ data: Data, page: Int) throws -> HomePage {
        if let end = try? JSONSerialization.jsonObject(with: data) as? [String: Any], end["success"] as? Bool == false {
            return HomePage(series: [], nextCursor: nil)
        }
        let cards = try HTMLDocument(data: data).select(".bs")
        let series = try readable(cards)
        return HomePage(series: series, nextCursor: cards.count < pageSize ? nil : "ajax:\(page + 1)")
    }

    // A page's cards without those the site sent incomplete; a page of cards none of which
    // can be read is an error.
    private static func readable(_ cards: [HTMLNode]) throws -> [HomeSeries] {
        let series = cards.compactMap { try? card($0) }
        if series.isEmpty && !cards.isEmpty { throw ProviderError.invalid("Violet's page had no readable series") }
        return series
    }

    static func card(_ card: HTMLNode) throws -> HomeSeries {
        guard let href = try card.first(".bsx > a[href*=\"/comics/\"]")?["href"], let slug = seriesSlug(href),
              let cover = try card.first("img"), let title = try card.first(".tt")?.normalizedText, !title.isEmpty else {
            throw ProviderError.invalid("Violet catalog card is incomplete")
        }
        var chapters: [HomeChapter] = [], seen = Set<String>()
        for link in try card.select(".chapter-list > a[href]") {
            // The card's last link is "All chapters" (the series page).
            guard let chapterHref = link["href"], seriesSlug(chapterHref) == nil else { continue }
            guard let path = Web.resolve(chapterHref, base)?.path, let route = route(path) else {
                throw ProviderError.invalid("Invalid Violet home chapter URL: \(chapterHref)")
            }
            guard seen.insert(route.chapterId).inserted else { continue }
            let label = try link.first(".epxs")?.normalizedText ?? ""
            let time = try link.first(".epxdate")?.normalizedText ?? ""
            let relative = time.range(of: #"^\d+\s+(?:minute|hour|day|week|month|year|second)s?$"#, options: [.regularExpression, .caseInsensitive]) != nil
            chapters.append(HomeChapter(chapterId: route.chapterId, label: label.isEmpty ? "Chapter \(route.number)" : label,
                                        uploadedAt: time.isEmpty ? nil : relative ? time + " ago" : time,
                                        locked: try link.first(".fa-coins") != nil, unlockAt: nil))
        }
        let src = cover["src"] ?? cover["data-src"] ?? ""
        return HomeSeries(slug: slug, title: title, coverUrl: Web.resolve(src, base)?.absoluteString ?? "", chapters: Array(chapters.prefix(5)))
    }

    func chapter(_ slug: String, _ chapterId: String) async throws -> ChapterData? {
        guard let response = try await Web.chapterPage(http, URL(string: "https://violetmanga.com/\(chapterId)/")!) else { return nil }
        return try Self.parseChapter(response.text, slug: slug, chapterId: chapterId)
    }

    // A coin-locked chapter answers with its page and `.lock-status` instead of the reader: nil.
    static func parseChapter(_ html: String, slug: String, chapterId: String) throws -> ChapterData? {
        let document = try HTMLDocument(data: Data(html.utf8))
        if try document.first(".lock-status") != nil { return nil }
        let sources = try Scythe.images(try Web.readerData(html))
        let history = Web.scriptJSON(in: html, after: "HISTORY.push(")
        let listed = try document.first(".allc a")?.normalizedText
        let title = [history?["manga_title"] as? String, listed]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let title else {
            throw ProviderError.invalid("Chapter page did not contain the series title (HISTORY manga_title or .allc link)")
        }
        return ChapterData(chapterId: chapterId, seriesSlug: slug, seriesTitle: title, images: sources.map { ChapterImage(url: $0) })
    }

    func chaptersNewestFirst(_ slug: String) async throws -> [String] {
        try Self.parseList(try await http.send(HTTPRequest(URL(string: "https://violetmanga.com/comics/\(slug)/")!)).data)
    }

    // The series page's list, newest first. Coin-locked chapters have no address (they open a
    // purchase dialog) and are left out, as the reader cannot open them.
    static func parseList(_ data: Data) throws -> [String] {
        let document = try HTMLDocument(data: data)
        guard try document.first("#chapterlist") != nil else { throw ProviderError.invalid("Violet series page did not contain a chapter list") }
        var chapters: [String] = [], seen = Set<String>()
        for item in try document.select("#chapterlist li[data-num]") {
            guard let href = try item.first("a[href]")?["href"] else { continue }
            guard let path = Web.resolve(href, base)?.path, let route = route(path) else {
                throw ProviderError.invalid("Invalid Violet chapter-list URL: \(href)")
            }
            if seen.insert(route.chapterId).inserted { chapters.append(route.chapterId) }
        }
        return chapters
    }
}

// MARK: - Yaksha (WordPress, Madara theme)

struct Yaksha: MangaProvider {
    let key = "yakshacomics"
    let origin = URL(string: "https://yakshacomics.com")!
    let http: SiteClient

    func home(_ cursor: String?) async throws -> HomePage {
        let page = cursor.map { Int($0) ?? 0 } ?? 1
        guard page >= 1 else { throw ProviderError.invalid("Invalid Yaksha home cursor: \(cursor ?? "")") }
        let url = page == 1 ? "https://yakshacomics.com/" : "https://yakshacomics.com/page/\(page)/"
        return try Self.parseHome(try await http.send(HTTPRequest(URL(string: url)!)).data, page: page)
    }

    static func parseHome(_ data: Data, page: Int) throws -> HomePage {
        let document = try HTMLDocument(data: data)
        let origin = URL(string: "https://yakshacomics.com")!
        let series = try document.select(".page-listing-item .page-item-detail").map { card -> HomeSeries in
            guard let link = try card.first(".post-title a"), let cover = try card.first(".item-thumb img"), let href = link["href"],
                  case let title = link.normalizedText, !title.isEmpty else { throw ProviderError.invalid("Yaksha catalog card is incomplete") }
            guard let path = Web.resolve(href, origin)?.path, let slug = Web.first(#"^/manga/([^/]+)/?$"#, in: path)?[1] else {
                throw ProviderError.invalid("Invalid Yaksha series URL: \(href)")
            }
            let chapters = try card.select(".list-chapter .chapter-item").prefix(5).map { row -> HomeChapter in
                guard let chapterLink = try row.first(".chapter a"), let chapterHref = chapterLink["href"], case let label = chapterLink.normalizedText, !label.isEmpty else {
                    throw ProviderError.invalid("Yaksha chapter in \(slug) is incomplete")
                }
                guard let chapterId = Web.resolve(chapterHref, origin)?.path.split(separator: "/").last.map(String.init) else {
                    throw ProviderError.invalid("Invalid Yaksha chapter URL: \(chapterHref)")
                }
                let date = try row.first(".post-on")?.normalizedText
                return HomeChapter(chapterId: chapterId, label: label, uploadedAt: date?.isEmpty == false ? date : nil, locked: false, unlockAt: nil)
            }
            return HomeSeries(slug: slug, title: title, coverUrl: Web.resolve(cover["src"] ?? "", origin)?.absoluteString ?? "", chapters: chapters)
        }
        let older = try document.select("a").contains { $0.normalizedText == "Older Posts" }
        return HomePage(series: series, nextCursor: older && !series.isEmpty ? String(page + 1) : nil)
    }

    func chapter(_ slug: String, _ chapterId: String) async throws -> ChapterData? {
        guard let response = try await Web.chapterPage(http, URL(string: "https://yakshacomics.com/manga/\(slug)/\(chapterId)/")!) else { return nil }
        return try Self.parseChapter(response.text, slug: slug, chapterId: chapterId)
    }

    static func parseChapter(_ html: String, slug: String, chapterId: String) throws -> ChapterData? {
        let document = try HTMLDocument(data: Data(html.utf8))
        let sources = try document.select("img.wp-manga-chapter-img").compactMap { node -> String? in
            guard let raw = node["src"] ?? node["data-src"] else { return nil }
            let cleaned = raw.split(whereSeparator: \.isWhitespace).joined()
            return cleaned.isEmpty ? nil : cleaned
        }
        if sources.isEmpty {
            // A missing chapter answers with the series page itself (200, same address).
            let body = try document.first("body")
            let classes = Set((body?["class"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
            if classes.contains(where: { $0.contains("manga-page") }) && !classes.contains("reading-manga") { return nil }
            throw ProviderError.invalid("Chapter page contained no wp-manga-chapter-img images")
        }
        guard let title = try document.select("ol.breadcrumb a[href*=\"/manga/\"]").first?.normalizedText, !title.isEmpty else {
            throw ProviderError.invalid("Chapter page did not contain the series title in the breadcrumb")
        }
        return ChapterData(chapterId: chapterId, seriesSlug: slug, seriesTitle: title, images: sources.map { ChapterImage(url: $0) })
    }

    func chaptersNewestFirst(_ slug: String) async throws -> [String] {
        try Self.parseList(try await http.send(HTTPRequest(URL(string: "https://yakshacomics.com/manga/\(slug)/")!)).data)
    }

    // Each chapter row's own link names the chapter (its last path part, as the reader's address
    // uses it). The web version's pattern read the number after "Chapter" instead and, for a
    // titled chapter ("Chapter 3 - Ashen City"), ran on into the next rows: chapters went
    // missing and the oldest became a number from elsewhere on the page.
    static func parseList(_ data: Data) throws -> [String] {
        let origin = URL(string: "https://yakshacomics.com")!
        var chapters: [String] = [], seen = Set<String>()
        for link in try HTMLDocument(data: data).select("li.wp-manga-chapter > a[href]") {
            guard let href = link["href"], let id = Web.resolve(href, origin)?.path.split(separator: "/").last.map(String.init), !id.isEmpty else { continue }
            if seen.insert(id).inserted { chapters.append(id) }
        }
        return chapters
    }
}

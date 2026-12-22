# Manga Reader apps

ReadingSession owns the reader document: chapter loading/retries, exact page publication,
reader priority, chapter/document index translation and progress. ReaderScreen renders
that session through StripReaderView and forwards viewport events. Library.recordPosition
updates logical progress and the exact resume position together. Navigation captures the
screen and checkpoints Library as one operation; app lifecycle code does not order writers.


Seven native iPhone apps, one per site: Asura, Scythe, Yaksha, QiScans, Lua,
EzScans and Violet. UIKit and Swift 6, iOS 26, no WebKit. One Xcode target and one
codebase build all seven; the site is chosen at build time (`ReaderProvider` and
`ReaderOrigin` in Info.plist, from `providers.json` through
`scripts/build-guest.py`). Never copy app logic per site. Shared parts (live screen
stack, image pipeline, strip reader, HTTP client and cookie jar, durable files,
background downloads, libxml2 HTML, FrameMonitor, test hooks) come from NativeKit,
vendored in `Kit/`; see the [NativeKit guide](../../../../ios-tools/native/README.md).

Restoration captures the current reader and Home viewport before navigation and
background suspension, including movement that has not settled. Per-series resume and
navigation use the same captured chapter/page point, zoom and horizontal pan. Page aspect
and zoomed document margins survive relaunch; pending placement waits for a valid inner
viewport. Catalog/routes/positions are drained with the navigation snapshot. Save timing
uses existing events, with no higher-frequency timer.

## What the apps do

The owner's checklist, with test series and sites, is [test.txt](../../test.txt).

Cover decoding prioritizes visible cards, then cached covers ahead in catalog
order within a 64 MiB budget. The asynchronous disk scan revisits the current
visible frontier when it finishes, even if activation already scanned past it.
Repeated visibility/catalog updates do not restart completed warming.

Home
- One card per series: the site's whole catalog, latest updates first. The phone's
  copy shows at once; the site is asked again in the background (at launch, on
  return to the app after 5 minutes, with a pull, and by iOS's background app
  refresh). Cards on screen stay where they are.
- A card has the cover, up to five newest chapters and "First chapter" (asked for
  because the app has no address bar). Chapter colours: read (purple), partly read
  (pink), unread (white), locked (amber, with a lock and the time until it unlocks,
  updated every minute).
- Tapping the cover resumes: a partly read chapter at its saved page, a finished
  one at its last page (so the next chapter follows on), a series never started at
  its first chapter. The one saved position per series always wins.
- Tapping a chapter: the saved chapter opens at its saved page, an older (read) one
  at its last page, a newer (unread) one at its top. Locked chapters do not open.
- The end of the list shows "Loaded N of M series" and, while the PC answers,
  **Load** and **Save**.
- Above the first card, while the Hetzner search service answers and its language model says hi,
  a search box ("Search for…"; no button). Enter sends the text and the catalog's titles to that
  service (server/README.md, "Home search"); the series its model thinks were meant move to the top,
  best first, each with its confidence as a percentage at the card's top right ("95%"), the
  rest following in their usual order without one, and Home shows the top. A spinner shows
  meanwhile; a new Enter replaces a running search. Emptying the box (or Enter with nothing
  typed) restores the usual order and the place Home was at before searching. A failed search
  changes nothing. The box appears and disappears without moving the cards on screen; the
  keyboard closes on Enter, when the list is dragged and when the box is emptied. The shown
  result and the place before it come back after a relaunch. `HomeSearch` (MangaLibrary) is the state machine: hidden,
  ready, searching, showing; an answer for anything but the current request is ignored.

Reader
- The series as one vertical strip: the chapter opened, then each newer chapter
  appended immediately when cached (exactly once; never older ones). Uncached
  preparation covers the visible current/next pair. Next follows the site's list
  order, not chapter numbers.
- When scrolling settles, the page at the screen's centre is the series' progress;
  the exact point (that page and how far down it) goes to `positions.json`.
  Opening a chapter at a saved page puts that page's top at the top of the screen;
  reopening a series from Home at the page it was left on, or a relaunch, returns
  to the exact point.
- Saved chapters and lists open without the network. The chapter list is asked for
  once the chapter is on screen, again every 5 minutes while the newest listed
  chapter is read (a reader can stay open for days), and on return to the app. A
  failed list or newer chapter is retried after 15 s.
- A failure names the chapter and the concrete reason: an unavailable chapter says
  `Chapter 18.1 unavailable (missing, locked or paid)`; a failed request says
  `Failed to load Chapter 18.1: HTTP 403 from luacomic.org: …`, a parse error
  (`Chapter page did not contain the site's chapter data`) or the transport error,
  then retries in 15 s. Pages that fail to load show `Page N failed: <reason>.
  Retrying…`. The reader does not skip to a later chapter; the footer and message
  text are also in `debug-state.json`.
- Half a screen of space above the first page and below the last. Pinch or double
  tap zooms; the back swipe is off while zoomed. The screen does not lock while
  reading.
  The same strip and image slices stay attached throughout a pinch. Sharper decodes,
  newly appended pages apply afterward, preserving the anchor. Decoder-measured boxes
  stay fixed through image arrival and sharper decodes.

Navigation: no bars. The left edge goes back (to the same Home, at once), the right
edge goes forward to the screen last left. The whole stack, both directions, comes
back after a relaunch.

There is no server history, tracking, provider login, search, settings or icon
artwork (iOS supplies its standard fallback icon).

## Modules

The code is three Swift modules. A release build optimizes each module as a whole, so one big
module re-optimized everything on every edit, on one core. Now an edit to a function body
recompiles only its own module, and independent modules optimize in parallel.

| Module | Folder | What | Imports |
| --- | --- | --- | --- |
| `MangaSources` | `Core/Sources/MangaSources` | The sites: admission and pacing, background transfers, the seven providers. | Kit |
| `MangaLibrary` | `Core/Sources/MangaLibrary` | Reading state, saved chapters and lists, downloads, the catalog walk. | `MangaSources`, Kit |
| `MangaReader` (app target) | `MangaReader/` | The UIKit screens and the app object only. | both, Kit |

`Core/` is a local Swift package in `MangaReader.xcodeproj`, like `Kit/`. Measured November 11
(Asura, unsigned release device build on the Mac). The ios-push case is a fresh build folder
with a warm compile cache.

| Edit (a function body) | Before (one module) | After |
| --- | --- | --- |
| A screen (`HomeScreen.swift`) | 35 s, ios-push 52 s | 15 s, ios-push 28 s |
| A site (`Providers.swift`) | 39 s, ios-push 52 s | 24 s, ios-push 33 s |
| The library (`Library.swift`) | 40 s, ios-push 51 s | 24 s, ios-push 36 s |
| A new declaration in `MangaLibrary` | ios-push 52 s | ios-push 43 s (it and the app target) |
| Nothing cached (cold) | 85 s | 93 s |

Rules that keep it fast:

- New code that does not need UIKit goes into a `Core` module, not `MangaReader/`. Do not move
  code back into the app target or merge modules.
- What another module uses is `public`, with an explicit `public init` where it is built
  elsewhere (Swift's memberwise initializer is never public). Mark an actor's `let` that
  others read `nonisolated`.
- Changing a function body rebuilds one module. Adding or changing a declaration rebuilds
  that module and the modules importing it. Keep the imports one-way:
  `MangaSources` ← `MangaLibrary` ← app.
- Split a module that grows past about 3,000 lines along its dependencies.
- `scripts/test.sh` builds the two modules separately with `-enable-testing`; `Tests/` use
  `@testable import`. QA overlays (`build-reader-qa.py`) build them testable too.

## Code map

| Path | What it owns |
| --- | --- |
| `MangaReader/AppDelegate.swift` | Launch, the background app refresh task (`<bundle id>.refresh`, earliest 20 minutes after leaving), background URLSession events, the dark window. |
| `MangaReader/AppController.swift` | The app object: data folder, site HTTP client (the site's origin as Referer, cookies), provider, image pipeline (192 MB, 6 decodes), screen stack (`navigation.json`), lifecycle hooks, simulator test-hook actions, the one-time `views.json` migration. |
| `Core/Sources/MangaSources/Providers.swift` | The seven sites: catalog pages, chapters, chapter lists, first chapter. |
| `Core/Sources/MangaSources/Site.swift` | Shared provider admission, pacing, concurrency, quota headers and durable cooldowns. |
| `Core/Sources/MangaSources/SiteTransfers.swift` | Durable, sequential background image handoff through the same provider gate. |
| `Core/Sources/MangaLibrary/Downloads.swift` | `MetadataQueue` (screen work before background work), `ChapterSource` (saved chapters and lists first, the site when needed), `ImageFiles` (the only owner of image bytes; cover rechecks). |
| `Core/Sources/MangaLibrary/Library.swift` | The catalog walk, the download plan, pruning, page sizes recorded from images, positions, the hand-off to iOS's background session and background refresh. |
| `Core/Sources/MangaLibrary/HomeSearch.swift` | Home search: the `HomeSearch` state machine, `SearchOrder`, `PCSearch` (the Hetzner search service, direct public route through `PCRoutes.publicSlow`). |
| `Core/Sources/MangaLibrary/Store.swift` | Reading progress (`database.json`), saved chapters and lists (`chapters/`), `withNewerChapters`, the catalog as last seen. |
| `MangaReader/HomeScreen.swift` | Home: the search box, cards, chapter colours and taps, status line, Load/Save. |
| `MangaReader/ReaderScreen.swift` | UIKit viewport and session binding. |
| `MangaReader/ReadingSession.swift` | Reader document, preparation/retries, priority and progress/resume mapping. |
| `MangaReader/PCSave.swift` | The PC Load/Save client and the PC's address/key (shared with search). |
| `Core/Sources/MangaLibrary/PCRoutes.swift` | Home-first routes for PC Load/Save and CA trust; the direct public HTTPS route for Home search. |
| `Core/Package.swift` | The `MangaSources` and `MangaLibrary` modules (see Modules). |
| `Kit/` | Vendored NativeKit. Do not edit here (see Rules). |
| `Resources/Info.plist` | The shared Info.plist; the builder sets `READER_PROVIDER`, `READER_DISPLAY_NAME` and `READER_ORIGIN` from `providers.json`. Background fetch, the refresh task ID, local network access for the PC. |
| `Resources/Native/` | Private, ignored `BackupConfig.json` and `LocalCA.cer`, bundled as `Native/`. |
| `providers.json` | The seven apps: builder argument, product name, display name, bundle ID, site key, origin. |
| `scripts/` | `build-guest.py` (builder), `build.sh`, `deploy.py`, `renewal.py`, `test.sh`. |
| `Tests/` | `MangaTests.swift` with saved site responses in `Fixtures/`; `test_signing_lock.py`. |

## Apps and identities

| Builder argument | iOS name | Site key | Installed bundle ID |
| --- | --- | --- | --- |
| asura | Asura | asurascans | com.visar.AsuraReader.paid |
| scythe | Scythe | scythescans | com.visar.ScytheReader.paid |
| yaksha | Yaksha | yakshacomics | com.visar.YakshaReader.paid |
| qiscans | QiScans | qimanga | com.visar.QiMangaReader.paid |
| lua | Lua | luacomic | com.visar.LuaReader.paid |
| ezmanga | EzScans | ezmanga | com.visar.EzMangaReader.paid |
| violet | Violet | violetscans | com.visar.VioletReader.paid |

The site key names the site in reading progress and in the PC's files. The product
name (`AsuraReader`, ...) names the data folder. Changing either orphans the
phone's data, so neither changes.

## Sites

All site requests send the site's origin as Referer. Metadata waits up to 60 s
without data for Lua and Scythe (cold origin work can exceed 20 s), 20 s elsewhere.
Metadata has a 120 s resource deadline; image requests keep 20/90 s deadlines. Reads retry on lost connectivity and on 408, 429 and 5xx (honouring
Retry-After), backing off from 1 s to 30 s. An entry the site sent incomplete is
skipped, not the whole page (one QiScans series without a cover once stopped every
catalog walk). Asura, EzScans and QiScans give page sizes; Lua, Scythe, Yaksha and
Violet do not. Site sizes are hints only: ImageIO measures the actual canvas and
applies EXIF orientation before a page box is published.

- **Asura** (JSON API, `api.asurascans.com`). URL slugs carry a rotating hex
  suffix (`-[0-9a-f]{8}`); the series identity drops it, and `routes.json` keeps
  each series' current slug for requests. Covers use the `-400.webp` variant. The
  last catalog page omits `has_more`: paging stops unless it is true. A catalog
  entry can lack `latest_chapters` (no chapters). Chapter lists are edge-cached for
  an hour, so they are asked with a unique `nocache=` query; the API answers a
  cache miss in about 0.1 s. Premium chapters are locked until
  `early_access_until`; a chapter answering `is_locked` is unavailable.
- **EzScans and QiScans** (one JSON API: `vapi.ezmanga.org`, `api.qimanga.com`).
  60 requests a minute per address, then 429 with a wait of up to a minute for
  every request, the chapter being opened included. Catalog: latest updates (50 a
  page), then the whole catalog (100 a page); `perPage=1000` answers 400. A chapter
  with a price is locked until `becameFreeAt`; a chapter answering `isFree: false`
  or `requiresPurchase: true` is unavailable. The first chapter is one request
  (`sort=asc&perPage=1`).
- **Lua** (JSON API, `api.luacomic.org`; chapters from the website's pages).
  Needs its real Referer (403 otherwise). The API answers a query it has answered
  before (for anyone) at once and others in 5 to 25 s. Catalog: the newest 100,
  then the whole catalog in one answer (offset pages repeat and skip series that
  share a sort key). Lists use one representation of 1000 rows per page in both
  foreground and background, avoiding speculative duplicate queries on opening.
  Chapter pages are Next.js: the app decodes the React Server Components
  `self.__next_f` stream and reads the chapter's own `chapter_data.images` and
  `series.title` (resolving `$row` references; decimal chapters such as
  `Chapter 18.1`/`chapter-18-1` and one-page chapters work), not the rendered
  HTML markup.
- **Scythe** (WordPress, MangaReader theme, parsed with libxml2). Never
  cache-bust: the origin renders an uncached page in 6 to 85 s (its feed and REST
  API took over 40 s), so only Cloudflare-cached pages are read. The cached series
  page can lag; the first Latest Update page is purged on publish, so its newer
  chapters go in front, joined through each chapter page's `prevUrl` when the gap
  is larger (at most 10 steps or 10 s). A list with a hole is never returned; the
  cached list is, and the next refresh retries. Later home pages' edge copies can
  be weeks old.
  Chapter IDs are `<series>-chapter-<n>[.m][-k]` (`-chapter-194-2` is 194).
  Coin-locked chapters carry `center-lock`. Pages come from the `ts_reader.run`
  JSON script's default source, read from inline scripts or base64 `data:` URI
  scripts with a balanced JSON scanner; the series title comes from the `.allc`
  link in the DOM (not HTML regexes). Until November 2026 the script was a base64
  `data:` URI; since then it is inline (as on Violet), and its images are on the
  website itself (`/wp-content/uploads/`, the website's budget) instead of
  `i*.wp.com`. Both forms are read (`Web.readerData`). On November 19, 2026 home,
  series and chapter pages answered `cf-cache-status: DYNAMIC` in 0.5 to 1.2 s;
  the no-cache-busting rule stays until slow origin renders are shown to be gone
  for good.
- **Yaksha** (WordPress, Madara theme). A missing chapter answers 200 with the
  series page: it counts as unavailable (the body is `manga-page` without
  `reading-manga`). Pages are `img.wp-manga-chapter-img` elements in the DOM and
  the series title is the `/manga/...` breadcrumb link, read with libxml2 rather
  than regex. The list is each chapter row's own link (reading the number after
  "Chapter" lost titled chapters such as "Chapter 3 - Ashen City" and decimal
  ones such as `chapter-1-1` in 18 of 62 series).
- **Violet** (WordPress, MangaReader theme; `violetmanga.com`, formerly
  `violetscans.org`, whose site key the app keeps). Every page is sent
  `Cache-Control: no-store`, which is why the Safari version could not keep it; the
  app reads pages itself, so it does not matter. Catalog: the home page's Latest
  Comics (pinned series, then the 25 newest), then the same list's "load more"
  (`POST /wp-admin/admin-ajax.php`, `action=load_more_manga_posts&page=N`, 12 comics
  a page from page 2; page 1 repeats page 2; novels load through another action).
  Past the last page the site answers `{"success":false,"data":"No more posts"}`;
  that or a short page ends the catalog, and a failed request throws (ending the
  walk on one would drop every series not yet read). A chapter is its address's own
  path part (`<series>-chapter-<n>`). Pages come from the inline `ts_reader.run`
  default source; the title from `HISTORY.push`'s JSON (or the `.allc` link); both
  script JSON and HTML are parsed structurally, not by regex. A coin-locked
  chapter's page shows the `.lock-status` element (unavailable); in the series
  list it has no link (a purchase dialog) and is left out; on Home its row carries
  `fa-coins`.

### Request budget and queue

`SiteClient` and one shared `RequestLimiter` gate **all** provider traffic: catalog,
chapter/list metadata, visible and prepared images, cover validators and background
URLSession downloads. API/website aliases share a budget. A separate CDN gets a
separate host budget; images on the website itself (including Violet covers) spend
the website's budget. PC Load/Save stays independent.

Starting ceilings (requests in a rolling minute / background share / concurrent
requests; the table also lists each concurrency cap):

| Provider | Requests per window | Background | Concurrent |
| --- | ---: | ---: | ---: |
| EzScans, QiScans | 57 per 30 s | 51 per 30 s | 2 (1 background) |
| Lua, Violet | 150 per 60 s | 135 per 60 s | 2 (1 background) |
| Asura | 150 per 60 s | 135 per 60 s | 3 (2 background) |
| Scythe | 72 per 60 s | 64 per 60 s | 2 (1 background) |
| Yaksha | 96 per 60 s | 86 per 60 s | 2 (1 background) |
| Lua, Asura, Qi, WordPress image CDNs tested below | 210 per 60 s | 189 per 60 s | 3 (2 background) |
| EzScans image CDN | 160 per 60 s | 144 per 60 s | 3 (2 background) |
| Other image CDNs | 120 per 60 s | 90 per 60 s | 3 (2 background) |

The Ez/Qi window is measured: responses reset from 0 to 59 remaining after 30
seconds; exhausting 60 requests returns 429 with Retry-After 30. The app uses
95% of that quota. Other values are ceilings below bounded measured throughput,
not claims about undocumented provider quotas. Admission
spaces starts across the window instead of spending the budget in one burst.
Queued reader work goes first and can use the reserved allowance; promotions wake
the existing waiter without restarting a transfer or polling. A response's numeric
`X-RateLimit-*` / `RateLimit-*` headers can reduce the ceiling and stop the whole host
when remaining quota reaches zero. A 429 reduces the ceiling further. After five minutes without a throttle,
successful traffic restores at most 10% of the allowed ceiling per window; this
recovery persists and never exceeds the advertised quota or configured limit. Retry-After
(seconds or HTTP date) is honoured in full, including waits longer than two minutes;
429s without it back off from one to fifteen minutes. Service failures and Cloudflare
403 responses also hold the shared gate. Every retry reacquires admission.

The small `request-limits.json` journal records admissions, learned ceilings and
cooldowns before issuing a request, so relaunch/reboot cannot reset the request window or
forget a provider's wait. Successful responses without state changes do not
rewrite/fsync the same journal a second time. Quotas, throttles, recovery and
background reservations still persist immediately. Background work keeps its plan in `background-images.json`
and hands iOS **one** admitted download at a time with `earliestBeginDate`. Its
completion records the provider response before the next admission. This prevents
an old 400-item handoff from bursting after iOS defers the session. Reclaiming the
session removes future reservations while preserving actual requests/cooldowns.
Existing background session identity and current/next cache retention are unchanged.

The November 6 PC pass reused the earlier browser evidence and measured full
responses with the app's Referer. Lua and Violet each completed 165 reads in about
60 seconds; Asura did so in 58 seconds (cache hits). Scythe took 126 seconds and
Yaksha 92 seconds for the same count; these are latency-limited lower bounds.
EzScans and QiScans hit the explicit 60/30-second throttle and stopped on their
first 429. Image-host probes completed 73–160 actual downloads before their
64 MiB/time/request bounds, with no throttles. No challenge was bypassed and no
retry was made inside Retry-After. Results and limits are in
[`provider-limits-20261106.json`](Tests/Fixtures/provider-limits-20261106.json).
Cache-hit samples and a bounded run cannot establish an exact unknown quota;
the common gate still honours headers, errors, aliases and persisted cooldowns.

`MetadataQueue` runs up to six pieces of work for the screen at once. Background
work runs two at a time, with chapter/list preparation before catalog pages.
Queued background metadata waits until the visible reader's current and next
chapter metadata and images are ready. Background work the screen then asks for
becomes urgent. List pages are asked
four at a time for the screen, one at a time in the background.

Opening a series never started asks only for its first chapter (from a kept list,
else the site's first chapter where the site can say); the list follows once the
chapter is on screen.

## Data on the phone

Everything is in `Library/Application Support/<product name>/shared/`, the folder
the earlier web version used, so its data carried over. Every change is written
atomically when it happens.

- `database.json`: reading progress, one position per series (`provider` +
  `"\0"` + series identity), the page index and page count. Version 1, schema 3
  (`progress-schema-version`), with the v1-to-v3 migrations; the PC keeps the same
  shape. Its `tokens` rows are legacy and kept untouched. A file that cannot be read
  is set aside as `database.unreadable-<time>.json`, never overwritten.
- `positions.json`: the exact point per series (chapter, page, fraction).
- `navigation.json`: the screen stack (Home's entry keeps its anchor and, while a search is
  shown, the result and the anchor before it). `views.json`, the web version's, is read
  once when `navigation.json` does not exist yet.
- `request-limits.json` (rolling request history, provider cooldowns and learned ceilings),
  `background-images.json` (the bounded pending background image plan).
- `catalog.json` (the catalog as last seen), `routes.json` (current slugs),
  `cookies.json`.
- `chapters/<sha256(key)>.json`: a chapter's pages (with sizes once known) or a
  series' list, under the web version's keys (`["<series>","<chapter>"]`,
  `["chapters","<series>"]`). A list file's date is when the site last gave it, so a
  relaunch does not ask for every list again.
- `images/` and `covers/`: `<sha256(url)>`, complete only once its `.mime` marker
  exists; decoder dimensions are in `<file>.dimensions`, and a cover's validators
  are in `<file>.check`.
- `debug-state.json`: written whenever the app leaves the screen (see Inspect).

## Catalog, downloads, covers and pruning

The preparation order is the owner's explicit contract. Home prepares metadata
and image bytes only for touched series' current and immediate next chapters.
Untouched series download covers only. Completed current chapters reopen at the
last page, with the immediate next chapter already prepared. In a reader,
the current image comes first, then the remaining current-chapter images, then
the next chapter. The visible chapter overrides that same series' saved pair while scrolling;
the old pair retires into grace without waiting for progress to settle. Other
entries resume background preparation after that reader's work is ready. Cached work is reused and promoted when needed. Page dimensions
are obtained before its box is published; decoded pixels fill the reserved box
without stretching or loading-time geometry changes.

- The catalog walk: a full walk (up to three pages in flight; at its end, series
  the site no longer lists go) when the phone's catalog is empty, incomplete or a
  day old; otherwise pages from the newest until one changes nothing. A series seen
  twice in one walk (latest updates, then the catalog) merges its new chapters into
  the first row, up to five.
- Only touched series prepare their current and next chapters. Home refreshes
  their chapter state so newly available next chapters prepare promptly. Retired
  downloaded pages expire after 24 hours; expiry persists across relaunch/reboot.
  Replanning never extends it, and open readers do not pin old chapters forever.
  The initial migration removes untouched-series page downloads immediately and
  gives existing touched-series history one 24-hour grace. Covers, positions,
  progress and chapter metadata remain. Retired chapters are never downloaded.
  Once the current chapter is finished, next downloads first.
- Order: pages on screen first (shared per image, dropped when nobody waits); then
  the plan: the chapter being read from the page on screen, then its next; then
  every catalog cover; then every started series, the most recently read first;
  with no chapter downloads for untouched entries. Unrelated entries wait while
  the reader's pair is incomplete.
  Planned files download three at a time, one while pages on screen load; a failed
  one waits 15 s, doubling up to 10 minutes.
- A new chapter is noticed as soon as Home's catalog or a chapter list shows it.
  A Home row extends a kept list when it continues that list exactly for at least
  two chapters, so a new chapter is known before its list request returns. Started
  series' lists are asked again when older than 15 minutes.
- Leaving the screen hands up to 400 unfinished planned files to iOS's background
  session (`<bundle id>.images`), which carries on while the phone is locked or
  the app is away; they are taken back on return. iOS's background app refresh
  reads the newest catalog pages and hands off the chapters they reveal.
- Pruning: page images outside the plan are deleted once no reader holds them
  (readers kept for going forward hold their chapters). Reading progress, saved
  chapter files and lists stay. Covers are never deleted.
- Covers download ahead of Home's background chapter bytes in catalog order.
  An active reader's current/next pair still goes first. Cover files are never
  pruned, even when their chapter or catalog entry leaves the active plan.
  `CoverImages` prepares visible covers first, then covers ahead in list order,
  one at a time at utility priority. It retains up to 64 MiB of ready cover
  pixels and pauses ahead decoding when full; moving the viewport frees the
  passed part. Originals remain downloaded regardless of decoded-cache eviction.
  A cover on screen not asked about for six hours is asked again, lazily,
  one at a time, behind everything else, with a conditional request (ETag,
  Last-Modified; a cover from before validators were kept uses its file's date).
  All seven sites answer 304 with no bytes when it did not change. Only new bytes
  replace the file, and the card shows them in place.

## Preparation work and CPU cost

Image completion updates measured dimensions for every page sharing that file
and advances the existing queue. It does not replan the catalog. A reader moving
within its chapter changes only its small current/next priority list; saving an
ordinary page position does not invalidate preparation. Catalog/progress chapter
changes and new metadata still rebuild the structural plan.

Image completion/missing-file knowledge is indexed for the process lifetime and
updated by commits/invalidation. Background downloads advance through a cursor;
reader priority is separate from the catalog array. Chapter manifests use a
32 MiB cost-limited memory cache rather than clearing all entries after 64.
Missing chapter/list metadata is indexed until saved, and filename hashes use
a cost-limited cache without a full-clear threshold. Notification registrations
are owned by their screen/model and unregister on release. The audit also checked
provider parsing, request budgets, image decode scheduling, durable state writers
and navigation/restoration paths.
Geometry publication examines only the unpublished tail. Retries, durable saves,
current/next retention and the download/preparation order stay in force.

`Library.debugState` records full-plan and reader-priority counts. Image state
records filesystem probes and queue position. Native tests exercise a 5,000-page
catalog with repeated completions/page changes and verify that those events do
not rebuild the full plan or repeatedly probe missing files.

## Restore and the main thread

These are the owner's requirements; NativeKit's guide has the shared mechanics and
how to measure them.

- The first frame after a relaunch is the screen as it was left. Covers and pages
  on the phone decode before it (NativeKit's restore mode,
  `ImagePipeline.beginRestore`), Home goes straight to its anchor, the reader lays
  out its saved chapter at once, and the screens below are built while the top one
  shows, so going back finds them complete.
- Nothing moves while images load: page sizes are known before a chapter is laid
  out, measured from the image decoder and persisted in the chapter file.
  Pages with unknown geometry wait offscreen; exact boxes append in order.
  No estimated-height placeholder is published. Failed downloads or unreadable
  cached bytes retry automatically; existing boxes do not change.
- The main thread only shows. Catalog pages are merged, compared and turned into
  chapter rows off it (`Library.step`); the download plan is worked out off it from
  a snapshot (`Library.plan`); file names (SHA-256 of URLs) and site dates are
  computed once each; Home under a reader does not redraw its cards; a newer catalog
  waits while Home's cards move (setting the offset would stop a fling).
- Images decode off the main thread: those on screen first at high priority, those
  ahead at low priority two at a time (a 57 MB page decoding ahead must not take
  the cores the screen needs). Tall pages are drawn in slices made display-ready off
  the main thread.
- FrameMonitor counts frames over 25 ms while scrolling, with the spans of app code
  in them (`home.cell`, `reader.settle`, ...). The goal is none. On 2026-10-13
  Asura, EzScans, QiScans and Scythe had none on Home and in the reader; Lua's one
  and Yaksha's three were 17000-pixel pages appearing, since drawn in slices
  prepared off the main thread.

## PC Load/Save and Home search

Save replaces the PC's copy of this site's reading state with the phone's; Load
replaces the phone's positions for this site with the PC's, even if older. Other
sites' positions and the `tokens` rows stay. Load rejects a save holding another
site's positions or a repeated series; an empty save is a valid Load. Nothing is
automatic: no merging, polling or background backup. The controls show only while
the PC answers. The server is in [server/README.md](../../server/README.md).

Search (Home's box) uses the same key, but it is served by Hetzner directly
(`manga-search.service`, behind `https://pc-apps.veron3.space/manga`) and does not
depend on the PC or the home network. `PCRoutes.publicSlow` sends its two long
requests to the public HTTPS route once, never to the home address and never
gated on Load/Save's PC status: 100 s for `/status`, 140 s for a search. So search
works on any network that can reach Hetzner (the path falls back to nothing; it
never tries a foreign `192.168.1.197`). A missing HTTPS `publicURL` hides search.

Load/Save still asks the PC at home first and then through its public route, the way
Guidance does (`PCRoutes` in MangaLibrary): `https://192.168.1.197:7711` for 2 s, and on a
transport failure `https://pc-apps.veron3.space/manga` (Hetzner, see environment
`services/hetzner-pc`, "pc-apps") with the system's certificate trust. Home is then
skipped for 45 s. An HTTP status from either address is final, and a Save is sent
once, to the address that just answered the status request. The same key goes to both.

The app reads the addresses and key from the ignored
`Resources/Native/BackupConfig.json` (`url`, `publicURL`, `key`) and trusts the PC's
mkcert CA from `Resources/Native/LocalCA.cer` for the home address only; without the
file there are no PC controls or search, without `publicURL` none away from home and
no search. Built apps contain the key: never publish or share them.

## Build, test, deploy

Mac and phone access: [mac-access.md](../../../../../environment/mac-access.md)
(`ssh mac`). If Ethernet `192.168.1.198` does not answer, ssh and `deploy.py` reach
the Mac through its Wi-Fi automatically;
`/home/visar/Documents/environment/mac-access/mac-connect --check` shows why. The
Mac mirror is `/Users/visar/Developer/manga-reader/apps/ios` for all seven apps.

Routine delivery from this PC uses the durable queue. Submit provider changes first,
then sanity-check the virtual iPhone; installation never launches the product app:

```sh
ios-push manga-reader:lua
ios-push manga-reader:violet
ios-push status JOB
```

Shared changes go to all seven apps. The lower-level deployment commands remain for
diagnosis, one app at a time:

```sh
python3 apps/ios/scripts/deploy.py sync asura     # rsync apps/ios to the Mac mirror (--delete)
python3 apps/ios/scripts/deploy.py build asura    # signed build on the Mac, attached; records its inputs
python3 apps/ios/scripts/deploy.py install asura  # checks, installs over the app, approves it for renewal
python3 apps/ios/scripts/deploy.py launch asura
```

`status` shows the build log's tail; `check` runs the install checks without
installing. The ignored `deploy.local.json` holds `host`, `knownHosts`, `guiUid`
(501), `signingTeam` (paid team `65U58U86DD`), `device` (the phone,
`00008101-000639912881401E`) and `bundleSuffix` (`.paid`). Output example:
`build/asura.paid/Release-iphoneos/AsuraReader.app`.

The build enters GUI UID 501 with `sudo launchctl asuser`, drops back to that user,
and supplies signing team, bundle suffix and device. It creates no LaunchAgent; keep
SSH attached until it reports BUILD SUCCEEDED. The builder checks the display name,
provider, bundle identity, absence of icon declarations, complete signature,
profile team and that the phone is in the profile. Install also checks every
bundled `Native` file's hash (the PC's address, key and CA) and the bundle ID. A
signing lock (`~/Library/Caches/ios-app-refresh/signing.lock`, shared with renewal)
refuses overlapping builds.

All seven providers compile the same sources under one Swift module name
(`PRODUCT_MODULE_NAME = MangaReader` on the app target) into one shared
`build/DerivedData/shared` and `build/shared` product directory; each finished bundle
is cloned to its provider's own `build/<provider><suffix>/` path. After a shared change
only the first provider of a batch compiles: on the Intel Mac a following provider took
16–18 s instead of 47 s (unsigned, same edit). Set the module name only on the app target;
a command-line/xcconfig setting would also rename the NativeKit package modules.

Tests:

```sh
bash apps/ios/scripts/test.sh   # this PC: Swift 6.2.4 for Linux, ~19 s (the Mac took ~36 s)
npm run test:ios:signing   # the builder's signing lock (this PC)
npm run test:server        # the PC server (this PC)
```

`scripts/test.sh` checks all seven providers against saved responses
(`Tests/Fixtures`), the reading state's
format, migrations and rules, and the request budget. It uses Swift 6, matching
the product target, and copies sources into an isolated temporary snapshot before
compilation so later edits/syncs cannot change inputs halfway through a check.
It runs on this PC (ios-tools native/README.md, "Logic tests on the PC"). On Linux one
check is skipped: the image decoder's canvas and EXIF orientation use Apple's ImageIO, so
after changing `ImageDimensions` also run it on the Mac (under `mac-workload build`).
NativeKit's own tests run from ios-tools (`native/scripts/kit-test.sh`).

Simulator, on the Mac mirror:

```sh
SIMULATOR=1 /usr/bin/python3 scripts/build-guest.py asura  # build/asura/Release-iphonesimulator, bundle ID without .paid
```

Simulator builds include NativeKit's test hooks on `127.0.0.1:8765` (see the
NativeKit guide), driven from this PC with ios-tools' `native/scripts/sim`. This
app adds two actions: `/action?name=open&series=…[&chapter=…][&image=…]` and
`/action?name=refresh[&full=1]`. NativeKit's `restore-check` (fast, coded) and
`restore-video.sh` (slow, visual) check the relaunch. Gestures, feel, frame times,
background downloads and background refresh are checked on the phone.

## Inspect on the phone

The app writes `debug-state.json` (screen stack, Home anchor, reader state,
library and pipeline counts, and FrameMonitor's "frames") whenever it leaves the
screen. Use the app, leave it, then from this PC:

```sh
../../ios-tools/native/scripts/frames com.visar.AsuraReader.paid 'Library/Application Support/AsuraReader/shared'
```

(run from the manga-reader root; `--json` for the whole report). It copies the file
with `xcrun devicectl device copy from --device <phone> --domain-type
appDataContainer --domain-identifier <bundle id> --source '<folder>/debug-state.json'`
on the Mac.

## Renewal

The seven apps renew monthly through this repository's Mac scheduler,
`com.visar.renewal.manga-reader`; see the
[renewal guide](../../../../ios-tools/renewal/README.md) and its paid-signing
lessons. `scripts/renewal.py` lists the apps and fingerprints their inputs:
`MangaReader`, the Xcode project, `Kit`, `Resources/Info.plist`,
`Resources/Native`, `providers.json` and `scripts/build-guest.py`. A changed input
(code, a re-vendored Kit, even a comment) blocks unattended renewal of every app
that uses it until that app is deployed again with `deploy.py build` and `install`,
which approve the new baseline. Approval is skipped when the inputs changed between
build and install (another sync) or when the build was unsuffixed. The seven apps
share their inputs, so a change means deploying all seven: the app the change is
about first (the owner tests each app as it appears on the phone).

The owner's delivery order is push first, then virtual-iPhone UI checks; if a check
requires a correction, push that correction before simulating again. Keep model
checks and native compilation/signing, but do not make simulator availability a
prerequisite for delivering an update.

Home search's visual check is `scripts/check-search.py --device UUID --app APP --output DIR`, run
the same way on an unsuffixed `SIMULATOR=1` Scythe build. It uses the real site and the real
search service (a few searches, a fraction of a cent) and saves a screenshot per step: the box arriving
mid-list without moving the cards (measured), the spinner, the matches at the top, the result after
a relaunch, the usual order and place back after emptying the box, the empty box at the top, and
the spinner in the box for a search typed there (only visible for a query the service has not cached).
It uninstalls the app afterwards.

The offline reader check is `scripts/check-reader.py --device UUID --app APP --output DIR`,
run on the Mac inside the shared `mac-workload simulator` guard after building with
all guests shut down. It reuses the shared iPhone, installs only the unsuffixed
simulator fixture and removes that app afterward. It checks untouched-series page cleanup,
deliberately wrong site dimensions, stable boxes through decoding/zoom and eight
cached chapters appended during an uninterrupted drag. Native model tests also cover
missing metadata lookups, observation cleanup, all EXIF orientations, persistent geometry correction, automatic cache invalidation,
reader priority and the current/next retention policy.

## Rules

- Never uninstall an app to update it: that deletes its reading progress and
  downloads. `deploy.py install` installs over it and keeps its data.
- Keep `bundleSuffix: .paid`. Without it the builder makes the registry's
  unsuffixed identities: a second app, not an update, and no renewal approval.
- Never commit `deploy.local.json`, `Resources/Native/BackupConfig.json` or
  `LocalCA.cer`, and never publish built apps (they contain the PC's key).
- Never press Save from a simulator build: it replaces the PC's copy.
- Do not edit `Kit/` here: change ios-tools' `native/Kit` and re-vendor with
  `native/scripts/vendor-kit.py` (`--check` shows a differing copy).
- Every site request goes through `SiteClient`; never bypass the budget.
- Never cache-bust Scythe; keep Asura's list bypass.
- Never change a site key or product name in `providers.json` (see Apps and
  identities).
- When copying files into an app's container with `devicectl device copy to`,
  never pass `--remove-existing-content`.

Continuous chapter loading uses the actual document end, independently of the last saved
page. It reads cached chapter manifests before any provider request and appends during a
continuous drag or deceleration. A newly cached next manifest wakes the reader directly.
Stopping a scroll only saves progress; it never decides whether a cached chapter may appear.
Home catalog updates also apply as they arrive, with no scroll-idle timer. Fixed page
geometry lets pending appends commit after a pinch even if dragging continues.

The current-and-next-chapter cache policy is intentional. Open reader chapters remain
protected while those readers are held for going forward.

The simulator CPU fixture is kept under `Tests/` and overlaid onto an exact Git
revision by `scripts/prepare-reader-qa.py`. It never enters a phone build. Build
the overlay using `scripts/build-reader-qa.py` inside the Mac build guard, then
run `scripts/check-reader-cpu.py --device UUID --app APP --output DIR` inside
the simulator guard after the product update is installed. The runner records
50,000-page work counts and process CPU time, then checks actual reader geometry,
zoom and continuous scrolling; it removes its diagnostic app on completion.

Storage cleanup runs automatically through the normal Home/reader plan, including
after app relaunch. No uninstall, container reset or external deletion is needed.

Provider xcconfigs set `READER_PRODUCT_NAME` and `READER_BUNDLE_IDENTIFIER`;
only the app target resolves them to Xcode's product settings. Global product-name
overrides also renamed NativeKit's generated Swift file lists/outputs per provider,
making compiler input/output names differ between providers. Package targets now
keep their own product names. App names, bundle IDs and storage roots stay the same.

## Explicit state transitions

Runtime workflow states and ownership invariants are catalogued in
[the shared state inventory](../../../../ios-tools/native/state-machines.json).
Tasks may publish only for their current owner. A cancelled caller releases its
own transfer lease, and callbacks from an older operation cannot finish a newer
one. Playback intent, readiness, terminal media, foreground ownership and gesture
visibility are separate machines. Recovery reuses the existing durable data and
bundle identities; it does not clear sessions, progress or caches.

# PC Load/Save and Home search

## PC Load/Save

The manga apps show **Load** and **Save** under Home's loaded count when this
server answers (`backups.mjs`, HTTPS on port 7711). The app side is described in
[apps/ios/README.md](../apps/ios/README.md#pc-loadsave-and-home-search).

- `GET /api/reader-backups/manual/manga-reader/<provider>/status` only reports
  availability; it never reads or transfers reading state.
- `GET …/<provider>` loads the saved state (404 until the first Save).
- `PUT …/<provider>` replaces it explicitly, including older, backward or empty
  progress. Malformed state (or a body over 5 MB) is rejected and leaves the file
  unchanged.

`<provider>` is the site key: `asurascans`, `scythescans`, `yakshacomics`,
`qimanga`, `luacomic`, `ezmanga`, `violetscans`. There is no automatic publishing, merging or
polling. Each provider's `manual-manga-<provider>.json` holds the current and the
previous complete snapshot. Load replaces only that provider's progress on the
phone; the legacy `tokens` rows stay local.

The service is the systemd user unit `manga-reader-backups.service` (a copy is in
this folder; chezmoi restores the installed one on a new PC). It runs
`server/backups.mjs` with the PC's mkcert certificate (`~/.local/share/mkcert/pwa`).
Data and the access key (`access-key`) live in `~/.local/share/manga-reader/backups/`
(mode 0700/0600, never in Git). The server creates the key on first start. The apps
get the PC's address and that key from the ignored
`apps/ios/Resources/Native/BackupConfig.json`, and trust the PC's mkcert CA from
`apps/ios/Resources/Native/LocalCA.cer`. Built app bundles contain the key: never
publish them. Keep that folder, key included, when moving the service to another PC;
a new key or address means updating `BackupConfig.json` and redeploying all seven
apps. The same process also answers Home search at home for older app builds; new
builds use the Hetzner search service directly.

```sh
systemctl --user status manga-reader-backups.service --no-pager
npm run backups:status   # what each phone saved (dates and counts only)
npm run test:server
```

Every response is `no-store`, and requests without the key get 401. Files are
written durably: temporary file, fsync, rename, directory fsync. This is a local-PC
backup, not protection against losing the PC.

## Home search

The manga apps' Home has a search box (apps/ios/README.md, "Home"). Pressing Enter sends what
was typed and the catalog's titles to the search service; a language model answers the titles it
thinks were meant, each with a confidence, and the phone moves those to the top.

The service runs on **Hetzner** (`manga-search.service`, `server/search-server.mjs`, listening on
`127.0.0.1:7713` only). The existing edge prefix `https://pc-apps.veron3.space/manga` routes the
two search calls straight to it (Caddy strips `/manga`), so search works on any network and does
not need the PC or the home router. The apps send the same `X-Reader-Backup-Key` as Load/Save;
the service checks it in constant time and fails closed if the key is missing. No key is in Git.
The edge allowlist is defined in environment `services/hetzner-pc/pc_apps.py`.

- `GET /api/manga-reader/search/<provider>/status` → `{"ready": true|false}`: whether the phone
  shows the box. Ready while the model answers "say hi and only hi" with "hi". A pass counts for
  five minutes, a failure for one, or until the reset time the provider names; a model known to
  be down is skipped meanwhile.
- `POST /api/manga-reader/search/<provider>` with `{"query", "titles": [{"id", "title"}]}` →
  `{"matches": [{"id", "confidence"}]}`, best first, at most 20, only ids that were sent. 400 for
  a malformed request, 503 when the model does not answer usefully. A reply that is not the
  asked-for JSON fails that search but does not take the model offline.
- **Pitfall: the titles are the site's catalog as it is, and sites list junk.** EzScans lists a
  series with an empty slug; when one bad entry made the whole request a 400, EzScans' search
  failed every time while the other six worked (November 21). Entries no search can use (empty
  id, blank title, too long, a repeated id) are now left out; only a request with nothing usable
  is a 400. Validate per entry, never per request, for anything taken from a site. The log line
  of a refused request carries its reason (`journalctl -u manga-search`).
- The same query (trimmed, lower case) on the same set of titles is answered from a durable
  cache (500 entries, `/var/lib/manga-search/cache.json` on Hetzner; written atomically) without
  asking a model. Titles are sorted before the prompt, so catalog order does not matter.

### Model (DeepSeek V4.1 Flash, no reasoning)

`SEARCH_MODELS` in `search.mjs` is one model, on the owner's OpenCode Go plan:
**`opencode-go/deepseek-v4.1-flash` with `reasoning_effort: "none"`**, over OpenCode Go's direct
OpenAI-compatible HTTP API (`https://opencode.ai/inference/go/openai/v1/chat/completions`). This is
the same transport used by `eb1-linux/battle-ai/eb_ai/opencode_transport.py`: `reasoning_effort`
`none` avoids reasoning tokens (high emits 7k-10k reasoning tokens and took 156 s in EB), the
gateway accepts it even though OpenCode's CLI rejects the `#none` variant, and a stable
`x-opencode-session` header per purpose (here per provider) keeps prompt prefixes cacheable. A
generic short 429 is retried on the same session with bounded backoff; a provider limit (including
`retryAfterMs` or a long `Retry-After`) sets the offline/retry time. Search measured about 1 s
for the status check and a small catalog against the live API.

The API key is read from `OPENCODE_API_KEY` (the Hetzner unit gets it from
`/etc/manga-search.env`, mode 0600, with `MANGA_SEARCH_ACCESS_KEY` too), or
`OPENCODE_API_KEY_FILE` / `~/.local/share/manga-reader/search/opencode-go.key`, or the PC's
existing OpenCode credential store (`~/.local/share/opencode/opencode.db`, read-only, the same
login T3 Code/OpenCode use). On the PC, `manga-reader-backups.service` uses that same model
code, so no stripped OpenCode server is needed; the old `manga-search-opencode.service` is
retired.

### Hetzner deployment and checks

The code is in `server/search.mjs`, `server/search-server.mjs`, `server/durable.mjs`; the unit is
`server/manga-search.service`. Install/update with:

```sh
server/deploy-hetzner.sh                    # code + unit + restart; requires /etc/manga-search.env
server/deploy-hetzner.sh --install-secrets  # first time: write /etc/manga-search.env from this PC's keys (never printed)
cd ../../environment/services/hetzner-pc && python3 pc_apps.py install edge && python3 pc_apps.py check
```

```sh
ssh erdal@157.90.28.14 'systemctl status manga-search --no-pager'
ssh erdal@157.90.28.14 'journalctl -u manga-search -n 50 --no-pager'
curl -sS -H "X-Reader-Backup-Key: $(cat ~/.local/share/manga-reader/backups/access-key)" \
  https://pc-apps.veron3.space/manga/api/manga-reader/search/asurascans/status
npm run test:server   # Load/Save, search state/cache, direct DeepSeek HTTP model and the Hetzner server
```

The state directory `/var/lib/manga-search` (mode 0700, user `mangasearch`) holds only the
disposable search cache; no reading state is on Hetzner. Built app bundles contain the access
key: never publish them.

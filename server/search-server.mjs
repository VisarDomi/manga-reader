#!/usr/bin/env node
// Hetzner Home search service (manga-search.service): HTTP on loopback behind Caddy's HTTPS edge.
// The seven manga apps reach /manga/api/manga-reader/search/<provider>[/status] on any network
// through pc-apps.veron3.space with X-Reader-Backup-Key; Caddy strips /manga and proxies here.
// It does not need the PC. The model is DeepSeek V4.1 Flash with reasoning_effort "none" over
// OpenCode Go's direct HTTP API (search.mjs).
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { timingSafeEqual } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { PROVIDERS, SEARCH_ROOT, Search, SearchInputError, searchModelsFromEnvironment } from './search.mjs';

export const HOST = '127.0.0.1';
export const PORT = Number(process.env.MANGA_SEARCH_PORT || 7713);
export const ROOT = process.env.MANGA_SEARCH_ROOT || SEARCH_ROOT;
export const KEY_FILE = process.env.MANGA_SEARCH_KEY_FILE || path.join(ROOT, 'access-key');
const SEARCH_LIMIT = 1024 * 1024;

function send(res, status, value) {
    if (value?.error) res.reason = value.error;  // in the log line: the reason, not just the status
    if (value === undefined) res.writeHead(status).end();
    else res.writeHead(status, { 'Content-Type': 'application/json' }).end(JSON.stringify(value));
}

function readBody(req, limit = SEARCH_LIMIT) {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let size = 0;
        req.on('data', chunk => { size += chunk.length; if (size <= limit) chunks.push(chunk); });
        req.on('end', () => size > limit ? reject(Object.assign(new Error('Request too large'), { status: 413 })) : resolve(Buffer.concat(chunks).toString('utf8')));
        req.on('error', reject);
    });
}

/** X-Reader-Backup-Key: MANGA_SEARCH_ACCESS_KEY from the environment (systemd EnvironmentFile), else a key file. */
export function readAccessKey(file = KEY_FILE) {
    const fromEnv = process.env.MANGA_SEARCH_ACCESS_KEY?.trim();
    if (fromEnv) return fromEnv;
    try { return fs.readFileSync(file, 'utf8').trim(); } catch { return ''; }
}

export function handler({ search, accessKey = () => readAccessKey(), providers = PROVIDERS } = {}) {
    return async (req, res) => {
        res.setHeader('Cache-Control', 'no-store');
        const expected = Buffer.from(String(accessKey() ?? ''));
        const supplied = Buffer.from(String(req.headers['x-reader-backup-key'] ?? ''));
        if (!expected.length || expected.length !== supplied.length || !timingSafeEqual(expected, supplied))
            return send(res, 401, { error: 'Backup access key required' });
        let pathname;
        try { pathname = new URL(req.url, 'https://localhost').pathname; }
        catch { return send(res, 400, { error: 'Invalid request' }); }
        const match = /^\/api\/manga-reader\/search\/([a-z0-9-]{1,40})(\/status)?$/.exec(pathname);
        if (!match) return send(res, 404, { error: 'Not found' });
        const [, provider, status] = match;
        if (!providers.includes(provider)) return send(res, 400, { error: 'Unknown provider' });
        if (req.method === 'GET' && status) return send(res, 200, await search.status());
        if (req.method === 'POST' && !status) {
            let body;
            try { body = JSON.parse(await readBody(req)); }
            catch (error) { return send(res, error.status ?? 400, { error: 'Invalid search' }); }
            try { return send(res, 200, await search.search(provider, body?.query, body?.titles)); }
            catch (error) {
                if (error instanceof SearchInputError) return send(res, 400, { error: error.message });
                return send(res, 503, { error: 'Search unavailable' });
            }
        }
        return send(res, 404, { error: 'Not found' });
    };
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
    const search = new Search({ root: ROOT, models: searchModelsFromEnvironment(ROOT) });
    const handle = handler({ search });
    const server = http.createServer((req, res) => {
        res.on('finish', () => {
            let pathname = req.url ?? '';
            try { pathname = new URL(req.url, 'http://localhost').pathname; } catch { /* keep raw */ }
            console.log(req.method, pathname, res.statusCode, ...(res.reason ? [res.reason] : []));
        });
        handle(req, res);
    });
    server.listen(PORT, HOST, () => console.log(`Manga Reader Home search on ${HOST}:${PORT}`));
    const stop = () => server.close(() => process.exit(0));
    process.on('SIGTERM', stop);
    process.on('SIGINT', stop);
}

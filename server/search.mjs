// Home search for the manga apps. The phone sends what was typed and its catalog's titles; a
// language model answers the titles it thinks were meant with a confidence, and the phone moves
// those to the top.
//
// - The model is DeepSeek V4.1 Flash on the owner's OpenCode Go plan, asked with
//   reasoning_effort "none" over the gateway's direct OpenAI-compatible HTTP API (the same
//   transport as eb1-linux/battle-ai/eb_ai/opencode_transport.py). No reasoning tokens.
// - Search is offered while the model answers "say hi and only hi" with "hi". A pass counts for
//   five minutes, a failure for one (longer when the provider names a reset time).
// - The same query on the same set of titles is answered from a durable cache (no model work).
// - Only titles the phone sent can come back, at most 20, best first; a reply that does not
//   parse is a failure, not an empty result, and does not take search offline (an unreachable
//   model or a provider refusal does).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { durableWrite, privateDirectory } from './durable.mjs';

export const SEARCH_ROOT = path.join(os.homedir(), '.local/share/manga-reader/search');
export const PROVIDERS = ['asurascans', 'ezmanga', 'qimanga', 'yakshacomics', 'scythescans', 'luacomic', 'violetscans'];
// The one search model, on the owner's OpenCode Go plan: DeepSeek V4.1 Flash with no reasoning.
// (OpenCode's CLI rejects the "#none" effort variant; the gateway accepts reasoning_effort "none".)
export const SEARCH_MODELS = [
    { name: 'deepseek', ref: { providerID: 'opencode-go', id: 'deepseek-v4.1-flash' }, effort: 'none' },
];
export const OPENCODE_GO_URL = 'https://opencode.ai/inference/go/openai/v1';
export const SEARCH_SYSTEM_PROMPT = "Answer the user's message directly with text only and nothing else. You have no tools.";

const READY_FOR = 5 * 60_000;
const OFFLINE_FOR = 60_000;
const OFFLINE_AT_MOST = 24 * 3600_000;
const CHECK_TIMEOUT = 30_000;
const SEARCH_TIMEOUT = 50_000;  // the phone waits up to 140 s
const MAX_MATCHES = 20;
const MAX_QUERY = 200;
const MAX_TITLES = 5000;
const MAX_ID = 300;
const MAX_TITLE = 400;
const CACHE_ENTRIES = 500;
const MAX_REPLY_BYTES = 4 * 1024 * 1024;
// A generic 429 is a short concurrency throttle, not the Go usage allowance; retry with backoff.
const TRANSIENT_429_RETRIES = 4;
const TRANSIENT_429_BASE_DELAY = 500;
const TRANSIENT_429_MAX_DELAY = 8000;
const TRANSIENT_429_MAX_RETRY_AFTER = 20;  // seconds; a longer Retry-After is a real limit
const TRANSIENT_429_MAX_TOTAL_WAIT = 15_000;  // ms within the request's own timeout
const USAGE_LIMIT_WORDS = ['5-hour', 'five-hour', 'weekly', 'monthly', 'usage limit', 'quota', 'allowance', 'subscription', 'insufficient_quota', 'free usage'];

/** The request itself is wrong (400); everything else the model or OpenCode did is 503. */
export class SearchInputError extends Error {}

/** The model or OpenCode did not answer. `retryAt` (ms) is the provider's own reset time, if it said. */
export class ModelUnavailable extends Error {
    constructor(message, retryAt = null) { super(message); this.retryAt = retryAt; }
}

/** The model answered, but not with the asked-for JSON: this search failed, the model is still up. */
export class ReplyError extends Error {}

export const normalizeQuery = query => query.trim().replace(/\s+/g, ' ').toLowerCase();

/** The titles in a fixed order (by title, then id), so the prompt and the cache do not depend on catalog order. */
export function orderTitles(titles) {
    return [...titles].sort((a, b) => a.title.toLowerCase().localeCompare(b.title.toLowerCase()) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
}

/** Titles first and the query last, so repeated searches of one catalog share a cached prefix. */
export function buildPrompt(ordered, query) {
    return ['You rank manga titles for a search box. Answer with JSON only.',
        'Titles, one per line as <number>|<title>:',
        ...ordered.map((entry, index) => `${index}|${entry.title.replace(/\s+/g, ' ')}`),
        `The user typed: ${JSON.stringify(query)}`,
        'Return the titles the user most likely means, best first, at most 20, only plausible matches, as:',
        '{"matches":[{"i":<number>,"c":<confidence 0-100 that this is the title the user means>}]}'].join('\n');
}

/** The model's reply as matches of the titles sent; throws when it is not the asked-for JSON. */
export function parseReply(text, ordered) {
    const found = /\{[\s\S]*\}/.exec(text ?? '');
    if (!found) throw new ReplyError('Reply without JSON');
    let matches;
    try { matches = JSON.parse(found[0]).matches; } catch { throw new ReplyError('Reply is not JSON'); }
    if (!Array.isArray(matches)) throw new ReplyError('Reply without matches');
    const seen = new Set(), result = [];
    for (const match of matches) {
        const index = match?.i, confidence = Number(match?.c);
        if (!Number.isInteger(index) || index < 0 || index >= ordered.length || seen.has(index)) continue;
        seen.add(index);
        result.push({ id: ordered[index].id, confidence: Number.isFinite(confidence) ? Math.round(Math.min(100, Math.max(0, confidence))) : 0 });
        if (result.length === MAX_MATCHES) break;
    }
    return result;
}

// The phone sends the site's catalog as it is, and a site can list an entry no search can use
// (EzScans lists a series with an empty slug). Such entries (no id, a blank title, too long, a
// repeated id) are left out rather than failing the whole search; only a request with nothing
// usable in it is invalid.
function usableTitles(query, titles) {
    if (typeof query !== 'string' || !query.trim() || query.length > MAX_QUERY) throw new SearchInputError('Invalid query');
    if (!Array.isArray(titles) || titles.length > MAX_TITLES) throw new SearchInputError('Invalid titles');
    const ids = new Set(), usable = [];
    for (const entry of titles) {
        if (typeof entry?.id !== 'string' || !entry.id || entry.id.length > MAX_ID || ids.has(entry.id)
            || typeof entry.title !== 'string' || !entry.title.trim() || entry.title.length > MAX_TITLE) continue;
        ids.add(entry.id);
        usable.push({ id: entry.id, title: entry.title.trim() });
    }
    if (usable.length === 0) throw new SearchInputError('No usable titles');
    return usable;
}

export class Search {
    /**
     * `models`: [{ name, ask(text, { timeout, provider }) }], main first. `ask` answers text or
     * throws (ModelUnavailable when the model cannot answer).
     */
    constructor({ root, models, now = () => Date.now() }) {
        this.root = root; this.models = models; this.now = now;
        privateDirectory(root);
        this.cacheFile = path.join(root, 'cache.json');
        this.cache = new Map();
        try {
            for (const [key, value] of JSON.parse(fs.readFileSync(this.cacheFile, 'utf8'))) this.cache.set(key, value);
        } catch (error) { if (error.code !== 'ENOENT') console.error('Search cache unreadable, starting empty:', error.message); }
        this.availability = new Map();  // model name -> { ready, until }
        this.checking = null;
        this.running = new Map();
    }

    known(model) {
        const state = this.availability.get(model.name);
        return state && this.now() < state.until ? state.ready : undefined;
    }

    /** { ready }: whether the phone should offer search now (the main model or the fallback answers). */
    async status() {
        const known = this.models.map(model => this.known(model));
        if (known.includes(true)) return { ready: true };
        if (known.every(ready => ready === false)) return { ready: false };
        this.checking ??= this.check().finally(() => { this.checking = null; });
        return { ready: await this.checking };
    }

    async check() {
        for (const model of this.models) {
            const known = this.known(model);
            if (known === true) return true;
            if (known === false) continue;
            try {
                const reply = await model.ask('say hi and only hi', { timeout: CHECK_TIMEOUT });
                const ready = String(reply).toLowerCase().replace(/[^a-z]/g, '') === 'hi';
                this.mark(model, ready);
                if (ready) return true;
            } catch (error) {
                this.mark(model, false, error.retryAt);
            }
        }
        return false;
    }

    mark(model, ready, retryAt = null) {
        const now = this.now();
        const until = ready ? now + READY_FOR : Math.min(now + OFFLINE_AT_MOST, Math.max(now + OFFLINE_FOR, retryAt ?? 0));
        this.availability.set(model.name, { ready, until });
    }

    /** { matches: [{ id, confidence }] }, best first. */
    async search(provider, query, titles) {
        const ordered = orderTitles(usableTitles(query, titles));
        const normalized = normalizeQuery(query);
        const key = createHash('sha256').update(JSON.stringify([provider, normalized, ordered.map(entry => [entry.id, entry.title])])).digest('hex');
        const cached = this.cache.get(key);
        if (cached) return { matches: cached.matches };
        // The same search already asked (a repeated Enter, or the phone retrying): share it.
        if (!this.running.has(key)) {
            this.running.set(key, this.ask(buildPrompt(ordered, normalized), ordered, provider)
                .then(matches => { this.remember(key, matches); return matches; })
                .finally(() => this.running.delete(key)));
        }
        return { matches: await this.running.get(key) };
    }

    /** The main model, else the fallback; a model known to be down is not asked. */
    async ask(prompt, ordered, provider) {
        let failure = new ModelUnavailable('No search model is available');
        for (const model of this.models) {
            if (this.known(model) === false) continue;
            try {
                const matches = parseReply(await model.ask(prompt, { timeout: SEARCH_TIMEOUT, provider }), ordered);
                this.mark(model, true);
                return matches;
            } catch (error) {
                // A bad reply says nothing about the model being up; anything else takes it down.
                if (!(error instanceof ReplyError)) this.mark(model, false, error.retryAt);
                failure = error;
            }
        }
        throw failure;
    }

    remember(key, matches) {
        this.cache.delete(key);
        this.cache.set(key, { matches, at: this.now() });
        while (this.cache.size > CACHE_ENTRIES) this.cache.delete(this.cache.keys().next().value);
        try { durableWrite(this.cacheFile, JSON.stringify([...this.cache])); }
        catch (error) { console.error('Search cache not saved:', error.message); }
    }
}

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

function retryAfterMs(value) {
    if (value === null || value === undefined) return null;
    const text = String(value).trim();
    if (!text) return null;
    const seconds = Number(text);
    if (Number.isFinite(seconds) && seconds > 0) return Math.round(seconds * 1000);
    const when = Date.parse(text);
    if (Number.isFinite(when)) { const ms = when - Date.now(); return ms > 0 ? ms : null; }
    return null;
}

function resetFromMessage(message) {
    if (typeof message !== 'string') return null;
    const match = /(?:try again|resets?|retry|available)[^.\n]{0,30}?(\d+(?:\.\d+)?)\s*(s|sec(?:ond)?s?|m|min(?:ute)?s?|h|hours?)/i.exec(message);
    if (!match) return null;
    const factor = match[2].toLowerCase().startsWith('h') ? 3600_000 : match[2].toLowerCase().startsWith('m') ? 60_000 : 1000;
    return Math.round(Number(match[1]) * factor);
}

// Classify an HTTP or stream error: is it a provider limit (and when is the reset), and is it
// the gateway's short generic 429 throttle that EB AI retries on the same session?
function classifyFailure(status, error, headers, message) {
    const now = Date.now();
    const bodyMs = Number.isFinite(error?.retryAfterMs) ? error.retryAfterMs
        : Number.isFinite(error?.data?.retryAfterMs) ? error.data.retryAfterMs : null;
    const headerMs = headers && typeof headers.get === 'function' ? retryAfterMs(headers.get('retry-after')) : null;
    const type = String(error?.type || '').toLowerCase();
    const text = `${message || ''} ${type}`.toLowerCase();
    const usageLimit = USAGE_LIMIT_WORDS.some(word => text.includes(word));
    let retryAt = null, explicitReset = false, shortHeader = false;
    if (Number.isFinite(bodyMs) && bodyMs > 0) { retryAt = now + bodyMs; explicitReset = true; }
    else if (headerMs !== null && headerMs > 0) {
        retryAt = now + headerMs; explicitReset = true;
        shortHeader = headerMs <= TRANSIENT_429_MAX_RETRY_AFTER * 1000;
    } else {
        const fromMessage = resetFromMessage(message);
        if (fromMessage) { retryAt = now + fromMessage; explicitReset = true; }
    }
    const limit = status === 429 || /rate|limit|quota|429/.test(type) || /rate limit|usage limit|too many requests|quota/i.test(message || '');
    const transient = status === 429 && !usageLimit && (!explicitReset || shortHeader);
    return {
        limit, transient, retryAt, usageLimit,
        retryDelay: shortHeader ? headerMs : null,
    };
}

async function readStream(response, deadline) {
    const reader = response.body?.getReader();
    if (!reader) return { text: await response.text(), error: null };
    const decoder = new TextDecoder();
    let buffer = '', text = '', error = null, bytes = 0;
    const handleLine = line => {
        if (!line.startsWith('data:')) return;
        const data = line.slice(5).trim();
        if (!data || data === '[DONE]') return;
        let event;
        try { event = JSON.parse(data); } catch { return; }
        if (event?.error || event?.type === 'error') { error = event; return; }
        const choice = Array.isArray(event?.choices) ? event.choices[0] : null;
        const delta = choice?.delta || choice?.message;
        if (delta && typeof delta.content === 'string') text += delta.content;
    };
    try {
        while (!error) {
            if (Date.now() >= deadline) throw new ModelUnavailable('Search model timed out');
            const { value, done } = await reader.read();
            if (done) break;
            if (!value) continue;
            bytes += value.byteLength;
            if (bytes > MAX_REPLY_BYTES) throw new ReplyError('Search reply is too large');
            buffer += decoder.decode(value, { stream: true });
            let newline;
            while ((newline = buffer.indexOf('\n')) >= 0) {
                const line = buffer.slice(0, newline).trim();
                buffer = buffer.slice(newline + 1);
                handleLine(line);
                if (error) break;
            }
        }
        if (!error) handleLine(buffer.trim());
    } finally {
        try { await reader.cancel(); } catch { /* already closed */ }
    }
    return { text, error };
}

/**
 * DeepSeek V4.1 Flash on OpenCode Go over the gateway's direct OpenAI-compatible HTTP API.
 * Sends reasoning_effort:"none" and a stable per-purpose x-opencode-session header so the
 * gateway can keep the conversation (prompt prefix) on one backend.
 */
export class OpencodeGoModel {
    constructor({
        name, model, providerID = 'opencode-go', effort = null, url = OPENCODE_GO_URL, apiKey,
        fetch = globalThis.fetch, systemPrompt = SEARCH_SYSTEM_PROMPT, sessionKey = 'manga-search',
    }) {
        this.name = name; this.model = model; this.providerID = providerID; this.effort = effort;
        this.url = url.replace(/\/$/, ''); this.apiKey = apiKey; this.fetch = fetch;
        this.systemPrompt = systemPrompt; this.sessionKey = sessionKey;
    }

    key() {
        const value = typeof this.apiKey === 'function' ? this.apiKey() : this.apiKey;
        return typeof value === 'string' && value.trim() ? value.trim() : null;
    }

    sessionId(provider) {
        const purpose = provider ? `${this.sessionKey}:${provider}` : this.sessionKey;
        return 'ses_' + createHash('sha256').update(`${this.providerID}/${this.model}|${purpose}`).digest('hex');
    }

    async ask(text, { timeout = SEARCH_TIMEOUT, provider = null } = {}) {
        const key = this.key();
        if (!key) throw new ModelUnavailable('OpenCode Go API key is unavailable');
        const deadline = Date.now() + timeout;
        const session = this.sessionId(provider);
        const headers = {
            Authorization: 'Bearer ' + key,
            'Content-Type': 'application/json',
            Accept: 'text/event-stream',
            'User-Agent': 'manga-search/1.0',
            'x-opencode-session-id': session,
            'x-session-affinity': session,
            'X-Session-Id': session,
            'x-opencode-session': session,
            'x-opencode-project': 'manga-reader',
            'x-opencode-client': 'manga-reader',
        };
        const body = {
            model: this.model,
            messages: [{ role: 'system', content: this.systemPrompt }, { role: 'user', content: text }],
            stream: true, stream_options: { include_usage: true },
        };
        if (this.effort && this.effort !== 'default') body.reasoning_effort = this.effort;
        const payload = JSON.stringify(body);
        let retries = 0, waited = 0;
        for (;;) {
            const remaining = deadline - Date.now();
            if (remaining <= 0) throw new ModelUnavailable('Search model timed out');
            let outcome;
            try {
                const response = await this.fetch(`${this.url}/chat/completions`, {
                    method: 'POST', headers, body: payload, signal: AbortSignal.timeout(remaining),
                });
                if (!response.ok) {
                    const raw = (await response.text().catch(() => '')).slice(0, 65536);
                    let data = {};
                    try { data = raw ? JSON.parse(raw) : {}; } catch { data = {}; }
                    const detail = data?.error && typeof data.error === 'object' ? data.error : (data && typeof data === 'object' ? data : {});
                    const message = String(detail?.message || data?.message || raw.slice(0, 500) || `HTTP ${response.status}`);
                    outcome = { failure: classifyFailure(response.status, detail, response.headers, message), message };
                } else {
                    const stream = await readStream(response, deadline);
                    if (!stream.error) return stream.text;
                    const event = stream.error;
                    const detail = event?.error && typeof event.error === 'object' ? event.error : event;
                    const message = String(detail?.message || detail?.type || 'OpenCode Go stream error');
                    const status = Number(detail?.status || detail?.statusCode || event?.status || 0);
                    outcome = { failure: classifyFailure(status, detail, response.headers, message), message };
                }
            } catch (error) {
                if (error instanceof ModelUnavailable || error instanceof ReplyError) throw error;
                if (error?.name === 'TimeoutError' || error?.name === 'AbortError') throw new ModelUnavailable('Search model timed out');
                throw new ModelUnavailable('Search model unreachable: ' + (error?.message || String(error)));
            }
            const failure = outcome.failure;
            if (failure.transient && retries < TRANSIENT_429_RETRIES) {
                const delay = failure.retryDelay ?? Math.min(TRANSIENT_429_MAX_DELAY, TRANSIENT_429_BASE_DELAY * (2 ** retries));
                if (waited + delay <= TRANSIENT_429_MAX_TOTAL_WAIT && Date.now() + delay < deadline) {
                    retries += 1; waited += delay; await sleep(delay); continue;
                }
            }
            const unavailable = new ModelUnavailable(outcome.message, failure.retryAt);
            if (failure.limit) unavailable.retryAt = failure.retryAt;
            throw unavailable;
        }
    }
}

/** The OpenCode Go API key: environment, key file, or the PC's OpenCode credential database (read-only). */
export function readOpencodeGoKey(root = SEARCH_ROOT) {
    if (process.env.OPENCODE_API_KEY?.trim()) return process.env.OPENCODE_API_KEY.trim();
    for (const file of [process.env.OPENCODE_API_KEY_FILE, path.join(root, 'opencode-go.key')]) {
        if (!file) continue;
        try {
            const key = fs.readFileSync(file, 'utf8').trim();
            if (key) return key;
        } catch (error) { if (error.code !== 'ENOENT') console.error('OpenCode key file unreadable:', file, error.message); }
    }
    try {
        const dataHome = process.env.OPENCODE_DATA_HOME || path.join(os.homedir(), '.local/share');
        const dbPath = path.join(dataHome, 'opencode', 'opencode.db');
        if (!fs.existsSync(dbPath)) return null;
        const { DatabaseSync } = createRequire(import.meta.url)('node:sqlite');
        const db = new DatabaseSync(dbPath, { readOnly: true });
        try {
            const row = db.prepare('select value from credential where integration_id = ? and active = 1 order by time_updated desc limit 1').get('opencode-go');
            if (!row?.value) return null;
            const data = JSON.parse(row.value);
            return typeof data?.key === 'string' && data.key ? data.key : null;
        } finally { db.close(); }
    } catch { return null; }
}

/** SEARCH_MODELS, as direct OpenCode Go HTTP models. */
export function searchModelsFromEnvironment(root = SEARCH_ROOT, options = {}) {
    let cachedKey = null;
    const apiKey = options.apiKey ?? (() => cachedKey ??= readOpencodeGoKey(root));
    return SEARCH_MODELS.map(({ name, ref, effort }) => new OpencodeGoModel({
        name, model: ref.id, providerID: ref.providerID, effort,
        url: options.url ?? process.env.OPENCODE_GO_URL ?? OPENCODE_GO_URL,
        apiKey, fetch: options.fetch,
    }));
}

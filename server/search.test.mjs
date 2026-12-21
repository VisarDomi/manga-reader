import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { handler } from './backups.mjs';
import { ModelUnavailable, OpencodeGoModel, ReplyError, Search, SearchInputError, buildPrompt, orderTitles, parseReply, readOpencodeGoKey, searchModelsFromEnvironment } from './search.mjs';

const titles = [{ id: 'b', title: 'Genius Magic Swordsman Returns' }, { id: 'a', title: 'Return of the Mount Hua Sect' }, { id: 'c', title: 'The Dignity of a Chaebol' }];
const temporary = () => fs.mkdtempSync(path.join(os.tmpdir(), 'manga-search-'));

/** A model that answers from a queue of replies (strings, or errors to throw) and counts questions. */
function model(name, ...replies) {
    return { name, asked: [], async ask(text, options) { this.asked.push({ text, options }); const next = replies.shift(); if (next instanceof Error) throw next; return next; } };
}

test('the prompt lists titles in a fixed order with the query last; replies map back to sent titles only', () => {
    const ordered = orderTitles(titles);
    assert.deepEqual(ordered.map(t => t.id), ['b', 'a', 'c']);
    assert.deepEqual(orderTitles([...titles].reverse()), ordered);
    const prompt = buildPrompt(ordered, 'mount hua');
    assert.ok(prompt.indexOf('0|Genius Magic Swordsman Returns') < prompt.indexOf('"mount hua"'));
    assert.match(prompt.split('\n').at(-2), /at most 20/);
    assert.deepEqual(parseReply('Sure: {"matches":[{"i":1,"c":97},{"i":1,"c":50},{"i":7,"c":40},{"i":"0","c":30},{"i":2,"c":250},{"i":0}]}', ordered),
        [{ id: 'a', confidence: 97 }, { id: 'c', confidence: 100 }, { id: 'b', confidence: 0 }]);
    assert.deepEqual(parseReply('{"matches":[]}', ordered), []);
    assert.throws(() => parseReply('no idea', ordered), ReplyError);
    assert.throws(() => parseReply('{"matches": 3}', ordered), ReplyError);
    const many = Array.from({ length: 40 }, (_, i) => ({ id: 'id' + i, title: 'Title ' + String(i).padStart(2, '0') }));
    assert.equal(parseReply(JSON.stringify({ matches: many.map((_, i) => ({ i, c: 50 })) }), orderTitles(many)).length, 20);
});

test('availability: offered while the main model or the fallback says hi; a failure hides a model for one minute or until the provider reset', async () => {
    let now = 1_000_000;
    const main = model('haiku', 'Hi!', new ModelUnavailable('Free usage limit reached', now + 5 * 60_000 + 3_600_000), 'hi');
    const fallback = model('deepseek', 'hello there', 'hi');
    const search = new Search({ root: temporary(), models: [main, fallback], now: () => now });
    const [first, second] = await Promise.all([search.status(), search.status()]);
    assert.deepEqual([first, second], [{ ready: true }, { ready: true }]);
    assert.equal(main.asked.length, 1, 'concurrent checks share one question');
    assert.equal(fallback.asked.length, 0, 'the fallback is not asked while the main model answers');
    assert.equal(main.asked[0].text, 'say hi and only hi');
    now += 4 * 60_000;
    assert.deepEqual(await search.status(), { ready: true });
    assert.equal(main.asked.length, 1, 'a pass counts for five minutes');
    now += 61_000;
    assert.deepEqual(await search.status(), { ready: false }, 'main refused, and the fallback did not say just hi');
    assert.deepEqual([main.asked.length, fallback.asked.length], [2, 1]);
    now += 61_000;
    assert.deepEqual(await search.status(), { ready: true }, 'the fallback alone offers search');
    assert.deepEqual([main.asked.length, fallback.asked.length], [2, 2], 'the main model is not asked before its reset');
    now += 60 * 60_000;
    assert.deepEqual(await search.status(), { ready: true });
    assert.equal(main.asked.length, 3, 'after the reset the main model is asked again');
});

test('search: validated, cached durably by query and title set, shared while running; the fallback answers when the main model cannot', async () => {
    const root = temporary();
    let release;
    const main = { name: 'haiku', asked: 0, async ask() { this.asked++; await new Promise(resolve => { release = resolve; }); return '{"matches":[{"i":1,"c":95}]}'; } };
    const search = new Search({ root, models: [main, model('deepseek')] });
    for (const [query, list] of [['', titles], ['x'.repeat(201), titles], ['ok', []], ['ok', [{ id: 'a', title: '' }]], ['ok', [{ id: '', title: 'x' }]], [3, titles]]) {
        await assert.rejects(search.search('qimanga', query, list), SearchInputError);
    }
    const running = [search.search('qimanga', 'Mount  HUA', titles), search.search('qimanga', 'mount hua', [...titles].reverse())];
    await new Promise(resolve => setImmediate(resolve));
    release();
    assert.deepEqual(await Promise.all(running), [{ matches: [{ id: 'a', confidence: 95 }] }, { matches: [{ id: 'a', confidence: 95 }] }]);
    assert.equal(main.asked, 1);
    const reopened = new Search({ root, models: [model('haiku')] });
    assert.deepEqual(await reopened.search('qimanga', 'mount hua', titles), { matches: [{ id: 'a', confidence: 95 }] }, 'answered from the saved cache');
    assert.equal(fs.statSync(path.join(root, 'cache.json')).mode & 0o777, 0o600);

    const haiku = model('haiku', 'not json', new ModelUnavailable('down'));
    const deepseek = model('deepseek', '{"matches":[{"i":0,"c":70}]}', '{"matches":[{"i":2,"c":60}]}', new ModelUnavailable('down too'));
    const both = new Search({ root: temporary(), models: [haiku, deepseek] });
    assert.deepEqual(await both.search('qimanga', 'a', titles), { matches: [{ id: 'b', confidence: 70 }] }, 'a bad main reply falls back');
    assert.deepEqual(await both.status(), { ready: true });
    assert.deepEqual(await both.search('qimanga', 'b', titles), { matches: [{ id: 'c', confidence: 60 }] }, 'a refused main model falls back');
    assert.deepEqual([haiku.asked.length, deepseek.asked.length], [2, 2]);
    await assert.rejects(both.search('qimanga', 'c', titles), ModelUnavailable);
    assert.equal(haiku.asked.length, 2, 'a model known to be down is not asked');
    assert.deepEqual(await both.status(), { ready: false });
});

test('HTTP: same key as Load/Save; status, search, input errors and model failures', async t => {
    const root = temporary();
    const search = new Search({ root: temporary(), models: [model('haiku', 'hi', '{"matches":[{"i":2,"c":80}]}', new ModelUnavailable('down'))] });
    const server = http.createServer(handler(root, { search })).listen(0, '127.0.0.1');
    await new Promise(resolve => server.once('listening', resolve));
    t.after(async () => { await new Promise(resolve => server.close(resolve)); });
    const base = `http://127.0.0.1:${server.address().port}/api/manga-reader/search`;
    const headers = { 'X-Reader-Backup-Key': fs.readFileSync(path.join(root, 'access-key'), 'utf8'), 'Content-Type': 'application/json' };
    assert.equal((await fetch(base + '/qimanga/status')).status, 401);
    const status = await fetch(base + '/qimanga/status', { headers });
    assert.deepEqual([status.status, await status.json(), status.headers.get('Cache-Control')], [200, { ready: true }, 'no-store']);
    assert.equal((await fetch(base + '/elsewhere/status', { headers })).status, 400);
    const post = body => fetch(base + '/qimanga', { method: 'POST', headers, body: typeof body === 'string' ? body : JSON.stringify(body) });
    const found = await post({ query: 'chaebol', titles });
    assert.deepEqual([found.status, await found.json()], [200, { matches: [{ id: 'c', confidence: 80 }] }]);
    assert.equal((await post('{')).status, 400);
    assert.equal((await post({ query: ' ', titles })).status, 400);
    assert.equal((await post({ query: 'another', titles })).status, 503);
    assert.equal((await fetch(base + '/qimanga', { method: 'PUT', headers, body: '{}' })).status, 404);
    assert.equal((await fetch(`http://127.0.0.1:${server.address().port}/api/reader-backups/manual/manga-reader/qimanga/status`, { headers })).status, 200, 'Load/Save unchanged');
});

function sse(res, payloads) {
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    for (const data of payloads) res.write(`data: ${typeof data === 'string' ? data : JSON.stringify(data)}\n\n`);
    res.end();
}

/** Local stand-in for https://opencode.ai/inference/go/openai/v1 (records each request). */
async function modelServer(t, respond) {
    const requests = [];
    const server = http.createServer(async (req, res) => {
        let raw = '';
        for await (const chunk of req) raw += chunk;
        const entry = { method: req.method, url: req.url, headers: req.headers, body: raw ? JSON.parse(raw) : null };
        requests.push(entry);
        await respond(entry, res, requests.length - 1);
    }).listen(0, '127.0.0.1');
    await new Promise(resolve => server.once('listening', resolve));
    t.after(async () => { server.closeAllConnections?.(); await new Promise(resolve => server.close(resolve)); });
    return { requests, url: `http://127.0.0.1:${server.address().port}/v1` };
}

test('OpenCode Go direct HTTP: DeepSeek V4.1 Flash with reasoning_effort none, stable session, SSE text', async t => {
    const { requests, url } = await modelServer(t, (entry, res) => sse(res, [
        { choices: [{ delta: { reasoning_content: '' } }] },
        { choices: [{ delta: { content: '{"matches":' } }] },
        { choices: [{ delta: { content: '[{"i":1,"c":95}]}' }, finish_reason: 'stop' }] },
        { choices: [], usage: { prompt_tokens: 10, completion_tokens: 5, completion_tokens_details: { reasoning_tokens: 0 } } },
    ]));
    const model = new OpencodeGoModel({ name: 'deepseek', model: 'deepseek-v4.1-flash', effort: 'none', url, apiKey: () => 'test-key', sessionKey: 'manga-search' });
    assert.equal(await model.ask('USER PROMPT', { timeout: 5000, provider: 'qimanga' }), '{"matches":[{"i":1,"c":95}]}');
    const req = requests[0];
    assert.equal(req.method, 'POST');
    assert.equal(req.url, '/v1/chat/completions');
    assert.equal(req.headers.authorization, 'Bearer test-key');
    assert.equal(req.body.model, 'deepseek-v4.1-flash');
    assert.equal(req.body.reasoning_effort, 'none');
    assert.equal(req.body.stream, true);
    assert.equal(req.body.messages[0].role, 'system');
    assert.equal(req.body.messages[1].role, 'user');
    assert.equal(req.body.messages[1].content, 'USER PROMPT');
    const session = req.headers['x-opencode-session'];
    assert.match(session, /^ses_[0-9a-f]{64}$/);
    for (const name of ['x-opencode-session-id', 'x-session-affinity', 'x-session-id']) assert.equal(req.headers[name], session);
    await model.ask('again', { timeout: 5000, provider: 'qimanga' });
    assert.equal(requests[1].headers['x-opencode-session'], session, 'the same provider keeps its session for prefix caching');
    await model.ask('again', { timeout: 5000, provider: 'asurascans' });
    assert.notEqual(requests[2].headers['x-opencode-session'], session, 'another provider gets another session');
    await model.ask('again', { timeout: 5000 });
    assert.notEqual(requests[3].headers['x-opencode-session'], session, 'a call without a provider has its own session');
});

test('OpenCode Go direct HTTP: provider limits name the reset; a generic short 429 retries on the same session', async t => {
    let mode = 'limit', shortCount = 0;
    const { requests, url } = await modelServer(t, (entry, res) => {
        if (mode === 'limit') {
            res.writeHead(429, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ error: { type: 'rate_limit', message: 'Too many requests', retryAfterMs: 120000 } }));
        } else if (mode === 'long') {
            res.writeHead(429, { 'Content-Type': 'application/json', 'Retry-After': '58' });
            res.end(JSON.stringify({ error: { type: 'rate_limit_error', message: 'Rate limit exceeded. Please try again later.' } }));
        } else {
            shortCount += 1;
            if (shortCount === 1) {
                res.writeHead(429, { 'Content-Type': 'application/json', 'Retry-After': '0.01' });
                res.end(JSON.stringify({ error: { type: 'rate_limit_error', message: 'Rate limit exceeded. Please try again later.' } }));
            } else sse(res, [{ choices: [{ delta: { content: 'ok' }, finish_reason: 'stop' }] }]);
        }
    });
    const model = new OpencodeGoModel({ name: 'deepseek', model: 'deepseek-v4.1-flash', effort: 'none', url, apiKey: 'test-key' });

    let before = Date.now();
    let error = await model.ask('x', { timeout: 5000 }).catch(value => value);
    assert.ok(error instanceof ModelUnavailable);
    assert.ok(error.retryAt >= before + 100000 && error.retryAt <= Date.now() + 130000, 'retryAfterMs is the reset time');
    assert.equal(requests.length, 1);

    mode = 'long';
    before = Date.now();
    error = await model.ask('x', { timeout: 5000 }).catch(value => value);
    assert.ok(error instanceof ModelUnavailable);
    assert.ok(error.retryAt >= before + 50000, 'a long Retry-After is a real provider limit');
    assert.equal(requests.length, 2);

    mode = 'short';
    assert.equal(await model.ask('x', { timeout: 5000, provider: 'qimanga' }), 'ok');
    assert.equal(requests.length, 4);
    assert.equal(requests[3].headers['x-opencode-session'], requests[2].headers['x-opencode-session'], 'retry keeps the session');
});

test('search models use the OpenCode Go key file or environment and DeepSeek no-reasoning', async t => {
    const root = temporary();
    fs.writeFileSync(path.join(root, 'opencode-go.key'), 'file-key\n', { mode: 0o600 });
    const saved = { OPENCODE_API_KEY: process.env.OPENCODE_API_KEY, OPENCODE_API_KEY_FILE: process.env.OPENCODE_API_KEY_FILE, OPENCODE_DATA_HOME: process.env.OPENCODE_DATA_HOME };
    t.after(() => {
        for (const [name, value] of Object.entries(saved)) {
            if (value === undefined) delete process.env[name];
            else process.env[name] = value;
        }
    });
    delete process.env.OPENCODE_API_KEY;
    delete process.env.OPENCODE_API_KEY_FILE;
    process.env.OPENCODE_DATA_HOME = path.join(root, 'empty');
    assert.equal(readOpencodeGoKey(root), 'file-key');
    process.env.OPENCODE_API_KEY = 'env-key';
    assert.equal(readOpencodeGoKey(root), 'env-key');
    delete process.env.OPENCODE_API_KEY;

    const { requests, url } = await modelServer(t, (entry, res) => sse(res, [{ choices: [{ delta: { content: 'hi' } }] }]));
    const models = searchModelsFromEnvironment(root, { url });
    assert.deepEqual(models.map(m => [m.name, m.model, m.effort]), [['deepseek', 'deepseek-v4.1-flash', 'none']]);
    assert.equal(await models[0].ask('x', { timeout: 5000 }), 'hi');
    assert.equal(requests[0].headers.authorization, 'Bearer file-key');
    assert.equal(requests[0].body.reasoning_effort, 'none');
});

test('search passes the provider to the model for per-catalog session routing', async () => {
    const calls = [];
    const main = { name: 'deepseek', async ask(text, options) {
        calls.push({ text, options });
        return text === 'say hi and only hi' ? 'hi' : '{"matches":[]}';
    } };
    const search = new Search({ root: temporary(), models: [main] });
    assert.deepEqual(await search.status(), { ready: true });
    assert.deepEqual(await search.search('qimanga', 'q', titles), { matches: [] });
    assert.equal(calls[1].options.provider, 'qimanga');
    assert.equal(calls[1].options.timeout, 50_000);
});

test('search: entries no search can use are left out, not a failed search (EzScans lists a series with an empty slug)', async () => {
    let prompt;
    const main = { name: 'haiku', async ask(text) { prompt = text; return '{"matches":[{"i":1,"c":90}]}'; } };
    const search = new Search({ root: temporary(), models: [main] });
    const listed = [...titles, { id: '', title: '숨은 신록 끝에서' }, { id: 'd', title: '  ' }, titles[1], { id: 'e', title: 'x'.repeat(401) }];
    assert.deepEqual(await search.search('ezmanga', 'mount hua', listed), await new Search({ root: temporary(), models: [main] }).search('ezmanga', 'mount hua', titles));
    assert.ok(!prompt.includes('숨은') && !prompt.includes('x'.repeat(401)));
});

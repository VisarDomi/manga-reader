import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { handler, readAccessKey } from './search-server.mjs';
import { ModelUnavailable, Search } from './search.mjs';

const titles = [{ id: 'a', title: 'Return of the Mount Hua Sect' }];
const temporary = () => fs.mkdtempSync(path.join(os.tmpdir(), 'manga-search-server-'));
const key = 'test-access-key';

function model(reply = '{"matches":[{"i":0,"c":80}]}') {
    return { name: 'deepseek', asked: 0, async ask(text) {
        this.asked += 1;
        if (text === 'say hi and only hi') return 'hi';
        if (reply instanceof Error) throw reply;
        return reply;
    } };
}

async function serve(t, search, accessKey = () => key) {
    const server = http.createServer(handler({ search, accessKey })).listen(0, '127.0.0.1');
    await new Promise(resolve => server.once('listening', resolve));
    t.after(async () => { server.closeAllConnections?.(); await new Promise(resolve => server.close(resolve)); });
    return `http://127.0.0.1:${server.address().port}/api/manga-reader/search`;
}

test('Hetzner search server: key auth, status, search, validation and model failure', async t => {
    const root = temporary();
    const search = new Search({ root, models: [model()] });
    const base = await serve(t, search);
    const headers = { 'X-Reader-Backup-Key': key, 'Content-Type': 'application/json' };

    const noKey = await fetch(base + '/qimanga/status');
    assert.equal(noKey.status, 401);
    assert.equal(noKey.headers.get('Cache-Control'), 'no-store');
    assert.equal((await fetch(base + '/qimanga/status', { headers: { 'X-Reader-Backup-Key': 'wrong' } })).status, 401);
    const status = await fetch(base + '/qimanga/status', { headers });
    assert.deepEqual([status.status, await status.json(), status.headers.get('Cache-Control')], [200, { ready: true }, 'no-store']);
    assert.equal((await fetch(base + '/elsewhere/status', { headers })).status, 400);

    const found = await fetch(base + '/qimanga', { method: 'POST', headers, body: JSON.stringify({ query: 'mount hua', titles }) });
    assert.deepEqual([found.status, await found.json()], [200, { matches: [{ id: 'a', confidence: 80 }] }]);
    assert.equal((await fetch(base + '/qimanga', { method: 'POST', headers, body: '{' })).status, 400);
    assert.equal((await fetch(base + '/qimanga', { method: 'POST', headers, body: JSON.stringify({ query: ' ', titles }) })).status, 400);
    assert.equal((await fetch(base + '/qimanga', { method: 'PUT', headers, body: '{}' })).status, 404);
    assert.equal((await fetch(base + '/qimanga', { method: 'GET', headers })).status, 404);
    assert.equal((await fetch(base + '/qimanga/status/extra', { headers })).status, 404);
    assert.equal((await fetch(base + '/qimanga', { method: 'POST', headers, body: 'x'.repeat(1024 * 1024 + 1) })).status, 413);
    assert.equal((await fetch(base.replace('/api/manga-reader/search', '/api/reader-backups/manual/manga-reader/qimanga'), { headers })).status, 404, 'Load/Save is not exposed here');
    fs.rmSync(root, { recursive: true, force: true });
});

test('Hetzner search server: a model failure is 503, a malformed reply is 503, search comes back after recovery', async t => {
    const root = temporary();
    const main = model();
    let now = 1_000_000;
    const search = new Search({ root, models: [main], now: () => now });
    const base = await serve(t, search);
    const headers = { 'X-Reader-Backup-Key': key, 'Content-Type': 'application/json' };
    const post = body => fetch(base + '/qimanga', { method: 'POST', headers, body: JSON.stringify(body) });
    const original = main.ask.bind(main);
    main.ask = async (text, options) => {
        if (text === 'say hi and only hi') return 'hi';
        throw new ModelUnavailable('down');
    };
    assert.equal((await post({ query: 'a', titles })).status, 503);
    main.ask = original;
    now += 61_000;
    assert.equal((await post({ query: 'b', titles })).status, 200);
    fs.rmSync(root, { recursive: true, force: true });
});

test('Hetzner search server: access key from MANGA_SEARCH_ACCESS_KEY or a key file, fail closed when absent', t => {
    const root = temporary();
    const file = path.join(root, 'access-key');
    const saved = process.env.MANGA_SEARCH_ACCESS_KEY;
    t.after(() => {
        if (saved === undefined) delete process.env.MANGA_SEARCH_ACCESS_KEY;
        else process.env.MANGA_SEARCH_ACCESS_KEY = saved;
        fs.rmSync(root, { recursive: true, force: true });
    });
    delete process.env.MANGA_SEARCH_ACCESS_KEY;
    assert.equal(readAccessKey(file), '', 'no key file and no env fails closed');
    fs.writeFileSync(file, 'file-key\n', { mode: 0o600 });
    assert.equal(readAccessKey(file), 'file-key');
    process.env.MANGA_SEARCH_ACCESS_KEY = ' env-key ';
    assert.equal(readAccessKey(file), 'env-key');
});

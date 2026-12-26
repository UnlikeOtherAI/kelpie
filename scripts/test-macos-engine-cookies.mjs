#!/usr/bin/env node
// Checks in the real Mac browser that ordinary tabs have the same cookies in WebKit and Chromium.
// Runs a copy of KelpieEmbeddingHost.app under its own bundle id, so its cookies, settings and
// control port are thrown away afterwards and an installed Kelpie is not touched. All cookies
// are synthetic; nothing prints a value.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const sourceAppPath = process.argv[2];
if (!sourceAppPath || !fs.existsSync(sourceAppPath)) {
  console.error('Usage: node scripts/test-macos-engine-cookies.mjs <path-to-KelpieEmbeddingHost.app>');
  process.exit(2);
}

const ENGINES = ['webkit', 'chromium'];
const other = (engine) => (engine === 'webkit' ? 'chromium' : 'webkit');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const run = (tool, ...args) => execFileSync(tool, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });

// MARK: - The app under test

const bundleId = `com.unlikeotherai.kelpie.enginecookies.t${randomBytes(4).toString('hex')}`;
const suite = `${bundleId}.kelpie.browser.default`;
const library = path.join(os.homedir(), 'Library');
const support = path.join(library, 'Application Support', bundleId);
const chromiumProfile = path.join(support, 'kelpie-cef-cache');
const ledgerPath = path.join(chromiumProfile, 'kelpie-engine-cookies.plist');
const webKitData = path.join(library, 'WebKit', bundleId);
const httpStorages = path.join(library, 'HTTPStorages', bundleId);
const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'kelpie-engine-cookies-'));
const appPath = path.join(tempDir, 'KelpieEmbeddingHost.app');

function stageApp() {
  run('/usr/bin/ditto', sourceAppPath, appPath);
  run('/usr/libexec/PlistBuddy', '-c', `Set :CFBundleIdentifier ${bundleId}`, path.join(appPath, 'Contents', 'Info.plist'));
  const frameworks = path.join(appPath, 'Contents', 'Frameworks');
  const entitlements = path.resolve(import.meta.dirname, '../core/apple/Helpers/KelpieHelper.entitlements');
  for (const entry of fs.readdirSync(frameworks)) {
    if (!entry.startsWith('Kelpie Helper') || !entry.endsWith('.app')) continue;
    run('/usr/bin/codesign', '--force', '--sign', '-', '--entitlements', entitlements, path.join(frameworks, entry));
  }
  run('/usr/bin/codesign', '--force', '--sign', '-', path.join(frameworks, 'Chromium Embedded Framework.framework'));
  run('/usr/bin/codesign', '--force', '--sign', '-', appPath);
}

function removeProfile() {
  for (const folder of [
    support, webKitData, httpStorages, tempDir, path.join(library, 'Caches', bundleId),
    path.join(library, 'Saved Application State', `${bundleId}.savedState`),
  ]) fs.rmSync(folder, { recursive: true, force: true });
  for (const domain of [bundleId, suite]) {
    try { run('/usr/bin/defaults', 'delete', domain); } catch { /* never written */ }
  }
}

let host = null;
let logs = '';

async function freePort() {
  const server = net.createServer();
  await new Promise((resolve) => server.listen(0, '::', resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
}

/** Starts the browser with `engine` as its default; `restore` keeps the tabs it had. */
async function launch(engine, { restore = false } = {}) {
  if (host) await quit();
  let port = await freePort();
  run('/usr/bin/defaults', 'write', suite, 'com.kelpie.renderer-engine', '-string', engine);
  run('/usr/bin/defaults', 'write', suite, 'hideWelcomeCard', '-bool', 'YES');
  if (!restore) {
    for (const key of ['sessionTabs', 'sessionTabURLs', 'sessionActiveIndex']) {
      try { run('/usr/bin/defaults', 'delete', suite, key); } catch { /* never written */ }
    }
  }
  const child = spawn(path.join(appPath, 'Contents', 'MacOS', 'KelpieEmbeddingHost'), [
    '--control-port', String(port), '-ApplePersistenceIgnoreState', 'YES', '-NSQuitAlwaysKeepsWindows', 'NO',
    '-hideWelcomeCard', 'YES',
  ], { stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, NSUnbufferedIO: 'YES' } });
  host = { child, port, exited: new Promise((resolve) => child.on('exit', resolve)), output: '' };
  for (const stream of [child.stdout, child.stderr]) {
    stream.on('data', (chunk) => {
      const text = String(chunk);
      logs += text;
      if (host?.child === child) {
        host.output += text;
        const fallback = text.match(/\[ServerState\] Port \d+ in use, falling back to (\d+)/);
        if (fallback) host.port = Number(fallback[1]);
      }
    });
  }
  await waitFor('the control port', async () => {
    assert.equal(child.exitCode, null, `The browser exited early (${child.exitCode}): ${host.output.slice(-500)}`);
    return (await fetch(`http://127.0.0.1:${host.port}/health`)).ok;
  }, 60000);
  await waitFor('the first window', async () => (await api('get-tabs')).tabs.length > 0);
  const renderer = await api('get-renderer');
  assert.equal(renderer.engine, engine, `Expected browser default engine ${engine}, got ${renderer.engine}`);
}

/** A normal quit, or with `kill` the end a crash or power cut gives it. */
async function quit({ kill = false } = {}) {
  if (!host) return;
  const { child, exited } = host;
  if (kill) child.kill('SIGKILL');
  else {
    run('/usr/bin/swift', '-e', `import AppKit; NSRunningApplication(processIdentifier: ${child.pid})?.terminate()`);
    await Promise.race([exited, sleep(10000)]);
    if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
  }
  await exited;
  host = null;
}

async function api(method, body = {}) {
  const response = await fetch(`http://127.0.0.1:${host.port}/v1/${method}`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
  });
  const json = await response.json();
  assert.equal(json.success, true, `${method}: ${JSON.stringify(json.error)}`);
  return json;
}

async function waitFor(label, check, timeout = 20000) {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    try {
      const value = await check();
      if (value) return value;
    } catch (error) { last = error; }
    await sleep(100);
  }
  throw new Error(`Timed out waiting for ${label}${last ? `: ${last.message}` : ''}`);
}

// MARK: - The site

/** Name -> attributes of the cookies a sign-in sets. The usual kinds, as real sites send them. */
const LOGIN = {
  session: 'HttpOnly',
  lasting: 'HttpOnly; Max-Age=86400',
  lax: 'SameSite=Lax; Max-Age=86400',
  strict: 'HttpOnly; SameSite=Strict; Max-Age=86400',
};
const NAMES = Object.keys(LOGIN).sort();
const LASTING = NAMES.filter((name) => name !== 'session');
const issued = {};
/** Every page request with the valid login cookies it carried. */
const pageLoads = [];

function startSite() {
  const server = http.createServer((request, response) => {
    const url = new URL(request.url, 'http://site');
    const site = request.headers.host;
    const sent = Object.fromEntries((request.headers.cookie ?? '').split('; ').filter(Boolean).map((part) => part.split(/=(.*)/s)));
    const valid = Object.keys(sent).filter((name) => sent[name] === issued[site]?.[name]).sort();
    const headers = { 'Cache-Control': 'no-store' };
    if (url.pathname === '/login') {
      issued[site] = Object.fromEntries(NAMES.map((name) => [name, randomBytes(12).toString('hex')]));
      headers['Set-Cookie'] = NAMES.map((name) => `${name}=${issued[site][name]}; Path=/; ${LOGIN[name]}`);
    } else if (url.pathname === '/logout') {
      headers['Set-Cookie'] = NAMES.map((name) => `${name}=; Path=/; Max-Age=0; ${LOGIN[name].replace(/; Max-Age=\d+|Max-Age=\d+/, '')}`);
    } else if (url.pathname === '/chips') {
      headers['Set-Cookie'] = 'chips=1; Path=/; Secure; SameSite=None; Partitioned; Max-Age=86400';
    } else if (url.pathname === '/page') {
      pageLoads.push({ mark: url.searchParams.get('mark'), valid });
      headers['Content-Type'] = 'text/html';
      return response.writeHead(200, headers).end('<!doctype html><title>Cookie page</title><h1>Cookie page</h1>');
    } else if (url.pathname !== '/who') {
      return response.writeHead(404).end();
    }
    // `sent` tells a signed-out browser from one that still sends old cookies.
    return response.writeHead(200, { ...headers, 'Content-Type': 'application/json' })
      .end(JSON.stringify({ valid, sent: Object.keys(sent).filter((name) => NAMES.includes(name)).sort() }));
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server)));
}

let sitePort = 0;
const address = (name, file) => `http://${name}:${sitePort}/${file}`;
let mark = 0;

/** Opens a page and returns its tab with the login cookies its very first request carried. */
async function open(engine, name = '127.0.0.1', options = {}) {
  const id = String(++mark);
  const { tabId } = await api('new-tab', { engine, url: address(name, `page?mark=${id}`), ...options });
  const load = await waitFor(`a page in ${engine}`, () => pageLoads.find((entry) => entry.mark === id));
  await waitFor('the page to finish', async () => {
    const tab = (await api('get-tabs')).tabs.find((entry) => entry.id === tabId);
    return tab?.engine === engine && !tab.isLoading && tab.title === 'Cookie page';
  });
  return { tabId, engine, first: load.valid };
}

/** Requests `file` from inside the page, as the site's own script would. */
async function visit(tab, file) {
  const expression = `(() => { const x = new XMLHttpRequest(); x.open('GET', '/${file}', false); x.send(); return x.responseText })()`;
  return JSON.parse((await api('evaluate', { tabId: tab.tabId, expression })).result);
}

/** Waits until the page sends exactly the login cookies `names`; returns the seconds it took. */
async function expectLogin(tab, names, label) {
  const started = Date.now();
  let seen;
  try {
    await waitFor(label, async () => {
      seen = await visit(tab, 'who');
      return JSON.stringify(seen) === JSON.stringify({ valid: names, sent: names });
    }, 10000);
  } catch (error) {
    throw new Error(`${label}: ${tab.engine} sent ${JSON.stringify(seen)}, expected ${JSON.stringify(names)}`, { cause: error });
  }
  return (Date.now() - started) / 1000;
}

const storeOf = async (tab, filter = {}) => (await api('get-cookies', { tabId: tab.tabId, all: true, ...filter })).cookies;
const engines = async () => (await api('get-cookie-sync-status')).engines;

// MARK: - Checks

const checks = [];
const check = (name, body) => checks.push({ name, body });

for (const engine of ENGINES) {
  check(`a login only ${engine} has at launch reaches ${other(engine)}'s first page`, async () => {
    // Older versions left logins only one engine has: rebuild that by emptying the other one.
    await launch(engine);
    await visit(await open(engine), 'login');
    await sleep(8000);
    await quit();
    fs.rmSync(ledgerPath, { force: true });
    if (engine === 'webkit') fs.rmSync(chromiumProfile, { recursive: true, force: true });
    else {
      fs.rmSync(webKitData, { recursive: true, force: true });
      fs.rmSync(httpStorages, { recursive: true, force: true });
      try { run('/usr/bin/defaults', 'delete', suite, 'kelpie.browser.website-store'); } catch { /* never written */ }
    }
    await launch(other(engine));
    const tab = await open(other(engine));
    assert.deepEqual(tab.first, LASTING, `${other(engine)}'s first request`);
    await quit();
  });
}

check('sign-in and sign-out reach the other engine while both have the site open', async () => {
  await launch('webkit');
  const tabs = { webkit: await open('webkit'), chromium: await open('chromium') };
  for (const engine of [...ENGINES, ...ENGINES]) {
    await visit(tabs[engine], 'login');
    const arrived = await expectLogin(tabs[other(engine)], NAMES, `sign-in from ${engine}`);
    await expectLogin(tabs[engine], NAMES, `${engine} keeps its own sign-in`);
    await visit(tabs[engine], 'logout');
    const left = await expectLogin(tabs[other(engine)], [], `sign-out from ${engine}`);
    await sleep(4000);
    for (const tab of Object.values(tabs)) await expectLogin(tab, [], `still signed out after ${engine}`);
    console.log(`  ${engine} -> ${other(engine)}: signed in after ${arrived.toFixed(1)} s, out after ${left.toFixed(1)} s`);
  }
});

check('attributes survive the crossing', async () => {
  const tabs = { webkit: await open('webkit'), chromium: await open('chromium') };
  const normalize = (list) => list.map(({ value, sameSite, ...rest }) => ({
    ...rest,
    // Newer macOS WebKit reads a cookie stored without SameSite back as "None"; Chromium
    // rejects SameSite=None without Secure, so Kelpie writes it as "Unspecified" there.
    sameSite: rest.name.endsWith('-Unspecified') && (sameSite === 'None' || sameSite === 'Unspecified')
      ? 'Unspecified'
      : sameSite,
  })).sort((a, b) => a.name.localeCompare(b.name));
  for (const engine of ENGINES) {
    const domain = `${engine}.kelpie-test.example`;
    const expiry = Math.floor(Date.now() / 1000) + 86400;
    const cookies = ['Strict', 'Lax', 'None', 'Unspecified'].flatMap((sameSite) => [
      { name: `lasting-${sameSite}`, value: 'v', domain, path: '/a', sameSite, secure: true, httpOnly: true, expires: expiry },
      { name: `session-${sameSite}`, value: 'v', domain: `.${domain}`, sameSite, secure: sameSite === 'None', httpOnly: false },
    ]);
    const report = await api('set-cookies', { tabId: tabs[engine].tabId, cookies });
    assert.deepEqual(report.failed, [], `${engine} took the cookies`);
    const read = async (tab) => normalize(await storeOf(tab, { domain }));
    const written = await read(tabs[engine]);
    assert.equal(written.length, cookies.length);
    assert.deepEqual(await read(tabs[other(engine)]), written, `${engine}'s cookies in ${other(engine)}`);
  }
});

check('a real HTTPS page sees what the other engine set', async () => {
  for (const engine of ENGINES) {
    const tabs = {};
    for (const each of ENGINES) tabs[each] = (await api('new-tab', { engine: each, url: 'https://example.com/' })).tabId;
    for (const each of ENGINES) {
      await waitFor(`example.com page load in ${each}`, async () => {
        const tab = (await api('get-tabs')).tabs.find((entry) => entry.id === tabs[each]);
        return tab && !tab.isLoading && (tab.url ?? '').startsWith('https://example.com');
      }, 30000);
    }
    const read = (each) => api('evaluate', { tabId: tabs[each], expression: 'location.protocol + document.cookie' });
    for (const each of ENGINES) await waitFor(`example.com in ${each}`, async () => (await read(each)).result.startsWith('https:'), 30000);
    const name = `kelpietest${engine}`;
    await api('evaluate', { tabId: tabs[engine], expression: `document.cookie = '${name}=1; Secure; Path=/; Max-Age=600'; document.cookie = '${name}plain=1; Path=/'` });
    for (const each of ENGINES) {
      await waitFor(`${engine}'s cookies in ${each}`, async () => {
        const { result } = await read(each);
        return result.includes(`${name}=1`) && result.includes(`${name}plain=1`);
      });
    }
    for (const each of ENGINES) await api('close-tab', { tabId: tabs[each] });
  }
});

check('a tab keeps its login through repeated engine switches', async () => {
  const tab = await open('webkit');
  await visit(tab, 'login');
  for (let round = 0; round < 10; round += 1) {
    tab.engine = other(tab.engine);
    await api('set-renderer', { tabId: tab.tabId, engine: tab.engine });
    await waitFor('the page after the switch', async () => (await visit(tab, 'who')).valid.length === NAMES.length, 15000);
    if (round % 3 === 2) await visit(tab, 'login');
  }
  await visit(tab, 'logout');
  tab.engine = other(tab.engine);
  await api('set-renderer', { tabId: tab.tabId, engine: tab.engine });
  await waitFor('the page after signing out', async () => (await visit(tab, 'who')).sent.length === 0, 15000);
});

check('an isolated partition and the shared store never mix', async () => {
  const shared = [await open('webkit'), await open('chromium')];
  for (const engine of ENGINES) {
    const isolated = await open(engine, '127.0.0.1', { partition: `isolated-${engine}` });
    await visit(isolated, 'login');
    await sleep(3000);
    for (const tab of shared) await expectLogin(tab, [], `${engine} partition stays out of ${tab.engine}`);
    await visit(shared[0], 'login');
    await expectLogin(shared[1], NAMES, 'the shared login');
    assert.deepEqual((await visit(isolated, 'who')).valid, [], `the shared login stays out of the ${engine} partition`);
    await visit(shared[0], 'logout');
    await expectLogin(shared[1], [], 'the shared sign-out');
    assert.deepEqual((await visit(isolated, 'who')).sent, NAMES, `the ${engine} partition keeps its own login`);
  }
});

check('partitioned (CHIPS) cookies stay in Chromium and are counted', async () => {
  const chromium = await open('chromium', 'localhost');
  await visit(chromium, 'chips');
  const names = (await storeOf(chromium)).map((cookie) => cookie.name);
  assert.ok(names.includes('chips'), 'Chromium stored the partitioned cookie');
  const webkit = await open('webkit', 'localhost');
  await sleep(3000);
  assert.equal((await storeOf(webkit, { name: 'chips' })).length, 0, 'WebKit must not get it as an ordinary cookie');
  assert.ok((await engines()).partitioned >= 1);
});

check('cookies Chromium refuses or drops stay in WebKit', async () => {
  const webkit = await open('webkit');
  await open('chromium');
  const before = await engines();
  // WebKit stores __Host- cookies with a non-root path; Chromium enforces RFC 6265bis and refuses them.
  const hostPrefix = await api('set-cookies', {
    tabId: webkit.tabId,
    cookies: [{ name: '__Host-bad', value: 'v', domain: 'prefix.kelpie-test.example', path: '/sub', secure: true, expires: Date.now() / 1000 + 86400 }],
  });
  assert.equal(hostPrefix.set, 1, 'WebKit stored the non-root __Host- cookie');
  assert.equal((await engines()).webkitOnly, before.webkitOnly + 1, 'Chromium refused the non-root __Host- cookie');
  const crowd = Array.from({ length: 200 }, (_, index) => ({ name: `c${index}`, value: 'v', domain: 'crowd.kelpie-test.example', expires: Date.now() / 1000 + 86400 }));
  await api('set-cookies', { tabId: webkit.tabId, cookies: crowd });
  await sleep(4000);
  const kept = await storeOf(webkit, { domain: 'crowd.kelpie-test.example' });
  const status = await engines();
  console.log(`  200 cookies for one site: WebKit holds ${kept.length}, only there ${status.webkitOnly - before.webkitOnly - 1}`);
  assert.equal(kept.length, 200, 'Chromium dropping cookies over its limit must not sign WebKit out');
  assert.ok(status.webkitOnly > before.webkitOnly + 1, 'Evicted cookies are counted as webkitOnly');
  assert.equal((await storeOf(webkit, { name: '__Host-bad' })).length, 1);
});

check('a large store crosses quickly', async () => {
  const webkit = await open('webkit');
  await open('chromium');
  const before = await engines();
  const started = Date.now();
  for (let batch = 0; batch < 2; batch += 1) {
    const cookies = Array.from({ length: 480 }, (_, index) => ({
      name: `bulk${index}`, value: 'v'.repeat(200), domain: `.site${batch}x${index % 24}.example`, secure: index % 2 === 0, expires: Date.now() / 1000 + 86400,
    }));
    assert.equal((await api('set-cookies', { tabId: webkit.tabId, cookies })).set, 480);
  }
  const written = (Date.now() - started) / 1000;
  assert.equal((await engines()).shared, before.shared + 960);
  const idle = Date.now();
  await engines();
  console.log(`  960 cookies in ${written.toFixed(1)} s; comparing both stores again took ${((Date.now() - idle) / 1000).toFixed(2)} s`);
  await quit();
});

for (const engine of ENGINES) {
  for (const [kill, delay] of [[false, 0], [true, 1500], [true, 9000]]) {
    check(`signing out in ${engine} lasts (${kill ? 'crash' : 'quit'} after ${delay / 1000} s)`, async () => {
      await launch(engine);
      const tabs = { webkit: await open('webkit'), chromium: await open('chromium') };
      await visit(tabs[engine], 'login');
      await expectLogin(tabs[other(engine)], NAMES, 'sign-in');
      await sleep(8000);
      await visit(tabs[engine], 'logout');
      await expectLogin(tabs[other(engine)], [], 'sign-out');
      await sleep(delay);
      await quit({ kill });
      for (const next of [other(engine), engine]) {
        await launch(next);
        for (const each of ENGINES) assert.deepEqual((await visit(await open(each), 'who')).sent, [], `${each} after relaunching in ${next}`);
        await quit();
      }
    });
  }
}

check('a login lasts a crash and a restored Chromium tab has it at once', async () => {
  await launch('webkit');
  const webkit = await open('webkit');
  await visit(webkit, 'login');
  // Seed extra sites so the check is self-contained even when run on its own.
  await api('set-cookies', {
    tabId: webkit.tabId,
    cookies: [1, 2, 3].map((n) => ({ name: `keep${n}`, value: '1', domain: `.keep${n}.kelpie-test.example`, expires: Date.now() / 1000 + 86400 })),
  });
  const tab = await open('chromium');
  await expectLogin(tab, NAMES, 'sign-in');
  await api('switch-tab', { tabId: tab.tabId });
  await sleep(4000);
  await quit();
  // A store that lost everything, as Chromium's did in the temporary folder, is filled again.
  for (const name of ['Cookies', 'Cookies-journal']) {
    for (const folder of ['Default', 'Default/Network']) fs.rmSync(path.join(chromiumProfile, folder, name), { force: true });
  }
  const loaded = pageLoads.length;
  await launch('chromium', { restore: true });
  const restored = await waitFor('the restored page', () => pageLoads[loaded]);
  assert.deepEqual(restored.valid, LASTING, 'the restored tab\'s first request');
  for (const each of ENGINES) await expectLogin(await open(each), LASTING, `${each} after a restart`);
});

check('the record on disk is private and holds no cookie', async () => {
  await waitFor('the record', () => fs.existsSync(ledgerPath));
  assert.equal(fs.statSync(ledgerPath).mode & 0o777, 0o600);
  const record = fs.readFileSync(ledgerPath, 'latin1');
  for (const name of LASTING) assert.ok(!record.includes(issued[`127.0.0.1:${sitePort}`][name]), 'no value on disk');
  assert.ok(!record.includes('127.0.0.1'), 'no site on disk');
  await quit();
});

// MARK: - Running

const only = process.argv[3];
let failures = 0;
const site = await startSite();
sitePort = site.address().port;
try {
  stageApp();
  for (const { name, body } of checks.filter((entry) => !only || entry.name.includes(only))) {
    try {
      // A check normally carries on in the browser the one before it left running.
      if (!host) await launch('webkit');
      if (/^(a login|signing out)/.test(name)) await quit();
      await body();
      console.log(`ok - ${name}`);
    } catch (error) {
      failures += 1;
      console.log(`not ok - ${name}\n  ${error.message}`);
      await quit({ kill: true });
    }
  }
} finally {
  await quit({ kill: true });
  site.close();
  removeProfile();
}
const reported = logs.split('\n').filter((line) => /\[(CEF|EngineCookie|DefaultCookieStore)/.test(line));
if (failures && reported.length) console.log([...new Set(reported)].slice(-40).join('\n'));
console.log(failures ? `${failures} failed` : 'All checks passed');
process.exit(failures ? 1 : 0);

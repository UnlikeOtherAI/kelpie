#!/usr/bin/env node
// Real macOS Chromium (CEF) pop-up end-to-end verification against KelpieEmbeddingHost.app.
// Drives an isolated control port so any installed /Applications/Kelpie.app on 8420 is untouched.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const sourceAppPath = process.argv[2];
if (!sourceAppPath || !fs.existsSync(sourceAppPath)) {
  console.error('Usage: node scripts/test-macos-cef-popup.mjs <path-to-KelpieEmbeddingHost.app>');
  process.exit(2);
}

// Stage an isolated copy and sign inside-out so CEF helpers modified by
// install_name_tool keep KelpieHelper.entitlements and valid arm64 signatures.
const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'kelpie-cef-popup-'));
const appPath = path.join(tempDir, 'KelpieEmbeddingHost.app');
const launchStartedAt = Date.now();
execFileSync('/usr/bin/ditto', [sourceAppPath, appPath]);
const frameworksDir = path.join(appPath, 'Contents', 'Frameworks');
const helperEntitlements = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../core/apple/Helpers/KelpieHelper.entitlements');
for (const entry of fs.readdirSync(frameworksDir)) {
  if (!entry.startsWith('Kelpie Helper') || !entry.endsWith('.app')) continue;
  execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', '--entitlements', helperEntitlements, path.join(frameworksDir, entry)], { stdio: 'pipe' });
}
execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', path.join(frameworksDir, 'Chromium Embedded Framework.framework')], { stdio: 'pipe' });
execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', appPath], { stdio: 'pipe' });

const executable = path.join(appPath, 'Contents', 'MacOS', 'KelpieEmbeddingHost');
assert.ok(fs.existsSync(executable), `Executable not found: ${executable}`);

function sleep(ms) { return new Promise((resolve) => setTimeout(resolve, ms)); }

async function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close((err) => (err ? reject(err) : resolve(port)));
    });
    server.on('error', reject);
  });
}

function startFixtureServer() {
  const server = http.createServer((req, res) => {
    const reqUrl = new URL(req.url, 'http://127.0.0.1');
    if (reqUrl.pathname === '/opener') {
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(`<!doctype html><title>CEF Opener</title><body>
  <h1>Opener Host</h1><div id="status">waiting</div><button id="open-oauth">Open OAuth</button>
  <script>
    window.receivedMessages = [];
    window.addEventListener('message', (e) => {
      window.receivedMessages.push(e.data);
      document.getElementById('status').textContent = typeof e.data === 'object' ? JSON.stringify(e.data) : String(e.data);
    });
    window.openOAuthPopup = function(name, tag) {
      const url = location.origin + '/oauth?tag=' + encodeURIComponent(tag || 'default');
      window.lastPopup = window.open(url, name || 'oauth-cef', 'width=520,height=640');
      return !!window.lastPopup;
    };
    document.getElementById('open-oauth').addEventListener('click', () => window.openOAuthPopup('oauth-click', 'click'));
  </script></body>`);
      return;
    }
    if (reqUrl.pathname === '/oauth') {
      const tag = reqUrl.searchParams.get('tag') || 'default';
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(`<!doctype html><title>OAuth Sign In (${tag})</title>
<body style="font:16px system-ui;padding:20px">
  <h1>Sign in with Provider (${tag})</h1>
  <label>Email <input id="email" type="text" value=""></label>
  <button id="approve">Approve</button><button id="self-close">Done</button>
  <script>
    window.approved = 0;
    document.getElementById('approve').addEventListener('click', () => {
      window.approved += 1;
      const email = document.getElementById('email').value;
      if (window.opener && !window.opener.closed) {
        window.opener.postMessage({ type: 'oauth-approved', email, tag: ${JSON.stringify(tag)} }, '*');
      }
    });
    document.getElementById('self-close').addEventListener('click', () => window.close());
  </script></body>`);
      return;
    }
    res.writeHead(404);
    res.end('not found');
  });
  return new Promise((resolve, reject) => {
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({ server, port: addr.port, baseUrl: `http://127.0.0.1:${addr.port}` });
    });
    server.on('error', reject);
  });
}

async function apiPost(port, endpoint, body = {}, extraHeaders = {}) {
  let res;
  try {
    res = await fetch(`http://127.0.0.1:${port}${endpoint}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...extraHeaders },
      body: JSON.stringify(body),
    });
  } catch (err) {
    throw new Error(`POST ${endpoint} (${body.method || ''}) failed: ${err.cause?.message || err.message}`, { cause: err });
  }
  const text = await res.text();
  if (!text) return { status: res.status, json: null };
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    throw new Error(`Non-JSON response from ${endpoint} (${res.status}): ${text}`);
  }
  return { status: res.status, json };
}

const MCP_HEADERS = {
  Accept: 'application/json, text/event-stream',
  'MCP-Protocol-Version': '2025-06-18',
};

let rpcId = 0;
async function mcpCall(port, method, params = {}, tabId = undefined) {
  const request = { version: 1, method, params };
  if (tabId !== undefined) request.tabId = tabId;
  const { status, json } = await apiPost(
    port,
    '/mcp',
    {
      jsonrpc: '2.0',
      id: ++rpcId,
      method: 'tools/call',
      params: { name: 'kelpie_browser_control', arguments: { request } },
    },
    MCP_HEADERS,
  );
  assert.equal(status, 200, `MCP HTTP status ${status}: ${JSON.stringify(json)}`);
  assert.equal(json.error, undefined, `MCP JSON-RPC error: ${JSON.stringify(json)}`);
  const text = json.result?.content?.[0]?.text;
  assert.ok(text, `Missing MCP tool text in ${JSON.stringify(json)}`);
  return JSON.parse(text);
}

function isPidAlive(pid) {
  try { process.kill(pid, 0); return true; } catch { return false; }
}

async function waitFor(label, fn, timeoutMs = 15000, intervalMs = 150) {
  const deadline = Date.now() + timeoutMs;
  let lastErr;
  while (Date.now() < deadline) {
    try {
      const val = await fn();
      if (val) return val;
    } catch (err) {
      lastErr = err;
    }
    await sleep(intervalMs);
  }
  throw new Error(
    `Timed out waiting for ${label}${lastErr ? `: ${lastErr.message}${lastErr.cause ? ` (${lastErr.cause.code || lastErr.cause.message})` : ''}` : ''}`,
  );
}

function listQuartzWindowsForPid(pid) {
  const swiftCode = [
    'import CoreGraphics; import Foundation',
    `let target = Int32(${pid})`,
    'let list = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []',
    'let matched = list.compactMap { info -> [String: Any]? in',
    '  guard let p = info[kCGWindowOwnerPID as String] as? Int32, p == target else { return nil }',
    '  if ((info[kCGWindowLayer as String] as? Int) ?? -1) != 0 { return nil }',
    '  let b = (info[kCGWindowBounds as String] as? [String: Any]) ?? [:]',
    '  let w = (b["Width"] as? Double) ?? 0; let h = (b["Height"] as? Double) ?? 0',
    '  if w < 50 || h < 50 { return nil }',
    '  return ["name": (info[kCGWindowName as String] as? String) ?? "", "width": w, "height": h]',
    '}',
    'print(String(data: try JSONSerialization.data(withJSONObject: matched), encoding: .utf8)!)',
  ].join('\n');
  return JSON.parse(execFileSync('/usr/bin/swift', ['-e', swiftCode], { encoding: 'utf8' }).trim());
}

function clickPopupCloseButton(pid, titlePrefix) {
  const swiftCode = [
    'import ApplicationServices; import Foundation',
    'guard AXIsProcessTrusted() else { fputs("AX_NOT_TRUSTED: Accessibility not granted to Bella worker\\n", stderr); exit(3) }',
    `let app = AXUIElementCreateApplication(Int32(${pid}))`,
    'var winsRef: CFTypeRef?',
    'guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success, let wins = winsRef as? [AXUIElement] else { fputs("AX_NO_WINDOWS\\n", stderr); exit(4) }',
    `let prefix = ${JSON.stringify(titlePrefix)}`,
    'for w in wins {',
    '  var titleRef: CFTypeRef?; _ = AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &titleRef)',
    '  guard let title = titleRef as? String, title.hasPrefix(prefix) else { continue }',
    '  var btnRef: CFTypeRef?',
    '  guard AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &btnRef) == .success else { fputs("AX_NO_CLOSE_BUTTON\\n", stderr); exit(5) }',
    '  let err = AXUIElementPerformAction(btnRef as! AXUIElement, kAXPressAction as CFString)',
    '  if err == .success { print("clicked-ax-close-button:\\(title)"); exit(0) }',
    '  fputs("AX_PRESS_FAILED:\\(err.rawValue)\\n", stderr); exit(6)',
    '}',
    'fputs("AX_WINDOW_NOT_FOUND\\n", stderr); exit(7)',
  ].join('\n');
  return execFileSync('/usr/bin/swift', ['-e', swiftCode], { encoding: 'utf8', timeout: 15000 }).trim();
}

async function listAllTabs(port) {
  const res = await mcpCall(port, 'tabs.list', {});
  assert.equal(res.ok, true, `tabs.list failed: ${JSON.stringify(res)}`);
  return res.value;
}
async function getHttpTabs(port) {
  const { status, json } = await apiPost(port, '/v1/get-tabs', {});
  assert.equal(status, 200);
  assert.equal(json.success, true, `get-tabs failed: ${JSON.stringify(json)}`);
  return json;
}
const waitForPopup = (port, openerTabId, label) =>
  waitFor(label, async () => (await listAllTabs(port)).find((t) => t.isPopup === true && t.openerTabId === openerTabId) || null);
const waitForTabGone = (port, tabIds, label) =>
  waitFor(label, async () => { const tabs = await listAllTabs(port); return tabIds.every((id) => !tabs.some((t) => t.id === id)); });

const waitForTabLoaded = (port, tabId, titlePart, label) =>
  waitFor(label, async () => {
    const tab = (await listAllTabs(port)).find((t) => t.id === tabId);
    return tab && !tab.isLoading && (!titlePart || String(tab.title || '').includes(titlePart)) ? tab : null;
  }, 25000);

async function openChromiumOpener(port, windowId, url, extra = {}) {
  const res = await apiPost(port, '/v1/new-tab', { windowId, engine: 'chromium', url, ...extra });
  assert.equal(res.json.success, true, `new-tab chromium failed: ${JSON.stringify(res.json)}`);
  const tabId = res.json.tab.id;
  const sel = await mcpCall(port, 'tabs.select', {}, tabId);
  assert.equal(sel.ok, true, `tabs.select failed on ${tabId}: ${JSON.stringify(sel)}`);
  await waitForTabLoaded(port, tabId, 'CEF Opener', `opener ${tabId} loaded`);
  const ready = await evalInTab(port, tabId, 'typeof window.openOAuthPopup === "function"');
  assert.equal(ready, true, `opener ${tabId} missing openOAuthPopup`);
  return res.json.tab;
}

async function evalInTab(port, tabId, expression) {
  const { json } = await apiPost(port, '/v1/evaluate', { tabId, expression });
  assert.equal(json.success, true, `evaluate failed on ${tabId}: ${JSON.stringify(json)}`);
  return json.result;
}

async function main() {
  const controlPort = await freePort();
  const fixture = await startFixtureServer();
  let hostProc = null;
  let hostPid = null;
  let hostExit = null;
  let hostLogs = '';

  const savedStateDir = path.join(
    os.homedir(), 'Library', 'Saved Application State', 'com.unlikeotherai.kelpie.embeddingverify.macos.savedState',
  );
  fs.rmSync(savedStateDir, { recursive: true, force: true });
  const cefCacheDir = path.join(
    os.homedir(), 'Library', 'Application Support', 'com.unlikeotherai.kelpie.embeddingverify.macos', 'kelpie-cef-cache',
  );
  for (const name of ['SingletonLock', 'SingletonCookie', 'SingletonSocket']) {
    fs.rmSync(path.join(cefCacheDir, name), { force: true });
  }

  try {
    hostProc = spawn(executable, [
      '--control-port', String(controlPort),
      '-ApplePersistenceIgnoreState', 'YES',
      '-NSQuitAlwaysKeepsWindows', 'NO',
      '-hideWelcomeCard', 'YES',
      '-sessionTabs', '',
      '-sessionTabURLs', '()',
    ], { stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, NSUnbufferedIO: 'YES' } });
    hostPid = hostProc.pid;
    hostProc.stdout.on('data', (chunk) => { hostLogs += chunk.toString('utf8'); });
    hostProc.stderr.on('data', (chunk) => { hostLogs += chunk.toString('utf8'); });
    hostProc.on('exit', (code, signal) => { hostExit = { code, signal }; });

    await waitFor('KelpieEmbeddingHost /health', async () => {
      if (hostExit) throw new Error(`Host exited early: ${JSON.stringify(hostExit)}`);
      const res = await fetch(`http://127.0.0.1:${controlPort}/health`);
      return res.ok;
    }, 30000);

    // Initialize MCP session (retry briefly in case NWListener restarts after Bonjour refusal).
    await waitFor('MCP initialize', async () => {
      if (hostExit) throw new Error(`Host exited during MCP init: ${JSON.stringify(hostExit)}`);
      const initResp = await apiPost(
        controlPort,
        '/mcp',
        {
          jsonrpc: '2.0',
          id: ++rpcId,
          method: 'initialize',
          params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'cef-popup-test', version: '1.0' } },
        },
        MCP_HEADERS,
      );
      assert.equal(initResp.status, 200);
      return true;
    }, 15000);
    await apiPost(controlPort, '/mcp', { jsonrpc: '2.0', method: 'notifications/initialized' }, MCP_HEADERS);

    // Wait for initial browser window registration.
    const initialTabs = await waitFor('initial window tab', async () => {
      const tabs = await listAllTabs(controlPort);
      return tabs.length >= 1 ? tabs : null;
    });
    const baseWindowId = initialTabs[0].windowId;
    const baseWindowCount = listQuartzWindowsForPid(hostPid).length;
    console.log(`[cef-popup] Host pid=${hostPid} port=${controlPort} baseWindowId=${baseWindowId} quartzWindows=${baseWindowCount}`);

    // Create an active Chromium opener tab in the main window.
    const openerTab = await openChromiumOpener(controlPort, baseWindowId, `${fixture.baseUrl}/opener`);
    const openerTabId = openerTab.id;
    assert.equal(openerTab.engine, 'chromium');

    // 1. Open Chromium pop-up via window.open with explicit size.
    const opened1 = await evalInTab(controlPort, openerTabId, `window.openOAuthPopup('oauth-1', 'primary')`);
    assert.equal(opened1, true, 'window.openOAuthPopup returned false');

    const popup1 = await waitForPopup(controlPort, openerTabId, 'popup #1 in tabs.list');
    assert.equal(popup1.isPopup, true);
    assert.equal(popup1.openerTabId, openerTabId);
    assert.equal(popup1.engine, 'chromium');
    assert.notEqual(popup1.windowId, baseWindowId);
    const popup1Win = await waitFor('popup #1 Quartz window sized', () => {
      const wins = listQuartzWindowsForPid(hostPid);
      return wins.find((w) => Math.abs(w.width - 520) <= 40 && w.height >= 600 && w.height <= 740) || null;
    });
    console.log(`[cef-popup] PASS: popup #1 Quartz window sized (${popup1Win.width}x${popup1Win.height})`);

    // Verify HTTP get-tabs agrees.
    const httpTabs1 = await getHttpTabs(controlPort);
    const flatHttpTabs1 = (httpTabs1.windows || []).flatMap((w) => w.tabs || []);
    const httpPopup1 = flatHttpTabs1.find((t) => t.id === popup1.id);
    assert.ok(httpPopup1, 'popup #1 missing from get-tabs');
    assert.equal(httpPopup1.isPopup, true);
    assert.equal(httpPopup1.openerTabId, openerTabId);

    // Wait for popup #1 OAuth page to finish loading before snapshotting.
    await waitForTabLoaded(controlPort, popup1.id, 'OAuth Sign In', 'popup #1 loaded');
    await waitFor('popup #1 OAuth DOM', async () => {
      const snap = await mcpCall(controlPort, 'tab.snapshot', { maxChars: 4000, maxElements: 50 }, popup1.id);
      if (!snap.ok) return null;
      const elements = snap.value?.elements || [];
      return elements.some((e) => e.name === 'Email') && elements.some((e) => e.name === 'Approve') ? snap : null;
    }, 20000);

    // 2. Snapshot, type, click inside Chromium pop-up, and verify window.opener.postMessage reaches opener.
    const snap1 = await mcpCall(controlPort, 'tab.snapshot', { maxChars: 4000, maxElements: 50 }, popup1.id);
    assert.equal(snap1.ok, true);
    const emailEl = snap1.value.elements.find((e) => e.name === 'Email');
    assert.ok(emailEl?.ref, `Email input missing from snapshot: ${JSON.stringify(snap1.value.elements)}`);

    const typed = await mcpCall(controlPort, 'tab.type', { ref: emailEl.ref, text: 'cef-user@example.test' }, popup1.id);
    assert.equal(typed.ok, true, `tab.type failed: ${JSON.stringify(typed)}`);

    const snap2 = await mcpCall(controlPort, 'tab.snapshot', { maxChars: 4000, maxElements: 50 }, popup1.id);
    assert.equal(snap2.ok, true);
    const approveEl = snap2.value.elements.find((e) => e.name === 'Approve');
    assert.ok(approveEl?.ref, 'Approve button missing after type');

    const clicked = await mcpCall(controlPort, 'tab.click', { ref: approveEl.ref }, popup1.id);
    assert.equal(clicked.ok, true, `tab.click failed: ${JSON.stringify(clicked)}`);

    // Verify window.opener.postMessage reached the opener.
    const openerStatus = await waitFor('postMessage received by opener', async () => {
      const msgJson = await evalInTab(controlPort, openerTabId, 'JSON.stringify(window.receivedMessages)');
      const msgs = JSON.parse(msgJson);
      return msgs.find((m) => m?.type === 'oauth-approved' && m?.email === 'cef-user@example.test') || null;
    });
    assert.equal(openerStatus.tag, 'primary');
    console.log('[cef-popup] PASS: window.open + tabs.list + snapshot + type + click + opener.postMessage');

    // 3. Close pop-up #1 via window.close() from inside the page.
    await evalInTab(controlPort, popup1.id, 'setTimeout(() => window.close(), 0); true');
    await waitForTabGone(controlPort, [popup1.id], 'popup #1 closed by window.close()');
    console.log('[cef-popup] PASS: window.close() from page');

    // 4. Open pop-up #2 and close via MCP tabs.close.
    await evalInTab(controlPort, openerTabId, `window.openOAuthPopup('oauth-2', 'mcp-close')`);
    const popup2 = await waitForPopup(controlPort, openerTabId, 'popup #2 open');
    const closedByMcp = await mcpCall(controlPort, 'tabs.close', {}, popup2.id);
    assert.equal(closedByMcp.ok, true, `tabs.close failed: ${JSON.stringify(closedByMcp)}`);
    await waitForTabGone(controlPort, [popup2.id], 'popup #2 removed after tabs.close');
    console.log('[cef-popup] PASS: tabs.close');

    // 5. Open pop-up #3 and close via macOS window close button (AXCloseButton).
    await evalInTab(controlPort, openerTabId, `window.openOAuthPopup('oauth-3', 'window-btn')`);
    const popup3 = await waitForPopup(controlPort, openerTabId, 'popup #3 open');
    await waitForTabLoaded(controlPort, popup3.id, 'OAuth Sign In', 'popup #3 loaded');
    await waitFor('popup #3 Quartz window present', () => listQuartzWindowsForPid(hostPid).length > baseWindowCount);
    let windowCloseButtonError = null;
    try {
      const btnResult = clickPopupCloseButton(hostPid, fixture.baseUrl);
      await waitForTabGone(controlPort, [popup3.id], 'popup #3 closed by window button');
      console.log(`[cef-popup] PASS: window close button (${btnResult})`);
    } catch (err) {
      windowCloseButtonError = err;
      console.error(`[cef-popup] WINDOW_CLOSE_BUTTON_BLOCKED: ${err.message}`);
      await mcpCall(controlPort, 'tabs.close', {}, popup3.id).catch(() => {});
      await waitForTabGone(controlPort, [popup3.id], 'popup #3 fallback cleanup').catch(() => {});
    }

    // 6. Close the opener tab while pop-up #4 is still open -> cascade close.
    const opener2 = await openChromiumOpener(controlPort, baseWindowId, `${fixture.baseUrl}/opener`);
    await evalInTab(controlPort, opener2.id, `window.openOAuthPopup('oauth-4', 'opener-close')`);
    const popup4 = await waitForPopup(controlPort, opener2.id, 'popup #4 open');
    assert.equal((await mcpCall(controlPort, 'tabs.close', {}, opener2.id)).ok, true);
    await waitForTabGone(controlPort, [popup4.id, opener2.id], 'popup #4 cascade-closed with opener');
    console.log('[cef-popup] PASS: closing opener cascade-closes pop-up');

    // 7. Pop-up in a named partition: metadata + cookie sharing + isolation from default partition.
    const partitionName = `cef-popup-part-${Date.now()}`;
    const partOpener = await openChromiumOpener(controlPort, baseWindowId, `${fixture.baseUrl}/opener`, {
      partition: partitionName,
      persistent: false,
    });
    assert.equal(partOpener.partition, partitionName);
    await evalInTab(controlPort, partOpener.id, `document.cookie = 'cef_part_secret=iso42; path=/'; document.cookie`);
    await evalInTab(controlPort, partOpener.id, `window.openOAuthPopup('oauth-5', 'partitioned')`);
    const partPopup = await waitForPopup(controlPort, partOpener.id, 'partitioned popup open');
    assert.equal(partPopup.partition, partitionName, `Expected partition ${partitionName}, got ${JSON.stringify(partPopup)}`);
    await waitForTabLoaded(controlPort, partPopup.id, 'OAuth Sign In', 'partitioned popup loaded');
    const partCookies = await evalInTab(controlPort, partPopup.id, 'document.cookie');
    assert.ok(String(partCookies).includes('cef_part_secret=iso42'), `Partition cookie missing in popup: ${partCookies}`);
    const defaultCookies = await evalInTab(controlPort, openerTabId, 'document.cookie');
    assert.equal(String(defaultCookies).includes('cef_part_secret=iso42'), false, `Cookie leaked: ${defaultCookies}`);
    assert.equal((await mcpCall(controlPort, 'tabs.close', {}, partOpener.id)).ok, true);
    await waitForTabGone(controlPort, [partPopup.id, partOpener.id], 'partitioned popup closed with opener');
    console.log('[cef-popup] PASS: partitioned pop-up metadata, cookie isolation, and cascade close');

    // 8. Final check: process alive, zero popups registered, no leftover/empty popup windows.
    assert.equal(hostExit, null, `Host process exited during test: ${JSON.stringify(hostExit)}`);
    assert.equal(isPidAlive(hostPid), true, 'Host process crashed during test');
    const healthRes = await fetch(`http://127.0.0.1:${controlPort}/health`);
    assert.equal(healthRes.status, 200);
    const finalTabs = await listAllTabs(controlPort);
    assert.equal(finalTabs.some((t) => t.isPopup === true), false, `Leftover popup tabs: ${JSON.stringify(finalTabs)}`);
    const finalQuartzWindows = await waitFor('quartz window count returns to baseline', async () => {
      const wins = listQuartzWindowsForPid(hostPid);
      return wins.length <= baseWindowCount ? wins : null;
    }, 10000);
    assert.equal(
      finalQuartzWindows.some((w) => Math.abs(w.width - 520) <= 40 && w.height >= 600 && w.height <= 740),
      false,
      `Leftover popup windows: ${JSON.stringify(finalQuartzWindows)}`,
    );
    console.log(`[cef-popup] PASS: host alive, zero popups, quartzWindows=${finalQuartzWindows.length} (baseline=${baseWindowCount})`);
    if (windowCloseButtonError) throw windowCloseButtonError;
  } catch (err) {
    console.error('[cef-popup] FAILED:', err);
    console.error(`--- Host exit: ${JSON.stringify(hostExit)} (pid=${hostPid}, alive=${hostPid ? isPidAlive(hostPid) : false}) ---`);
    console.error('--- Host logs ---\n' + (hostLogs.slice(-4000) || '(empty)'));
    await sleep(1000);
    const reportsDir = path.join(os.homedir(), 'Library', 'Logs', 'DiagnosticReports');
    try {
      const files = fs.readdirSync(reportsDir)
        .filter((f) => f.startsWith('KelpieEmbeddingHost') && (f.endsWith('.ips') || f.endsWith('.crash')))
        .map((f) => ({ f, mtime: fs.statSync(path.join(reportsDir, f)).mtimeMs }))
        .filter((x) => x.mtime >= launchStartedAt - 5000)
        .sort((a, b) => b.mtime - a.mtime);
      if (files.length > 0) {
        const raw = fs.readFileSync(path.join(reportsDir, files[0].f), 'utf8');
        const nl = raw.indexOf('\n');
        const p = nl > 0 && raw.startsWith('{') ? JSON.parse(raw.slice(nl + 1)) : null;
        if (p) {
          const frames = (p.threads?.[p.faultingThread ?? 0]?.frames || []).slice(0, 20).map((fr) => `${fr.symbol || '?'} (+${fr.symbolLocation || 0})`);
          console.error(`--- Crash ${files[0].f} ---`, JSON.stringify({ termination: p.termination, exception: p.exception, asi: p.asi, frames }, null, 2));
        } else {
          console.error(`--- Crash ${files[0].f} ---\n` + raw.slice(0, 3000));
        }
      }
    } catch (e) { console.error('--- Crash report read error ---', e.message); }
    process.exitCode = 1;
  } finally {
    fixture.server.close();
    if (hostPid && isPidAlive(hostPid)) {
      try { process.kill(hostPid, 'SIGTERM'); } catch {}
      for (let i = 0; i < 15 && isPidAlive(hostPid); i += 1) await sleep(200);
      if (isPidAlive(hostPid)) { try { process.kill(hostPid, 'SIGKILL'); } catch {} }
    }
    fs.rmSync(savedStateDir, { recursive: true, force: true });
    fs.rmSync(tempDir, { recursive: true, force: true });
  }
}

main();

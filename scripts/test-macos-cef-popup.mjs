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

// Stage an isolated copy and deep ad-hoc sign it so embedded CEF helpers
// modified by install_name_tool carry valid arm64 signatures.
const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'kelpie-cef-popup-'));
const appPath = path.join(tempDir, 'KelpieEmbeddingHost.app');
execFileSync('/usr/bin/ditto', [sourceAppPath, appPath]);
execFileSync('/usr/bin/codesign', ['--force', '--deep', '--sign', '-', appPath], { stdio: 'pipe' });

const executable = path.join(appPath, 'Contents', 'MacOS', 'KelpieEmbeddingHost');
if (!fs.existsSync(executable)) {
  console.error(`Executable not found: ${executable}`);
  process.exit(2);
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      server.close((err) => (err ? reject(err) : resolve(addr.port)));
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

async function apiPost(port, endpoint, body = {}) {
  const res = await fetch(`http://127.0.0.1:${port}${endpoint}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
  const text = await res.text();
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    throw new Error(`Non-JSON response from ${endpoint} (${res.status}): ${text}`);
  }
  return { status: res.status, json };
}

let rpcId = 0;
async function mcpCall(port, method, params = {}, tabId = undefined) {
  const args = { method, params };
  if (tabId !== undefined) args.tabId = tabId;
  const { status, json } = await apiPost(port, '/mcp', {
    jsonrpc: '2.0',
    id: ++rpcId,
    method: 'tools/call',
    params: { name: 'kelpie_browser_control', arguments: args },
  });
  assert.equal(status, 200, `MCP HTTP status ${status}: ${JSON.stringify(json)}`);
  assert.equal(json.error, undefined, `MCP JSON-RPC error: ${JSON.stringify(json)}`);
  const text = json.result?.content?.[0]?.text;
  assert.ok(text, `Missing MCP tool text in ${JSON.stringify(json)}`);
  return JSON.parse(text);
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
  throw new Error(`Timed out waiting for ${label}${lastErr ? `: ${lastErr.message}` : ''}`);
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
  const script = `
tell application "System Events"
  set procList to (every process whose unix id is ${pid})
  if (count of procList) is 0 then error "Process ${pid} not found in System Events"
  set p to item 1 of procList
  set matchingWins to (every window of p whose name starts with "${titlePrefix}")
  if (count of matchingWins) is 0 then error "No window starting with ${titlePrefix}"
  set w to item 1 of matchingWins
  set closeButtons to (every button of w whose subrole is "AXCloseButton")
  if (count of closeButtons) is 0 then error "No AXCloseButton on popup window"
  click item 1 of closeButtons
  return "clicked-ax-close-button"
end tell
`;
  return execFileSync('/usr/bin/osascript', ['-e', script], { encoding: 'utf8' }).trim();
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

async function evalInTab(port, tabId, expression) {
  const { json } = await apiPost(port, '/v1/evaluate', { tabId, expression });
  assert.equal(json.success, true, `evaluate failed on ${tabId}: ${JSON.stringify(json)}`);
  return json.result;
}

async function main() {
  const controlPort = await freePort();
  const fixture = await startFixtureServer();
  const logs = [];
  let child;

  try {
    child = spawn(
      executable,
      [
        '--control-port', String(controlPort),
        '-hideWelcomeCard', 'YES',
        '-sessionTabs', '',
        '-sessionTabURLs', '()',
      ],
      {
        stdio: ['ignore', 'pipe', 'pipe'],
        env: { ...process.env, NSUnbufferedIO: 'YES' },
      },
    );
    child.stdout.on('data', (d) => logs.push(d.toString()));
    child.stderr.on('data', (d) => logs.push(d.toString()));
    let exitInfo = null;
    child.on('exit', (code, signal) => {
      exitInfo = { code, signal };
    });

    await waitFor('KelpieEmbeddingHost /health', async () => {
      if (exitInfo) throw new Error(`Host exited early: code=${exitInfo.code} signal=${exitInfo.signal}`);
      const res = await fetch(`http://127.0.0.1:${controlPort}/health`);
      return res.ok;
    }, 30000);

    // Initialize MCP session.
    const initResp = await apiPost(controlPort, '/mcp', {
      jsonrpc: '2.0',
      id: ++rpcId,
      method: 'initialize',
      params: { protocolVersion: '2025-03-26', capabilities: {}, clientInfo: { name: 'cef-popup-test', version: '1.0' } },
    });
    assert.equal(initResp.status, 200);

    // Wait for initial browser window registration.
    const initialTabs = await waitFor('initial window tab', async () => {
      const tabs = await listAllTabs(controlPort);
      return tabs.length >= 1 ? tabs : null;
    });
    const baseWindowId = initialTabs[0].windowId;
    const baseWindowCount = listQuartzWindowsForPid(child.pid).length;
    console.log(`[cef-popup] Host pid=${child.pid} port=${controlPort} baseWindowId=${baseWindowId} quartzWindows=${baseWindowCount}`);

    // Create an active Chromium opener tab in the main window.
    const createdOpener = await apiPost(controlPort, '/v1/new-tab', {
      windowId: baseWindowId,
      engine: 'chromium',
      url: `${fixture.baseUrl}/opener`,
    });
    assert.equal(createdOpener.json.success, true, `new-tab chromium failed: ${JSON.stringify(createdOpener.json)}`);
    const openerTabId = createdOpener.json.tab.id;
    assert.equal(createdOpener.json.tab.engine, 'chromium');

    // Select the Chromium tab so it is active & visible, then wait for /opener to load.
    await mcpCall(controlPort, 'tabs.select', {}, openerTabId);
    await waitFor('opener page ready', async () => {
      const { json } = await apiPost(controlPort, '/v1/evaluate', {
        tabId: openerTabId,
        expression: 'typeof window.openOAuthPopup === "function" && document.title',
      });
      return json.success && json.result === 'CEF Opener';
    }, 20000);

    // 1. Open Chromium pop-up via window.open with explicit size.
    const opened1 = await evalInTab(controlPort, openerTabId, `window.openOAuthPopup('oauth-1', 'primary')`);
    assert.equal(opened1, true, 'window.openOAuthPopup returned false');

    const popup1 = await waitFor('popup #1 in tabs.list', async () => {
      const tabs = await listAllTabs(controlPort);
      return tabs.find((t) => t.isPopup === true && t.openerTabId === openerTabId) || null;
    });
    assert.equal(popup1.isPopup, true);
    assert.equal(popup1.openerTabId, openerTabId);
    assert.equal(popup1.engine, 'chromium');
    assert.notEqual(popup1.windowId, baseWindowId);

    // Verify HTTP get-tabs agrees.
    const httpTabs1 = await getHttpTabs(controlPort);
    const flatHttpTabs1 = (httpTabs1.windows || []).flatMap((w) => w.tabs || []);
    const httpPopup1 = flatHttpTabs1.find((t) => t.id === popup1.id);
    assert.ok(httpPopup1, 'popup #1 missing from get-tabs');
    assert.equal(httpPopup1.isPopup, true);
    assert.equal(httpPopup1.openerTabId, openerTabId);

    // Wait for popup #1 OAuth page DOM to be ready.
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
    await waitFor('popup #1 closed by window.close()', async () => {
      const tabs = await listAllTabs(controlPort);
      return !tabs.some((t) => t.id === popup1.id);
    });
    console.log('[cef-popup] PASS: window.close() from page');

    // 4. Open pop-up #2 and close via MCP tabs.close.
    await evalInTab(controlPort, openerTabId, `window.openOAuthPopup('oauth-2', 'mcp-close')`);
    const popup2 = await waitFor('popup #2 open', async () => {
      const tabs = await listAllTabs(controlPort);
      return tabs.find((t) => t.isPopup === true && t.openerTabId === openerTabId) || null;
    });
    const closedByMcp = await mcpCall(controlPort, 'tabs.close', {}, popup2.id);
    assert.equal(closedByMcp.ok, true, `tabs.close failed: ${JSON.stringify(closedByMcp)}`);
    await waitFor('popup #2 removed after tabs.close', async () => {
      const tabs = await listAllTabs(controlPort);
      return !tabs.some((t) => t.id === popup2.id);
    });
    console.log('[cef-popup] PASS: tabs.close');

    // 5. Open pop-up #3 and close via macOS window close button (AXCloseButton).
    await evalInTab(controlPort, openerTabId, `window.openOAuthPopup('oauth-3', 'window-btn')`);
    const popup3 = await waitFor('popup #3 open', async () => {
      const tabs = await listAllTabs(controlPort);
      return tabs.find((t) => t.isPopup === true && t.openerTabId === openerTabId) || null;
    });
    await waitFor('popup #3 title set to loopback origin', async () => {
      const wins = listQuartzWindowsForPid(child.pid);
      return wins.some((w) => w.name.startsWith(fixture.baseUrl));
    });
    let windowButtonResult;
    try {
      windowButtonResult = clickPopupCloseButton(child.pid, fixture.baseUrl);
      await waitFor('popup #3 closed by window button', async () => {
        const tabs = await listAllTabs(controlPort);
        return !tabs.some((t) => t.id === popup3.id);
      });
      console.log(`[cef-popup] PASS: window close button (${windowButtonResult})`);
    } catch (err) {
      console.error(`[cef-popup] WINDOW_CLOSE_BUTTON_BLOCKED: ${err.message}`);
      throw err;
    }

    // 6. Close the opener tab while pop-up #4 is still open -> cascade close.
    const opener2Res = await apiPost(controlPort, '/v1/new-tab', {
      windowId: baseWindowId,
      engine: 'chromium',
      url: `${fixture.baseUrl}/opener`,
    });
    assert.equal(opener2Res.json.success, true);
    const opener2TabId = opener2Res.json.tab.id;
    await mcpCall(controlPort, 'tabs.select', {}, opener2TabId);
    await waitFor('opener #2 ready', async () => {
      const { json } = await apiPost(controlPort, '/v1/evaluate', {
        tabId: opener2TabId,
        expression: 'typeof window.openOAuthPopup === "function"',
      });
      return json.success && json.result === true;
    }, 20000);
    await evalInTab(controlPort, opener2TabId, `window.openOAuthPopup('oauth-4', 'opener-close')`);
    const popup4 = await waitFor('popup #4 open', async () => {
      const tabs = await listAllTabs(controlPort);
      return tabs.find((t) => t.isPopup === true && t.openerTabId === opener2TabId) || null;
    });
    const closedOpener2 = await mcpCall(controlPort, 'tabs.close', {}, opener2TabId);
    assert.equal(closedOpener2.ok, true);
    await waitFor('popup #4 cascade-closed with opener', async () => {
      const tabs = await listAllTabs(controlPort);
      return !tabs.some((t) => t.id === popup4.id) && !tabs.some((t) => t.id === opener2TabId);
    });
    console.log('[cef-popup] PASS: closing opener cascade-closes pop-up');

    // 7. Pop-up in a named partition: metadata + cookie sharing + isolation from default partition.
    const partitionName = `cef-popup-part-${Date.now()}`;
    const partTabRes = await apiPost(controlPort, '/v1/new-tab', {
      windowId: baseWindowId,
      engine: 'chromium',
      partition: partitionName,
      persistent: false,
      url: `${fixture.baseUrl}/opener`,
    });
    assert.equal(partTabRes.json.success, true, `partitioned new-tab failed: ${JSON.stringify(partTabRes.json)}`);
    const partOpenerId = partTabRes.json.tab.id;
    assert.equal(partTabRes.json.tab.partition, partitionName);
    await mcpCall(controlPort, 'tabs.select', {}, partOpenerId);
    await waitFor('partitioned opener ready', async () => {
      const { json } = await apiPost(controlPort, '/v1/evaluate', {
        tabId: partOpenerId,
        expression: 'typeof window.openOAuthPopup === "function"',
      });
      return json.success && json.result === true;
    }, 20000);

    await evalInTab(controlPort, partOpenerId, `document.cookie = 'cef_part_secret=iso42; path=/'; document.cookie`);
    await evalInTab(controlPort, partOpenerId, `window.openOAuthPopup('oauth-5', 'partitioned')`);
    const partPopup = await waitFor('partitioned popup open', async () => {
      const tabs = await listAllTabs(controlPort);
      return tabs.find((t) => t.isPopup === true && t.openerTabId === partOpenerId) || null;
    });
    assert.equal(partPopup.partition, partitionName, `Expected partition ${partitionName}, got ${JSON.stringify(partPopup)}`);
    await waitFor('partitioned popup loaded', async () => {
      const { json } = await apiPost(controlPort, '/v1/evaluate', {
        tabId: partPopup.id,
        expression: 'document.cookie',
      });
      return json.success && typeof json.result === 'string' && json.result.includes('cef_part_secret=iso42');
    }, 20000);

    // Default-partition opener must NOT see the partitioned cookie.
    const defaultCookies = await evalInTab(controlPort, openerTabId, 'document.cookie');
    assert.equal(String(defaultCookies).includes('cef_part_secret=iso42'), false, `Partition cookie leaked into default partition: ${defaultCookies}`);

    // Close partitioned opener -> partitioned pop-up closes cleanly.
    const closedPartOpener = await mcpCall(controlPort, 'tabs.close', {}, partOpenerId);
    assert.equal(closedPartOpener.ok, true);
    await waitFor('partitioned popup closed with opener', async () => {
      const tabs = await listAllTabs(controlPort);
      return !tabs.some((t) => t.id === partPopup.id) && !tabs.some((t) => t.id === partOpenerId);
    });
    console.log('[cef-popup] PASS: partitioned pop-up metadata, cookie isolation, and cascade close');

    // 8. Final check: process alive, zero popups registered, no leftover/empty popup windows.
    assert.equal(exitInfo, null, `Host process crashed during test: ${JSON.stringify(exitInfo)}`);
    const healthRes = await fetch(`http://127.0.0.1:${controlPort}/health`);
    assert.equal(healthRes.status, 200);
    const finalTabs = await listAllTabs(controlPort);
    assert.equal(finalTabs.some((t) => t.isPopup === true), false, `Leftover popup tabs: ${JSON.stringify(finalTabs)}`);
    const finalQuartzWindows = await waitFor('quartz window count returns to baseline', async () => {
      const wins = listQuartzWindowsForPid(child.pid);
      return wins.length <= baseWindowCount ? wins : null;
    }, 10000);
    assert.equal(
      finalQuartzWindows.some((w) => w.name.startsWith(fixture.baseUrl) || w.name === 'Pop-up'),
      false,
      `Leftover popup windows: ${JSON.stringify(finalQuartzWindows)}`,
    );
    console.log(`[cef-popup] PASS: host alive, zero popups, quartzWindows=${finalQuartzWindows.length} (baseline=${baseWindowCount})`);
  } catch (err) {
    console.error('[cef-popup] FAILED:', err);
    if (logs.length > 0) {
      console.error('--- Host logs (last 4000 chars) ---');
      console.error(logs.join('').slice(-4000));
    } else {
      console.error('--- Host produced no stdout/stderr output ---');
    }
    process.exitCode = 1;
  } finally {
    fixture.server.close();
    if (child && child.exitCode === null && child.signalCode === null) {
      child.kill('SIGTERM');
      await sleep(1000);
      if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
    }
    fs.rmSync(tempDir, { recursive: true, force: true });
  }
}

main();

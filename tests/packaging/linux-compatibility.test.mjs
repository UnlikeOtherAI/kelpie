import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import { bearerHeaders, control, resultValue } from "../windows/lib/http.mjs";
import { startBrowser, stopBrowser, waitForReadiness } from "../windows/lib/process.mjs";

const binary = process.env.KELPIE_LINUX_BINARY;
const chromium = process.env.KELPIE_COMPATIBILITY_BROWSER;
const requestedHints = [
  "sec-ch-ua-full-version-list", "sec-ch-ua-arch", "sec-ch-ua-platform-version",
  "sec-ch-ua-bitness", "sec-ch-ua-model", "sec-ch-ua-wow64", "sec-ch-ua-full-version", "sec-ch-ua-form-factors",
];

// Restrict the default HTTP handler to this test's child processes. Never
// change a developer's browser preferences or use their signed-in profile.
async function isolatedBrowser(root) {
  const applications = join(root, "applications");
  await mkdir(applications);
  await writeFile(join(root, "mimeapps.list"), [
    "[Default Applications]", "x-scheme-handler/http=compatibility.desktop;", "",
  ].join("\n"));
  await writeFile(join(applications, "compatibility.desktop"), [
    "[Desktop Entry]", "Type=Application", "Name=Compatibility test",
    "MimeType=x-scheme-handler/http;",
    // Keep headless Chrome alive through the second navigation for Accept-CH.
    'Exec="' + resolve(chromium) + '" --headless --accept-lang=fr-CA,fr --disable-background-networking --no-first-run --virtual-time-budget=1500 --dump-dom %u',
    "",
  ].join("\n"));
  const env = { XDG_DATA_HOME: root, XDG_CONFIG_HOME: root, XDG_CACHE_HOME: root };
  const handler = execFileSync("gio", ["mime", "x-scheme-handler/http"], {
    env: { ...process.env, ...env, LC_ALL: "C" }, encoding: "utf8",
  });
  assert.match(handler.split("\n")[0], /compatibility\.desktop$/);
  return Object.entries(env).map(([key, value]) => key + "=" + value);
}

function mcpTools(ready) {
  let id = 0;
  return async (name, args = {}) => {
    const response = await fetch("http://127.0.0.1:" + ready.port + "/mcp", {
      method: "POST",
      headers: { ...bearerHeaders(ready.token), accept: "application/json, text/event-stream" },
      body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method: "tools/call", params: { name, arguments: args } }),
      signal: AbortSignal.timeout(25_000),
    });
    const packet = await response.json();
    assert.equal(packet.error, undefined);
    const result = JSON.parse(packet.result.content[0].text);
    assert.equal(result.ok, true, name + " failed: " + JSON.stringify(result.error));
    return result.value;
  };
}

test("system browser capture, tab-scoped CEF traffic, MCP refresh and restore", {
  skip: process.platform !== "linux" || !binary || !chromium, timeout: 120_000,
}, async () => {
  const root = await mkdtemp(join(tmpdir(), "kelpie-compatibility-"));
  const profile = join(root, "profile");
  const received = new Map();
  const server = createServer((request, response) => {
    received.set(request.url, request.headers);
    response.writeHead(200, {
      "content-type": "text/html", "cache-control": "no-store",
      "accept-ch": requestedHints.join(", "),
    });
    response.end("<!doctype html><title>Kelpie compatibility test</title>");
  });
  let browser;
  let ready;
  try {
    const env = await isolatedBrowser(root);
    await mkdir(profile);
    const baseline = "Kelpie-Test/1.0";
    await writeFile(join(profile, "user_agent.txt"), baseline);
    await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
    const origin = "http://127.0.0.1:" + server.address().port;
    browser = startBrowser("/usr/bin/env", [...env, resolve(binary), "--headless", "--port", "0",
      "--profile-dir", profile, "--url", origin + "/start"]);
    ready = await waitForReadiness(join(profile, "readiness.json"), 30_000);
    const tool = mcpTools(ready);
    const extension = (name, args) => tool("kelpie_extension", { name: "kelpie_" + name, arguments: args });
    const status = tabId => extension("get_compatibility_mode", { tabId });
    const set = (tabId, enabled) => extension("set_compatibility_mode", { tabId, enabled });
    const pageLanguage = async tabId => resultValue(await control(ready, "evaluate", {
      tabId, expression: "navigator.language",
    }));
    const visit = async (tabId, path, expected) => {
      await control(ready, "navigate", { tabId, url: origin + path });
      const headers = received.get(path);
      assert.equal(headers?.["user-agent"], expected);
      const value = await control(ready, "evaluate", { tabId, expression: "navigator.userAgent" });
      assert.equal(resultValue(value), expected);
      return headers;
    };
    const names = await tool("kelpie_extensions");
    for (const action of ["get", "set", "refresh"]) assert.ok(names.includes("kelpie_" + action + "_compatibility_mode"));
    const active = async () => (await control(ready, "get-tabs")).tabs.find(tab => tab.active).id;
    const ordinary = await active();
    const target = (await control(ready, "new-tab", { url: "about:blank" })).tabId;
    assert.equal((await status(target)).enabled, false);
    const normal = await visit(ordinary, "/before", baseline);
    const normalLanguage = await pageLanguage(ordinary);
    const captured = await set(target, true);
    assert.equal(captured.cached, false);
    assert.equal(captured.enabled, true);
    assert.ok(captured.applied.includes("userAgent"));
    assert.ok(captured.applied.includes("userAgentMetadata"));
    const identity = captured.profile.headers;
    assert.ok(identity["user-agent"]);
    assert.notEqual(identity["user-agent"], baseline);
    assert.equal(await active(), ordinary);
    const actual = await visit(target, "/enabled", identity["user-agent"]);
    for (const key of ["sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform"]) {
      assert.ok(identity[key], "Missing initial browser hint " + key);
      assert.equal(actual[key], identity[key], key);
    }
    const second = await visit(target, "/hints", identity["user-agent"]);
    for (const key of ["sec-ch-ua-full-version-list", "sec-ch-ua-arch", "sec-ch-ua-platform-version"]) {
      assert.ok(identity[key], "Missing negotiated browser hint " + key);
    }
    // Some Chrome versions omit deprecated or platform-specific hints.
    const offered = requestedHints.filter(key => Object.hasOwn(identity, key));
    for (const key of offered) assert.equal(second[key], identity[key], key);
    assert.ok(identity["accept-language"], "Test browser did not supply a language");
    const language = identity["accept-language"].split(/[,;]/)[0];
    assert.equal(language, "fr-CA");
    assert.equal(second["accept-language"].split(/[,;]/)[0], language);
    assert.equal(await pageLanguage(target), language);
    console.log("Matched three initial and", offered.length, "negotiated UA hints plus primary language");
    const unchanged = await visit(ordinary, "/ordinary", baseline);
    assert.equal(unchanged["accept-language"], normal["accept-language"]);
    assert.equal(await pageLanguage(ordinary), normalLanguage);
    const cached = await set(ordinary, true);
    assert.equal(cached.cached, true);
    assert.deepEqual(cached.profile, captured.profile);
    const refreshed = await extension("refresh_compatibility_mode", { tabId: target });
    assert.equal(refreshed.cached, false);
    assert.ok(refreshed.profile.capturedAt > captured.profile.capturedAt);
    assert.deepEqual((await status(ordinary)).profile, captured.profile);
    const next = await extension("refresh_compatibility_mode", {});
    assert.equal(next.tabId, undefined);
    assert.deepEqual((await status(target)).profile, refreshed.profile);
    assert.equal((await set(target, false)).enabled, false);
    const restored = await visit(target, "/restored", baseline);
    assert.equal(restored["accept-language"], normal["accept-language"]);
    assert.equal(await pageLanguage(target), normalLanguage);
    assert.deepEqual((await set(target, true)).profile, next.profile);
    assert.equal(await active(), ordinary);
  } catch (error) {
    const diagnostics = browser?.logs().stderr.split("\n").filter(line =>
      /FATAL|sandbox|shared libraries|Could not start Chromium|Error opening display/i.test(line));
    if (diagnostics?.length) error.message += "\n" + diagnostics.slice(-3).join("\n");
    throw error;
  } finally {
    try {
      if (browser) await stopBrowser(browser, { gracefulClose: ready ? () => control(ready, "close-browser") : undefined });
    } finally {
      server.closeAllConnections();
      await new Promise(resolve => server.close(resolve));
      await rm(root, { recursive: true, force: true, maxRetries: 10 });
    }
  }
});

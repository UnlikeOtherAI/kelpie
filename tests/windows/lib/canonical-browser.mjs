import assert from "node:assert/strict";
import { bearerHeaders, control, rawRequest, resultValue, waitFor } from "./http.mjs";

/** Shared HTTP fixture also runs against Linux CEF; only private renderer/native routes can satisfy it. */
export async function runCanonicalAcceptance(readiness, fixtureUrl) {
  const call = async (method, params = {}, tabId) => {
    const response = await rawRequest({ port: readiness.port, path: "/v1/browser-control", headers: bearerHeaders(readiness.token), body: JSON.stringify({ version: 1, method, params, ...(tabId ? { tabId } : {}) }) });
    assert.equal(response.status, 200);
    assert.equal(response.json.version, 1);
    return response.json;
  };
  const caps = await call("capabilities");
  assert.ok(caps.value.methods.includes("tab.snapshot"));
  const listTabs = async () => (await call("tabs.list")).value;
  const visible = (await listTabs()).find(candidate => candidate.active).id;
  const created = await call("tabs.new", { url: fixtureUrl });
  assert.equal(created.ok, true);
  const tab = created.value.id;
  const evaluate = async (expression) => resultValue(await control(readiness, "evaluate", { tabId: tab, expression }));
  await waitFor(() => evaluate('document.querySelector("#text-input") !== null'), "new native fixture document");
  const existing = new Set((await listTabs()).map(candidate => candidate.id));
  await evaluate(`document.body.insertAdjacentHTML("afterbegin", '<a id="background-link" href="#child" target="_blank">Open child</a>'); true`);
  const linkSnapshot = await call("tab.snapshot", {}, tab);
  const link = linkSnapshot.value.elements.find(element => element.name === "Open child");
  assert.ok(link);
  assert.equal((await call("tab.click", { ref: link.ref }, tab)).ok, true);
  await waitFor(async () => (await listTabs()).some(candidate => !existing.has(candidate.id)), "background link opened a tab");
  const afterLink = await listTabs();
  assert.equal(afterLink.find(candidate => candidate.active).id, visible);
  assert.equal((await call("tabs.close", {}, afterLink.find(candidate => !existing.has(candidate.id)).id)).ok, true);
  await evaluate('document.querySelector("#background-link").remove(); true');
  await evaluate(`document.body.insertAdjacentHTML("afterbegin",
    '<div data-selector-fixture><button id="2:entry">Decoy selector action</button><button id="2:entry">Exact selector action</button></div>');
    const selectorFixture = document.querySelector("[data-selector-fixture]");
    selectorFixture.onclick = event => selectorFixture.dataset.clicked = event.target.textContent;
    true`);
  const semantic = resultValue(await control(readiness, "find-element", { tabId: tab, text: "Exact selector action", role: "button" }));
  assert.equal(semantic.found, true);
  await control(readiness, "click", { tabId: tab, selector: semantic.selector });
  assert.equal(await evaluate('document.querySelector("[data-selector-fixture]").dataset.clicked'), "Exact selector action");
  await evaluate('document.querySelector("[data-selector-fixture]").remove(); true');
  await evaluate('document.querySelector("#text-input").value="INITIAL_SECRET"; document.body.insertAdjacentHTML("beforeend", \'<input type="password" value="PASSWORD_SECRET"><textarea>TEXTAREA_SECRET</textarea><div contenteditable="true"><p>EDITOR_SECRET</p></div>\'); true');
  const snapshot = await call("tab.snapshot", { maxChars: 12000 }, tab);
  assert.equal(snapshot.ok, true);
  for (const secret of ["INITIAL_SECRET", "PASSWORD_SECRET", "TEXTAREA_SECRET", "EDITOR_SECRET"]) assert.ok(!JSON.stringify(snapshot.value).includes(secret));
  // Observe first, then prove a page-world expression cannot enumerate the live registry.
  assert.equal(await evaluate('Object.getOwnPropertyNames(window).some(key=>key.startsWith("__kelpie_"))'), false);
  const refreshed = await call("tab.snapshot", {}, tab);
  const input = refreshed.value.elements.find(el => el.name === "Fixture text");
  assert.ok(input);
  const typed = await call("tab.type", { ref: input.ref, text: "!" }, tab);
  assert.equal(typed.ok, true);
  assert.equal((await call("tab.type", { ref: input.ref, text: "DUPLICATE" }, tab)).error.code, "STALE_REFERENCE");
  assert.equal(await evaluate('document.querySelector("#text-input").value'), "INITIAL_SECRET!");
  await evaluate('setTimeout(()=>{const node=document.querySelector("#trusted-button");node.replaceWith(node.cloneNode(true));},1000);true');
  const fresh = await call("tab.snapshot", {}, tab);
  const button = fresh.value.elements.find(el => el.name === "Trusted action");
  assert.ok(button);
  // A replacement before dispatch refuses; actions no longer re-query a copied selector.
  await new Promise(resolve => setTimeout(resolve, 1200));
  assert.equal((await call("tab.click", { ref: button.ref }, tab)).error.code, "STALE_REFERENCE");
  assert.equal((await call("tab.screenshot", { fullPage: true }, tab)).error.code, "UNSUPPORTED");
  const delayed = await rawRequest({ port: readiness.port, path: "/v1/evaluate", headers: bearerHeaders(readiness.token),
    body: JSON.stringify({ tabId: tab, timeout: 100, expression: 'new Promise(resolve=>setTimeout(()=>{window.__delayedCount=(window.__delayedCount||0)+1;resolve(window.__delayedCount);},1500))' }) });
  assert.equal(delayed.json.success, false);
  assert.equal(delayed.json.error.diagnostics.operationMayHaveCompleted, true);
  assert.equal((await call("tab.snapshot", {}, tab)).error.code, "BUSY");
  await new Promise(resolve => setTimeout(resolve, 1600));
  assert.equal((await call("tab.snapshot", {}, tab)).ok, true);
  assert.equal(await evaluate('window.__delayedCount'), 1);
  const final = await call("tab.snapshot", { maxChars: 256 }, tab);
  assert.ok(final.value.text.length <= 256);
  const image = await call("tab.screenshot", {}, tab);
  assert.equal(image.value.type, "image");
  const measured = { snapshotBytes: Buffer.byteLength(JSON.stringify(snapshot.value)), referenceChars: input.ref.length };
  console.log("Canonical native browser fixture passed", measured);
  assert.equal((await call("tabs.close", {}, tab)).ok, true);
  return measured;
}

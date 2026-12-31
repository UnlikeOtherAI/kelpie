import { afterEach, describe, expect, it, vi } from "vitest";
import { addDevice, clearDevices } from "../../src/discovery/registry.js";
import { createProgram } from "../../src/program.js";

describe("compatibility commands", () => {
  afterEach(() => {
    clearDevices();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it.each([
    ["status t1", "get", { tabId: "t1" }],
    ["set t1 on", "set", { tabId: "t1", enabled: true }],
    ["set t2 off", "set", { tabId: "t2", enabled: false }],
    ["refresh", "refresh", {}],
    ["refresh t2", "refresh", { tabId: "t2" }],
  ] as const)("sends %s to the correct tab", async (args, operation, body) => {
    addDevice({
      id: "compat-test", name: "Test", ip: "192.168.1.42", port: 8420, platform: "linux",
      model: "test", width: 1200, height: 900, version: "1.0.0", lastSeen: Date.now(),
    });
    vi.spyOn(console, "log").mockImplementation(() => undefined);
    const fetch = vi.fn(async (_url: string, _init?: RequestInit) => Response.json({ success: true }));
    vi.stubGlobal("fetch", fetch);
    await createProgram("0.0.0-test").parseAsync([
      "node", "kelpie", "--device", "compat-test", "compatibility", ...args.split(" "),
    ]);
    expect(fetch).toHaveBeenCalledOnce();
    const [url, init] = fetch.mock.calls[0]!;
    expect(url).toBe(`http://192.168.1.42:8420/v1/${operation}-compatibility-mode`);
    expect(JSON.parse(String(init?.body))).toEqual(body);
  });
});

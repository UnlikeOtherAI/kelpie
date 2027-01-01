import { describe, expect, it } from "vitest";
import { z } from "zod";
import { BrowserMcpTools, httpToMcp, sharedBrowserTools } from "../src/index.js";

describe("default browser compatibility extensions", () => {
  const device = "d";
  const tabId = "tab-1";
  for (const operation of ["set", "get", "refresh"] as const) {
    it(`registers ${operation} on every platform and protects tab ownership`, () => {
      const name = `kelpie_${operation}_compatibility_mode` as const;
      const definition = sharedBrowserTools.find((tool) => tool.name === name);
      if (!definition) throw new Error(`missing ${name}`);
      expect(BrowserMcpTools).toContain(name);
      expect(httpToMcp[`${operation}-compatibility-mode`]).toBe(name);
      expect(definition.platforms).toBeUndefined();
      const parse = (args: Record<string, unknown>) => z.strictObject(definition.schema).safeParse(args).success;
      const valid = operation === "set" ? { device, tabId, enabled: true } : { device, tabId };
      expect(parse(valid)).toBe(true);
      expect(parse({ ...valid, tabId: "" })).toBe(false);
      expect(parse({ ...valid, tabId: undefined })).toBe(operation === "refresh");
      expect(parse({ ...valid, url: "https://example.org" })).toBe(false);
      expect(parse({ ...valid, headers: { "user-agent": "injected" } })).toBe(false);
      if (operation === "set") {
        expect(parse({ device, tabId })).toBe(false);
        expect(parse({ device, tabId, enabled: "false" })).toBe(false);
        expect(parse({ device, tabId, enabled: false })).toBe(true);
      }
    });
  }
});

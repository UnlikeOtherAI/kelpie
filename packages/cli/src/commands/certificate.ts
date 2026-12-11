import type { Command } from "commander";
import { deviceCommand } from "./helpers.js";

export function registerCertificate(program: Command): void {
  const certificate = program
    .command("certificate")
    .description("Inspect and handle TLS/SSL certificate warnings");

  certificate
    .command("check")
    .description("Check if a TLS/SSL certificate warning is showing")
    .option("--tab-id <id>", "Target tab ID")
    .action(async (opts: { tabId?: string }) => {
      const body: Record<string, unknown> = {};
      if (opts.tabId) body.tabId = opts.tabId;
      await deviceCommand(program, "getCertificateWarning", body);
    });

  certificate
    .command("proceed")
    .description("Trust the warned certificate for this session and continue loading the page")
    .option("--tab-id <id>", "Target tab ID")
    .option("--timeout <ms>", "Navigation timeout in milliseconds")
    .action(async (opts: { tabId?: string; timeout?: string }) => {
      const body: Record<string, unknown> = { action: "proceed" };
      if (opts.tabId) body.tabId = opts.tabId;
      if (opts.timeout) body.timeout = parseInt(opts.timeout, 10);
      await deviceCommand(program, "handleCertificateWarning", body);
    });

  certificate
    .command("cancel")
    .description("Dismiss the active TLS/SSL certificate warning without connecting")
    .option("--tab-id <id>", "Target tab ID")
    .action(async (opts: { tabId?: string }) => {
      const body: Record<string, unknown> = { action: "cancel" };
      if (opts.tabId) body.tabId = opts.tabId;
      await deviceCommand(program, "handleCertificateWarning", body);
    });
}

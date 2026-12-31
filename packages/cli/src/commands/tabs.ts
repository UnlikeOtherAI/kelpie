import { Argument, type Command } from "commander";
import { deviceCommand } from "./helpers.js";
import {
  partitionFlagError,
  partitionTabBody,
  printValidationError,
  type PartitionTabOptions,
} from "./partition-options.js";

export function registerTabs(program: Command): void {
  const compatibility = program.command("compatibility").description("Test a tab with the default browser's identity");
  compatibility.command("status <id>")
    .description("Show captured and applied identity fields for a tab")
    .action(async (tabId: string) => { await deviceCommand(program, "getCompatibilityMode", { tabId }); });
  compatibility.command("set <id>")
    .addArgument(new Argument("<mode>").choices(["on", "off"]))
    .description("Use or restore the tab's browser identity. First use opens the system browser")
    .action(async (tabId: string, mode: string) => {
      await deviceCommand(program, "setCompatibilityMode", { tabId, enabled: mode === "on" });
    });
  compatibility.command("refresh [id]")
    .description("Recapture the system browser identity and optionally apply it to one tab")
    .action(async (tabId?: string) => {
      await deviceCommand(program, "refreshCompatibilityMode", tabId ? { tabId } : {});
    });

  program
    .command("tabs")
    .description("List all open tabs")
    .action(async () => { await deviceCommand(program, "getTabs"); });

  const tab = program
    .command("tab")
    .description("Manage tabs");

  tab
    .command("new [url]")
    .description("Open a new tab")
    .option("--engine <webkit|chromium>", "Browser engine for this tab on macOS ('webkit' or 'chromium')")
    .option("--name <label>", "Display label for the tab (max 200 characters)")
    .option("--partition <id>", "Storage partition to isolate the tab's cookies and local storage")
    .option("--persistent", "Save a named partition after its last tab closes (requires --partition)")
    .option("--ephemeral", "Keep the partition's storage in memory only (requires --partition)")
    .option("--non-persistent", "Alias for --ephemeral")
    .action(async (url: string | undefined, opts: PartitionTabOptions) => {
      const invalid = partitionFlagError(opts);
      if (invalid) {
        printValidationError(program, invalid);
        return;
      }
      const body = partitionTabBody(opts);
      if (url) body.url = url;
      await deviceCommand(program, "newTab", body);
    });

  tab
    .command("switch <id>")
    .description("Switch to a tab by ID")
    .action(async (id: string) => {
      await deviceCommand(program, "switchTab", { tabId: id });
    });

  tab
    .command("close <id>")
    .description("Close a tab by ID")
    .action(async (id: string) => {
      await deviceCommand(program, "closeTab", { tabId: id });
    });
}

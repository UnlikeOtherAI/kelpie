import { z } from "zod";
import { isValidPartition, validatePartitionDeletion } from "./partition.js";

const platforms = ["ios", "android", "macos", "linux", "windows"] as const;
type ToolPlatform = (typeof platforms)[number];
const allPlatforms = [...platforms] as readonly ToolPlatform[];
const mobilePlatforms = ["ios", "android"] as const;
const viewportPresetPlatforms = ["ios", "android", "macos"] as const;
const coordinateDiagnosticsPlatforms = ["ios", "android", "macos"] as const;
const fullscreenPlatforms = ["macos", "linux", "windows"] as const;
const iosOnlyPlatforms = ["ios"] as const;
const macosOnlyPlatforms = ["macos"] as const;
const partitionPlatforms = allPlatforms;

/**
 * Partition identifier, validated with the shared rules so the MCP layer, the
 * CLI, and every device reject exactly the same strings.
 */
const partitionId = z
  .string()
  .refine(isValidPartition, "Must be 1-128 chars from [A-Za-z0-9._-], contain a letter or digit, and not be \".\", \"..\", \"default\" or start with \"ephemeral-\"");
const deletablePartitionId = z.string().refine(value => validatePartitionDeletion(value).ok, "Must be a partition ID or a listed orphan ID");
const orientationPlatforms = ["ios", "android", "macos"] as const;
// Geolocation and request-interception have no working native implementation today —
// every platform's handler returns PLATFORM_NOT_SUPPORTED.
const unavailablePlatforms = [] as const;

// --- Shared schema fragments ---

export const deviceSelector = z.string().describe("Device ID, name, IP address, or host:port (for example 192.168.1.42:8422).");
const device = deviceSelector;
const selector = z.string().describe("CSS selector");
const url = z.string().describe("URL");
const timeout = z.number().optional().describe("Timeout in milliseconds");
const message = z.string().optional().describe("Optional message to show on device screen as a toast overlay while this action runs. Use this to narrate what you are doing, e.g. 'Clicking the login button' or 'Scrolling to pricing section'. The toast appears at the bottom of the viewport with a semi-transparent background.");
const screenshotResolution = z.enum(["native", "viewport"]).optional().describe("Screenshot resolution: 'viewport' returns CSS-pixel/non-retina output that lines up with tap coordinates more directly; 'native' preserves full renderer detail.");
const tabId = z.string().optional().describe("Pass the ID from kelpie_new_tab or kelpie_get_tabs to work in that tab while the person uses another.");
const compatibilityTab = z.string().min(1).describe("Exact tab ID from kelpie_get_tabs or kelpie_new_tab.");

// Cookie stores: no tabId and no partition means the default store, the one
// cookie sync keeps in step across the person's signed-in Kelpie devices.
const cookieTabId = z.string().optional().describe("Tab whose cookie store to use: its partition's store, or the default store for an unpartitioned tab. Use kelpie_get_tabs for IDs. Pass tabId or partition, not both.");
const cookiePartition = partitionId.optional().describe("Partition whose cookie store to use. Pass tabId or partition, not both.");
const cookieDomain = z.string().optional().describe("Keep cookies whose host is this domain or a subdomain of it, e.g. example.com");
const cookieStore = z.object({ tabId: cookieTabId, partition: cookiePartition });
/** One cookie in the shape `get-cookies` returns and `set-cookies` accepts. */
export const cookieInfoSchema = z.object({
  name: z.string().describe("Cookie name"),
  value: z.string().describe("Cookie value"),
  domain: z.string().describe("Cookie domain. A leading dot (.example.com) makes a domain cookie; without it the cookie is host-only"),
  path: z.string().describe("Cookie path, usually /"),
  expires: z.string().nullable().describe("Expiry as kelpie_get_cookies returns it (ISO 8601), or null for a session cookie"),
  httpOnly: z.boolean(),
  secure: z.boolean(),
  sameSite: z.enum(["Strict", "Lax", "None", "Unspecified"]).describe("Unspecified means the cookie has no SameSite attribute"),
});

const point = z.object({
  x: z.number().describe("Viewport X coordinate"),
  y: z.number().describe("Viewport Y coordinate"),
});
export const tapMarkerSchema = z.strictObject({
  style: z.enum(["circle", "crosshair-coordinates"]).optional().describe("Circle (default) or crosshair labeled with viewport and document coordinates in CSS pixels"),
  durationMs: z.number().int().min(0).max(2147483647).optional().describe("Milliseconds before the marker fades, default 550"),
});
const coordinateDiagnosticsPoint = point.extend({
  label: z.string().optional().describe("Optional label for this sampled point"),
  expectedSelector: selector.optional().describe("Optional selector expected at this point"),
});
const coordinateDiagnosticsAction = z.discriminatedUnion("type", [
  z.object({
    type: z.literal("tap"),
    label: z.string().optional().describe("Optional action label"),
    x: z.number().describe("Viewport X coordinate"),
    y: z.number().describe("Viewport Y coordinate"),
    expectedSelector: selector.optional().describe("Optional selector expected to receive the tap"),
  }),
  z.object({
    type: z.literal("swipe"),
    label: z.string().optional().describe("Optional action label"),
    from: coordinateDiagnosticsPoint.describe("Swipe start point"),
    to: coordinateDiagnosticsPoint.describe("Swipe end point"),
    durationMs: z.number().optional().describe("Swipe duration in milliseconds"),
    steps: z.number().optional().describe("Interpolation steps for the swipe"),
    expectedSelector: selector.optional().describe("Optional selector expected after the swipe"),
  }),
  z.object({
    type: z.literal("scroll"),
    label: z.string().optional().describe("Optional action label"),
    deltaX: z.number().optional().describe("Horizontal scroll delta in viewport CSS pixels"),
    deltaY: z.number().optional().describe("Vertical scroll delta in viewport CSS pixels"),
    expectedSelector: selector.optional().describe("Optional selector expected after scrolling"),
  }),
]);

const filterProps = {
  platform: z.enum(platforms).optional().describe("Filter by platform"),
  include: z.string().optional().describe("Comma-separated device IDs or names to include"),
  exclude: z.string().optional().describe("Comma-separated device IDs or names to exclude"),
};

// --- Tool definition types ---

export interface BrowserToolDef {
  name: string;
  description: string;
  method: string;
  platforms?: readonly ToolPlatform[];
  /** Device request timeout; defaults to 10 s. Long-running AI calls set their own. */
  timeoutMs?: number;
  schema: Record<string, z.ZodType>;
  bodyFromArgs: (args: Record<string, unknown>) => Record<string, unknown>;
}

export interface CliToolDef {
  name: string;
  description: string;
  method: string;
  kind: "group" | "smartQuery" | "discovery";
  platforms?: readonly ToolPlatform[];
  schema: Record<string, z.ZodType>;
  bodyFromArgs: (args: Record<string, unknown>) => Record<string, unknown>;
}

function passthrough(args: Record<string, unknown>): Record<string, unknown> {
  const { device: _d, ...rest } = args;
  return rest;
}

function screenshotBody(defaultResolution: "native" | "viewport") {
  return (args: Record<string, unknown>): Record<string, unknown> => {
    const { device: _d, resolution, ...rest } = args;
    return { ...rest, resolution: resolution ?? defaultResolution };
  };
}

function filterBody(args: Record<string, unknown>): Record<string, unknown> {
  const { platform: _p, include: _i, exclude: _e, ...rest } = args;
  return rest;
}

// --- Browser tool definitions ---

export const sharedBrowserTools: BrowserToolDef[] = [
  // Navigation
  { name: "kelpie_navigate", description: "Navigate device browser to a URL", method: "navigate", schema: { device, url: url.describe("URL to navigate to"), tabId, message }, bodyFromArgs: passthrough },
  { name: "kelpie_back", description: "Go back in browser history", method: "back", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_forward", description: "Go forward in browser history", method: "forward", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_reload", description: "Reload the current page", method: "reload", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_current_url", description: "Get the current URL and page title", method: "getCurrentUrl", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_set_home", description: "Set the device home page URL. Persisted across app restarts.", method: "setHome", schema: { device, url: url.describe("Home page URL") }, bodyFromArgs: passthrough },
  { name: "kelpie_get_home", description: "Get the device home page URL", method: "getHome", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_close_browser", description: "Request an orderly local browser shutdown", method: "closeBrowser", platforms: ["windows", "linux"] as const, schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_bookmarks_list", description: "List saved bookmarks", method: "bookmarksList", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_bookmarks_add", description: "Add a saved bookmark", method: "bookmarksAdd", schema: { device, url, title: z.string().optional(), parentId: z.string().regex(/^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$/).nullable().optional().describe("Folder UUID; supported on iOS, Android and macOS") }, bodyFromArgs: passthrough },
  { name: "kelpie_bookmarks_create_folder", description: "Create a favourites folder", method: "bookmarksCreateFolder", platforms: ["ios", "android", "macos"], schema: { device, title: z.string().min(1), parentId: z.string().regex(/^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$/).nullable().optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_bookmarks_update", description: "Rename a favourite or folder, or edit a bookmark URL", method: "bookmarksUpdate", platforms: ["ios", "android", "macos"], schema: { device, id: z.string().regex(/^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$/), title: z.string().min(1).optional(), url: z.string().optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_bookmarks_move", description: "Move or reorder a favourite. parentId null means root; beforeId names a destination sibling, omitted/null appends.", method: "bookmarksMove", platforms: ["ios", "android", "macos"], schema: { device, id: z.string().regex(/^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$/), parentId: z.string().regex(/^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$/).nullable(), beforeId: z.string().regex(/^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$/).nullable().optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_bookmarks_remove", description: "Remove a saved bookmark", method: "bookmarksRemove", schema: { device, id: z.string() }, bodyFromArgs: passthrough },
  { name: "kelpie_bookmarks_clear", description: "Remove all saved bookmarks", method: "bookmarksClear", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_history_list", description: "List browser history", method: "historyList", schema: { device, limit: z.number().int().positive().optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_history_clear", description: "Clear browser history", method: "historyClear", schema: { device }, bodyFromArgs: passthrough },

  // Debug
  { name: "kelpie_debug_screens", description: "Get screen/scene/external display diagnostics. Shows UIScreen count, connected scenes, and external display manager state.", method: "debugScreens", platforms: iosOnlyPlatforms, schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_set_debug_overlay", description: "Enable or disable the on-screen debug overlay showing screen/scene/connection info", method: "setDebugOverlay", platforms: iosOnlyPlatforms, schema: { device, enabled: z.boolean().describe("Enable or disable the debug overlay") }, bodyFromArgs: passthrough },
  { name: "kelpie_get_debug_overlay", description: "Get current debug overlay state", method: "getDebugOverlay", platforms: iosOnlyPlatforms, schema: { device }, bodyFromArgs: passthrough },

  // Screenshots
  { name: "kelpie_screenshot", description: "Take a screenshot of the device browser. For LLM use, this defaults to viewport/CSS-pixel resolution so coordinates line up with tap more directly and the image uses less context. Request resolution='native' only when you need full renderer detail.", method: "screenshot", schema: { device, fullPage: z.boolean().optional().describe("Capture full page"), format: z.enum(["png", "jpeg"]).optional().describe("Image format"), quality: z.number().optional().describe("JPEG quality 0-100"), resolution: screenshotResolution, tabId }, bodyFromArgs: screenshotBody("viewport") },

  // DOM
  { name: "kelpie_get_dom", description: "Get the DOM tree as HTML", method: "getDOM", schema: { device, selector: selector.optional().describe("Root selector"), depth: z.number().optional().describe("Max depth"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_query_selector", description: "Find a single element matching a CSS selector", method: "querySelector", schema: { device, selector, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_query_selector_all", description: "Find all elements matching a CSS selector", method: "querySelectorAll", schema: { device, selector, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_element_text", description: "Get text content of an element", method: "getElementText", schema: { device, selector, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_attributes", description: "Get all attributes of an element", method: "getAttributes", schema: { device, selector, tabId }, bodyFromArgs: passthrough },

  // Interaction
  { name: "kelpie_click", description: "Click an element by CSS selector. Prefer this over coordinate taps whenever you can identify the target semantically or via find-element/get-accessibility-tree. The selectors returned by semantic and annotation tools are meant to be fed back here directly. Shows a blue touch indicator at the element location.", method: "click", schema: { device, selector, timeout, tabId, message }, bodyFromArgs: passthrough },
  { name: "kelpie_tap", description: "Tap at specific viewport coordinates as a last resort. Prefer click, fill, or click-annotation first. Saved tap calibration offsets are applied automatically before dispatch. Shows a marker at the applied tap point.", method: "tap", schema: { device, x: z.number().describe("X coordinate"), y: z.number().describe("Y coordinate"), coordinateSpace: z.enum(["viewport", "screenshot"]).optional().describe("Viewport CSS pixels or screenshot image pixels"), marker: tapMarkerSchema.optional().describe("Options for the tap marker"), tabId, message }, bodyFromArgs: passthrough },
  { name: "kelpie_fill", description: "Fill a form field with a value. Shows a touch indicator at the field.", method: "fill", schema: { device, selector, value: z.string().describe("Value to fill"), mode: z.enum(["instant", "typing"]).optional().describe("Fill mode: instant (default) sets value immediately, typing types character by character"), delay: z.number().optional().describe("Delay between keystrokes in ms when mode is typing (default 50)"), timeout, tabId, message }, bodyFromArgs: passthrough },
  { name: "kelpie_type", description: "Type text character by character", method: "type", schema: { device, selector: selector.optional(), text: z.string().describe("Text to type"), delay: z.number().optional().describe("Delay between keystrokes in ms"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_press_key", description: "Send a trusted native key press to the focused browser element", method: "pressKey", platforms: ["windows", "linux"] as const, schema: { device, key: z.string().describe("Key value"), code: z.string().optional().describe("Physical key code"), modifiers: z.array(z.enum(["Alt", "Control", "Meta", "Shift"])).optional().describe("Modifier keys"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_select_option", description: "Select an option from a dropdown", method: "selectOption", schema: { device, selector, value: z.string().describe("Option value to select"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_check", description: "Check a checkbox", method: "check", schema: { device, selector, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_uncheck", description: "Uncheck a checkbox", method: "uncheck", schema: { device, selector, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_swipe", description: "Swipe between two viewport coordinates with a visible trail overlay", method: "swipe", schema: { device, from: point.describe("Swipe start point"), to: point.describe("Swipe end point"), durationMs: z.number().optional().describe("Swipe duration in milliseconds"), steps: z.number().optional().describe("Interpolation steps for the swipe"), color: z.string().optional().describe("Swipe overlay color, e.g. #3B82F6"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_coordinate_diagnostics", description: "Run a structured coordinate debugging oracle in the page. Samples elementFromPoint/elementsFromPoint, executes optional page-synthesized tap/swipe/scroll actions, captures delivered pointer/mouse event targets, and can include a screenshot with viewport mapping metadata. Current inputSource is page-synthesized; use inputCapabilities in the response before assuming trusted native input.", method: "coordinateDiagnostics", platforms: coordinateDiagnosticsPlatforms, schema: { device, points: z.array(coordinateDiagnosticsPoint).optional().describe("Viewport CSS-pixel points to sample"), actions: z.array(coordinateDiagnosticsAction).optional().describe("Ordered coordinate actions to execute"), setupExpression: z.string().optional().describe("JavaScript expression to evaluate before sampling/actions"), exportExpression: z.string().optional().describe("JavaScript expression to evaluate after actions"), captureScreenshot: z.boolean().optional().describe("Include a screenshot payload in the response"), screenshotFormat: z.enum(["png", "jpeg"]).optional().describe("Screenshot image format"), screenshotResolution, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_show_commentary", description: "Show a commentary text pill overlay inside the page viewport", method: "showCommentary", schema: { device, text: z.string().describe("Commentary text to display"), durationMs: z.number().optional().describe("How long to show the commentary. Use 0 to keep it visible until hidden."), position: z.enum(["top", "center", "bottom"]).optional().describe("Commentary position"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_hide_commentary", description: "Hide the active commentary overlay", method: "hideCommentary", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_highlight", description: "Draw a colored highlight ring/box around an element. Use this when you already know the selector and want to visually anchor that element in a screenshot before asking an LLM to reason over the image. Set durationMs=0 to keep it visible until hidden.", method: "highlight", schema: { device, selector, color: z.string().optional().describe("Highlight color, e.g. #EF4444"), thickness: z.number().optional().describe("Highlight stroke width in pixels"), padding: z.number().optional().describe("Padding around the highlighted element in pixels"), animation: z.enum(["appear", "draw"]).optional().describe("Highlight animation style"), durationMs: z.number().optional().describe("How long to keep the highlight visible. Use 0 to keep it until hidden."), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_hide_highlight", description: "Hide the active highlight overlay", method: "hideHighlight", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_play_script", description: "Run a timed recording script made of navigation, interaction, overlay, and wait actions", method: "playScript", schema: { device, actions: z.array(z.record(z.string(), z.any())).describe("Ordered list of script action objects"), overlayColor: z.string().optional().describe("Default overlay color for taps, typing, and swipes"), defaultWaitBetweenActions: z.number().optional().describe("Implicit wait inserted between actions in milliseconds"), continueOnError: z.boolean().optional().describe("Continue script playback after non-fatal action failures") }, bodyFromArgs: passthrough },
  { name: "kelpie_abort_script", description: "Abort the currently running recording script", method: "abortScript", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_get_script_status", description: "Get the current recording script playback status", method: "getScriptStatus", schema: { device }, bodyFromArgs: passthrough },

  // Scrolling
  { name: "kelpie_scroll", description: "Scroll by pixel delta", method: "scroll", schema: { device, deltaX: z.number().describe("Horizontal pixels"), deltaY: z.number().describe("Vertical pixels"), tabId, message }, bodyFromArgs: passthrough },
  { name: "kelpie_scroll2", description: "Scroll to make an element visible (resolution-aware). Shows a touch indicator at the target element.", method: "scroll2", schema: { device, selector, position: z.enum(["top", "center", "bottom"]).optional().describe("Target position in viewport"), maxScrolls: z.number().optional().describe("Max scroll attempts"), tabId, message }, bodyFromArgs: passthrough },
  { name: "kelpie_scroll_to_top", description: "Scroll to the top of the page", method: "scrollToTop", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_scroll_to_bottom", description: "Scroll to the bottom of the page", method: "scrollToBottom", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_scroll_to_y", description: "Scroll to an absolute pixel offset. Works in 3D inspector mode on macOS.", method: "scrollToY", schema: { device, y: z.number().describe("Vertical pixel offset from top"), x: z.number().optional().describe("Horizontal pixel offset from left (default 0)"), tabId, message }, bodyFromArgs: passthrough },

  // Viewport & Device
  { name: "kelpie_get_viewport", description: "Get viewport dimensions and device pixel ratio", method: "getViewport", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_get_viewport_presets", description: "List named viewport presets available for the current device or window geometry. Linux does not support viewport presets yet.", method: "getViewportPresets", platforms: viewportPresetPlatforms, schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_get_device_info", description: "Get full device information", method: "getDeviceInfo", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_get_capabilities", description: "Get device capabilities", method: "getCapabilities", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_report_issue", description: "Report an automation failure with structured context so it can be aggregated locally and improved later.", method: "reportIssue", platforms: allPlatforms, schema: { device, category: z.string().describe("Failure category"), command: z.string().describe("Command that failed"), error: z.string().optional().describe("Error code"), context: z.string().optional().describe("What happened and why it mattered"), url: url.optional().describe("Page URL where the failure happened"), params: z.record(z.string(), z.unknown()).optional().describe("Original command params as a JSON object"), diagnostics: z.record(z.string(), z.unknown()).optional().describe("Structured diagnostics from the failure response"), screenshotBase64: z.string().optional().describe("Optional screenshot payload") }, bodyFromArgs: passthrough },

  // Wait
  { name: "kelpie_wait_for_element", description: "Wait for an element to appear or reach a state", method: "waitForElement", schema: { device, selector, timeout, state: z.enum(["attached", "visible", "hidden"]).optional().describe("Target state"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_wait_for_navigation", description: "Wait for a navigation to complete", method: "waitForNavigation", schema: { device, timeout, tabId }, bodyFromArgs: passthrough },

  // Smart queries
  { name: "kelpie_find_element", description: "Find an element by text content or role and return a stable selector you can use with click or fill. Prefer this before screenshot-driven tapping.", method: "findElement", schema: { device, text: z.string().describe("Text to search for"), role: z.string().optional().describe("ARIA role filter"), selector: selector.optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_find_button", description: "Find a button by its text and return a stable selector for follow-up click or highlight", method: "findButton", schema: { device, text: z.string().describe("Button text"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_find_link", description: "Find a link by its text and return a stable selector for follow-up click or highlight", method: "findLink", schema: { device, text: z.string().describe("Link text"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_find_input", description: "Find an input field by label, placeholder, or name and return a stable selector for follow-up fill, click, or highlight", method: "findInput", schema: { device, label: z.string().optional().describe("Input label"), placeholder: z.string().optional().describe("Input placeholder"), name: z.string().optional().describe("Input name attribute"), tabId }, bodyFromArgs: passthrough },

  { name: "kelpie_get_links", description: "Read up to 200 page links with their href and visible text", method: "getLinks", platforms: macosOnlyPlatforms, schema: { device, tabId, windowId: z.string().optional() }, bodyFromArgs: passthrough },

  // Downloads (macOS WebKit). Page-started downloads are recorded too.
  { name: "kelpie_download", description: "Save a URL as a file in the browser's Downloads folder through the tab's own session, so the request carries that tab's cookies and sign-ins. Returns at once with a download id; poll kelpie_get_downloads until its state is complete or failed.", method: "download", platforms: macosOnlyPlatforms, schema: { device, url: z.string().describe("http or https URL of the file"), tabId, windowId: z.string().optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_get_downloads", description: "List downloads started by pages (links or responses served as files) or by kelpie_download, newest first. Each has state in-progress, complete or failed with an error; complete downloads include the local path, size in bytes and SHA-256.", method: "getDownloads", platforms: macosOnlyPlatforms, schema: { device, id: z.string().optional().describe("Return only this download") }, bodyFromArgs: passthrough },

  // Evaluate
  { name: "kelpie_evaluate", description: "Evaluate JavaScript in the page context", method: "evaluate", schema: { device, expression: z.string().describe("JavaScript expression to evaluate"), tabId, message }, bodyFromArgs: passthrough },

  // Toast
  { name: "kelpie_toast", description: "Show a toast message overlay on the device screen. Use this to narrate actions, explain what you are doing, or communicate status to anyone watching the device. The message appears in a semi-transparent card at the bottom of the viewport for 3 seconds.", method: "toast", schema: { device, message: z.string().describe("Message to display on the device screen") }, bodyFromArgs: passthrough },

  // Console
  { name: "kelpie_get_console_messages", description: "Get console messages for the requested browser tab", method: "getConsoleMessages", schema: { device, level: z.enum(["log", "warn", "error", "info", "debug"]).optional().describe("Filter by level"), since: z.string().optional().describe("ISO timestamp cutoff"), limit: z.number().optional().describe("Max messages"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_js_errors", description: "Get JavaScript errors for the requested browser tab", method: "getJSErrors", schema: { device, tabId }, bodyFromArgs: passthrough },

  // Network
  { name: "kelpie_get_network_log", description: "Get network request log for the requested tab, including HTTP and transport errors", method: "getNetworkLog", schema: { device, type: z.string().optional().describe("Filter by resource type"), status: z.enum(["success", "error", "pending"]).optional(), since: z.string().optional(), limit: z.number().optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_clear_network_log", description: "Clear the network request log", method: "clearNetworkLog", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_get_resource_timeline", description: "Get resource loading timeline", method: "getResourceTimeline", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_websockets", description: "List active WebSocket connections", method: "getWebSockets", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_websocket_messages", description: "Get recent WebSocket messages", method: "getWebSocketMessages", schema: { device, connectionIndex: z.number().optional().describe("Active connection index from getWebSockets"), limit: z.number().optional().describe("Max messages"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_clear_console", description: "Clear console messages", method: "clearConsole", schema: { device, tabId }, bodyFromArgs: passthrough },

  // Accessibility
  { name: "kelpie_get_accessibility_tree", description: "Get the semantic accessibility tree for the page. This is usually the best first step for LLMs before clicking or filling.", method: "getAccessibilityTree", schema: { device, root: z.string().optional().describe("Root selector"), interactableOnly: z.boolean().optional(), maxDepth: z.number().optional(), tabId }, bodyFromArgs: passthrough },

  // Annotated screenshots
  { name: "kelpie_screenshot_annotated", description: "Take a screenshot with numbered element annotations as a visual fallback. This defaults to viewport/CSS-pixel resolution for lower token cost and simpler coordinate mapping. If you already know the selector but want visual confirmation in the image, highlight it first and then capture a screenshot. Prefer semantic tools first, then use click-annotation or fill-annotation instead of raw taps.", method: "screenshotAnnotated", schema: { device, fullPage: z.boolean().optional(), format: z.enum(["png", "jpeg"]).optional(), interactableOnly: z.boolean().optional(), labelStyle: z.enum(["numbered", "badge"]).optional(), resolution: screenshotResolution, tabId }, bodyFromArgs: screenshotBody("viewport") },
  { name: "kelpie_click_annotation", description: "Click an annotated element by index from the most recent annotated screenshot. Prefer this over raw coordinate taps when you need visual grounding.", method: "clickAnnotation", schema: { device, index: z.number().describe("Annotation index"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_fill_annotation", description: "Fill an annotated input by index from the most recent annotated screenshot. Prefer this over raw coordinate taps when working from a visual fallback.", method: "fillAnnotation", schema: { device, index: z.number().describe("Annotation index"), value: z.string().describe("Value to fill"), tabId }, bodyFromArgs: passthrough },

  // 3D DOM inspector (macOS only)
  { name: "kelpie_snapshot_3d_enter", description: "Enter the 3D DOM inspector view. Applies 3D transforms to the current page to visualize stacking depth. macOS only.", method: "snapshot3dEnter", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_snapshot_3d_exit", description: "Exit the 3D DOM inspector and restore the normal page view. macOS only.", method: "snapshot3dExit", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_snapshot_3d_status", description: "Return whether the 3D DOM inspector is currently active. macOS only.", method: "snapshot3dStatus", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_snapshot_3d_set_mode", description: "Switch the 3D inspector interaction mode between rotate (orbit the scene) and scroll (pan the page). macOS only.", method: "snapshot3dSetMode", schema: { device, mode: z.enum(["rotate", "scroll"]).describe("Interaction mode") }, bodyFromArgs: passthrough },
  { name: "kelpie_snapshot_3d_zoom", description: "Zoom the 3D inspector scene. Provide either a signed 'delta' (e.g. 0.1 to zoom in, -0.1 to zoom out) or 'direction' ('in' | 'out'). macOS only.", method: "snapshot3dZoom", schema: { device, delta: z.number().optional().describe("Signed zoom delta (positive=in, negative=out)"), direction: z.enum(["in", "out"]).optional().describe("Zoom direction") }, bodyFromArgs: passthrough },
  { name: "kelpie_snapshot_3d_reset_view", description: "Reset the 3D inspector camera to its default rotation and scale. macOS only.", method: "snapshot3dResetView", schema: { device }, bodyFromArgs: passthrough },

  // Visible elements
  { name: "kelpie_get_visible_elements", description: "Get all visible elements in the viewport", method: "getVisibleElements", schema: { device, interactableOnly: z.boolean().optional(), includeText: z.boolean().optional(), tabId }, bodyFromArgs: passthrough },

  // Page text
  { name: "kelpie_get_page_text", description: "Extract readable text content from the page", method: "getPageText", schema: { device, mode: z.enum(["readable", "full", "markdown"]).optional().describe("Extraction mode"), selector: selector.optional(), tabId }, bodyFromArgs: passthrough },

  // Form state
  { name: "kelpie_get_form_state", description: "Get the state of all forms on the page", method: "getFormState", schema: { device, selector: selector.optional(), tabId }, bodyFromArgs: passthrough },

  // Dialogs
  { name: "kelpie_get_dialog", description: "Get the currently showing dialog", method: "getDialog", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_handle_dialog", description: "Accept or dismiss a dialog", method: "handleDialog", schema: { device, action: z.enum(["accept", "dismiss"]).describe("Dialog action"), promptText: z.string().optional().describe("Text for prompt dialogs"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_set_dialog_auto_handler", description: "Set automatic dialog handling", method: "setDialogAutoHandler", schema: { device, enabled: z.boolean().describe("Enable auto-handling"), defaultAction: z.enum(["accept", "dismiss", "queue"]).optional(), promptText: z.string().optional(), tabId }, bodyFromArgs: passthrough },

  // TLS Certificate Warnings
  { name: "kelpie_get_certificate_warning", description: "Get the active TLS/SSL certificate warning for a tab, including host, reason, subject, issuer, and SHA-256 fingerprint", method: "getCertificateWarning", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_handle_certificate_warning", description: "Dismiss or proceed past a TLS/SSL certificate warning. 'proceed' trusts the warned certificate for this host and port for the current session and reloads the page; 'cancel' dismisses the warning without connecting.", method: "handleCertificateWarning", schema: { device, action: z.enum(["proceed", "cancel"]).describe("Action to take: 'proceed' to trust the certificate for this session and continue, or 'cancel' to dismiss"), tabId, timeout }, bodyFromArgs: passthrough },

  // Tabs
  { name: "kelpie_get_tabs", description: "Get all open tabs, including open website pop-up windows (marked with isPopup: true and openerTabId)", method: "getTabs", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_get_compatibility_mode", description: "Read this tab's compatibility status, captured browser headers and applied fields without opening the default browser.", method: "getCompatibilityMode", schema: { device, tabId: compatibilityTab }, bodyFromArgs: passthrough },
  { name: "kelpie_set_compatibility_mode", description: "Use the system browser's identity for one tab or restore its normal identity. First use opens the default browser for local capture. Navigate or reload to test.", method: "setCompatibilityMode", schema: { device, tabId: compatibilityTab, enabled: z.boolean() }, bodyFromArgs: passthrough },
  { name: "kelpie_refresh_compatibility_mode", description: "Open the system default browser to recapture its identity. Supply tabId to apply it to that tab, or omit it to update only the saved profile.", method: "refreshCompatibilityMode", schema: { device, tabId: compatibilityTab.optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_new_tab", description: "Open a new tab in the background. On macOS, pass engine ('webkit' or 'chromium') to choose that tab's renderer independently without switching the user's active tab. Pass a partition to give the tab its own isolated cookie/localStorage container - tabs sharing a partition string share storage, different strings are fully isolated.", method: "newTab", schema: { device, url: url.optional().describe("URL to open in new tab"), engine: z.enum(["webkit", "chromium"]).optional().describe("Browser rendering engine for this tab ('webkit' or 'chromium'). On macOS, each tab can use either engine independently; other platforms accept only their native engine."), name: z.string().max(200).optional().describe("Display label for the tab, shown in the tab bar and returned by kelpie_get_tabs"), partition: partitionId.optional().describe("Storage container id. Omit for the shared default container."), persistent: z.boolean().optional().describe("With partition, true saves storage and false requests memory-only storage. New macOS partitions default to temporary. Saved names reopen their store. Other platforms default to true. Mobile rejects false.") }, bodyFromArgs: passthrough },
  { name: "kelpie_switch_tab", description: "Show this tab to the person. To work in a background tab, pass its tabId to page commands.", method: "switchTab", schema: { device, tabId: z.string().describe("Tab UUID to switch to") }, bodyFromArgs: passthrough },
  { name: "kelpie_close_tab", description: "Close a tab", method: "closeTab", schema: { device, tabId: z.string().describe("Tab UUID to close") }, bodyFromArgs: passthrough },
  { name: "kelpie_get_partitions", description: "List storage partitions with their live tab counts", method: "getPartitions", platforms: partitionPlatforms, schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_delete_partition", description: "Delete a storage partition, closing every tab bound to it. Idempotent: an unknown id returns existed:false.", method: "deletePartition", platforms: partitionPlatforms, schema: { device, id: deletablePartitionId.describe("Partition or orphan id returned by kelpie_get_partitions") }, bodyFromArgs: passthrough },

  // Iframes
  { name: "kelpie_get_iframes", description: "Get all iframes on the page", method: "getIframes", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_switch_to_iframe", description: "Switch context to an iframe", method: "switchToIframe", schema: { device, iframeId: z.number().optional().describe("Iframe ID"), selector: selector.optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_switch_to_main", description: "Switch back to the main frame", method: "switchToMain", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_iframe_context", description: "Get current iframe context", method: "getIframeContext", schema: { device, tabId }, bodyFromArgs: passthrough },

  // Cookies
  { name: "kelpie_get_cookies", description: "Get cookies, HttpOnly ones included. Without all, returns the cookies the current page would send. all:true returns every cookie in one store: with no tabId and no partition that is the default store, which also holds the cookies synced from the person's other signed-in Kelpie devices. complete:false in the reply (Android) means only cookies for URLs the device knows were found.", method: "getCookies", schema: { device, url: url.optional().describe("Keep cookies that would be sent to this URL"), name: z.string().optional().describe("Filter by name"), all: z.boolean().optional().describe("Return every cookie in the target store, not just the current page's"), domain: cookieDomain, tabId: z.string().optional().describe("Tab to read: its current page's cookies, or with all:true its whole store (its partition, or the default store). Use kelpie_get_tabs for IDs. Pass tabId or partition, not both."), partition: cookiePartition }, bodyFromArgs: passthrough },
  { name: "kelpie_set_cookie", description: "Set a cookie", method: "setCookie", schema: { device, url: url.optional(), name: z.string().describe("Cookie name"), value: z.string().describe("Cookie value"), domain: z.string().optional(), path: z.string().optional(), httpOnly: z.boolean().optional(), secure: z.boolean().optional(), sameSite: z.enum(["Strict", "Lax", "None", "strict", "lax", "none"]).optional(), expires: z.string().optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_delete_cookies", description: "Delete cookies", method: "deleteCookies", schema: { device, name: z.string().optional().describe("Cookie name"), domain: z.string().optional(), deleteAll: z.boolean().optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_clear_cookies", description: "Delete all cookies", method: "clearCookies", schema: { device, tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_set_cookies", description: "Write up to 500 cookies, in the shape kelpie_get_cookies returns, into one store: the default store when neither tabId nor partition is given, otherwise that tab's or partition's store. Returns how many were set and each refused cookie by index. Cookies written to the default store sync to the person's other signed-in Kelpie devices. To move cookies between stores on one device, use kelpie_copy_cookies instead.", method: "setCookies", schema: { device, cookies: z.array(cookieInfoSchema).max(500).describe("Cookies to write, at most 500"), tabId: cookieTabId, partition: cookiePartition }, bodyFromArgs: passthrough },
  { name: "kelpie_copy_cookies", description: "Copy cookies from one store to another on the same device; the values never pass through you. {} (no tabId, no partition) is the default store, which holds the cookies synced from the person's other signed-in Kelpie devices. To sign an isolated tab in with those sessions: open it with kelpie_new_tab and a partition, then call this with from:{} and to:{tabId:<that tab>}, optionally with domain. Copying into the default store syncs the cookies to every signed-in device. Using the same store for from and to fails with INVALID_PARAMS.", method: "copyCookies", schema: { device, from: cookieStore.describe("Source store; {} is the default store"), to: cookieStore.describe("Target store; {} is the default store"), domain: cookieDomain }, bodyFromArgs: passthrough },
  { name: "kelpie_get_cookie_sync_status", description: "Report peer-to-peer cookie sync on this device: whether it runs and why not (reason), sign-in state, this run's replica id, whether the sync listener is up, every peer's platform, name, state, last sync and last error, the store's counts, and on macOS Chromium builds the engines parity counts (shared, webkitOnly, chromiumOnly, partitioned). Sync covers the default store only and never names a cookie.", method: "getCookieSyncStatus", schema: { device }, bodyFromArgs: passthrough },

  // Storage
  { name: "kelpie_get_storage", description: "Get localStorage or sessionStorage entries", method: "getStorage", schema: { device, type: z.enum(["local", "session"]).optional().describe("Storage type"), key: z.string().optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_set_storage", description: "Set a storage entry", method: "setStorage", schema: { device, type: z.enum(["local", "session"]).optional(), key: z.string().describe("Storage key"), value: z.string().describe("Storage value"), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_clear_storage", description: "Clear storage", method: "clearStorage", schema: { device, type: z.enum(["local", "session", "both"]).optional(), tabId }, bodyFromArgs: passthrough },

  // Mutations
  { name: "kelpie_watch_mutations", description: "Start watching DOM mutations", method: "watchMutations", schema: { device, selector: selector.optional(), attributes: z.boolean().optional(), childList: z.boolean().optional(), subtree: z.boolean().optional(), characterData: z.boolean().optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_mutations", description: "Get recorded DOM mutations", method: "getMutations", schema: { device, watchId: z.string().describe("Watch ID"), clear: z.boolean().optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_stop_watching", description: "Stop watching DOM mutations", method: "stopWatching", schema: { device, watchId: z.string().describe("Watch ID"), tabId }, bodyFromArgs: passthrough },

  // Shadow DOM
  { name: "kelpie_query_shadow_dom", description: "Query inside a shadow DOM", method: "queryShadowDOM", schema: { device, hostSelector: z.string().describe("Shadow host selector"), shadowSelector: z.string().describe("Selector within shadow root"), pierce: z.boolean().optional(), tabId }, bodyFromArgs: passthrough },
  { name: "kelpie_get_shadow_roots", description: "Get all shadow root hosts on the page", method: "getShadowRoots", schema: { device, tabId }, bodyFromArgs: passthrough },

  // Clipboard
  { name: "kelpie_get_clipboard", description: "Get clipboard contents", method: "getClipboard", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_set_clipboard", description: "Set clipboard text", method: "setClipboard", schema: { device, text: z.string().describe("Text to copy to clipboard") }, bodyFromArgs: passthrough },

  // Geolocation
  { name: "kelpie_set_geolocation", description: "Override device geolocation", method: "setGeolocation", platforms: unavailablePlatforms, schema: { device, latitude: z.number().describe("Latitude"), longitude: z.number().describe("Longitude"), accuracy: z.number().optional().describe("Accuracy in meters") }, bodyFromArgs: passthrough },
  { name: "kelpie_clear_geolocation", description: "Clear geolocation override", method: "clearGeolocation", platforms: unavailablePlatforms, schema: { device }, bodyFromArgs: passthrough },

  // Request interception
  { name: "kelpie_set_request_interception", description: "Set request interception rules", method: "setRequestInterception", platforms: unavailablePlatforms, schema: { device, rules: z.array(z.object({ pattern: z.string(), action: z.enum(["block", "mock", "allow"]), mockResponse: z.object({ status: z.number(), headers: z.record(z.string(), z.string()), body: z.string() }).optional() })).describe("Interception rules") }, bodyFromArgs: passthrough },
  { name: "kelpie_get_intercepted_requests", description: "Get intercepted requests", method: "getInterceptedRequests", platforms: unavailablePlatforms, schema: { device, since: z.string().optional(), limit: z.number().optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_clear_request_interception", description: "Clear all interception rules", method: "clearRequestInterception", platforms: unavailablePlatforms, schema: { device }, bodyFromArgs: passthrough },

  // Keyboard & Viewport
  { name: "kelpie_show_keyboard", description: "Show the on-screen keyboard", method: "showKeyboard", platforms: mobilePlatforms, schema: { device, selector: selector.optional(), keyboardType: z.enum(["default", "email", "number", "phone", "url"]).optional() }, bodyFromArgs: passthrough },
  { name: "kelpie_hide_keyboard", description: "Hide the on-screen keyboard", method: "hideKeyboard", platforms: mobilePlatforms, schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_get_keyboard_state", description: "Get keyboard visibility and state", method: "getKeyboardState", platforms: mobilePlatforms, schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_resize_viewport", description: "Resize the browser viewport", method: "resizeViewport", schema: { device, width: z.number().int().min(1).max(16384).optional().describe("Viewport width"), height: z.number().int().min(1).max(16384).optional().describe("Viewport height") }, bodyFromArgs: passthrough },
  { name: "kelpie_reset_viewport", description: "Reset viewport to device default", method: "resetViewport", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_set_viewport_preset", description: "Activate a named viewport preset such as Compact / Base, Standard / Pro, or foldable sizes. Linux does not support viewport presets yet.", method: "setViewportPreset", platforms: viewportPresetPlatforms, schema: { device, presetId: z.string().describe("Viewport preset id returned by getViewportPresets") }, bodyFromArgs: passthrough },
  { name: "kelpie_is_element_obscured", description: "Check if an element is obscured by keyboard or other elements", method: "isElementObscured", platforms: mobilePlatforms, schema: { device, selector }, bodyFromArgs: passthrough },

  // Orientation
  { name: "kelpie_set_orientation", description: "Force the device into portrait, landscape, or auto orientation. Useful for testing responsive layouts and orientation-dependent features.", method: "setOrientation", platforms: orientationPlatforms, schema: { device, orientation: z.enum(["portrait", "landscape", "auto"]).describe("Target orientation. 'auto' unlocks rotation.") }, bodyFromArgs: passthrough },
  { name: "kelpie_get_orientation", description: "Get the current device orientation and lock state", method: "getOrientation", platforms: orientationPlatforms, schema: { device }, bodyFromArgs: passthrough },

  // Fullscreen (macOS only)
  { name: "kelpie_set_fullscreen", description: "Enable or disable fullscreen mode for the desktop browser window", method: "setFullscreen", platforms: fullscreenPlatforms, schema: { device, enabled: z.boolean().describe("Enable or disable fullscreen") }, bodyFromArgs: passthrough },
  { name: "kelpie_get_fullscreen", description: "Get whether the desktop browser window is currently fullscreen", method: "getFullscreen", platforms: fullscreenPlatforms, schema: { device }, bodyFromArgs: passthrough },

  // Renderer (macOS only)
  { name: "kelpie_set_renderer", description: "Switch the browser rendering engine ('webkit' or 'chromium') on macOS. Pass tabId to switch only that tab without disturbing other tabs; omit tabId to switch the default engine and open tabs. Cookies are migrated automatically so login sessions are preserved.", method: "setRenderer", platforms: macosOnlyPlatforms, schema: { device, engine: z.enum(["webkit", "chromium"]).describe("Rendering engine to activate"), tabId, message }, bodyFromArgs: passthrough },
  { name: "kelpie_get_renderer", description: "Get the current rendering engine and available engines", method: "getRenderer", platforms: macosOnlyPlatforms, schema: { device }, bodyFromArgs: passthrough },

  // AI / Local Inference
  { name: "kelpie_ai_status", description: "Get the local inference engine status — whether a model is loaded, which model, its capabilities, and memory usage", method: "ai-status", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_ai_unload", description: "Unload the current model from a device, freeing memory", method: "ai-unload", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_ai_record", description: "Control audio recording on the device for voice input to the AI model", method: "ai-record", schema: { device, action: z.enum(["start", "stop", "status"]).optional().describe("Recording action (default: start)") }, bodyFromArgs: passthrough },
  { name: "kelpie_ai_catalog", description: "List the approved on-device model catalog with download URLs and per-model metadata (size, RAM requirements, capabilities). Requires a HuggingFace token configured on the device.", method: "ai-catalog", schema: { device }, bodyFromArgs: passthrough },
  { name: "kelpie_ai_fitness", description: "Evaluate whether a catalog model fits a device's resources. Returns a fitness level (recommended, possible, not_recommended, no_storage) and an explanatory message. Pass the available RAM and free disk in GB to score against.", method: "ai-fitness", schema: { device, model: z.string().describe("Model ID from the catalog (e.g. 'gemma-4-e2b-q4')"), ramGB: z.number().optional().describe("Total device RAM in GB to score against"), diskGB: z.number().optional().describe("Free disk space in GB to score against") }, bodyFromArgs: passthrough },
];

// --- CLI tool definitions (25 tools) ---

export const cliTools: CliToolDef[] = [
  // Discovery
  { name: "kelpie_discover", description: "Discover devices via mDNS or a loopback probe. Returns scan diagnostics without starting pairing.", method: "discover", kind: "discovery", schema: { timeout: z.number().optional().describe("Discovery timeout in ms (default 3000)") }, bodyFromArgs: filterBody },
  { name: "kelpie_list_devices", description: "List cached devices. Use kelpie_discover to run a fresh scan.", method: "listDevices", kind: "discovery", schema: {}, bodyFromArgs: filterBody },
  { name: "kelpie_pair", description: "Pair the CLI with a device. The end-user must explicitly approve on the device — this tool blocks until approval, denial, or timeout. Resulting tokens are scoped 'session' (process-memory) or 'persistent' (~/.kelpie/tokens.json, 0600).", method: "pair", kind: "discovery", schema: { device, clientName: z.string().optional().describe("Self-reported name displayed on the device prompt"), timeoutMs: z.number().optional().describe("How long to wait for approval before giving up (default 300000)") }, bodyFromArgs: passthrough },
  { name: "kelpie_feedback_summary", description: "Summarize locally stored automation feedback reports", method: "feedbackSummary", kind: "discovery", schema: { limit: z.number().optional().describe("How many recent reports to include (default 10)") }, bodyFromArgs: filterBody },

  // Group commands
  { name: "kelpie_group_navigate", description: "Navigate all (or filtered) devices to a URL", method: "navigate", kind: "group", schema: { ...filterProps, url: url.describe("URL to navigate to") }, bodyFromArgs: filterBody },
  { name: "kelpie_group_screenshot", description: "Take screenshots on all (or filtered) devices", method: "screenshot", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_find_button", description: "Find a button across all devices", method: "findButton", kind: "smartQuery", schema: { ...filterProps, text: z.string().describe("Button text") }, bodyFromArgs: filterBody },
  { name: "kelpie_group_fill", description: "Fill a form field on all devices", method: "fill", kind: "group", schema: { ...filterProps, selector, value: z.string().describe("Value to fill") }, bodyFromArgs: filterBody },
  { name: "kelpie_group_click", description: "Click an element on all devices", method: "click", kind: "group", schema: { ...filterProps, selector }, bodyFromArgs: filterBody },
  { name: "kelpie_group_scroll2", description: "Resolution-aware scroll on all devices", method: "scroll2", kind: "group", schema: { ...filterProps, selector }, bodyFromArgs: filterBody },
  { name: "kelpie_group_find_element", description: "Find an element across all devices", method: "findElement", kind: "smartQuery", schema: { ...filterProps, text: z.string().describe("Text to search for") }, bodyFromArgs: filterBody },
  { name: "kelpie_group_find_link", description: "Find a link across all devices", method: "findLink", kind: "smartQuery", schema: { ...filterProps, text: z.string().describe("Link text") }, bodyFromArgs: filterBody },
  { name: "kelpie_group_find_input", description: "Find an input across all devices", method: "findInput", kind: "smartQuery", schema: { ...filterProps, label: z.string().optional().describe("Input label") }, bodyFromArgs: filterBody },
  { name: "kelpie_group_a11y", description: "Get accessibility tree from all devices", method: "getAccessibilityTree", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_dom", description: "Get DOM from all devices", method: "getDOM", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_eval", description: "Evaluate JavaScript on all devices", method: "evaluate", kind: "group", schema: { ...filterProps, expression: z.string().describe("JavaScript expression") }, bodyFromArgs: filterBody },
  { name: "kelpie_group_console", description: "Get console messages from all devices", method: "getConsoleMessages", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_errors", description: "Get JavaScript errors from all devices", method: "getJSErrors", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_form_state", description: "Get form state from all devices", method: "getFormState", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_visible", description: "Get visible elements from all devices", method: "getVisibleElements", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_keyboard_show", description: "Show keyboard on all devices", method: "showKeyboard", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },
  { name: "kelpie_group_keyboard_hide", description: "Hide keyboard on all devices", method: "hideKeyboard", kind: "group", schema: { ...filterProps }, bodyFromArgs: filterBody },

  // AI Model Management
  { name: "kelpie_ai_models", description: "List all approved models and their download status", method: "aiModels", kind: "discovery", schema: {}, bodyFromArgs: filterBody },
  { name: "kelpie_ai_pull", description: "Download a model from HuggingFace to the local model store", method: "aiPull", kind: "discovery", schema: { model: z.string().describe("Model ID or HuggingFace repo path") }, bodyFromArgs: filterBody },
  { name: "kelpie_ai_remove", description: "Delete a downloaded model from the local store", method: "aiRemove", kind: "discovery", schema: { model: z.string().describe("Model ID to remove") }, bodyFromArgs: filterBody },
];

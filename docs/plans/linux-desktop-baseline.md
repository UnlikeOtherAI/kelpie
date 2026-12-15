# Desktop parity baseline · 15 December 2026

Linux Chromium and Windows expose the same 18 browser-control operations. Windows adds 11 inference extensions. macOS exposes a further 33 native extensions after removing eight registry entries that its own handlers reject.

## Linux Chromium 0.2.26

The measured inventory is 18 core operations and 96 direct extensions. It includes all 86 Windows names and ten additional names listed on the Mac. These are `get_links`, `scroll2`, `highlight`, `get_iframes`, `query_shadow_dom`, `get_shadow_roots`, `get_resource_timeline`, `get_renderer`, `ai_catalog` and `ai_fitness`. The corresponding HTTP methods use hyphens. Use `POST /v1/hide-highlight` to remove a persistent ring. Linux reports Chromium as its only renderer. Frame discovery does not change the execution context. Shadow queries can reach open roots only. [Linux inference](../api/local-gguf.md#linux-chromium) covers the text-only backend and the key-entry policy.

The remaining 23 Mac extension names, excluding explicit stubs, are grouped by dependency.

| Area | Remaining names |
| --- | --- |
| Favourites tree | `bookmarks_create_folder`, `bookmarks_update`, `bookmarks_move` |
| File management | `download`, `get_downloads` |
| Network diagnostics | `get_websockets`, `get_websocket_messages` |
| Numbered screenshots | `screenshot_annotated`, `click_annotation`, `fill_annotation` |
| Dialogs and frame context | `set_dialog_auto_handler`, `switch_to_iframe`, `switch_to_main`, `get_iframe_context` |
| Mutation tracking | `watch_mutations`, `get_mutations`, `stop_watching` |
| Desktop integration | `get_clipboard`, `set_clipboard`, `ai_record` |
| Viewport and engines | `set_orientation`, `get_orientation`, `set_renderer` |

The baseline below records the original installed builds. The GTK changes address the broken inspector, isolated-tab startup, session safety, link activation, search and removal in saved pages, home settings, tab controls and model selection. Mac-specific page actions, automatic model downloads, named viewport staging, a second renderer, signed Linux distribution and a verified Chromium sandbox remain separate work.

## How to read this inventory

Direct requests to the installed apps used `/mcp` with `tools/list`, `kelpie_extensions`, `kelpie_extension_tools` in batches of at most 20, `kelpie_get_capabilities` and the browser-control `capabilities` method. The four entry points on each were `kelpie_browser_control`, `kelpie_extensions`, `kelpie_extension_tools` and `kelpie_extension`.

| Reference | App | Core operations | Listed extensions | Of which explicitly unsupported |
| --- | --- | ---: | ---: | ---: |
| dictator | macOS 0.2.34 | 17 | 123 | 8 |
| Minis | Windows 0.2.21 | 18 | 86 | 0 |
| umac, Ubuntu 24.04, X11 | Linux 0.2.23 | 18 | 75 | 0 |

These are pre-change discovery results. All listed schemas were retrievable. Discovery does not prove each operation succeeds. The Linux release predates the optional `engine` argument on `new_tab`, the only schema difference among its shared extensions. Source at `ffbb9945` includes that argument and restricts Linux and Windows to Chromium. The Linux no-CEF development stub is outside this comparison.

## Browser control v1

All three advertise `capabilities`, `documentation`, `page.scroll`, `tab.back`, `tab.click`, `tab.forward`, `tab.goto`, `tab.reload`, `tab.screenshot`, `tab.snapshot`, `tab.title`, `tab.type`, `tab.url`, `tabs.close`, `tabs.list`, `tabs.new`, `tabs.select`. Windows and Linux additionally support `page.press`.

## Direct extensions

Prefix each name below with `kelpie_`. A tool can be callable through the gateway even when a platform's static capabilities list omits it. The registry and registered handlers determine discovery. See [the C++ gateway](../../core/native/engine-chromium-desktop/src/desktop_mcp_server.cpp), [the Apple gateway](../../core/apple/shared/Network/Router+BrowserControl.swift) and [the shared registry](../../core/native/core-mcp/src/mcp_tool.cpp).

| Where listed | Count | Extension names |
| --- | ---: | --- |
| All three | 71 | `navigate`, `back`, `forward`, `reload`, `get_current_url`, `set_home`, `get_home`, `bookmarks_list`, `bookmarks_add`, `bookmarks_remove`, `bookmarks_clear`, `history_list`, `history_clear`, `set_fullscreen`, `get_fullscreen`, `screenshot`, `get_dom`, `query_selector`, `query_selector_all`, `get_element_text`, `get_attributes`, `click`, `tap`, `fill`, `type`, `select_option`, `check`, `uncheck`, `scroll`, `scroll_to_top`, `scroll_to_bottom`, `get_viewport`, `get_device_info`, `get_capabilities`, `wait_for_element`, `wait_for_navigation`, `find_element`, `find_button`, `find_link`, `find_input`, `evaluate`, `toast`, `get_console_messages`, `get_js_errors`, `get_network_log`, `clear_console`, `get_accessibility_tree`, `get_visible_elements`, `get_page_text`, `get_form_state`, `get_dialog`, `handle_dialog`, `get_certificate_warning`, `handle_certificate_warning`, `get_tabs`, `new_tab`, `switch_tab`, `close_tab`, `get_partitions`, `delete_partition`, `get_cookies`, `set_cookie`, `delete_cookies`, `set_cookies`, `copy_cookies`, `get_cookie_sync_status`, `get_storage`, `set_storage`, `clear_storage`, `resize_viewport`, `reset_viewport` |
| Windows and Linux | 4 | `close_browser`, `press_key`, `clear_network_log`, `clear_cookies` |
| Windows and macOS | 11 | `ai_status`, `ai_load`, `ai_unload`, `ai_ask`, `ai_cancel`, `ai_endpoints`, `ai_endpoint_save`, `ai_endpoint_remove`, `ai_endpoint_models`, `ai_endpoint_test`, `ai_endpoint_health` |
| macOS only | 33 | `bookmarks_create_folder`, `bookmarks_update`, `bookmarks_move`, `scroll2`, `get_links`, `download`, `get_downloads`, `get_resource_timeline`, `get_websockets`, `get_websocket_messages`, `screenshot_annotated`, `click_annotation`, `fill_annotation`, `highlight`, `set_dialog_auto_handler`, `get_iframes`, `switch_to_iframe`, `switch_to_main`, `get_iframe_context`, `watch_mutations`, `get_mutations`, `stop_watching`, `query_shadow_dom`, `get_shadow_roots`, `get_clipboard`, `set_clipboard`, `ai_record`, `ai_catalog`, `ai_fitness`, `set_orientation`, `get_orientation`, `set_renderer`, `get_renderer` |
| macOS lists these but returns unsupported | 8 | `debug_screens`, `set_debug_overlay`, `get_debug_overlay`, `set_geolocation`, `clear_geolocation`, `set_request_interception`, `get_intercepted_requests`, `clear_request_interception` |

## CLI and HTTP differences

The CLI connector listed 174 names including every direct extension above. These 47 additional names do not appear in any direct extension inventory.

- macOS advertises the following HTTP methods in its capability response. The CLI can expose them without a corresponding direct MCP extension. `swipe`, `coordinate_diagnostics`, `show_commentary`, `hide_commentary`, `hide_highlight`, `play_script`, `abort_script`, `get_script_status`, `scroll_to_y`, `get_viewport_presets`, `report_issue`, `snapshot_3d_enter`, `snapshot_3d_exit`, `snapshot_3d_status`, `snapshot_3d_set_mode`, `snapshot_3d_zoom`, `snapshot_3d_reset_view`, `set_viewport_preset`.
- The remaining CLI names cover orchestration, group operations, model management and mobile-specific input. `show_keyboard`, `hide_keyboard`, `get_keyboard_state`, `is_element_obscured`, `discover`, `list_devices`, `pair`, `feedback_summary`, `group_navigate`, `group_screenshot`, `group_find_button`, `group_fill`, `group_click`, `group_scroll2`, `group_find_element`, `group_find_link`, `group_find_input`, `group_a11y`, `group_dom`, `group_eval`, `group_console`, `group_errors`, `group_form_state`, `group_visible`, `group_keyboard_show`, `group_keyboard_hide`, `ai_models`, `ai_pull`, `ai_remove`.

The Mac also reports `get-tap-calibration` and `set-tap-calibration` in HTTP capabilities. Neither appeared in the measured extension lists. A visible 3D inspector, a working download button or a callable HTTP route alone does not establish a direct MCP extension.

## User-facing comparison at ffbb9945

| Area | Windows and macOS reference | Linux starting point |
| --- | --- | --- |
| Chrome and input | Focus the address on new tabs, show start-page and fallback icons, expose overflow. Windows has Stop during loading and a context menu on the plus. Mac has link previews and scroll-aware chrome. | GTK uses the Windows geometry and adaptive colours. The address shows a private start URL, Reload never changes and overflow lacks a visible control. Keep GTK IME, native menus, keyboard focus and system motion preferences. |
| Favourites and history | Visit times on both. Both support drag-off removal. Mac adds folders, reordering, Undo and Clear History. | Flat lists open URLs. Removal, history times and clearing are absent in the dialogs. |
| Profiles and launch | Windows checks restored tab identities and partitions and uses Home when no session exists. Both systems activate the running window. | Linux excludes temporary stores. Invalid partition metadata can lose isolation. A desktop URI arrives as a positional argument but the parser expects `--url`. |
| Inspectors | Search, refresh, clear and selected request details. Mac adds named viewport stages, orientation, camera controls and WebKit. | The GTK network list assumes non-null sizes. Both CEF shells have raw viewport sizing, a 3D picker and a tree. |
| Files and permissions | Native downloads and file selection, microphone approval, certificate and JS dialog handling. Mac adds download automation, stored grants and dialog policy. | GTK supports file selection, downloads, reveal and microphone prompts. CEF lacks Mac download extensions and dialog automation policy. |
| AI | Windows has tab chat, CPU GGUF and named OpenAI-compatible servers. Mac also manages downloads, fitness, recording and agent actions. | Shared CEF tab chat state exists. GTK controls, provider settings, inference routes and Nessie local extraction are missing. |
| Account and connectivity | Shared UOA sign-in, favourites, cookie sync, computer trust and Nessie browser jobs. Mac adds same-account pairing and automation discovery. | Linux has the shared account and job services. Avahi advertises cookie sync separately. Foreground state and local model availability need explicit wiring. |
| Distribution | Native update paths differ. Windows retains its Chromium sandbox. | Linux packages include a helper, but CEF disables sandboxing. Package signing, installed update verification, Wayland, assistive technology and multi-monitor coverage require independent qualification. |

For comparisons, use the same page, active tab, theme and logical window dimensions. Check the title strip, toolbar, address field, conditional favourites, network details, history and settings. Preserve native keyboard navigation, file dialogs, scaling, desktop settings and window-manager behaviour.

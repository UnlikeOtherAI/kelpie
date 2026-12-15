#!/usr/bin/env python3
"""Exercise the tab API against an isolated KelpieEmbeddingHost control port."""

import argparse
import http.server
import json
import threading
import time
import urllib.error
import urllib.request


class FixturePage(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_GET(self):
        title = {"first": "Issue 73 first", "second": "Issue 73 second"}.get(self.path[1:])
        if title is None:
            self.send_error(404)
            return
        page = f"<!doctype html><title>{title}</title><body style='height:3200px'><h1>{title}</h1></body>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(page)))
        self.end_headers()
        self.wfile.write(page)


def wait_for(label, check):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for {label}")


def verify(control_port, page_port):
    def exchange(path, body):
        target = f"http://127.0.0.1:{control_port}{path}"
        request = urllib.request.Request(
            target, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"}
        )
        try:
            response = urllib.request.urlopen(request, timeout=12)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            return json.load(response)

    def request(method, **body):
        return exchange(f"/v1/{method}", body)

    def call(method, **body):
        result = request(method, **body)
        assert result.get("success") is True, (method, result)
        return result

    def expect_error(code, method, **body):
        result = request(method, **body)
        assert result.get("error", {}).get("code") == code, (method, result)

    def open_page(path):
        tab_id = call("new-tab", url=f"http://127.0.0.1:{page_port}/{path}")["tabId"]
        wait_for(f"{path} document", lambda: any(
            tab["id"] == tab_id and tab["title"] == f"Issue 73 {path}" and not tab["isLoading"]
            for tab in call("get-tabs")["tabs"]
        ))
        return tab_id

    def select(tab_id):
        assert call("switch-tab", tabId=tab_id)["tab"]["id"] == tab_id

    def close(tab_id):
        assert call("close-tab", tabId=tab_id)["closed"] == tab_id

    def evaluate(tab_id, expression):
        return call("evaluate", tabId=tab_id, expression=expression)["result"]

    def mcp_call(request_payload):
        response = exchange("/mcp", {
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "kelpie_browser_control", "arguments": {
                "request": request_payload
            }}
        })
        result = json.loads(response["result"]["content"][0]["text"])
        assert result["ok"], (request_payload, result)
        return result["value"]

    def mcp_tabs():
        return mcp_call({"version": 1, "method": "tabs.list"})

    # 1. Mixed-engine mode: stay on a visible WebKit tab while MCP opens and drives
    #    multiple background Chromium tabs without disturbing the user's active tab.
    call("set-renderer", engine="webkit")
    wk_home = open_page("first")
    select(wk_home)
    assert call("get-tabs")["activeTab"] == wk_home

    bg_chrome_1 = mcp_call({
        "version": 1, "method": "tabs.new",
        "params": {"url": f"http://127.0.0.1:{page_port}/first", "engine": "chromium"}
    })["id"]
    bg_chrome_2 = call("new-tab", url=f"http://127.0.0.1:{page_port}/second", engine="chromium")["tabId"]
    wait_for("bg_chrome_1", lambda: any(
        tab["id"] == bg_chrome_1 and tab["engine"] == "chromium" and tab["title"] == "Issue 73 first" and not tab["isLoading"]
        for tab in call("get-tabs")["tabs"]
    ))
    wait_for("bg_chrome_2", lambda: any(
        tab["id"] == bg_chrome_2 and tab["engine"] == "chromium" and tab["title"] == "Issue 73 second" and not tab["isLoading"]
        for tab in call("get-tabs")["tabs"]
    ))
    assert call("get-tabs")["activeTab"] == wk_home, "Background Chromium tabs must not switch the user's active WebKit tab"
    assert evaluate(bg_chrome_1, "typeof IdentityCredential") == "undefined", "CEF #4373 requires FedCM to be disabled"
    evaluate(bg_chrome_1, "console.log('bg-chrome-1-ping'); window.bgTag = 'c1'")
    evaluate(bg_chrome_2, "window.bgTag = 'c2'")
    assert evaluate(bg_chrome_1, "window.bgTag") == "c1"
    assert evaluate(bg_chrome_2, "window.bgTag") == "c2"
    snap = mcp_call({"version": 1, "method": "tab.snapshot", "tabId": bg_chrome_1, "params": {}})
    assert "Issue 73 first" in snap["title"]
    console_msgs = call("get-console-messages", tabId=bg_chrome_1)["messages"]
    assert any("bg-chrome-1-ping" in m.get("text", m.get("message", "")) for m in console_msgs), console_msgs
    assert call("get-tabs")["activeTab"] == wk_home

    # Chromium storage partitions (persistent and ephemeral) isolate cookies/localStorage.
    part_a = call("new-tab", url=f"http://127.0.0.1:{page_port}/first", engine="chromium", partition="chrome-iso-a", persistent=False)["tabId"]
    part_b = call("new-tab", url=f"http://127.0.0.1:{page_port}/second", engine="chromium", partition="chrome-iso-b", persistent=True)["tabId"]
    wait_for("part_a", lambda: any(tab["id"] == part_a and not tab["isLoading"] and tab["title"] == "Issue 73 first" for tab in call("get-tabs")["tabs"]))
    wait_for("part_b", lambda: any(tab["id"] == part_b and not tab["isLoading"] and tab["title"] == "Issue 73 second" for tab in call("get-tabs")["tabs"]))
    evaluate(part_a, "localStorage.setItem('who', 'partA'); document.cookie = 'iso=A'")
    evaluate(part_b, "localStorage.setItem('who', 'partB'); document.cookie = 'iso=B'")
    assert evaluate(part_a, "localStorage.getItem('who')") == "partA"
    assert evaluate(part_b, "localStorage.getItem('who')") == "partB"
    assert "iso=A" in evaluate(part_a, "document.cookie") and "iso=B" not in evaluate(part_a, "document.cookie")
    assert call("delete-partition", id="chrome-iso-a")["existed"] is True
    assert call("delete-partition", id="chrome-iso-b")["existed"] is True
    close(bg_chrome_1)
    close(bg_chrome_2)
    close(wk_home)
    print("Mixed WebKit + background Chromium tabs, MCP snapshot, diagnostics, and Chromium partitions passed.")

    # 2. Full Chromium mode multi-tab lifecycle and rapid tab churn.
    call("set-renderer", engine="chromium")
    initial = call("get-tabs")
    initial_count = initial["count"]
    first = open_page("first")
    evaluate(first, "window.tabMarker = 'first'; scrollTo(0, 180); document.cookie = 'kelpie_issue73=shared'")
    second = open_page("second")
    evaluate(second, "window.tabMarker = 'second'; scrollTo(0, 360)")
    assert "kelpie_issue73=shared" in evaluate(second, "document.cookie")
    assert call("get-tabs")["activeTab"] == initial["activeTab"]
    assert {first, second} <= {tab["id"] for tab in mcp_tabs()}

    for _ in range(10):
        select(first)
        select(second)
    assert call("get-tabs")["activeTab"] == second
    assert evaluate(second, "window.tabMarker + ':' + scrollY") == "second:360"
    select(first)
    assert evaluate(first, "window.tabMarker + ':' + scrollY") == "first:180"
    close(second)
    expect_error("TAB_NOT_FOUND", "switch-tab", tabId=second)
    assert evaluate(first, "window.tabMarker") == "first"

    # Each iteration closes a tab whose first load may still be in progress.
    for _ in range(17):
        temporary = call("new-tab", url=f"http://127.0.0.1:{page_port}/second")["tabId"]
        select(first)
        close(temporary)
    assert call("get-tabs")["count"] == initial_count + 1
    assert evaluate(first, "window.tabMarker") == "first"
    print("Chromium retained DOM and scroll state, shared its default cookies, and passed 51 rapid tab operations.")

    call("set-renderer", engine="webkit")
    webkit_first = open_page("first")
    webkit_second = open_page("second")
    select(webkit_first)
    assert call("get-tabs")["activeTab"] == webkit_first
    close(webkit_second)
    partition = call("new-tab", partition="issue73-fixture", persistent=False)["tabId"]
    call("set-renderer", tabId=partition, engine="chromium")
    assert any(tab["id"] == partition and tab["engine"] == "chromium" for tab in call("get-tabs")["tabs"])
    assert any(tab["id"] == webkit_first and tab["engine"] == "webkit" for tab in call("get-tabs")["tabs"])
    call("delete-partition", id="issue73-fixture")
    close(webkit_first)
    call("set-renderer", engine="chromium")
    select(first)
    assert evaluate(first, "window.tabMarker + ':' + scrollY") == "first:180"
    close(first)
    print("WebKit tabs, per-tab engine switching, and the renderer round trip passed.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control_port", type=int, help="Loopback port of the isolated embedding fixture")
    args = parser.parse_args()
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), FixturePage) as page_server:
        threading.Thread(target=page_server.serve_forever, daemon=True).start()
        try:
            verify(args.control_port, page_server.server_port)
        finally:
            page_server.shutdown()


if __name__ == "__main__":
    main()

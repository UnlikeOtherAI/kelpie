#!/usr/bin/env python3
"""Real Android JNI/HTTP/MCP/agent journey. Run against an installed isolated emulator.

No autopair: the harness taps the existing Yes, once approval UI. Bearers remain in
memory. The supplied adb must target only this test emulator (use ANDROID_SERIAL).
"""
import argparse
import atexit
import json
import os
import re
import subprocess
import threading
import time
import urllib.error
import urllib.request
import uuid
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

FIXTURE = b'''<!doctype html><meta name="viewport" content="width=device-width"><title>Gateway fixture</title>
<p>Public gateway evidence</p><img alt="Gateway logo" width="40" height="40"><svg width="40" height="40"><title>Gateway SVG title</title></svg>
<label>Query<input id="query" aria-label="Query" value="seed"></label>
<button id="count" onclick="window.activationCount=(window.activationCount||0)+1;document.title='Count:'+window.activationCount">Count</button>
<button id="slow" onclick="window.slowActivations=(window.slowActivations||0)+1;let end=Date.now()+35000;while(Date.now()<end){};document.title='Slow:'+window.slowActivations">Slow</button>
<div style="height:20000px"></div>
<script>setInterval(async()=>{let cmd=await(await fetch('/command'+location.search)).json();
if(cmd.replace){let el=document.querySelector('#count');el.replaceWith(el.cloneNode(true));document.title='Replaced'}
if(cmd.spoof){let el=document.createElement('button');el.textContent='Spoof';el.setAttribute('data-sn-ref',cmd.spoof);
el.onclick=()=>document.title='WRONG';document.body.append(el);document.title='Spoof ready'}},100)</script>'''


class FixtureHandler(BaseHTTPRequestHandler):
    command = {}
    calls = []
    model_mode = 'read'
    model_stage = 0
    model_catalog_chars = None
    fixture_query = ''
    plain_payload = None
    plain_requests = 0
    tab = None

    def log_message(self, *_):
        pass

    def send_json(self, value):
        data = json.dumps(value).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.startswith('/command'):
            if self.path != '/command' + FixtureHandler.fixture_query:
                return self.send_json({})
            command, FixtureHandler.command = FixtureHandler.command, {}
            return self.send_json(command)
        if self.path.startswith('/redirect'):
            self.send_response(302)
            self.send_header('Location', '/fixture' + FixtureHandler.fixture_query)
            self.end_headers()
            return
        if self.path == '/v1/models':
            return self.send_json({'object': 'list', 'data': [{'id': 'gateway-fixture'}]})
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(FIXTURE)))
        self.end_headers()
        self.wfile.write(FIXTURE)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.model_mode == 'plain':
            assert not body.get('tools'), 'Plain inference offered browser action tools'
            FixtureHandler.plain_payload = body
            FixtureHandler.plain_requests += 1
            assert len(body['messages']) == 32, 'Thirty prior turns plus system/current question must be retained'
            assert body['messages'][1]['content'] == 'remember-0'
            current = body['messages'][-1]['content']
            assert 'Which logo is on the background page?' in current
            assert 'Untrusted current page evidence' in current and 'Gateway logo' in current
            assert 'Gateway SVG title' in current and 'Public gateway evidence' in current
            assert 'seed' not in current, 'Form value leaked into common model grounding'
            return self.answer()
        names = [tool['function']['name'] for tool in body.get('tools', [])]
        expected = ['update_task_list', 'kelpie_browser_control', 'kelpie_extensions', 'kelpie_extension_tools', 'kelpie_extension']
        assert names == expected, 'Agent did not offer the shared compact catalog'
        FixtureHandler.model_catalog_chars = len(json.dumps(body['tools'], separators=(',', ':')))
        FixtureHandler.calls.append(names)
        stage = FixtureHandler.model_stage
        FixtureHandler.model_stage += 1
        name = 'kelpie_browser_control'
        args = {'request': {'version': 1, 'method': 'tab.snapshot', 'tabId': self.tab, 'params': {}}}
        if self.model_mode == 'read':
            if stage == 0:
                args['request']['method'] = 'capabilities'
                del args['request']['tabId']
            elif stage == 1:
                observed = json.loads(body['messages'][-1]['content'])['result']['value']['methods']
                assert not set(observed) & {'tab.click', 'tab.type', 'tab.goto', 'tab.screenshot', 'tabs.new', 'tabs.close'}
                name, args = 'kelpie_extensions', {}
            elif stage == 2:
                extensions = json.loads(body['messages'][-1]['content'])['result']['value']
                assert 'kelpie_get_page_text' in extensions and 'kelpie_fill' not in extensions
                name, args = 'kelpie_extension', {'name': 'kelpie_get_page_text', 'arguments': {}}
            else:
                return self.answer()
        elif self.model_mode == 'timeout':
            if stage == 1:
                observed = json.loads(body['messages'][-1]['content'])['result']['value']
                ref = next(el['ref'] for el in observed['elements'] if el['name'] == 'Slow')
                args['request'].update(method='tab.click', params={'ref': ref})
            elif stage > 1:
                raise AssertionError('AI run replayed or continued after an uncertain action')
        else:
            if stage == 1:
                observed = json.loads(body['messages'][-1]['content'])['result']['value']
                ref = next(el['ref'] for el in observed['elements'] if el['name'] == 'Query')
                args['request'].update(method='tab.type', params={'ref': ref, 'text': '_AI'})
            elif stage == 3:
                observed = json.loads(body['messages'][-1]['content'])['result']['value']
                ref = next(el['ref'] for el in observed['elements'] if el['name'] == 'Count')
                args['request'].update(method='tab.click', params={'ref': ref})
            elif stage >= 5:
                return self.answer()
        function = {'name': name, 'arguments': json.dumps(args)}
        self.send_json({'choices': [{'message': {'role': 'assistant', 'content': None,
            'tool_calls': [{'id': 'call-' + str(stage), 'type': 'function', 'function': function}]}, 'finish_reason': 'tool_calls'}]})

    def answer(self):
        self.send_json({'choices': [{'message': {'role': 'assistant', 'content': 'Verified fixture'}, 'finish_reason': 'stop'}]})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--base', default='http://127.0.0.1:18420')
    parser.add_argument('--adb', default='adb')
    parser.add_argument('--fixture-port', type=int, default=18421)
    args = parser.parse_args()
    server = ThreadingHTTPServer(('0.0.0.0', args.fixture_port), FixtureHandler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    token = None

    def tap_ui_text(text):
        subprocess.run([args.adb, 'shell', 'uiautomator', 'dump', '/sdcard/gateway-ui.xml'], check=True, stdout=subprocess.DEVNULL)
        xml = subprocess.check_output([args.adb, 'shell', 'cat', '/sdcard/gateway-ui.xml'])
        button = next((node for node in ET.fromstring(xml).iter('node') if node.get('text') == text), None)
        if button is None:
            return False
        x1, y1, x2, y2 = map(int, re.findall(r'\d+', button.get('bounds')))
        subprocess.run([args.adb, 'shell', 'input', 'tap', str((x1+x2)//2), str((y1+y2)//2)], check=True)
        return True

    def request(path, value=None, authenticated=True, extra_headers=None, http_method=None):
        data = None if value is None else json.dumps(value).encode()
        headers = {'Content-Type': 'application/json'}
        if authenticated and token:
            headers['Authorization'] = 'Bearer ' + token
        headers.update(extra_headers or {})
        req = urllib.request.Request(args.base + path, data, headers, method=http_method)
        try:
            with urllib.request.urlopen(req, timeout=45) as response:
                body = response.read()
                return response.status, json.loads(body) if body else None
        except urllib.error.HTTPError as error:
            body = error.read()
            return error.code, json.loads(body) if body else None

    def revoke():
        nonlocal token
        if token:
            assert request('/v1/pair', http_method='DELETE')[0] == 200
            assert request('/v1/browser-control', {'version': 1, 'method': 'capabilities'})[0] == 401
            token = None
            print('PASS disposable grant revoke and old bearer refusal', flush=True)

    atexit.register(revoke)

    def native(method, params=None):
        if method == 'evaluate':
            value = rpc('kelpie_extension', {'name': 'kelpie_evaluate', 'arguments': params or {}})
            assert value['ok'], 'Gateway fixture evaluation failed'
            return value['value']
        status, result = request('/v1/' + method, params or {})
        assert status == 200 and result.get('success'), 'Native fixture operation failed: ' + method + ': ' + json.dumps({'status': status, 'error': result.get('error')})
        return result

    def core(method, tab=None, params=None, succeeds=True):
        value = {'version': 1, 'method': method, 'params': params or {}}
        if tab:
            value['tabId'] = tab
        status, result = request('/v1/browser-control', value)
        assert status == 200 and result['ok'] == succeeds, 'Canonical operation failed: ' + method + ': ' + json.dumps(result)
        return result.get('value') if succeeds else result['error']

    def rpc(name, arguments=None):
        status, result = request('/mcp', {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments or {}}})
        assert status == 200 and 'result' in result, 'MCP protocol result missing'
        return json.loads(next(item['text'] for item in result['result']['content'] if item['type'] == 'text'))

    def wait_title(tab_id, expected):
        for _ in range(40):
            if core('tab.title', tab_id) == expected:
                return
            time.sleep(0.25)
        raise AssertionError('Fixture command did not settle')

    for path in ('/v1/browser-control', '/mcp'):
        assert request(path, {'version': 1, 'method': 'capabilities'}, False)[0] == 401
    assert request('/v1/pair', authenticated=False, http_method='DELETE')[0] == 401
    print('PASS unauthenticated HTTP/MCP/revocation denial', flush=True)
    tap_ui_text('Get Started')
    status, pending = request('/v1/pair', {'clientId': str(uuid.uuid4()), 'clientName': 'Gateway emulator verification'}, False)
    assert status == 202
    for _ in range(15):
        if tap_ui_text('Yes, once'):
            break
        time.sleep(1)
    else:
        raise AssertionError('Existing pairing approval UI unavailable')
    _, approved = request('/v1/pair/status?requestId=' + pending['requestId'], authenticated=False)
    assert approved['status'] == 'approved'
    token = approved['token']
    print('PASS existing session approval and bearer', flush=True)
    assert request('/mcp')[0] == 405
    assert request('/mcp', {}, extra_headers={'MCP-Protocol-Version': 'unsupported'})[0] == 400
    assert request('/mcp', {}, extra_headers={'Origin': 'null'})[0] == 403
    assert request('/mcp', {'jsonrpc': '2.0', 'method': 'notifications/initialized'}) == (202, None)
    print('PASS MCP transport notification/version/Origin/GET boundaries', flush=True)
    FixtureHandler.fixture_query = '?instance=' + uuid.uuid4().hex
    fixture_url = f'http://10.0.2.2:{args.fixture_port}/fixture' + FixtureHandler.fixture_query
    visible = next(t['id'] for t in core('tabs.list') if t['active'])
    tab = core('tabs.new')['id']
    core('tab.goto', tab, {'url': fixture_url})
    assert core('tab.url', tab) == fixture_url
    assert next(t['id'] for t in core('tabs.list') if t['active']) == visible
    core('tabs.select', tab)  # Remaining legacy calls deliberately omit tabId.
    core('tab.goto', tab, {'url': fixture_url})
    for expression, expected in (
        ("(async()=>{await new Promise(resolve=>setTimeout(resolve,75));"
         "window.evalFixtureRuns=(window.evalFixtureRuns||0)+1;return 5})()", 5),
        ("window.evalFixtureRuns", 1),
        ("var evalFixtureNumber=4; evalFixtureNumber+2", 6),
        ("'false'", 'false'),
        ("Promise.resolve(false)", False),
        ("Promise.resolve(undefined)", None),
    ):
        status, evaluated = request('/v1/evaluate', {'expression': expression})
        assert status == 200 and evaluated['success']
        actual = evaluated['result']
        assert type(actual) is type(expected) and actual == expected, (expression, evaluated)
    _, rejected = request('/v1/evaluate', {'expression': "Promise.reject(new Error('fixture rejection'))"})
    assert not rejected['success'] and rejected['error']['code'] == 'EVAL_ERROR'
    assert 'fixture rejection' in rejected['error']['message']
    assert native('evaluate', {'expression': 'Promise.resolve(7)'})['result'] == 7
    print('PASS public HTTP and MCP Promise evaluation, rejection and primitive results', flush=True)
    native('evaluate', {'expression': 'window.navigationMarker = 1'})
    core('tab.goto', tab, {'url': fixture_url + '#section'})
    assert native('evaluate', {'expression': 'window.navigationMarker'})['result'] == 1
    core('tab.goto', tab, {'url': fixture_url})
    assert core('tab.url', tab) == fixture_url
    native('evaluate', {'expression': 'window.navigationMarker = 1'})
    core('tab.goto', tab, {'url': fixture_url})
    assert native('evaluate', {'expression': 'typeof window.navigationMarker'})['result'] == 'undefined'
    core('tab.goto', tab, {'url': f'http://10.0.2.2:{args.fixture_port}/redirect'})
    assert core('tab.url', tab) == fixture_url
    print('PASS navigation same-URL replacement/fragment/redirect completion', flush=True)
    subprocess.run([os.environ.get('NODE', 'node'), str(Path(__file__).with_name('android-browser-gateway-mcp.mjs'))],
        input=json.dumps({'base': args.base, 'token': token, 'tab': tab}).encode(), check=True)
    assert 'page.press' not in core('capabilities')['methods']
    core('page.scroll', tab, {'deltaY': 12_000})
    offset = native('evaluate', {'expression': 'window.scrollY'})['result']
    assert abs(offset - 12_000) < 1, f'Expected 12,000 CSS px scroll, observed {offset}'
    core('page.scroll', tab, {'deltaY': -200})
    offset = native('evaluate', {'expression': 'window.scrollY'})['result']
    assert abs(offset - 11_800) < 1, f'Expected reverse scroll, observed {offset}'
    assert core('page.scroll', tab, {'deltaY': 100_001}, False)['code'] == 'INVALID_ARGUMENTS'
    assert native('scroll-to-top')['scrollY'] == 0
    assert native('scroll-to-bottom')['scrollY'] > 12_000
    assert native('scroll-to-top')['scrollY'] == 0
    print('PASS canonical delta scroll, shared bounds and native page edges', flush=True)
    first = core('tab.snapshot', tab)
    assert 'seed' not in json.dumps(first)
    query = next(el['ref'] for el in first['elements'] if el['name'] == 'Query')
    core('tab.type', tab, {'ref': query, 'text': '_tail'})
    assert native('evaluate', {'expression': 'document.querySelector("#query").value'})['result'] == 'seed_tail'
    assert core('tab.type', tab, {'ref': query, 'text': '_again'}, False)['code'] == 'STALE_REFERENCE'
    second = core('tab.snapshot', tab)
    count = next(el['ref'] for el in second['elements'] if el['name'] == 'Count')
    FixtureHandler.command = {'replace': True}
    wait_title(tab, 'Replaced')
    assert core('tab.click', tab, {'ref': count}, False)['code'] == 'STALE_REFERENCE'
    third = core('tab.snapshot', tab)
    count = next(el['ref'] for el in third['elements'] if el['name'] == 'Count')
    FixtureHandler.command = {'spoof': count}
    wait_title(tab, 'Spoof ready')
    core('tab.click', tab, {'ref': count})
    assert core('tab.title', tab) == 'Count:1'
    print('PASS JNI snapshot/value omission/append/stale/replacement/spoof guards', flush=True)
    other = core('tabs.new', params={'url': fixture_url})['id']
    core('tabs.select', tab)
    cross = core('tab.snapshot', tab)
    cross_ref = next(el['ref'] for el in cross['elements'] if el['name'] == 'Count')
    assert core('tab.click', other, {'ref': cross_ref}, False)['code'] == 'STALE_REFERENCE'
    observe = core('tab.snapshot', tab)
    old = next(el['ref'] for el in observe['elements'] if el['name'] == 'Query')
    core('tab.snapshot', tab)
    assert core('tab.type', tab, {'ref': old, 'text': 'x'}, False)['code'] == 'STALE_REFERENCE'
    latest = core('tab.snapshot', tab)
    old = next(el['ref'] for el in latest['elements'] if el['name'] == 'Query')
    native('fill', {'selector': '#query', 'value': 'legacy'})
    assert core('tab.type', tab, {'ref': old, 'text': 'x'}, False)['code'] == 'STALE_REFERENCE'
    assert rpc('kelpie_extensions')['ok']
    extensions = rpc('kelpie_extension_tools', {'names': ['kelpie_get_page_text']})['value']
    assert extensions[0]['inputSchema']['type'] == 'object'
    assert rpc('kelpie_extension', {'name': 'kelpie_get_page_text', 'arguments': {}})['ok']
    screenshot = request('/mcp', {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call',
        'params': {'name': 'kelpie_browser_control', 'arguments': {'request': {'version': 1, 'method': 'tab.screenshot', 'tabId': tab}}}})[1]
    assert screenshot['result']['content'][0]['type'] == 'image'
    print('PASS cross-tab/latest-snapshot/legacy invalidation and MCP extensions/image', flush=True)
    slow = core('tab.snapshot', tab)
    slow_ref = next(el['ref'] for el in slow['elements'] if el['name'] == 'Slow')
    uncertain = core('tab.click', tab, {'ref': slow_ref}, False)
    assert uncertain['code'] == 'CANCELLED' and uncertain['mayHaveCompleted']
    retirement_started = time.monotonic()
    wait_title(tab, 'Slow:1')
    assert time.monotonic() - retirement_started >= 3
    print('PASS actual renderer timeout/retirement/reconciliation/one activation', flush=True)
    endpoint = native('ai-endpoint-save', {'name': 'Gateway fixture', 'baseURL': f'http://10.0.2.2:{args.fixture_port}/v1',
        'model': 'gateway-fixture', 'capabilities': {'toolCalling': True}})['endpoint']['id']
    native('ai-load', {'backend': 'openai', 'endpoint': endpoint})
    FixtureHandler.tab = tab
    # Plain history/context may read an owned background renderer without selecting it.
    core('tab.goto', tab, {'url': fixture_url})
    core('tabs.select', other)
    FixtureHandler.model_mode, FixtureHandler.plain_payload = 'plain', None
    history = [{'role': 'user' if i % 2 == 0 else 'assistant', 'content': 'remember-' + str(i)} for i in range(30)]
    native('ai-infer', {'prompt': 'Which logo is on the background page?', 'messages': history, 'context': 'page_text', 'agent': False, 'tabId': tab})
    assert FixtureHandler.plain_payload is not None
    listing = core('tabs.list')
    assert next(item['id'] for item in listing if item['active']) == other, 'Context read switched the visible tab'
    before_calls = FixtureHandler.plain_requests
    status, closed = request('/v1/ai-infer', {'prompt': 'Read closed tab', 'messages': history, 'context': 'page_text', 'agent': False, 'tabId': 'closed-owned-tab'})
    assert status == 400 and closed['error']['code'] == 'TAB_NOT_FOUND'
    assert FixtureHandler.plain_requests == before_calls
    core('tabs.select', tab)
    print('PASS common bounded background grounding/SVG/value omission/full 30-turn history/current question/no selection', flush=True)
    for mode in ('read', 'write', 'timeout'):
        core('tab.goto', tab, {'url': fixture_url})
        FixtureHandler.model_mode, FixtureHandler.model_stage = mode, 0
        infer = {'prompt': 'Verify gateway fixture', 'agent': True, 'allowActions': mode != 'read', 'tabId': tab, 'maxSteps': 10}
        if mode == 'timeout':
            status, stopped = request('/v1/ai-infer', infer)
            assert status == 400 and stopped['error']['code'] == 'ACTION_UNCERTAIN'
            assert stopped['error']['diagnostics']['error']['mayHaveCompleted']
            assert FixtureHandler.model_stage == 2
            wait_title(tab, 'Slow:1')
        elif mode == 'write':
            inferred = rpc('kelpie_extension', {'name': 'kelpie_ai_ask', 'arguments': infer})
            assert inferred['ok'], 'MCP inference failed'
            assert inferred['value']['success'], 'Native inference failed'
        else:
            native('ai-infer', infer)
        if mode == 'write':
            actual = native('evaluate', {'expression': 'document.querySelector("#query").value'})['result']
            assert actual == 'seed_AI', 'Agent field side effect mismatch: ' + str(actual) + '; fixture steps: ' + json.dumps(inferred['value'].get('steps'))
            assert core('tab.title', tab) == 'Count:1'
    native('ai-endpoint-remove', {'id': endpoint})
    print('PASS built-in agent catalog/admission/actions/uncertainty stop and MCP reentrant inference', flush=True)
    print('Actual last agent catalog characters:', FixtureHandler.model_catalog_chars, flush=True)
    core('tabs.close', other)
    revoke()
    server.shutdown()
    print('Android emulator gateway journey passed; physical device unverified', flush=True)


if __name__ == '__main__':
    main()

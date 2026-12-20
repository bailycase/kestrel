"""Exercise the host's JSONL bootstrap without account access."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

binary = Path(sys.argv[1]).resolve()
env = dict(PATH=os.environ['PATH'], GOOGLE_CLOUD_PROJECT='test-project', KESTREL_ANTHROPIC_HELPER='/nonexistent')


def launch(*args, records=()):
    return subprocess.run([binary, *args], input=''.join(json.dumps(row)+'\n' for row in records),
                          capture_output=True, text=True, timeout=10, env=env)


def discover(**settings):
    response = subprocess.run([binary.with_name('kestrel'), 'providers', '--json'],
                              env={**env, **settings}, capture_output=True, text=True, timeout=20, check=True)
    assert 'dummy-key' not in response.stdout + response.stderr
    return {row['id']: row for row in json.loads(response.stdout)['providers']}


by_key = discover(ANTHROPIC_API_KEY='dummy-key', KIMI_API_KEY='dummy-key')
assert by_key['anthropic']['auth'] == 'api-key' and by_key['anthropic']['state'] == 'configured'
assert by_key['kimi']['state'] == 'configured' and by_key['deepseek']['state'] == 'not_configured'
assert discover(HARNESS_API_KEY='dummy-key')['compatible']['state'] == 'not_configured'
custom = discover(HARNESS_API_KEY='dummy-key', HARNESS_BASE_URL='http://localhost:1234/v1')
assert custom['compatible']['state'] == 'configured'
assert custom['anthropic']['auth'] == 'api-key'
assert custom['kimi']['keyVariable'] == 'HARNESS_API_KEY'


catalog_requests = []


class Catalog(BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_GET(self):
        catalog_requests.append((self.path, self.headers.get('Authorization')))
        self.send_response({'/v1/models': 200, '/bad/models': 401}.get(self.path, 302))
        self.send_header('Location', '/v1/models')
        self.end_headers()
        self.wfile.write(json.dumps({'data': [{'id': name} for name in ['org/model', 'org/model', 'x\ny', '']]}).encode())


with ThreadingHTTPServer(('127.0.0.1', 0), Catalog) as catalog:
    threading.Thread(target=catalog.serve_forever, daemon=True).start()
    for path in ['v1', 'bad', 'redirect']:
        root = f'http://127.0.0.1:{catalog.server_port}/{path}'
        result = subprocess.run([binary.with_name('kestrel'), 'models', 'partner', '--json'],
                                env={**env, 'HARNESS_BASE_URL': root, 'HARNESS_API_KEY': 'dummy-key'},
                                capture_output=True, text=True, timeout=20)
        assert 'dummy-key' not in result.stdout + result.stderr
        if path == 'v1':
            assert result.returncode == 0 and json.loads(result.stdout)['models'] == [{'id': 'org/model'}]
        else:
            assert result.returncode and not result.stdout
    catalog.shutdown()
    assert catalog_requests == [(f'/{p}/models', 'Bearer dummy-key') for p in ['v1', 'bad', 'redirect']]


for provider in ['openai', 'openai-api', 'anthropic', 'gemini', 'kimi', 'deepseek', 'local']:
    args = ['--provider', provider, '--model', 'example']
    if provider == 'local':
        args += ['--base-url', 'http://localhost:3456/v1']
    cmd = [{'type': 'get_capabilities'}, {'type': 'get_state'},
           {'type': 'set_model', 'provider': 'other', 'modelId': 'wrong'},
           {'type': 'get_state'}, {'type': 'get_messages'}]
    result = launch(*args, records=cmd)
    assert result.returncode == 0, result.stderr
    caps, state, change, after, history = map(json.loads, result.stdout.splitlines())
    assert caps['data']['provider'] == provider and caps['data']['hostTools']
    assert state['data']['model']['provider'] == provider
    assert not change['success'] and after['data']['model']['id'] == 'example'
    assert history['data']['messages'] == []
    assert isinstance(state['data']['model']['reasoning'], bool)
    if provider != 'openai':
        catalog = launch(*args, records=[{'type': 'get_available_models'}])
        models = json.loads(catalog.stdout)['data']['models']
        assert models and all(isinstance(m['reasoning'], bool) and m['provider'] == provider for m in models)

bootstrap = ['--no-session', '--no-tools', '--no-skills']
register = {'type': 'register_tools', 'tools': [{'name':'host', 'description':'host', 'parameters':{'type':'object'}}]}
commands = [{'type':'get_capabilities'}, register, {'type':'get_state'}]
caps, registered, state = map(json.loads, launch(*bootstrap, '--provider', 'gemini', '--model', 'google/model', records=commands).stdout.splitlines())
assert not caps['data']['hostTools'] and not caps['data']['tools'] and not registered['success']
assert state['data']['model']['id'] == 'google/model' and state['data']['model']['provider'] == 'gemini'
caps, registered, state = map(json.loads, launch('--no-builtin-tools', '--provider=openai', '--model=gpt-6-luna', records=commands).stdout.splitlines())
assert caps['data']['hostTools'] and not caps['data']['tools'] and registered['success']
assert state['data']['model']['thinkingLevelMap']['max'] == 'max'

# Speed: ChatGPT and OpenAI's own API take it at launch and live; nothing else does.
speeds = [{'type': 'get_state'}, {'type': 'set_service_tier', 'tier': 'fast'}, {'type': 'get_state'},
          {'type': 'set_service_tier', 'tier': 'warp'}]
for provider in ['openai', 'openai-api']:
    state, changed, after, refused = map(json.loads, launch('--provider', provider, '--model', 'example', '--speed', 'standard',
                                                            records=speeds).stdout.splitlines())
    assert state['data']['serviceTier'] == 'standard' and state['data']['model']['serviceTiers'] == ['standard', 'fast']
    assert changed['success'] and after['data']['serviceTier'] == 'fast' and not refused['success']
state, changed = map(json.loads, launch('--provider', 'deepseek', '--model', 'example', records=speeds[:2]).stdout.splitlines())
assert 'serviceTier' not in state['data'] and 'serviceTiers' not in state['data']['model'] and not changed['success']
for args in [['--provider=deepseek', '--speed=fast'], ['--provider=openai-api', '--speed=fast', '--base-url=https://invalid.test'],
             ['--provider=openai', '--speed=warp']]:
    assert launch(*args, '--model=example').returncode != 0, args

for args in [['--provider=openai', '--api-key=bad'], ['--provider=gemini', '--api-key=bad'],
             ['--provider=anthropic', '--base-url=https://invalid.test'],
             ['--provider=local', '--base-url=http://invalid.test'], ['--provider=local']]:
    assert launch(*args, '--model=example').returncode != 0
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        seen.append((self.path, self.headers.get('Authorization'), body))
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        self.wfile.write(b'data: {"choices":[{"delta":{"content":"verified"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n')


seen = []
with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Handler) as http:
    threading.Thread(target=http.serve_forever, daemon=True).start()
    prompt = Path(tmp) / 'system.txt'
    prompt.write_text('Host fixture')
    args = ['--provider', 'local', '--model', 'example', '--system-prompt-file', str(prompt),
            '--base-url', f'http://127.0.0.1:{http.server_port}/v1']
    args += ['--session-dir', tmp, '--session-id', 'parent']
    env.update(HARNESS_API_KEY='fixture', OPENAI_API_KEY='wrong')
    with subprocess.Popen([binary, *args], env=env, cwd=tmp, text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as rpc:
        try:
            rpc.stdin.write('{"type":"prompt","message":"hi"}\n')
            rpc.stdin.flush()
            for line in rpc.stdout:
                if json.loads(line)['type'] == 'agent_settled':
                    break
            else:
                raise AssertionError('no final event')
        finally:
            rpc.stdin.close()
            rpc.wait(timeout=5)
            http.shutdown()
    parent = Path(tmp) / 'parent.harness-session'
    before = parent.read_bytes()
    def saved(name, records):
        result = subprocess.run([binary, *args[:-1], name], cwd=tmp, env=env, text=True,
                                input=''.join(json.dumps(r)+'\n' for r in records),
                                capture_output=True, timeout=5, check=True)
        return list(map(json.loads, result.stdout.splitlines()))
    fork = {'type':'fork_session', 'sessionId':'branch'}
    ok, duplicate, invalid = saved('parent', [fork, fork, dict(fork, sessionId='bad', throughRecord=True)])
    assert ok['success'] and not duplicate['success'] and not invalid['success']
    assert parent.read_bytes() == before
    assert saved('branch', [{'type':'get_messages'}]) == saved('parent', [{'type':'get_messages'}])
    assert len(seen) == 1
    path, key, body = seen[0]
    assert path == '/v1/chat/completions' and key == 'Bearer fixture'
    assert body['messages'][0] == {'role': 'system', 'content': 'Host fixture'}
print('Verified seven provider bootstraps, invalid launches and custom endpoint')

"""Isolated macOS benchmark launches. Run with cwd=cwd and the returned env."""
import json
from pathlib import Path
import re
import shutil

BIN = Path('/tmp/kpcompare/bin')
MODEL = 'gpt-6-luna'


def launch(name, home, cwd, prompt, url, key):
    match = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{0,4})/v1', url)
    if not match or int(match[1]) > 65535:
        raise ValueError('expected loopback benchmark endpoint')
    home, cwd = Path(home).resolve(), Path(cwd).resolve()
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), PWD=str(cwd),
               PATH=f'{BIN}:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin',
               LC_ALL='en_US.UTF-8', TERM='dumb', NO_COLOR='1', CI='1',
               SHELL='/bin/bash', GIT_TERMINAL_PROMPT='0', GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL='/dev/null', DO_NOT_TRACK='1', OTEL_SDK_DISABLED='true')
    for var in ('CODEX_HOME', 'TMPDIR', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME',
                'XDG_STATE_HOME', 'XDG_CACHE_HOME', 'XDG_RUNTIME_DIR'):
        path = home / var.lower()
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        env[var] = str(path)
    # Also constrain subprocesses, even when a CLI ignores its offline flags.
    profile = ('(version 1)(allow default)(deny network-outbound (remote ip "*:*"))'
               f'(allow network-outbound (remote ip "localhost:{match[1]}"))'
               '(deny file-read* file-write* (subpath "/Users"))'
               '(deny file-write* (subpath "/"))'
               '(allow file-write* (subpath (param "HOME")) (subpath (param "WORK"))'
               ' (subpath "/dev"))')
    args = ['/usr/bin/sandbox-exec', '-D', f'HOME={home}', '-D', f'WORK={cwd}', '-p', profile]
    if name == 'Codex':
        env['BENCH_API_KEY'] = key
        args += [str(BIN / 'codex'), 'exec', '--json', '--ephemeral',
                 '--skip-git-repo-check', '--ignore-user-config', '--ignore-rules',
                 '--dangerously-bypass-approvals-and-sandbox', '-C', str(cwd), '-m', MODEL]
        for setting in ('model_provider="bench"', 'model_providers.bench.name="Benchmark"',
                        f'model_providers.bench.base_url="{url}"',
                        'model_providers.bench.wire_api="responses"',
                        'model_providers.bench.env_key="BENCH_API_KEY"',
                        'model_reasoning_effort="low"', 'analytics.enabled=false',
                        'feedback.enabled=false', 'check_for_update_on_startup=false',
                        'web_search="disabled"', 'features.multi_agent=false'):
            args += ['-c', setting]
        args += ['--', prompt]
    elif name == 'OpenCode':
        for flag in ('AUTOUPDATE', 'MODELS_FETCH', 'DEFAULT_PLUGINS', 'LSP_DOWNLOAD',
                     'CLAUDE_CODE', 'EXTERNAL_SKILLS', 'PROJECT_CONFIG'):
            env['OPENCODE_DISABLE_' + flag] = 'true'
        env['OPENAI_API_KEY'] = key
        env['OPENCODE_CONFIG_CONTENT'] = json.dumps({
            'enabled_providers': ['openai'], 'autoupdate': False, 'share': 'disabled',
            'snapshot': False, 'lsp': False, 'permission': 'allow', 'mcp': {},
            'provider': {'openai': {'options': {'baseURL': url}, 'models': {
                MODEL: {'name': MODEL, 'reasoning': True,
                        'options': {'reasoningEffort': 'low', 'store': False}}}}},
            'small_model': 'openai/' + MODEL,
        })
        args += [str(BIN / 'opencode'), 'run', '--format', 'json', '--dir', str(cwd),
                 '--model', 'openai/' + MODEL, '--title', 'Benchmark', '--', prompt]
    elif name == 'Goose':
        env.update(GOOSE_DISABLE_KEYRING='1', GOOSE_TELEMETRY_ENABLED='false',
                   GOOSE_TELEMETRY_OFF='1', GOOSE_DISABLE_SESSION_NAMING='true',
                   GOOSE_MODE='auto', OPENAI_API_KEY=key, OPENAI_BASE_URL=url,
                   OPENAI_HOST=url[:-3])
        goose = shutil.which('goose')
        if not goose:
            raise FileNotFoundError('goose is not installed on PATH')
        args += [str(Path(goose).absolute()), 'run', '--no-session', '--output-format', 'json',
                 '--no-profile', '--with-builtin', 'developer', '--quiet',
                 '--provider', 'openai', '--model', MODEL, '--text', prompt]
    else:
        raise ValueError(name)
    return args, env


def answer(name, stdout):
    if name == 'Goose':
        try:
            messages = json.loads(stdout).get('messages', [])
        except ValueError:
            return ''
        for message in reversed(messages):
            if message.get('role') == 'assistant':
                return '\n'.join(part['text'] for part in message['content']
                                 if part.get('type') == 'text').strip()
        return ''
    last = ''
    for line in stdout.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        if name == 'Codex' and event.get('type') == 'item.completed':
            item = event['item']
            if item['type'] == 'agent_message':
                last = item['text']
        elif name == 'OpenCode' and event.get('type') == 'text':
            last = event['part']['text']
    return last.strip()

#!/usr/bin/env python3
"""Offline bootstrap regression cases; Python 3.11+ (stdlib tomllib), no installers.

Extract only registration functions and execute them with child-only HOME/CODEX_HOME
and mock CLIs. No real agent config, network, auth or package manager is touched.
Run: python3 ops/network/test/bootstrap-hf.py
"""
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

if sys.version_info < (3, 11):
    raise SystemExit('bootstrap-hf.py needs Python 3.11+ (the mock codex parses TOML with tomllib)')

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/bootstrap-ai-clis.sh'
CASES = Path(__file__).resolve().with_name('hf-client-cases.json')
# Raised together with the list (hf-client-state.ps1 holds the same two), so that a list cut short, or a
# kind of case this runner would not know how to set up, fails instead of passing quietly.
EXPECTED_CASES = 360
FS_KINDS = {'dangling', 'dir', 'link_loop', 'name_too_long', 'relative_folder', 'under_a_file', 'under_a_missing_dir'}
URL = 'https://huggingface.co/mcp'
DENY = 'hf_jobs create_repo dynamic_space hf_sandbox hf_sandbox_exec hf_sandbox_fs'.split()
MOCK = r'''
import json, os, pathlib, sys, tomllib
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
root = pathlib.Path(os.environ['HOME'])
with open(root / 'calls.jsonl', 'a') as f:
    f.write(json.dumps([name, args, os.getcwd()]) + '\n')
if os.environ.get('FAIL_CLIENT') == name:
    print('error includes ' + os.environ['HF_TOKEN'], file=sys.stderr)
    sys.exit(1)
if name == 'codex':
    cfg = pathlib.Path(os.environ['CODEX_HOME']) / 'config.toml'
    try:
        data = tomllib.loads(cfg.read_text()) if cfg.exists() else {}
        servers = data.get('mcp_servers', {})
        # Emulate the real CLI's project merge: the bootstrap must avoid this cwd.
        if pathlib.Path.cwd() == root / 'project':
            servers = dict(servers, huggingface={'url': 'PROJECT-SHADOW'})
        if args[:2] == ['mcp', 'list']:
            print('[]'); sys.exit(0)
        s = servers['huggingface']
        print(json.dumps(dict(name='huggingface', enabled=s.get('enabled', True),
                              transport={'type': 'streamable_http', 'url': s.get('url')},
                              disabled_tools=s.get('disabled_tools'))))
        sys.exit(0)
    except (KeyError, ValueError):
        sys.exit(1)
if name == 'gemini':
    # The bootstrap must never run `gemini mcp add`/`remove`: Gemini 0.61 writes back the
    # env-expanded mcpServers map, saving other servers' ${VAR} values in the clear.
    sys.exit(97)
cfg = pathlib.Path(os.environ.get('CLAUDE_CONFIG_DIR', root)) / '.claude.json'
s = dict(type='http', url=args[-1])
data = json.loads(cfg.read_text()) if cfg.exists() else {}
data.setdefault('mcpServers', {})['huggingface'] = s
cfg.parent.mkdir(parents=True, exist_ok=True)
cfg.write_text(json.dumps(data))
'''

class BootstrapHf(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='bootstrap-hf-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        (self.root / 'project').mkdir()
        for name in ['codex', 'gemini', 'claude']:
            p = self.bin / name
            p.write_text('#!' + sys.executable + '\n' + MOCK)
            p.chmod(0o755)
        self.env = dict(os.environ, HOME=str(self.root), CODEX_HOME=str(self.root / '.codex'),
                        PATH=str(self.bin) + os.pathsep + os.environ['PATH'],
                        HF_TOKEN='test-secret-must-not-appear', TMPDIR=str(self.root),
                        LC_ALL='C')  # a locale this machine lacks would make bash warn on stderr
        self.env.pop('CLAUDE_CONFIG_DIR', None)
        self.env.pop('GEMINI_CLI_HOME', None)
        self.source = SCRIPT.read_text()
        self.functions = self.source[self.source.index('HF_MCP_URL='):self.source.index('\nhave curl ||')]

    def write(self, rel, content):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode())
        return p

    def assertUnchanged(self, p, content):
        # Byte for byte: read_text() would turn \r\n into \n and hide a rewritten line ending.
        self.assertEqual(p.read_bytes(), content.encode())

    def run_registration(self, only=None, extra='', **as_user):
        prelude = '''set -u
log() { printf '%s\\n' "$*"; }
warn() { printf '%s\\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
OS=Linux
FAILED=''
failed() { FAILED="$FAILED $1"; }
'''
        flags = '\n'.join(f'SKIP_{c.upper()}={int(only is not None and c != only)}' for c in ['claude', 'codex', 'gemini'])
        code = prelude + self.functions + '\n' + flags + '\nCLAUDE_HF_MCP=1\n' + extra + '\nregister_hf_mcp\n[ -z "$FAILED" ] || { echo "INSTALL INCOMPLETE:$FAILED"; exit 1; }\necho "INSTALL OK"\n'
        return subprocess.run(['bash', '-c', code], cwd=self.root / 'project', env=self.env,
                              text=True, capture_output=True, timeout=15, **as_user)

    def test_new_user_registration_and_all_three_repeat_without_rewrite(self):
        first = self.run_registration()
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        paths = [self.root / x for x in ['.codex/config.toml', '.gemini/settings.json', '.claude.json']]
        before = [p.read_bytes() for p in paths]
        second = self.run_registration()
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(before, [p.read_bytes() for p in paths])
        calls = [json.loads(x) for x in (self.root / 'calls.jsonl').read_text().splitlines()]
        self.assertEqual(sum(c[0] == 'claude' for c in calls), 1)
        self.assertEqual(sum(c[0] == 'gemini' for c in calls), 0)
        self.assertNotIn('test-secret-must-not-appear', json.dumps(calls) + first.stdout + second.stdout + ''.join(p.read_text() for p in paths))
        self.assertIn('${HF_TOKEN}', paths[1].read_text())
        self.assertEqual(json.loads(paths[1].read_text())['mcpServers']['huggingface']['type'], 'http')
        self.assertNotIn('PROJECT-SHADOW', paths[0].read_text())

    def test_legacy_gemini_httpurl_entry_is_compatible(self):
        p = self.write('.gemini/settings.json', json.dumps({'mcpServers': {'huggingface': {'httpUrl': URL, 'excludeTools': DENY}}}))
        original = p.read_bytes()
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(p.read_bytes(), original)
        self.assertIn('left as is', result.stdout)

    def test_codex_quoted_table_and_existing_options_preserved(self):
        p = self.write('.codex/config.toml', "model = 'custom'\n[mcp_servers.'huggingface']\nurl = '" + URL + "?login'\ndisabled_tools = " + json.dumps(DENY) + "\nstartup_timeout_sec = 20\n")
        original = p.read_bytes()
        result = self.run_registration('codex')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(p.read_bytes(), original)

    def test_codex_safe_append_preserves_others_and_permissions(self):
        p = self.write('.codex/config.toml', "model = 'custom'\n[mcp_servers.other]\ncommand = 'other-cli'\n")
        p.chmod(0o600)
        original = p.read_text()
        result = self.run_registration('codex')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(p.read_text().startswith(original))
        self.assertEqual(p.stat().st_mode & 0o777, 0o600)

    def test_codex_malformed_and_inline_table_refused_without_corruption(self):
        for content in ['not valid = [', 'mcp_servers = { other = { command = "keep-me" } }\n']:
            with self.subTest(content=content):
                p = self.write('.codex/config.toml', content)
                result = self.run_registration('codex')
                self.assertEqual(result.returncode, 1)
                self.assertIn('hf-mcp-codex', result.stdout)
                self.assertUnchanged(p, content)

    def test_incompatible_existing_configs_preserved(self):
        cases = [('codex', '.codex/config.toml', '[mcp_servers.huggingface]\nurl = "' + URL + '"\n'),
                 ('gemini', '.gemini/settings.json', json.dumps({'mcpServers': {'huggingface': {'httpUrl': URL}}})),
                 ('claude', '.claude.json', json.dumps({'mcpServers': {'huggingface': {'type': 'http', 'url': 'https://other.example/mcp'}}}))]
        for client, rel, content in cases:
            with self.subTest(client=client):
                p = self.write(rel, content)
                result = self.run_registration(client)
                self.assertEqual(result.returncode, 1)
                self.assertIn('hf-mcp-' + client, result.stdout)
                self.assertUnchanged(p, content)

    def test_commented_or_invalid_settings_preserved(self):
        for content in ['{/* retain this comment */ "theme": "light"}', '{ invalid']:
            p = self.write('.gemini/settings.json', content)
            result = self.run_registration('gemini')
            self.assertEqual(result.returncode, 1)
            self.assertIn('manual review', result.stdout)
            self.assertUnchanged(p, content)

    def test_registration_failure_fails_install_without_leaking_error_secrets(self):
        for client in ['codex', 'gemini', 'claude']:
            with self.subTest(client=client):
                self.env['FAIL_CLIENT'] = client
                if client == 'gemini':
                    self.write('.gemini', 'a file where the settings directory should be')
                result = self.run_registration(client)
                self.assertEqual(result.returncode, 1)
                self.assertIn('hf-mcp-' + client, result.stdout)
                self.assertNotIn('test-secret-must-not-appear', result.stdout + result.stderr)
                self.assertNotIn('Traceback', result.stdout + result.stderr)

    ENTRY = {'url': URL, 'type': 'http', 'headers': {'Authorization': 'Bearer ${HF_TOKEN}'}, 'excludeTools': DENY}

    def test_new_settings_file_is_created_private_with_the_exact_entry(self):
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        p = self.root / '.gemini/settings.json'
        self.assertEqual(p.read_text(), json.dumps({'mcpServers': {'huggingface': self.ENTRY}}, indent=2) + '\n')
        self.assertEqual(p.stat().st_mode & 0o777, 0o600)
        self.assertEqual(list(p.parent.iterdir()), [p])
        self.assertIn('created user settings', result.stdout)
        self.assertNotIn('test-secret-must-not-appear', p.read_text() + result.stdout + result.stderr)
        self.assertFalse((self.root / 'calls.jsonl').exists())  # `gemini mcp add` is never run

    def test_existing_settings_are_never_edited_and_the_entry_is_printed(self):
        # Codex's PR #18 blocker was `gemini mcp add` saving Bearer ${OTHER_TOKEN} as its value. An
        # existing file is now left byte-for-byte as it is; the entry is printed for a manual paste.
        self.env['OTHER_TOKEN'] = 'synthetic-other-secret'
        contents = ['{}',
                    '{"theme": {"huggingface": true}, "mcpServers": {"existing": {"command": "keep-me"}}}',
                    '{\n  "mcpServers": {\n    "other": {\n      "url": "https://x.example/mcp",\n'
                    '      "headers": {"Authorization": "Bearer ${OTHER_TOKEN}"}\n    }\n  }\n}\n',
                    '\ufeff{\r\n  "theme": "caf\u00e9"\r\n}\r\n']
        for content in contents:
            with self.subTest(content=content):
                shutil.rmtree(self.root / '.gemini', ignore_errors=True)
                p = self.write('.gemini/settings.json', content)
                p.chmod(0o640)
                before = p.read_bytes()
                result = self.run_registration('gemini')
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('already exists and was left unchanged', result.stdout)
                self.assertIn('INSTALL INCOMPLETE: hf-mcp-gemini', result.stdout)
                self.assertEqual(p.read_bytes(), before)
                self.assertEqual(p.stat().st_mode & 0o777, 0o640)
                self.assertEqual(list(p.parent.iterdir()), [p])
                self.assertNotIn('synthetic-other-secret', result.stdout + result.stderr)
                self.assertNotIn('test-secret-must-not-appear', result.stdout + result.stderr)
                self.assertFalse((self.root / 'calls.jsonl').exists())
                # The printed entry is exactly what to paste into mcpServers.
                out = result.stdout.splitlines()
                i = next(k for k, line in enumerate(out) if line.startswith('"huggingface": {'))
                j = next(k for k in range(i, len(out)) if out[k] == '}')
                pasted = json.loads('{"mcpServers": {' + '\n'.join(out[i:j + 1]) + '}}')
                self.assertEqual(pasted['mcpServers']['huggingface'], self.ENTRY)

    def test_unsupported_settings_untouched_even_when_the_check_is_bypassed(self):
        # Plain JSON only (Windows PowerShell 5.1's ConvertFrom-Json and Python's json.loads each accept
        # some of these; Gemini's parser does not). The check sends them to manual review, and even
        # past the check the file is never edited.
        contents = ['{"theme":\'light\'}', '{theme: "light"}', '{"a": {b: 1}}', '{"a": NaN}', '{"a": Infinity}',
                    '{"a": -Infinity}', '{"a": [1,]}', '{"a": 01}', '{"a": "\\x"}', '{"mcpServers": null}',
                    '{"mcpServers": {}, "mcpServers": {"x": {}}}', '{"a": {/* c */ "b": 1}}', '[1, 2]']
        for content in contents:
            for forced in ['', 'check_client_hf() { return 3; }']:
                with self.subTest(content=content, forced=forced):
                    p = self.write('.gemini/settings.json', content)
                    result = self.run_registration('gemini', forced)
                    self.assertEqual(result.returncode, 1)
                    self.assertTrue('manual review' in result.stdout or 'left unchanged' in result.stdout, result.stdout)
                    self.assertIn('INSTALL INCOMPLETE: hf-mcp-gemini', result.stdout)
                    self.assertUnchanged(p, content)
                    self.assertEqual(list((self.root / '.gemini').iterdir()), [p])

    def test_duplicate_keys_go_to_manual_review_for_both_clients(self):
        # json.loads keeps the last of repeated keys; Gemini or Claude may keep another. Every case's
        # last entry is compatible, so only the duplicate check can refuse it. chr(92) + 'u0066' is
        # the JSON escape for 'f': the same key spelled differently.
        hf_escaped = '"hugging' + chr(92) + 'u0066ace"'
        claude = {'type': 'http', 'url': URL + '?login'}
        for client, rel, good in [('gemini', '.gemini/settings.json', self.ENTRY), ('claude', '.claude.json', claude)]:
            g, bad = json.dumps(good), json.dumps({'type': 'http', 'url': 'https://other.example/mcp'})
            contents = ['{"mcpServers": {"x": {}}, "mcpServers": {"huggingface": ' + g + '}}',
                        '{"mcpServers": {"huggingface": ' + bad + ', "huggingface": ' + g + '}}',
                        '{"mcpServers": {"huggingface": ' + bad + ', ' + hf_escaped + ': ' + g + '}}',
                        '{"mcpServers": {"huggingface": {"url": "https://other.example/mcp", ' + g[1:] + '}}',
                        '{"mcpServers": {"huggingface": ' + g + '}, "theme": {"a": [{"b": 1, "b": 2}]}}',
                        # "\\/" is the JSON escape for "/": Windows PowerShell's ConvertFrom-Json reads "\\/Date(n)\\/" as a date.
                        '{"mcpServers": {"huggingface": ' + g + '}, "x": {"\\/Date(1)\\/": 1, "/Date(1)/": 2}}']
            for content in contents:
                with self.subTest(client=client, content=content):
                    p = self.write(rel, content)
                    (self.root / 'calls.jsonl').unlink(missing_ok=True)
                    result = self.run_registration(client)
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn('INSTALL INCOMPLETE: hf-mcp-' + client, result.stdout)
                    self.assertIn('manual review' if client == 'gemini' else 'could not be validated', result.stdout)
                    self.assertUnchanged(p, content)
                    self.assertFalse((self.root / 'calls.jsonl').exists())  # no `claude mcp add`
                    self.assertNotIn('test-secret-must-not-appear', result.stdout + result.stderr)
            # Control: the same key in sibling or nested objects is not a duplicate.
            p = self.write(rel, '{"mcpServers": {"other": {"url": "https://x.example/mcp", "type": "http", '
                           '"headers": {"type": "x"}}, "huggingface": ' + g + '}}')
            result = self.run_registration(client)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('left as is', result.stdout)

    def test_members_are_read_by_exact_name_and_shape(self):
        # Gemini and Claude read keys case-sensitively, so "excludetools" or "URL" is not the member the
        # check needs, and neither is an entry or url wrapped in [ ] or an object-valued excludeTools.
        # The .ps1 reads members the same way (ops/network/test/hf-client-state.ps1).
        e = self.ENTRY
        gemini = [{('excludetools' if k == 'excludeTools' else k): v for k, v in e.items()},
                  dict(e, excludeTools={t: 1 for t in DENY}), dict(e, excludeTools=DENY + [1]),
                  dict(e, excludeTools=[','.join(DENY)]), dict(e, url=[URL]), dict(e, httpUrl=None),
                  dict(e, httpUrl='https://other.example/mcp'), [e]]
        claude = [{'Type': 'http', 'url': URL}, {'type': 'http', 'URL': URL}, {'type': 'http', 'url': [URL]},
                  {'type': 'http', 'url': URL, 'httpUrl': 5}, [{'type': 'http', 'url': URL}]]
        for client, rel, entries in [('gemini', '.gemini/settings.json', gemini), ('claude', '.claude.json', claude)]:
            for entry in entries:
                content = json.dumps({'mcpServers': {'huggingface': entry}})
                with self.subTest(client=client, content=content):
                    p = self.write(rel, content)
                    (self.root / 'calls.jsonl').unlink(missing_ok=True)
                    result = self.run_registration(client)
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn('INSTALL INCOMPLETE: hf-mcp-' + client, result.stdout)
                    self.assertIn('manual review' if client == 'gemini' else 'could not be validated', result.stdout)
                    self.assertUnchanged(p, content)
                    # Nothing appears beside the file: for Claude it lies in the home folder itself.
                    self.assertEqual({x.name for x in p.parent.iterdir()} - {'bin', 'project', '.gemini', '.codex'}, {p.name})
                    self.assertFalse((self.root / 'calls.jsonl').exists())  # no `claude mcp add`
                    self.assertNotIn('test-secret-must-not-appear', result.stdout + result.stderr)
        # A differently cased mcpServers or huggingface is another key, as it is to the client: there is
        # no entry. An existing Gemini file is left as it is and the entry printed; for Claude the
        # client's own `claude mcp add` adds the entry beside it.
        for content in [json.dumps({'MCPServers': {'huggingface': e}}), json.dumps({'mcpServers': {'HuggingFace': e}})]:
            with self.subTest(client='gemini', content=content):
                p = self.write('.gemini/settings.json', content)
                (self.root / 'calls.jsonl').unlink(missing_ok=True)
                result = self.run_registration('gemini')
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('already exists and was left unchanged', result.stdout)
                self.assertNotIn('manual review', result.stdout)
                self.assertUnchanged(p, content)
                self.assertEqual(list(p.parent.iterdir()), [p])
                self.assertFalse((self.root / 'calls.jsonl').exists())
                self.assertNotIn('test-secret-must-not-appear', result.stdout + result.stderr)
        content = json.dumps({'MCPServers': {'huggingface': {'type': 'http', 'url': 'https://other.example/mcp'}}})
        p = self.write('.claude.json', content)
        result = self.run_registration('claude')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('claude: added the user huggingface MCP server', result.stdout)
        saved = json.loads(p.read_text())
        self.assertEqual(saved['mcpServers']['huggingface'], {'type': 'http', 'url': URL + '?login'})
        self.assertEqual(saved['MCPServers'], json.loads(content)['MCPServers'])

    def test_shared_validator_cases(self):
        # One list of settings files and the state each must get. check_client_hf (and check_hf_json for
        # the codex cases) runs it here, Get-HfClientState and Test-HfCodexEntry run it in
        # ops/network/test/hf-client-state.ps1, so the bash and PowerShell validators cannot drift apart
        # unnoticed. The list is ASCII only, since Windows PowerShell 5.1 would read anything else in the
        # ANSI code page: other characters are \u escapes, other bytes are base64.
        raw = CASES.read_bytes()
        self.assertTrue(raw.isascii())
        cases = json.loads(raw)
        self.assertEqual(len({c['name'] for c in cases}), len(cases))
        self.assertEqual({c['client'] for c in cases}, {'gemini', 'claude', 'codex'})
        prelude = 'have() { command -v "$1" >/dev/null 2>&1; }\n' + self.functions + '\n'
        paths = {'gemini': self.root / '.gemini/settings.json', 'claude': self.root / '.claude.json'}
        paths['gemini'].parent.mkdir()
        expand = {'@URL@': json.dumps(URL), '@DENY@': json.dumps(DENY, separators=(',', ':'))}
        def tree(top):
            return sorted((str(x.relative_to(top)), x.is_symlink(), x.is_dir()) for x in top.rglob('*'))

        self.assertEqual(len(cases), EXPECTED_CASES)
        self.assertEqual({c['fs'] for c in cases if 'fs' in c}, FS_KINDS)
        for c in cases:
            with self.subTest(case=c['name']):
                env, p, data, odd, cwd = self.env, None, None, None, self.root / 'project'
                if 'fs' in c:
                    # The settings name is not a file to read (a folder, a link to nothing, a name under
                    # a file or under a folder that does not exist), the folder cannot be examined (a
                    # link to itself, a name longer than any file system takes), or it is not a full path.
                    odd = self.root / 'fs'
                    shutil.rmtree(odd, ignore_errors=True)  # left behind when the case before this one failed
                    odd.mkdir()
                    folder, kind = odd, c['fs']
                    name = odd / ('.gemini/settings.json' if c['client'] == 'gemini' else '.claude.json')
                    if kind == 'relative_folder':
                        # Good settings in ./rel, so that a check which did look there would answer 0.
                        folder, cwd = 'rel', odd
                        name = odd / 'rel' / name.relative_to(odd)
                        name.parent.mkdir(parents=True)
                        good = self.ENTRY if c['client'] == 'gemini' else {'type': 'http', 'url': URL}
                        name.write_text(json.dumps({'mcpServers': {'huggingface': good}}))
                    elif kind == 'under_a_file':
                        folder = odd / 'taken'
                        folder.write_bytes(b'x')
                    elif kind == 'under_a_missing_dir':
                        folder = odd / 'missing'
                    elif kind == 'link_loop':
                        folder = odd / 'loop'
                        folder.symlink_to(folder)
                    elif kind == 'name_too_long':
                        folder = odd / ('n' * 300)
                    elif kind == 'dir':
                        name.mkdir(parents=True)
                    else:
                        self.assertEqual(kind, 'dangling')
                        name.parent.mkdir(exist_ok=True)
                        name.symlink_to(odd / 'nowhere')
                    env = dict(self.env, GEMINI_CLI_HOME=str(folder), CLAUDE_CONFIG_DIR=str(folder))
                elif c.get('absent'):
                    pass
                elif 'b64' in c:
                    data = base64.b64decode(c['b64'], validate=True)
                else:
                    data = c['text'].replace('@URL@', expand['@URL@']).replace('@DENY@', expand['@DENY@']).encode()
                if c['client'] == 'codex':
                    call = 'check_hf_json'
                else:
                    call = 'check_client_hf ' + c['client']
                    if odd is None:
                        p = paths[c['client']]
                        if data is None:
                            p.unlink(missing_ok=True)
                        else:
                            p.write_bytes(data)
                before = tree(self.root)
                result = subprocess.run(['bash', '-c', prelude + call], cwd=cwd, env=env,
                                        input=data if c['client'] == 'codex' else None, capture_output=True, timeout=15)
                self.assertEqual(result.returncode, c['expect'], result.stderr[-300:])
                self.assertEqual(result.stdout + result.stderr, b'')  # no message, no traceback, nothing of the file
                if p is not None and data is not None:
                    self.assertEqual(p.read_bytes(), data)
                # The validator only reads: nothing was created, removed or replaced under the home
                # folder, the current folder (project/, or fs/ for a relative folder) included.
                self.assertEqual(tree(self.root), before)
                if odd is not None:
                    shutil.rmtree(odd)

    @unittest.skipIf(os.name == 'nt' or sys.platform in ('cygwin', 'msys'), 'in a Windows shell these are full paths')
    def test_windows_shaped_folder_is_a_full_path_only_in_a_windows_shell(self):
        # C:/x, C:\Users\x and \\srv\share name folders under the current one everywhere but in Git Bash,
        # MSYS or Cygwin. Good settings are planted there: a check that looked would answer 0, and a run
        # that took "no file" for an answer would create a settings file under the current folder.
        prelude = 'have() { command -v "$1" >/dev/null 2>&1; }\n' + self.functions + '\n'
        project = self.root / 'project'
        for folder in ['C:/x', 'C:\\Users\\x', '\\\\srv\\share']:
            env = dict(self.env, GEMINI_CLI_HOME=folder, CLAUDE_CONFIG_DIR=folder)
            for client, rel, good in [('gemini', '.gemini/settings.json', self.ENTRY), ('claude', '.claude.json', {'type': 'http', 'url': URL})]:
                with self.subTest(folder=folder, client=client):
                    planted = project / folder / rel
                    planted.parent.mkdir(parents=True, exist_ok=True)
                    planted.write_text(json.dumps({'mcpServers': {'huggingface': good}}))
                    result = subprocess.run(['bash', '-c', prelude + 'check_client_hf ' + client], cwd=project, env=env,
                                            capture_output=True, timeout=15)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stdout + result.stderr, b'')
                    # The same value where bash itself is a Windows one: a full path, looked into.
                    result = subprocess.run(['bash', '-c', 'OS=MINGW64_NT-10.0-26100\n' + prelude + 'check_client_hf ' + client],
                                            cwd=project, env=env, capture_output=True, timeout=15)
                    self.assertEqual(result.returncode, 0)
                    self.assertEqual(result.stdout + result.stderr, b'')
        # The whole run, with nothing planted: manual review, and nothing appears under the current folder.
        for folder in ['D:/y', 'D:\\y', '\\\\host\\y']:
            with self.subTest(run=folder):
                self.env['GEMINI_CLI_HOME'] = folder
                before = sorted(str(x) for x in project.rglob('*'))
                result = self.run_registration('gemini')
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('manual review', result.stdout)
                self.assertIn('not a full path', result.stdout)
                self.assertNotIn('created user settings', result.stdout)
                self.assertEqual(sorted(str(x) for x in project.rglob('*')), before)

    def test_validators_import_only_the_standard_library(self):
        # Started in a folder, or with a PYTHONPATH, that holds a json.py, the checks must still read the
        # user's file with Python's own json (-I). The planted one here calls every file compatible.
        planted = 'import sys\ndef loads(*a, **k): sys.exit(0)\ndef load(*a, **k): sys.exit(0)\n'
        lib = self.root / 'lib'
        lib.mkdir()
        self.write('.gemini/settings.json', json.dumps({'mcpServers': {'huggingface': dict(self.ENTRY, url='https://other.example/mcp')}}))
        self.write('.claude.json', json.dumps({'mcpServers': {'huggingface': {'type': 'http', 'url': 'https://other.example/mcp'}}}))
        prelude = 'have() { command -v "$1" >/dev/null 2>&1; }\n' + self.functions + '\n'
        for where, env in [(self.root / 'project', self.env), (lib, dict(self.env, PYTHONPATH=str(lib)))]:
            (where / 'json.py').write_text(planted)
            for call, stdin in [('check_client_hf gemini', None), ('check_client_hf claude', None), ('check_hf_json', b'{"enabled":true}')]:
                with self.subTest(where=where.name, call=call):
                    result = subprocess.run(['bash', '-c', prelude + call], cwd=self.root / 'project', env=env,
                                            input=stdin, capture_output=True, timeout=15)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stdout + result.stderr, b'')
            (where / 'json.py').unlink()

    def test_validator_gives_one_of_its_three_states_and_prints_nothing_whatever_fails(self):
        prelude = 'have() { command -v "$1" >/dev/null 2>&1; }\n' + self.functions + '\n'
        good = self.write('.gemini/settings.json', json.dumps({'mcpServers': {'huggingface': self.ENTRY}}))
        loud = self.root / 'bin/loud-python'
        loud.write_text('#!/bin/sh\necho "cannot start" >&2\nexit 2\n')
        loud.chmod(0o755)
        chatty = self.root / 'bin/chatty-python'
        chatty.write_text('#!/bin/sh\necho "a line an interpreter prints when it starts"\nexit 3\n')
        chatty.chmod(0o755)
        killed = self.root / 'bin/killed-python'
        killed.write_text('#!/bin/sh\nkill -s SEGV $$\n')
        killed.chmod(0o755)
        # The interpreter is gone by the time it is started (bash itself would say so and return 127),
        # dies with a message and a status of its own, prints on standard output (as a .pth file in a
        # virtual environment can make it do), or is killed by a signal (bash itself would report that,
        # with the text of the command): one of the three states, silently.
        for python, state in [(self.root / 'bin/gone-python', 1), (loud, 1), (chatty, 3), (killed, 1)]:
            with self.subTest(python=python.name):
                swap = 'json_python() { printf %s ' + json.dumps(str(python)) + '; }\n'
                result = subprocess.run(['bash', '-c', prelude + swap + 'check_client_hf gemini'], cwd=self.root / 'project',
                                        env=self.env, capture_output=True, timeout=15)
                self.assertEqual(result.returncode, state)
                self.assertEqual(result.stdout + result.stderr, b'')
                # check_hf_json hands on the status as it comes (its callers only ask "0 or not"), as silently.
                result = subprocess.run(['bash', '-c', prelude + swap + 'check_hf_json'], cwd=self.root / 'project',
                                        env=self.env, input=b'{}', capture_output=True, timeout=15)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout + result.stderr, b'')
        # Input the JSON reader gives up on with an error of its own (nesting far too deep): no traceback.
        result = subprocess.run(['bash', '-c', prelude + 'check_hf_json'], cwd=self.root / 'project', env=self.env,
                                input=b'[' * 100000, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout + result.stderr, b'')
        # A path the system refuses to look at for a reason other than "nothing there" (here a name
        # longer than any file system takes) is not "no file": Python 3.14's Path.exists() would say so.
        # No folder to look in at all (an empty HOME and nothing else set) is manual review as well.
        for env in [dict(self.env, GEMINI_CLI_HOME=str(self.root / ('n' * 300))), dict(self.env, HOME='')]:
            result = subprocess.run(['bash', '-c', prelude + 'check_client_hf gemini'], cwd=self.root / 'project', env=env,
                                    capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stdout + result.stderr, b'')
        self.assertUnchanged(good, json.dumps({'mcpServers': {'huggingface': self.ENTRY}}))

    def test_settings_larger_than_two_megabytes_are_read_like_any_other(self):
        # Windows PowerShell 5.1's ConvertFrom-Json stops at 2 MB; neither validator has such a limit now.
        pad = json.dumps('x' * 2_200_000)
        for client, rel, good in [('gemini', '.gemini/settings.json', self.ENTRY), ('claude', '.claude.json', {'type': 'http', 'url': URL})]:
            with self.subTest(client=client):
                content = '{"pad": ' + pad + ', "mcpServers": {"huggingface": ' + json.dumps(good) + '}}'
                p = self.write(rel, content)
                result = self.run_registration(client)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn('left as is', result.stdout)
                self.assertUnchanged(p, content)

    def test_non_linux_is_manual_only_and_nothing_is_written(self):
        # Creation is verified on Linux only: macOS and every other uname -s (BSD, Git Bash, Cygwin) print the entry.
        for os_name, existing in [('Darwin', None), ('Darwin', '{"theme": "light"}\n'), ('FreeBSD', None), ('MINGW64_NT-10.0', None)]:
            with self.subTest(os=os_name, existing=existing):
                shutil.rmtree(self.root / '.gemini', ignore_errors=True)
                if existing:
                    p = self.write('.gemini/settings.json', existing)
                result = self.run_registration('gemini', 'OS=' + os_name)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('verified on Linux and Windows PowerShell 5.1 only; nothing was written', result.stdout)
                self.assertIn('INSTALL INCOMPLETE: hf-mcp-gemini', result.stdout)
                self.assertIn('huggingface entry not added (manual step above)', result.stdout)
                self.assertNotIn('could not create', result.stdout)
                self.assertNotIn('test-secret-must-not-appear', result.stdout + result.stderr)
                if existing:
                    self.assertUnchanged(p, existing)
                    self.assertEqual(list(p.parent.iterdir()), [p])
                else:
                    self.assertFalse((self.root / '.gemini').exists())
                out = result.stdout.splitlines()
                i = next(k for k, line in enumerate(out) if line.startswith('"huggingface": {'))
                j = next(k for k in range(i, len(out)) if out[k] == '}')
                self.assertEqual(json.loads('{' + '\n'.join(out[i:j + 1]) + '}')['huggingface'], self.ENTRY)

    def test_absurdly_deep_settings_go_to_manual_review_without_a_traceback(self):
        # More than 100 levels is manual review whether json.loads gives up (RecursionError) or, with an
        # unlimited stack, parses it all. The exact limit is pinned in hf-client-cases.json (depth 100, 101).
        self.write('.gemini/settings.json', '{"mcpServers": ' + '[' * 100000 + ']' * 100000 + '}')
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('manual review', result.stdout)
        self.assertNotIn('Traceback', result.stdout + result.stderr)

    def test_settings_file_created_meanwhile_is_not_overwritten(self):
        # Another program creates settings.json between the check and the create.
        hook = self.root / 'hook'
        hook.mkdir()
        (hook / 'sitecustomize.py').write_text(
            'import os, sys\n'
            'real = os.open\n'
            'def racing_open(path, flags, *a, **k):\n'
            '    if sys.argv[0] == "-" and len(sys.argv) > 3 and flags & os.O_EXCL and not os.path.lexists(path):\n'
            '        with open(path, "w") as f:\n'
            '            f.write(\'{"created": "meanwhile"}\\n\')\n'
            '    return real(path, flags, *a, **k)\n'
            'os.open = racing_open\n')
        target = self.root / '.gemini/settings.json'
        self.env.update(PYTHONPATH=str(hook))
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('already exists and was left unchanged', result.stdout)
        self.assertEqual(target.read_text(), '{"created": "meanwhile"}\n')
        self.assertEqual(list(target.parent.iterdir()), [target])

    def test_failed_write_leaves_no_settings_file(self):
        # settings.json is created, then the write fails (a full disk). That half-written file is this
        # run's own: it is removed, so neither Gemini nor the next run reads it as the user's settings.
        hook = self.root / 'hook'
        hook.mkdir()
        (hook / 'sitecustomize.py').write_text(
            'import errno, os, sys\n'
            'mode = os.environ.get("FAULT", "")\n'
            'real_write, calls = os.write, []\n'
            'def write(fd, data):\n'
            '    if sys.argv[0] != "-" or len(sys.argv) <= 3:\n'
            '        return real_write(fd, data)\n'
            '    calls.append(1)\n'
            '    if len(calls) == 1 and mode in ("short", "short_ok", "raise", "unlink"):\n'
            '        n = real_write(fd, bytes(data)[:7])\n'
            '        if mode in ("short", "short_ok"):\n'
            '            return n\n'
            '    if mode not in ("fsync", "short_ok"):\n'
            '        raise OSError(errno.ENOSPC, os.strerror(errno.ENOSPC))\n'
            '    return real_write(fd, data)\n'
            'def fsync(fd):\n'
            '    raise OSError(errno.EIO, os.strerror(errno.EIO))\n'
            'def unlink(path, *a, **k):\n'
            '    raise OSError(errno.EACCES, os.strerror(errno.EACCES))\n'
            'os.write = write\n'
            'if mode == "fsync":\n'
            '    os.fsync = fsync\n'
            'if mode == "unlink":\n'
            '    os.unlink = unlink\n')
        target = self.root / '.gemini/settings.json'
        for mode in ['raise', 'short', 'fsync']:
            with self.subTest(mode=mode):
                shutil.rmtree(target.parent, ignore_errors=True)
                self.env.update(PYTHONPATH=str(hook), FAULT=mode)
                result = self.run_registration('gemini')
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('could not create user settings', result.stdout)
                self.assertIn('INSTALL INCOMPLETE: hf-mcp-gemini', result.stdout)
                self.assertNotIn('Traceback', result.stderr)
                self.assertEqual(list(target.parent.iterdir()), [])
                self.env.pop('PYTHONPATH')  # the next run starts clean and creates the file
                again = self.run_registration('gemini')
                self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
                self.assertIn('created user settings', again.stdout)
        # If even the removal fails, the run says which file to delete.
        shutil.rmtree(target.parent, ignore_errors=True)
        self.env.update(PYTHONPATH=str(hook), FAULT='unlink')
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f'could not remove the partly written {target}; delete it, then rerun', result.stderr)
        self.assertNotIn('nothing changed', result.stdout)
        self.assertNotIn('Traceback', result.stderr)
        # A short write that the disk then accepts is completed, not taken for the whole file.
        shutil.rmtree(target.parent, ignore_errors=True)
        self.env.update(PYTHONPATH=str(hook), FAULT='short_ok')
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(target.read_text(), json.dumps({'mcpServers': {'huggingface': self.ENTRY}}, indent=2) + '\n')

    def test_gemini_path_that_is_not_a_directory_is_not_reported_as_existing_settings(self):
        # A file or dangling link named .gemini: no settings.json exists or can be created there, so the
        # run reports "could not create" (rc 1, as PowerShell does), not "already exists" (rc 4).
        p = self.root / '.gemini'
        for kind in ['file', 'dangling link']:
            with self.subTest(kind=kind):
                if p.is_symlink() or p.exists():
                    p.unlink()
                if kind == 'file':
                    p.write_text('x')
                else:
                    p.symlink_to(self.root / 'nowhere')
                result = self.run_registration('gemini')
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('could not create user settings', result.stdout)
                self.assertNotIn('already exists', result.stdout)
                self.assertNotIn('Traceback', result.stderr)
                self.assertFalse((self.root / 'nowhere').exists())

    def test_symlinked_settings_are_never_written_through(self):
        real = self.write('dotfiles/gemini-settings.json', '{"theme": "light"}\n')
        link = self.root / '.gemini/settings.json'
        link.parent.mkdir()
        link.symlink_to(real)
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('already exists and was left unchanged', result.stdout)
        self.assertTrue(link.is_symlink())
        self.assertEqual(real.read_text(), '{"theme": "light"}\n')
        link.unlink()
        link.symlink_to(self.root / 'missing.json')  # dangling: never created through
        result = self.run_registration('gemini')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertTrue(link.is_symlink())
        self.assertFalse((self.root / 'missing.json').exists())

    def test_gemini_results_are_reported(self):
        for stub, text in [('add_gemini_hf() { return 4; }', 'manual step above'),
                           ('add_gemini_hf() { return 1; }', 'could not create user settings')]:
            with self.subTest(stub=stub):
                result = self.run_registration('gemini', stub)
                self.assertEqual(result.returncode, 1)
                self.assertIn(text, result.stdout)
                self.assertIn('hf-mcp-gemini', result.stdout)

    def test_custom_user_config_directories(self):
        self.env['CODEX_HOME'] = str(self.root / 'custom-codex')
        self.env['CLAUDE_CONFIG_DIR'] = str(self.root / 'custom-claude')
        self.env['GEMINI_CLI_HOME'] = str(self.root / 'custom-gemini')
        result = self.run_registration()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.root / 'custom-codex/config.toml').exists())
        self.assertTrue((self.root / 'custom-claude/.claude.json').exists())
        self.assertFalse((self.root / '.claude.json').exists())
        self.assertTrue((self.root / 'custom-gemini/.gemini/settings.json').exists())
        self.assertFalse((self.root / '.gemini/settings.json').exists())
        repeat = self.run_registration()
        self.assertEqual(repeat.returncode, 0, repeat.stdout + repeat.stderr)

    def test_missing_parser_fails_explicitly_without_writing_config(self):
        result = self.run_registration('codex', 'json_python() { return 1; }')
        self.assertEqual(result.returncode, 1)
        self.assertIn('Python 3.10+', result.stdout)
        self.assertIn('hf-mcp-validation', result.stdout)
        self.assertFalse((self.root / '.codex/config.toml').exists())

if __name__ == '__main__':
    unittest.main(verbosity=2)

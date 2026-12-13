"""Check model selection without SSH, Ollama, or changes to user configuration."""

import copy
import fnmatch
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / 'opencode_setup.sh'
SELECTION = SCRIPT.read_text().split("<<'PY'\n", 1)[1].split('\nPY\n', 1)[0]


class ModelSelectionTests(unittest.TestCase):
    def select(self, reported_context, *, existing=False):
        build = 'qwen3.8:27b'
        plan = 'qwen4-opencode-1024k:35b-a3b' if existing else 'qwen4:35b-a3b'
        models = {}
        for mid, maximum in [(build, 262144), (plan, 1048576)]:
            models[mid] = {
                'capabilities': ['completion', 'tools'],
                'model_info': {
                    'general.architecture': 'qwen',
                    'qwen.context_length': maximum,
                },
                'parameters': 'num_ctx 65536',
            }
        if existing:
            models[plan]['parameters'] = 'num_ctx ' + reported_context
        creates = []

        def urlopen(request, timeout):
            payload = json.loads(request.data)
            if request.full_url.endswith('/api/show'):
                result = models[payload['model']]
            else:
                self.assertTrue(request.full_url.endswith('/api/create'))
                self.assertEqual(payload['stream'], False)
                self.assertEqual(set(payload['parameters']), {'num_ctx'})
                creates.append(payload)
                info = copy.deepcopy(models[payload['from']])
                value = str(payload['parameters']['num_ctx'])
                if payload['parameters']['num_ctx'] == 1048576:
                    value = reported_context
                info['parameters'] = 'num_ctx                        ' + value
                models[payload['model']] = info
                result = {'status': 'success'}
            return io.StringIO(json.dumps(result))

        listing = json.dumps({'data': [{'id': mid} for mid in models]})
        # Manual selection also covers reusing an alias left by a previous run.
        argv = ['-', listing, '2', '1', '2', 'max']
        output, errors = io.StringIO(), io.StringIO()
        status = 0
        with patch.object(sys, 'argv', argv), \
                patch('urllib.request.urlopen', urlopen), \
                redirect_stdout(output), redirect_stderr(errors):
            try:
                exec(compile(SELECTION, str(SCRIPT), 'exec'), {})
            except SystemExit as error:
                status = error.code

        self.creates = creates
        self.errors = errors.getvalue()
        if status:
            self.assertEqual(status, 1)
            return None
        entries, build_alias, plan_alias = output.getvalue().strip().split('|||')
        models = json.loads('{' + entries + '}')
        self.assertEqual(build_alias, 'qwen3.8-opencode-256k:27b')
        self.assertEqual(plan_alias, 'qwen4-opencode-1024k:35b-a3b')
        self.assertEqual(models[build_alias]['limit']['context'], 262144)
        self.assertEqual(models[plan_alias]['limit']['context'], 1048576)
        return models

    def test_million_token_context_accepts_equivalent_numeric_formats(self):
        for value in ['1048576', '1048576.0', '1.048576e+06', '1.048576E+6']:
            with self.subTest(value=value):
                self.assertIsNotNone(self.select(value), self.errors)
                self.assertEqual(
                    [call['parameters']['num_ctx'] for call in self.creates],
                    [262144, 1048576],
                )

    def test_existing_alias_accepts_scientific_notation_without_recreation(self):
        self.assertIsNotNone(self.select('1.048576e+06', existing=True), self.errors)
        self.assertEqual(len(self.creates), 1)
        self.assertEqual(self.creates[0]['from'], 'qwen3.8:27b')

    def test_wrong_fractional_or_invalid_values_still_fail(self):
        for value in [
            '65536', '1.048575e+06', '1048576.5',
            '1048576.0000000000000001', 'NaN', 'sNaN', 'Infinity',
            '-Infinity', 'null', '"1048576"', '',
        ]:
            with self.subTest(value=value):
                self.assertIsNone(self.select(value))
                self.assertIn('did not retain num_ctx=1048576', self.errors)
                self.assertIn('reported:', self.errors)


class SetupTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='opencode-setup-test-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.user = self.root / 'user'
        self.user.mkdir()
        self.ssh_config = self.user / '.ssh/config'
        self.config_dir = self.user / '.config/opencode'
        self.legacy = self.user / '.opencode/opencode.json'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        # Substitute paths in a disposable script copy; never change HOME or
        # read/write the real user's SSH files or OpenCode configuration.
        self.script = self.root / 'setup.zsh'
        self.script.write_text(SCRIPT.read_text().replace('$HOME', '$SETUP_TEST_HOME'))
        self.env = dict(os.environ, SETUP_TEST_HOME=str(self.user),
                        TEST_COMMAND_LOG=str(self.root / 'commands.log'),
                        OPENCODE_CONTEXT_LENGTH='max', PYTHONPATH=str(self.root),
                        PATH=str(self.bin) + os.pathsep + os.environ['PATH'])
        self.env.pop('XDG_CONFIG_HOME', None)
        self.env.pop('PYTHONSTARTUP', None)
        self.command('ssh-keygen', '''
key = Path(sys.argv[sys.argv.index('-f') + 1])
key.write_text('disposable key fixture')
key.with_suffix('.pub').write_text('disposable public key fixture')
''')
        self.command('ssh-copy-id', '')
        self.command('curl', '''
print(json.dumps({'data': [{'id': 'qwen3.8:27b'}, {'id': 'qwen4:35b-a3b'}]}))
''')
        (self.root / 'sitecustomize.py').write_text('''
import io, json, urllib.request
models = {'qwen3.8:27b': (262144, 65536), 'qwen4:35b-a3b': (1048576, 65536)}
def urlopen(request, timeout):
    payload = json.loads(request.data)
    if request.full_url.endswith('/api/create'):
        models[payload['model']] = (models[payload['from']][0], payload['parameters']['num_ctx'])
        result = {'status': 'success'}
    elif request.full_url.endswith('/api/show'):
        maximum, context = models[payload['model']]
        value = '1.048576e+06' if context == 1048576 else str(context)
        result = {'capabilities': ['completion', 'tools'],
                  'model_info': {'general.architecture': 'qwen', 'qwen.context_length': maximum},
                  'parameters': 'num_ctx ' + value}
    else:
        raise AssertionError('Unexpected API call: ' + request.full_url)
    return io.StringIO(json.dumps(result))
urllib.request.urlopen = urlopen
''')

    def command(self, name, body):
        script = self.bin / name
        script.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
with open(os.environ['TEST_COMMAND_LOG'], 'a') as log:
    log.write(Path(sys.argv[0]).name + '\\n')
''' + body)
        script.chmod(0o755)

    def existing_ssh(self, text='Host server\n    HostName old.example\n'):
        self.ssh_config.parent.mkdir(parents=True, exist_ok=True)
        self.ssh_config.write_text(text)

    def run_setup(self, answers, success=True):
        result = subprocess.run(['zsh', '-f', str(self.script)], input=answers,
                                text=True, capture_output=True, env=self.env,
                                cwd=self.root, timeout=10)
        self.assertEqual(result.returncode, 0 if success else 1, result.stdout + result.stderr)
        return result

    def generated_config(self):
        return json.loads((self.config_dir / 'opencode.json').read_text())

    def test_fresh_setup_creates_both_global_files_and_valid_ssh_config(self):
        self.run_setup('new.example\ntester\n\n3\n1\n')
        self.assertTrue((self.config_dir / 'AGENTS.md').is_file())
        self.assertFalse(self.legacy.exists())
        self.assertEqual(self.ssh_config.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.ssh_config.parent.stat().st_mode & 0o777, 0o700)
        # ssh -G parses the actual output without connecting to a server.
        parsed = subprocess.run(['ssh', '-F', str(self.ssh_config), '-G', 'server'],
                                capture_output=True, text=True, timeout=10, check=True)
        self.assertIn('hostname new.example\n', parsed.stdout)
        self.assertIn('user tester\n', parsed.stdout)
        forwarding = next(line for line in parsed.stdout.splitlines() if line.startswith('localforward '))
        self.assertEqual(forwarding.replace('[', '').replace(']', '').split()[1:],
                         ['127.0.0.1:11434', '127.0.0.1:11434'])
        models = self.generated_config()['providers']['ollama']['models']
        self.assertEqual(models['qwen4-opencode-1024k:35b-a3b']['limit']['context'], 1048576)

    def test_ssh_replacement_preserves_other_hosts_match_blocks_and_precedence(self):
        prefix = '# User settings\n'
        suffix = ('Match host other\n    Compression yes\n'
                  'Host other\n    HostName other.example\n'
                  'Host *\n    ServerAliveInterval 99\n')
        self.existing_ssh(prefix + '  hOsT = server # old entry\n    HostName old.example\n' + suffix)
        self.ssh_config.chmod(0o640)
        self.run_setup('n\nnew.example\ntester\n\n2\n')
        written = self.ssh_config.read_text()
        self.assertTrue(written.startswith(prefix + 'Host server\n'))
        self.assertTrue(written.endswith(suffix))
        self.assertNotIn('old.example', written)
        self.assertEqual(self.ssh_config.stat().st_mode & 0o777, 0o640)
        parsed = subprocess.run(['ssh', '-F', str(self.ssh_config), '-G', 'server'],
                                capture_output=True, text=True, timeout=10, check=True)
        self.assertIn('serveraliveinterval 60\n', parsed.stdout)

    def test_new_ssh_entry_precedes_wildcard_defaults(self):
        self.existing_ssh('Host *\n    HostName fallback.example\n')
        self.run_setup('new.example\ntester\n\n2\n')
        self.assertTrue(self.ssh_config.read_text().startswith('Host server\n'))
        self.assertTrue(self.ssh_config.read_text().endswith('Host *\n    HostName fallback.example\n'))

    def test_duplicate_server_blocks_are_replaced_without_removing_other_hosts(self):
        self.existing_ssh('Host server\n    HostName old-one.example\n'
                          'Host other\n    HostName other.example\n'
                          'Host server\n    HostName old-two.example\n')
        self.run_setup('n\nnew.example\ntester\n\n2\n')
        written = self.ssh_config.read_text()
        self.assertEqual(written.count('Host server\n'), 1)
        self.assertTrue(written.endswith('Host other\n    HostName other.example\n'))

    def test_tilde_key_path_is_expanded(self):
        self.existing_ssh()
        self.run_setup('n\nnew.example\ntester\n~/.ssh/custom-key\n2\n')
        self.assertTrue((self.user / '.ssh/custom-key').exists())
        self.assertIn(f'IdentityFile "{self.user}/.ssh/custom-key"', self.ssh_config.read_text())

    def test_reusing_ssh_config_does_not_change_it_or_copy_keys(self):
        original = 'Host server\n    HostName old.example\n'
        self.existing_ssh(original)
        self.run_setup('y\n2\n')
        self.assertEqual(self.ssh_config.read_text(), original)
        self.assertFalse((self.root / 'commands.log').exists())

    def test_ssh_config_symlink_and_key_path_with_spaces_are_preserved(self):
        self.ssh_config.parent.mkdir()
        target = self.root / 'shared_ssh_config'
        target.write_text('Host server\n    HostName old.example\n')
        self.ssh_config.symlink_to(target)
        key = self.user / 'key with spaces'
        key.write_text('disposable key fixture')
        self.run_setup(f'n\nnew.example\ntester\n{key}\n2\n')
        self.assertTrue(self.ssh_config.is_symlink())
        parsed = subprocess.run(['ssh', '-F', str(self.ssh_config), '-G', 'server'],
                                capture_output=True, text=True, timeout=10, check=True)
        self.assertIn(f'identityfile {key}\n', parsed.stdout)

    def test_xdg_config_home_applies_to_both_files(self):
        self.existing_ssh()
        self.config_dir = self.root / 'custom-config/opencode'
        self.env['XDG_CONFIG_HOME'] = str(self.config_dir.parent)
        self.run_setup('y\n3\n1\n')
        self.assertTrue((self.config_dir / 'AGENTS.md').is_file())
        self.generated_config()
        self.assertFalse((self.user / '.config/opencode').exists())

    def test_legacy_config_is_backed_up_after_generation(self):
        self.existing_ssh()
        self.legacy.parent.mkdir()
        self.legacy.write_text('old config with custom settings')
        self.run_setup('y\n1\ny\n1\n')
        self.generated_config()
        self.assertFalse(self.legacy.exists())
        backups = list(self.legacy.parent.glob('opencode.json.backup.*'))
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].read_text(), 'old config with custom settings')

    def test_shared_global_and_legacy_directory_keeps_new_config_active(self):
        self.existing_ssh()
        self.legacy.parent.mkdir()
        self.legacy.write_text('old config')
        self.config_dir.parent.mkdir()
        self.config_dir.symlink_to(self.legacy.parent, target_is_directory=True)
        self.run_setup('y\n1\ny\n1\n')
        self.generated_config()
        self.assertTrue(self.legacy.samefile(self.config_dir / 'opencode.json'))
        self.assertEqual(list(self.legacy.parent.glob('opencode.json.backup.*')), [])

    def test_declining_regeneration_preserves_existing_and_legacy_configs(self):
        self.existing_ssh()
        self.legacy.parent.mkdir()
        self.legacy.write_text('legacy config')
        self.config_dir.mkdir(parents=True)
        (self.config_dir / 'opencode.json').write_text('global config')
        self.run_setup('y\n1\nn\n')
        self.assertEqual(self.legacy.read_text(), 'legacy config')
        self.assertEqual((self.config_dir / 'opencode.json').read_text(), 'global config')
        self.assertFalse((self.root / 'commands.log').exists())

    def test_model_validation_failure_preserves_configs(self):
        self.existing_ssh()
        self.legacy.parent.mkdir()
        self.legacy.write_text('legacy config')
        self.config_dir.mkdir(parents=True)
        (self.config_dir / 'opencode.json').write_text('global config')
        self.env['OPENCODE_CONTEXT_LENGTH'] = '2000000'
        self.run_setup('y\n1\ny\n1\n', success=False)
        self.assertEqual(self.legacy.read_text(), 'legacy config')
        self.assertEqual((self.config_dir / 'opencode.json').read_text(), 'global config')

    def test_permissions_block_plan_mutations_and_require_build_shell_approval(self):
        self.existing_ssh()
        self.run_setup('y\n1\n1\n')
        config = self.generated_config()

        def effect(agent, action, resource):
            result = 'allow'  # OpenCode's base policy
            rules = config['permissions'] + config['agents'][agent]['permissions']
            for rule in rules:
                if fnmatch.fnmatchcase(action, rule['action']) and fnmatch.fnmatchcase(resource, rule['resource']):
                    result = rule['effect']
            return result

        for command in ['find . -delete', 'cat .env', 'rg --pre script secret',
                        'head .env', 'git diff --output=.env', 'git pull']:
            self.assertEqual(effect('plan', 'shell', command), 'deny')
            self.assertEqual(effect('build', 'shell', command), 'ask')
        self.assertEqual(effect('plan', 'edit', 'file.txt'), 'deny')
        self.assertEqual(effect('plan', 'subagent', 'general'), 'deny')
        self.assertEqual(effect('plan', 'read', 'file.txt'), 'allow')
        self.assertEqual(effect('plan', 'grep', 'pattern'), 'allow')
        self.assertEqual(effect('build', 'edit', 'file.txt'), 'allow')
        for agent in ['build', 'plan']:
            for path in ['.env', '.env.local', 'nested/.env']:
                self.assertEqual(effect(agent, 'read', path), 'deny')
                self.assertEqual(effect(agent, 'edit', path), 'deny')
            self.assertEqual(effect(agent, 'edit', 'deno.lock'), 'deny')

    def test_generated_config_uses_model_defaults_without_sampling_overrides(self):
        self.existing_ssh()
        self.run_setup('y\n1\n1\n')
        config = self.generated_config()
        models = config['providers']['ollama']['models']
        for entry in models.values():
            self.assertEqual(set(entry), {'limit'})
        for agent in config['agents'].values():
            self.assertNotIn('#', agent['model'])
            self.assertIn(agent['model'].removeprefix('ollama/'), models)

    def test_regeneration_removes_old_zero_temperature_configuration(self):
        self.existing_ssh()
        self.config_dir.mkdir(parents=True)
        (self.config_dir / 'opencode.json').write_text(json.dumps({
            'agents': {'build': {'model': 'ollama/old#zero-temperature'}},
            'providers': {'ollama': {'models': {
                'old': {'variants': [{'id': 'zero-temperature', 'body': {'temperature': 0}}]},
            }}},
        }))
        self.run_setup('y\n1\ny\n1\n')
        config = self.generated_config()
        self.assertNotIn('zero-temperature', json.dumps(config))
        self.assertNotIn('temperature', json.dumps(config))


if __name__ == '__main__':
    unittest.main()

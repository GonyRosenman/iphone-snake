"""Import real generated modules in isolated interpreters, never provider code.

Mutation: import a context dependency before validating the whole pinned chain,
or reuse a module cached from another directory. A marker witnesses execution.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class ContextLoaderTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.directory = Path(self.temp.name)
        self.marker = self.directory/'imported.txt'
        self.config = {'shared_voice_directory': str(self.directory)}
        for name, field in [('agent_context', 'agent_context_sha256'), ('native_tools', 'native_tools_sha256'),
                            ('runtime_binding', 'runtime_binding_sha256')]:
            source = ('from pathlib import Path\nwith Path(' + repr(str(self.marker)) +
                      ').open("a") as stream: stream.write(' + repr(name+'\n') + ')\n')
            path = self.directory/(name+'.py'); path.write_text(source)
            self.config[field] = hashlib.sha256(path.read_bytes()).hexdigest()
    def tearDown(self):
        self.temp.cleanup()
    def child(self, config, prefix=''):
        code = prefix + '\nfrom homevoice_broker.context_adapter import load_context_api\n'
        code += 'context, binding = load_context_api(' + repr(config) + ')\n'
        code += 'print(context.__name__, binding.__name__)\n'
        return subprocess.run([sys.executable, '-c', code], text=True, capture_output=True)
    def test_complete_pinned_chain_imports_actual_modules(self):
        result = self.child(self.config)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'agent_context runtime_binding')
        self.assertEqual(sorted(self.marker.read_text().splitlines()), ['agent_context', 'native_tools', 'runtime_binding'])
    def test_missing_or_changed_dependency_executes_no_module(self):
        for field in ('agent_context_sha256', 'native_tools_sha256', 'runtime_binding_sha256'):
            for digest in (None, '0'*64):
                with self.subTest(field=field, digest=digest):
                    config = dict(self.config)
                    if digest is None: config.pop(field)
                    else: config[field] = digest
                    result = self.child(config)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('ValueError: Reviewed context dependency', result.stderr)
                    self.assertFalse(self.marker.exists(), 'A module executed before all dependency pins passed')
    def test_wrong_cached_module_origin_refuses_before_any_import(self):
        prefix = ('import sys, types\nmodule = types.ModuleType("native_tools")\n'
                  'module.__file__ = ' + repr(str(self.directory/'foreign.py')) + '\n'
                  'sys.modules["native_tools"] = module\n')
        result = self.child(self.config, prefix)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Canonical context module origin changed', result.stderr)
        self.assertFalse(self.marker.exists())

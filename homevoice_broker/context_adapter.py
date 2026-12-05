"""Load only the reviewed descriptive-context dependency chain.

No worker import, CLI execution, native call or binding-file read occurs here.
All dependency bytes and cached module origins are checked before any import.
"""
import hashlib
import importlib
from pathlib import Path
import re
import sys

DEPENDENCIES = (
    ('agent_context', 'agent_context_sha256'),
    ('native_tools', 'native_tools_sha256'),
    ('runtime_binding', 'runtime_binding_sha256'),
)


def load_context_api(config):
    folder = config.get('shared_voice_directory')
    if not isinstance(folder, str) or not Path(folder).is_absolute():
        raise ValueError('Explicit canonical context source directory required')
    shared = Path(folder).resolve()
    for name, field in DEPENDENCIES:
        expected = config.get(field)
        if not isinstance(expected, str) or not re.fullmatch('[a-f0-9]{64}', expected):
            raise ValueError('Reviewed context dependency pin required: ' + field)
        path = shared / (name + '.py')
        with path.open('rb') as stream:
            source = stream.read(2 * 1024 * 1024 + 1)
        if len(source) > 2 * 1024 * 1024 or hashlib.sha256(source).hexdigest() != expected:
            raise ValueError('Reviewed context dependency changed: ' + name)
        cached = sys.modules.get(name)
        if cached is not None and Path(getattr(cached, '__file__', '')).resolve() != path:
            raise ValueError('Canonical context module origin changed: ' + name)
    # No module executes until the entire chain above passes.
    if not sys.path or sys.path[0] != str(shared):
        sys.path.insert(0, str(shared))
    modules = {name: importlib.import_module(name) for name, _ in reversed(DEPENDENCIES)}
    for name, module in modules.items():
        if Path(getattr(module, '__file__', '')).resolve() != shared / (name + '.py'):
            raise ValueError('Canonical context module origin changed: ' + name)
    return modules['agent_context'], modules['runtime_binding']

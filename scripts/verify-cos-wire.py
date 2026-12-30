#!/usr/bin/env python3
"""Independent Python receiver for TypeScript-emitted company contract wire bytes."""
import importlib.util
import json
from pathlib import Path
import sys

root = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('contract_pack', root / 'spec/_tools/contract_pack.py')
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)
results = []
for frame in json.load(sys.stdin):
    contract = json.loads((root / 'spec' / frame['pack'] / 'contract.json').read_text())
    message = contract['messages'][frame['message']]
    raw = frame['raw']
    checker.scan_numbers(raw, 'wire')
    value = json.loads(raw)
    checker.check_integers(value, 'wire')
    violations = []
    checker.check(message['schema'], value, '$', contract['types'], violations)
    checker.forbidden(value, set(contract['directions'][message['direction']].get('forbidden_fields', [])), '$', violations)
    checker.invariants(contract.get('invariants', []), frame['message'], value, violations)
    actual = 'reject' if violations else 'accept'
    if actual != frame['expect']:
        raise ValueError(f"wire disagreement: {frame['message']}: {violations}")
    results.append({'raw': raw, 'expect': actual})
json.dump(results, sys.stdout, ensure_ascii=False)

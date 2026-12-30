"""Authenticated Company GBrain contract. Only SQL can authorize cleanup."""
import json
import logging
import re
from pathlib import Path

from auth import canonical_uuid
from errors import Failure

OPS = {
    'context_reset_poll': {'agent', 'generation'},
    'context_reset_report': {'agent', 'generation', 'contextEpoch', 'evidence'},
    'obligations': {'after'},
    'retired_reset_poll': set(),
    'retired_reset_report': {'agent', 'generation', 'contextEpoch', 'evidence'},
    'site': set(),
    'ready': {'bindingGeneration', 'ports'},
    'plan': {'after'},
    'grant': {'fileId', 'revision'},
    'index_commit': {'bindingGeneration', 'fileId', 'revision', 'sha256'},
    'check': {'binding', 'fileIds'},
    'record_retrieval': {'binding', 'request', 'bindingGeneration', 'restrictionEpoch', 'hits'},
    'withdraw_ack': {'step', 'evidence'},
}
MAINTENANCE = frozenset({'obligations', 'retired_reset_poll', 'retired_reset_report', 'withdraw_ack'})
HOST_LEVEL = frozenset({'obligations'})
FIXTURES = Path(__file__).parent / 'fixtures' / 'company-brain'
RESULTS = {op: json.loads((FIXTURES / 'results' / (op + '.json')).read_text()) for op in OPS}
BINDING = RESULTS['site']['agents'][0]['binding']
HIT = {'fileId', 'revision', 'sha256', 'indexRevision'}
NUMBERS = {'generation', 'bindingGeneration', 'restrictionEpoch', 'revision', 'indexRevision', 'contextEpoch'}
IDS = {'computer', 'incarnation', 'company', 'agent', 'audienceId', 'executor', 'membershipIncarnation',
       'grant', 'fileId', 'after', 'next', 'released', 'request'}
CAPS = {'agents': 500, 'resets': 64, 'companies': 64, 'files': 100, 'released': 64}


def require(ok):
    if not ok:
        raise Failure('invalid_request', 400)


def scalar(key, value):
    if key in IDS:
        canonical_uuid(value)
    elif key in NUMBERS:
        require(type(value) is int and 0 <= value <= 9007199254740990)
    elif key in ('sha256', 'indexedSha256'):
        require(isinstance(value, str) and re.fullmatch('[a-f0-9]{64}', value))


def binding(value):
    require(isinstance(value, dict) and value.keys() == BINDING.keys())
    require(value['audience'] in ('company', 'member'))
    require((value['membershipIncarnation'] is None) == (value['audience'] == 'company'))
    for key, v in value.items():
        if key != 'membershipIncarnation' or v is not None:
            scalar(key, v)


def validate_input(op, data):
    require(isinstance(data, dict) and data.keys() == OPS[op])
    for key, value in data.items():
        if key == 'after' and value is None:
            continue
        if op == 'index_commit' and data['revision'] is None and key in ('revision', 'sha256'):
            require(value is None)
        elif key == 'binding':
            binding(value)
        elif key == 'fileIds':
            require(isinstance(value, list) and len(value) <= 32)
            for file_id in value:
                canonical_uuid(file_id)
        elif key == 'hits':
            require(isinstance(value, list) and len(value) <= 64)
            for hit in value:
                require(isinstance(hit, dict) and hit.keys() == HIT)
                for field, witness in hit.items():
                    scalar(field, witness)
            require(len({h['fileId'] for h in value}) == len(value))
        elif key == 'ports':
            require(isinstance(value, dict) and value.keys() == {'edge', 'native'})
            require(all(type(n) is int for n in value.values()) and 33000 <= value['edge'] <= 33999
                    and value['native'] == value['edge'] + 1000)
        elif key == 'step':
            require(value in ('inaccessible', 'deletion_pending', 'erased'))
        elif key == 'evidence':
            require(isinstance(value, dict))
            try:
                encoded = json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(',', ':')).encode()
            except (ValueError, UnicodeError):
                raise Failure('invalid_request', 400) from None
            require(len(encoded) <= 4096)
        else:
            scalar(key, value)


def match(example, value, key=''):
    # The examples freeze object keys and item types. Nullable fields have
    # separate non-null constraints, including the unindexed file case.
    if key == 'binding':
        binding(value)
    elif key == 'operations' or key in ('source', 'schemaVersion'):
        require(type(value) is type(example) and value == example)
    elif isinstance(example, dict):
        require(isinstance(value, dict) and value.keys() == example.keys())
        for field, child in example.items():
            if field == 'indexRevision' and 'fileId' in example and value[field] is None:
                require(value['indexedRevision'] is None)
                continue
            match(child, value[field], field)
    elif isinstance(example, list):
        require(isinstance(value, list) and len(value) <= CAPS[key])
        for item in value:
            match(example[0], item, key)
    elif key == 'waiting':
        require(value in (None, 'sessions'))
    elif key == 'instance':
        require(value in (None, 'provisioning', 'active', 'withdrawing', 'inaccessible', 'deletion_pending'))
    elif value is None and key in ('next', 'contextEpoch', 'indexedRevision', 'indexedSha256'):
        return
    elif key in ('contextEpoch', 'next'):
        scalar(key, value)
    else:
        require(type(value) is type(example))
        scalar(key, value)


def validate_result(op, data, result):
    try:
        match(RESULTS[op], result)
        if op == 'record_retrieval':
            released = result['released']
            require(len(released) == len(set(released)) and set(released) <= {h['fileId'] for h in data['hits']})
        if op == 'check':
            require(len(result['files']) <= 32)
        if 'pending' in result:
            require(result['pending'] == (result['contextEpoch'] is not None))
        require(len(json.dumps(result, ensure_ascii=True)) <= 1_000_000)
    except (Failure, TypeError, ValueError, KeyError):
        logging.getLogger('atum_cloud_host_bridge').error('company_brain_result_contract op=%s', op)
        raise Failure('authority_unavailable', 503) from None
    return result


async def dispatch(bridge, headers, body):
    if not bridge.company_s2_enabled:
        raise Failure('authority_unavailable', 503)
    require(body.keys() == {'op', 'company', 'input'})
    op, data, company = body['op'], body['input'], body['company']
    require(isinstance(op, str) and op in OPS)
    if op in HOST_LEVEL:
        require(company is None)
    else:
        canonical_uuid(company)
    validate_input(op, data)
    _, result = await bridge.host_rpc(
        headers, 'host_company_brain',
        None if op in MAINTENANCE else company,
        extra_params=dict(p_company=company, p_op=op, p_input=data),
    )
    return validate_result(op, data, result)

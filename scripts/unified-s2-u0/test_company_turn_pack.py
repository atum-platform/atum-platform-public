#!/usr/bin/env python3
"""Independent cross-check of spec/company-turn/v2 (stdlib only).

The pack is written by a Node script and checked by the two generic pack checkers. Neither
generic checker can recompute a hex digest or strip hyphens, and the author script checks its
own arithmetic. This file re-derives those values in a second language and asserts the
coverage U0-9 asked for.

    python3 scripts/unified-s2-u0/test_company_turn_pack.py
"""
from __future__ import annotations

import hashlib
import json
import pathlib
import unicodedata
import unittest

REPO = pathlib.Path(__file__).resolve().parents[2]
PACK = REPO / 'spec/company-turn/v2'
CONTRACT = json.loads((PACK / 'contract.json').read_text(encoding='utf-8'))
PARAMETERS = CONTRACT['parameters']
ENTRIES = {entry['file']: entry for entry in CONTRACT['fixtures']}
NOTICE_KINDS = ['busy', 'insufficient_funds', 'daily_limit', 'unavailable', 'interrupted']


# Independent 2026-12-15 §6.6 copy lock, ordered by language within each kind.
LOCKED_DIGESTS = {
    'insufficient_funds': {
        'en': '657c1fd894e395b039bf758a4f1529e15923333f336ec28d69ebd845c9ef2197',
        'vi': '2b3faee5681df405a236481bd5922dcbb257c854720b1b6141f7365ca7ad6a5f'
    },
    'daily_limit': {
        'en': 'a330580553e23008b25bde65ca5b3f151603149b2bb6e9a49440f74677d1649b',
        'vi': '3b721f9b9bb3633fccaae96503722b4e249ce819a1a701d88730f181fbc08100'
    },
    'unavailable': {
        'en': '645b20a1eac17465f8b17fdc9e40f02cdc89c7aabab17dc41e8e8a69f21d4fcb',
        'vi': '3906dbbcf0e45dcf5ea1f52a8772a1feb8b362a1d0003cb30d861aa85bfe40fe'
    },
    'busy': {
        'en': 'e947f35eb01adf1282e7818522bfc8de3293c84af1063df7545e8c89db603fd8',
        'vi': '6a89b81349fa4ecf426b0e3575abfc0874e4547a2ecb8a021e7d8ecee647453a'
    },
    'interrupted': {
        'en': 'bcdccbdc0cb71ae7462edea9bafae68c35edd4e028eb2bdcf7edb65712902a44',
        'vi': 'e744c4be8533795dcbd5c8019ba5c6d6beb865e92cf507208a0269a127bcc3b8'
    }
}


def body(relative: str) -> dict:
    return json.loads((PACK / relative).read_text(encoding='utf-8'))


def accepted(prefix: str) -> dict[str, dict]:
    return {name: body(name) for name, entry in ENTRIES.items() if name.startswith(prefix) and entry['expect'] == 'accept'}


def sha256_hex(text: str) -> str:
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


class Pin(unittest.TestCase):
    def test_the_pin_is_the_documented_digest_of_the_declared_files(self):
        digest = hashlib.sha256()
        for name in CONTRACT['pack_files']:
            path, data = name.encode('utf-8'), (PACK / name).read_bytes()
            digest.update(len(path).to_bytes(4, 'big') + path + len(data).to_bytes(8, 'big') + data)
        self.assertEqual(digest.hexdigest(), (PACK / 'PINNED-SHA256').read_text().strip())

    def test_identity_and_status(self):
        self.assertEqual((CONTRACT['contract_id'], CONTRACT['version'], CONTRACT['status']), ('atum.company-turn', 2, 'frozen'))
        self.assertEqual(PARAMETERS['wire'], 'atum.company-turn/2')
        self.assertTrue(CONTRACT['require_reject_per_invariant'] and CONTRACT['require_illegal_transition_per_machine'])

    def test_nothing_in_the_pack_is_a_production_value(self):
        text = ''.join((PACK / name).read_text(encoding='utf-8') for name in CONTRACT['pack_files'] if name.startswith('fixtures/'))
        self.assertNotIn('atumplatform.com', text)
        self.assertNotIn('Skinexa', text)
        self.assertNotIn('Evelyn', text)


class Digests(unittest.TestCase):
    def test_capability_digest_is_hex_sha256_of_the_43_ascii_characters(self):
        vector = body('fixtures/vector/capability-digest.json')
        self.assertEqual(len(vector['capability']), PARAMETERS['capability_characters'])
        self.assertEqual(vector['capabilityDigest'], hashlib.sha256(vector['capability'].encode('ascii')).hexdigest())
        # Every request in the pack is from that one execution.
        for name, request in accepted('fixtures/turn/').items():
            if '.request.' in name:
                self.assertEqual(request['request']['capabilityDigest'], vector['capabilityDigest'], name)

    def test_payload_digest_is_hex_sha256_of_type_nul_body(self):
        vectors = accepted('fixtures/vector/payload-digest.')
        self.assertEqual(len(vectors), 3)
        for name, vector in vectors.items():
            self.assertEqual(vector['payloadDigest'], sha256_hex(vector['messageType'] + '\x00' + vector['body']), name)

    def test_reply_check_requests_carry_the_digest_of_their_chunk(self):
        chunks = [body(f'fixtures/vector/payload-digest.reply-chunk-{index}.json') for index in range(3)]
        for audience in ('company', 'member'):
            for index, chunk in enumerate(chunks):
                request = body(f'fixtures/turn/check.request.{audience}.reply-chunk-{index}.json')['request']
                self.assertEqual((request['kind'], request['chunkIndex'], request['chunkCount']), ('reply', index, 3))
                self.assertEqual(request['payloadDigest'], chunk['payloadDigest'])

    def test_a_digest_can_never_pass_for_a_capability_or_the_reverse(self):
        vector = body('fixtures/vector/capability-digest.json')
        self.assertEqual((len(vector['capability']), len(vector['capabilityDigest'])), (43, 64))
        self.assertEqual(ENTRIES['fixtures/turn/reserve.request.token-as-digest.reject.json']['violation'], 'pattern')
        self.assertEqual(ENTRIES['fixtures/gateway/request-headers.digest-as-capability.reject.json']['violation'], 'pattern')


class NoticeLines(unittest.TestCase):
    def test_ten_slots_five_kinds_two_languages_ten_different_digests(self):
        lines = accepted('fixtures/vector/notice-line.')
        self.assertEqual(sorted((line['kind'], line['language']) for line in lines.values()),
                         sorted((kind, language) for kind in NOTICE_KINDS for language in ('en', 'vi')))
        self.assertEqual(len({line['payloadDigest'] for line in lines.values()}), 10)
        self.assertEqual({line['messageType'] for line in lines.values()}, {'m.text'})

    def test_the_copy_source_and_the_pack_match_the_locked_nfc_digests(self):
        copy = json.loads((REPO / 'spec/company-turn/notice-copy.json').read_text(encoding='utf-8'))
        self.assertEqual(PARAMETERS['notice_copy_status'], 'locked')
        self.assertEqual(copy['status'], 'locked')
        for kind in NOTICE_KINDS:
            for language in ('en', 'vi'):
                line = body(f'fixtures/vector/notice-line.{kind}.{language}.json')
                self.assertEqual(line['body'], copy['lines'][kind][language])
                self.assertTrue(unicodedata.is_normalized('NFC', line['body']))
                self.assertNotRegex(line['body'], r'[\r\n]')
                self.assertEqual(sha256_hex(line['body']), LOCKED_DIGESTS[kind][language])
                self.assertEqual(line['payloadDigest'], LOCKED_DIGESTS[kind][language])

    def test_every_notice_check_request_is_one_chunk_of_a_frozen_line_of_its_kind(self):
        for audience in ('company', 'member'):
            for kind in NOTICE_KINDS:
                request = body(f'fixtures/turn/check.request.{audience}.notice-{kind}.json')['request']
                self.assertEqual((request['kind'], request['chunkIndex'], request['chunkCount']), ('notice', 0, 1))
                language = 'vi' if audience == 'company' else 'en'
                self.assertEqual(request['payloadDigest'], LOCKED_DIGESTS[kind][language], (audience, kind))


class ClosedSets(unittest.TestCase):
    def test_parameters_name_the_plan_values(self):
        self.assertEqual(PARAMETERS['phases'], ['reserve', 'check', 'settle'])
        self.assertEqual(PARAMETERS['spending_states'], ['open', 'closing', 'settled'])
        self.assertEqual(PARAMETERS['publication_dispositions'], ['pending', 'reply', 'notice', 'cancelled', 'complete'])
        self.assertEqual(PARAMETERS['notice_kinds'], NOTICE_KINDS)
        self.assertEqual(PARAMETERS['audiences'], ['company', 'member'])
        self.assertEqual(PARAMETERS['company_roles'], {'company': 'company-cos', 'member': 'member-pair'})
        self.assertEqual((PARAMETERS['turn_deadline_seconds'], PARAMETERS['call_grace_seconds'], PARAMETERS['reply_window_seconds'],
                          PARAMETERS['notice_window_seconds'], PARAMETERS['event_freshness_seconds']), (600, 600, 120, 60, 180))
        self.assertEqual((PARAMETERS['gateway_capability_header'], PARAMETERS['gateway_placeholder_bearer']),
                         ('x-atum-company-turn', 'atum-company-turn-unbillable'))
        self.assertEqual((PARAMETERS['model_alias'], PARAMETERS['provider_model']), ('nguyet-thuc', 'openai/gpt-6-luna'))

    def test_every_reserve_state_has_a_receipt_and_refusals_name_their_line(self):
        states = ['reserved', 'duplicate', 'busy', 'insufficient_funds', 'daily_limit', 'policy_refused', 'payer_stopped']
        receipts = accepted('fixtures/turn/reserve.receipt.')
        self.assertEqual(sorted({receipt['state'] for receipt in receipts.values()}), sorted(states))
        for receipt in receipts.values():
            expected = PARAMETERS['reserve_refusal_notice_kind'].get(receipt['state'])
            self.assertEqual(receipt.get('noticeKind'), expected, receipt)
        self.assertEqual(PARAMETERS['reserve_refusal_notice_kind']['policy_refused'], 'unavailable')
        self.assertEqual(PARAMETERS['reserve_refusal_notice_kind']['payer_stopped'], 'unavailable')
        self.assertNotIn('interrupted', PARAMETERS['reserve_refusal_notice_kind'].values())

    def test_check_and_settle_receipts_cover_their_closed_sets(self):
        self.assertEqual({r['state'] for r in accepted('fixtures/turn/check.receipt.').values()}, {'checked', 'closed'})
        settle = accepted('fixtures/turn/settle.receipt.').values()
        self.assertEqual({r['state'] for r in settle}, {'settled', 'closed'})
        self.assertEqual({r.get('publication') for r in settle if r['state'] == 'settled'}, {'reply', 'notice', 'none'})
        self.assertEqual({r['noticeKind'] for r in settle if r.get('publication') == 'notice'}, set(NOTICE_KINDS))

    def test_the_thread_is_carried_for_the_company_audience_only(self):
        self.assertIn('thread', body('fixtures/turn/reserve.receipt.reserved.company.json'))
        self.assertIn('thread', body('fixtures/turn/check.receipt.checked.company.json'))
        self.assertNotIn('thread', body('fixtures/turn/reserve.receipt.reserved.member.json'))
        self.assertNotIn('thread', body('fixtures/turn/check.receipt.checked.member.json'))

    def test_every_phase_and_audience_has_a_request(self):
        requests = {name: request for name, request in accepted('fixtures/turn/').items() if '.request.' in name}
        self.assertEqual({request['phase'] for request in requests.values()}, set(PARAMETERS['phases']))
        for phase in PARAMETERS['phases']:
            for audience in PARAMETERS['audiences']:
                self.assertTrue(any(f'{phase}.request.{audience}' in name for name in requests), (phase, audience))
        for request in requests.values():
            self.assertEqual(sorted(request), ['event', 'phase', 'request', 'room'])

    def test_rows_cover_every_spending_state_disposition_and_notice_kind(self):
        rows = accepted('fixtures/row/').values()
        self.assertEqual({row['disposition'] for row in rows}, set(PARAMETERS['publication_dispositions']))
        self.assertEqual({row['spending'] for row in rows}, {None, *PARAMETERS['spending_states']})
        self.assertEqual({row['noticeKind'] for row in rows if 'noticeKind' in row}, set(NOTICE_KINDS))
        for row in rows:
            self.assertEqual(row['spending'] is None, row['admitted'] is False, row)

    def test_the_publication_machine_is_exactly_the_plans_seven_transitions(self):
        machine = CONTRACT['state_machines']['publication']
        self.assertEqual({(a, b) for a, b, _ in machine['transitions']}, {
            ('pending', 'reply'), ('pending', 'notice'), ('pending', 'cancelled'), ('reply', 'cancelled'),
            ('reply', 'complete'), ('notice', 'cancelled'), ('notice', 'complete')})
        self.assertEqual((machine['initial'], machine['terminal']), (['pending', 'notice'], ['cancelled', 'complete']))
        self.assertEqual([(a, b) for a, b, _ in CONTRACT['state_machines']['spending']['transitions']],
                         [('open', 'closing'), ('closing', 'settled')])


class Projections(unittest.TestCase):
    def test_the_device_id_is_the_hyphen_free_agent_id(self):
        for audience in ('company', 'member'):
            session = body(f'fixtures/projection/matrix-session.{audience}.json')
            self.assertEqual(session['deviceId'], 'ATUM_HERMES_' + session['agent'].replace('-', ''))
            self.assertNotIn('-', session['deviceId'])
            self.assertEqual(session['companyRole'], PARAMETERS['company_roles'][audience])
        self.assertIn('membershipIncarnation', body('fixtures/projection/matrix-session.member.json'))
        self.assertNotIn('membershipIncarnation', body('fixtures/projection/matrix-session.company.json'))

    def test_the_account_carries_the_alias_and_the_partition_room_and_no_personal_revision(self):
        for audience in ('company', 'member'):
            account = body(f'fixtures/projection/account.{audience}.json')
            self.assertEqual(account['model'], 'nguyet-thuc')
            self.assertEqual(account['ownerRoom'], account['homeIdentity']['room'])
            self.assertEqual(account['companyRole'], account['homeIdentity']['role'])
            self.assertEqual(account['homeIdentity']['audienceKind'], audience)
            self.assertEqual(sorted(account['companyDefinition']), ['companyName', 'displayName', 'instructions', 'revision'])
            for forbidden in ('definitionRevision', 'persona', 'identityRevision'):
                self.assertNotIn(forbidden, account)
        self.assertIn('audienceUserId', body('fixtures/projection/account.member.json'))
        self.assertNotIn('audienceUserId', body('fixtures/projection/account.company.json'))
        forbidden = CONTRACT['directions']['platform_to_host']['forbidden_fields']
        self.assertTrue({'definitionRevision', 'persona', 'identityRevision'} <= set(forbidden))


class GatewayClass(unittest.TestCase):
    def test_headers(self):
        headers = body('fixtures/gateway/request-headers.json')
        self.assertEqual(headers['authorization'], 'Bearer atum-company-turn-unbillable')
        self.assertRegex(headers['x-atum-company-turn'], r'^[A-Za-z0-9_-]{43}$')
        forbidden = set(CONTRACT['directions']['guest_to_gateway']['forbidden_fields'])
        # Every header Company Work's class already refuses, plus Company Work's own and the Store's.
        self.assertTrue({'cookie', 'origin', 'x-atum-principal', 'x-atum-controller', 'x-atum-mac-job-signature',
                         'x-atum-model-grant', 'x-atum-agent', 'x-atum-company-work', 'x-atum-store-*'} <= forbidden)

    def test_the_refusal_list_is_the_u0_11_list(self):
        self.assertEqual(PARAMETERS['provider_refusal_statuses'], [401, 402, 404, 413, 422, 429])
        self.assertEqual(PARAMETERS['provider_refusal_guarded_statuses'],
                         {'400': ['max_tokens_exceeded'], '403': ['content_policy_violation', 'refusal']})
        self.assertEqual(PARAMETERS['provider_refusal_strict_fallback_statuses'], [401, 402, 404, 413, 422, 429])
        self.assertEqual(PARAMETERS['provider_refusal_evidence'], 'upstream_http_status_line_of_a_complete_error_response')

    def test_every_listed_status_has_a_zero_vector_and_nothing_else_is_free(self):
        vectors = accepted('fixtures/gateway/failure.')
        free = {v['upstreamHttpStatus'] for v in vectors.values() if v['class'] == 'definitive_no_charge'}
        self.assertEqual(free, {400, 401, 402, 403, 404, 413, 422, 429})
        for name, vector in vectors.items():
            if vector['class'] == 'definitive_no_charge':
                self.assertTrue(vector['dispatched'] and vector['completeErrorResponse'], name)
                self.assertEqual(vector['statusSource'], 'http_status_line', name)
                guarded = PARAMETERS['provider_refusal_guarded_statuses'].get(str(vector['upstreamHttpStatus']), [])
                if guarded:
                    self.assertNotIn(vector['errorType'], [*guarded, 'unreadable', 'absent'], name)
            if vector['class'] == 'proved_non_dispatch':
                self.assertFalse(vector['dispatched'], name)
            if vector['record'] == 'zero':
                self.assertIn(vector['class'], ('proved_non_dispatch', 'definitive_no_charge'), name)
            if vector['class'] == 'ambiguous':
                self.assertEqual((vector['record'], vector['allocation']), ('nothing', 'unresolved'), name)

    def test_the_cases_r3_1_turned_on_are_ambiguous(self):
        for name in ('connection-reset', 'status-500', 'status-502', 'status-503', 'status-504', 'status-408',
                     'error-429-inside-a-200-body', 'sdk-synthetic-400', 'truncated-429', 'generation-zero-is-not-proof',
                     'generation-missing', 'status-400-max-tokens', 'status-403-refusal', 'status-403-content-policy',
                     'status-400-unreadable-body', 'status-400-untyped', 'status-403-untyped', 'status-451'):
            self.assertEqual(body(f'fixtures/gateway/failure.{name}.json')['class'], 'ambiguous', name)

    def test_a_wrong_outcome_is_a_rejected_vector(self):
        rejected = [name for name, entry in ENTRIES.items() if name.startswith('fixtures/gateway/failure.') and entry['expect'] == 'reject']
        self.assertGreaterEqual(len(rejected), 7)
        self.assertTrue(all(ENTRIES[name]['violation'] == 'variant' for name in rejected))


if __name__ == '__main__':
    unittest.main(verbosity=1)

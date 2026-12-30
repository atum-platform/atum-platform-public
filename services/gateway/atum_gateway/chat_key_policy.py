"""Chat-key no-training policy. Read-only observation never repairs provider policy."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import re
from dataclasses import replace
from urllib.parse import quote, unquote

# OpenRouter stores guardrail allowlist entries as canonical dated slugs
# (google/gemini-3.8-flash is stored as google/gemini-3.8-flash-20260902).
# The gateway config may name a short dated slug (deepseek/deepseek-v4.1-flash-1017) that OpenRouter stores
# as its full dated form (deepseek/deepseek-v4.1-flash-20261017); both compare as the undated base.
DATED = re.compile(r'-(?:\d{4})?\d{4}$')


def canonical(model):
    return DATED.sub('', model)


def assignments(provider, path):
    rows = []
    while True:
        page = provider.request('GET', path + '?limit=100&offset=' + str(len(rows)))
        batch = page['data']
        rows.extend(batch)
        if len(rows) == page['total_count']:
            return rows
        if not batch or len(rows) > page['total_count']:
            raise ValueError('incomplete assignments')


class AssignmentViolation(ValueError):
    """Readable provider assignment contradicts dedicated-key policy."""


def read_assigned_guard(provider, key, key_assignments=None):
    matches = [row['guardrail_id'] for row in (assignments(provider, 'guardrails/assignments/keys') if key_assignments is None else key_assignments)
               if row['key_hash'] == key]
    if len(matches) != 1:
        raise AssignmentViolation('missing or ambiguous guardrail')
    path = 'guardrails/' + quote(matches[0], safe='')
    guard = provider.request('GET', path)['data']
    return path, guard


def check_dedicated_guard(provider, key, path, guard, *, key_assignments=None, members=None):
    # The provisioning path creates one dedicated guardrail per owner key.
    # Refuse a manual reassignment or shared/member guardrail rather than
    # widening anyone else's permissions. Operator must reconcile separately.
    if guard['name'] != 'Atum ' + key:
        raise AssignmentViolation('not a dedicated Atum guardrail')
    guard_id = guard.get('id') or unquote(path.removeprefix('guardrails/'))
    if key_assignments is not None:
        keys = [row for row in key_assignments if row.get('guardrail_id') == guard_id]
    else:
        keys = assignments(provider, path + '/assignments/keys')
    if members is not None:
        guard_members = [row for row in members if isinstance(row, dict) and row.get('guardrail_id') == guard_id]
    else:
        guard_members = assignments(provider, path + '/assignments/members')
    if len(keys) != 1 or keys[0]['key_hash'] != key or guard_members:
        raise AssignmentViolation('shared guardrail')
    return path, guard

ZDR_FLAGS = (
    'enforce_zdr', 'enforce_zdr_anthropic', 'enforce_zdr_openai',
    'enforce_zdr_google', 'enforce_zdr_xai', 'enforce_zdr_other')
DENIAL_FLAGS = (
    'allow_safety_retention_google', 'allow_safety_retention_other',
    'enable_paid_model_training', 'enable_free_model_training',
    'enable_free_model_publication')
FLAGS = dict.fromkeys((*ZDR_FLAGS, *DENIAL_FLAGS), False)


METADATA = set("id name description created_at updated_at workspace_id limit_usd reset_interval include_byok_in_budgets allowed_models allowed_providers ignored_models ignored_providers allowed_data_regions content_filters content_filter_builtins enforce_first_party_harness_models".split())

# The provider now exposes these nullable overrides. Missing/null leaves the
# pinned denials in force. An explicit opt-in contradicts the policy.
OPTIONAL_DENIALS = ('allow_provisional_providers', 'allow_safety_retention_openai')

# Nullable ZDR restriction fields added by OpenRouter. Missing/null/False
# matches the relaxed-ZDR chat policy; True stays 'unknown' (never 'violated').
OPTIONAL_ZDR_FLAGS = ('enforce_verified_zdr',)


def retention_status(guard):
    if any(guard.get(name) is True for name in (*DENIAL_FLAGS, *OPTIONAL_DENIALS)):
        return 'violated'
    # Legacy ZDR restrictions can block image input, but are safe to retain
    # until reconciliation. Never attest them as the new policy or defund for them.
    if (any(name not in METADATA and name not in FLAGS and name not in OPTIONAL_DENIALS and name not in OPTIONAL_ZDR_FLAGS for name in guard)
            or any(guard.get(name) is not expected for name, expected in FLAGS.items())
            or any(guard.get(name) is not None and guard[name] is not False for name in (*OPTIONAL_DENIALS, *OPTIONAL_ZDR_FLAGS))):
        return 'unknown'
    return 'ok'


def policy(models=None):
    # Models evolve independently of the security-policy digest pinned in SQL.
    return dict(FLAGS, assignment='sole_dedicated_no_members')


def digest(document):
    return hashlib.sha256(json.dumps(document, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def observation(provider, key, models, key_assignments=None, members=None):
    try:
        path, guard = read_assigned_guard(provider, key, key_assignments)
        # A readable pinned violation takes precedence over ambiguous policy state.
        status = retention_status(guard)
        if status != 'ok':
            return status, None
        if members is None:
            members = assignments(provider, 'guardrails/assignments/members')
        if members:
            return 'unknown', None
        check_dedicated_guard(provider, key, path, guard, key_assignments=key_assignments, members=members)
        allowed = guard['allowed_models']
        if not isinstance(allowed, list) or not allowed or {canonical(m) for m in allowed} != {canonical(m) for m in models}:
            return 'unknown', None
        return 'ok', digest(policy())
    except Exception:
        return 'unknown', None


def page(conn, key, emit=print):
    from .usage_billing import page_once
    if page_once(conn, 'hermes_chat_key_policy_page_required', key):
        emit(json.dumps(dict(event='hermes_chat_key_policy_page_required',
                             key_ref=hashlib.sha256(key.encode()).hexdigest()[:16])))


def record(conn, key, status, observed_digest):
    return conn.execute('''insert into atum_private.chat_key_policy_attestations
        (key_hash,digest,status,attested_at,consecutive_violations)
        values(%s,%s,%s,clock_timestamp(),case when %s='violated' then 1 else 0 end)
        on conflict(key_hash) do update set digest=excluded.digest,status=excluded.status,
        attested_at=excluded.attested_at,consecutive_violations=case when excluded.status='violated'
        then chat_key_policy_attestations.consecutive_violations+1
        when excluded.status='ok' then 0 else chat_key_policy_attestations.consecutive_violations end
        returning consecutive_violations''', (key, observed_digest, status, status)).fetchone()[0]


def _chat_key_active(conn, key, *, for_share=False):
    clause = ' for share' if for_share else ''
    row = conn.execute(
        f"select purpose, coalesce((state->>'final')::boolean, false) from atum_private.hermes_usage_keys where key_hash=%s{clause}",
        (key,),
    ).fetchone()
    if row is None:
        raise ValueError('unknown key')
    purpose, final = row
    return purpose == 'chat' and not bool(final)


def attest(conn, key, provider, models, *, emit=print, key_assignments=None, members=None, _prechecked=False, _precomputed=None):
    from . import usage_billing as billing
    from .usage_billing import locked, load, save, drain
    lightweight = load is billing._ORIGINAL_LOAD
    if not _prechecked:
        with conn.transaction():
            if lightweight:
                if not _chat_key_active(conn, key):
                    return None
            else:
                state = load(conn, key)
                if state.purpose != 'chat' or state.final:
                    return None
    # Network reads happen outside the billing key lock.
    status, observed_digest = (
        _precomputed if _precomputed is not None
        else observation(provider, key, models, key_assignments, members)
    )
    with locked(conn, key):
        with conn.transaction():
            if lightweight and status != 'violated':
                if not _chat_key_active(conn, key, for_share=True):
                    return None
                count = record(conn, key, status, observed_digest)
            else:
                # A violation may defund the key. Take answering and wallet
                # locks before any key row lock, just like billing.
                state = load(conn, key)
                if state.purpose != 'chat' or state.final:
                    return None
                count = record(conn, key, status, observed_digest)
                if status == 'violated' and count >= 3 and not state.policy_violated:
                    save(conn, replace(state, allowance_micro_usd=0, policy_violated=True,
                                       disable_reason='chat_key_policy_violated', desired_rev=state.desired_rev+1))
        if status != 'ok':
            page(conn, key, emit)
        if status == 'violated' and count >= 3:
            drain(conn, key, provider)
        return status


_ORIGINAL_ATTEST = attest


def sweep(conn, provider, models, *, emit=print):
    from .usage_billing import value
    try:
        if not value(conn, "select to_regclass('atum_private.chat_key_policy_attestations') is not null"):
            return
        keys = conn.execute("""select key_hash, audience_type, guest_model from atum_private.hermes_usage_keys
            where purpose='chat' and audience_type in ('owner','guest','stranger_pool')
            and (state->>'final')::boolean is not true""").fetchall()
        try:
            listing = assignments(provider, 'guardrails/assignments/keys')
        except Exception:
            listing = []
        try:
            members = assignments(provider, 'guardrails/assignments/members')
        except Exception:
            members = [None]
        items = []
        for row in keys:
            if len(row) == 3:
                key, audience_type, guest_model = row
                expected = ([guest_model] if guest_model else []) if audience_type in ('guest', 'stranger_pool') else models
            else:
                (key,) = row
                guest = conn.execute("select guest_model from atum_private.hermes_usage_keys where key_hash=%s and audience_type in ('guest','stranger_pool')", (key,)).fetchone()
                expected = [guest[0]] if guest and guest[0] else ([] if guest else models)
            items.append((key, expected))
        precomputed = {}
        if attest is _ORIGINAL_ATTEST and len(items) > 1:
            def _observe_item(item):
                key, expected = item
                return key, observation(provider, key, expected, listing, members)
            with ThreadPoolExecutor(max_workers=min(8, len(items))) as pool:
                for key, result in pool.map(_observe_item, items):
                    precomputed[key] = result
        for key, expected in items:
            try:
                if attest is _ORIGINAL_ATTEST:
                    attest(conn, key, provider, expected, emit=emit, key_assignments=listing, members=members,
                           _prechecked=True, _precomputed=precomputed.get(key))
                else:
                    attest(conn, key, provider, expected, emit=emit, key_assignments=listing, members=members)
            except Exception:
                # Never block settlement. Close eligibility best effort, then page.
                try:
                    with conn.transaction():
                        record(conn, key, 'unknown', None)
                except Exception:
                    pass
                try:
                    page(conn, key, emit)
                except Exception:
                    emit(json.dumps(dict(event='hermes_chat_key_policy_page_required',
                        key_ref=hashlib.sha256(key.encode()).hexdigest()[:16])))
    except Exception:
        emit(json.dumps(dict(event='hermes_chat_key_policy_sweep_failed_page_required')))


def configured_sweep(conn, provider, directory):
    from .usage_billing import model_allowlist
    try:
        sweep(conn, provider, model_allowlist(directory))
    except Exception:
        print(json.dumps(dict(event='hermes_chat_key_policy_sweep_failed_page_required')))


def attestation_loop(dsn, provider, directory, stop):
    import psycopg
    from .usage_billing import BILLING_CONNECTION
    conn = None
    try:
        while not stop.is_set():
            try:
                if conn is None or getattr(conn, 'closed', False) is True or getattr(conn, 'broken', False) is True:
                    if conn is not None:
                        try:
                            conn.close()
                        except Exception:
                            pass
                    conn = psycopg.connect(dsn, **BILLING_CONNECTION)
                configured_sweep(conn, provider, directory)
                if getattr(conn, 'closed', False) is True or getattr(conn, 'broken', False) is True:
                    try:
                        conn.close()
                    except Exception:
                        pass
                    conn = None
            except Exception:
                if conn is not None:
                    try:
                        conn.close()
                    except Exception:
                        pass
                    conn = None
                print(json.dumps(dict(event='hermes_chat_key_policy_sweep_failed_page_required')))
            stop.wait(60)
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass

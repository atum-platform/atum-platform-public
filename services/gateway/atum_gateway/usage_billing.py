"""Hermes G6 adapter. Native ledger truth, settlement.py owns money transitions.

Connections must be dedicated autocommit psycopg connections as service_role.
The session advisory lock spans HTTP and committed in-flight/unknown records.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, nullcontext
from dataclasses import asdict, replace, dataclass
from decimal import Decimal
from .settlement import RATES
import json
import logging
import re
import time
import weakref
from pathlib import Path
from urllib.error import HTTPError

import httpx

from .settlement import (State, Loss, Hold, begin_write, counter_regressed, readback, settle, units, write_result,
                         open_debit, finish_debit, gateway_hold, gateway_finish, limit, money, MICRO, reserve, LOSS_STOPS,
                         GATEWAY_TARGET, GATEWAY_REFILL_BELOW, cancel_debit)


def decode(data: dict) -> State:
    fields = dict(data)
    fields["losses"] = tuple(Loss(**x) for x in fields.get("losses", []))
    if fields.get("hold"):
        fields["hold"] = Hold(**fields["hold"])
    for key in ("completed_debits", "gateway_holds"):
        fields[key] = tuple(tuple(x) for x in fields.get(key, []))
    fields["completed_gateway"] = tuple(fields.get("completed_gateway", []))
    return State(**fields)


DAILY_RAISE_BUDGET = 9_000
log = logging.getLogger(__name__)
# Resilient libpq connection kwargs for long-running billing/policy/backfill workers.
# Keepalives detect half-open RDS/Supavisor sockets; statement_timeout prevents silent hangs.
BILLING_CONNECTION = {
    'autocommit': True,
    'connect_timeout': 10,
    'keepalives': 1,
    'keepalives_idle': 30,
    'keepalives_interval': 10,
    'keepalives_count': 3,
    'options': '-c statement_timeout=30000',
}
_SCHEMA_CACHE: weakref.WeakKeyDictionary = weakref.WeakKeyDictionary()
_MODEL_ALLOWLIST_CACHE: dict[tuple, tuple[str, ...]] = {}


@dataclass(frozen=True)
class BillingConfig:
    allowance_micro_usd: int = 2_000_000
    # Derived shares of the owner-wide $2 allowance, never extra allowances.
    video_allowance_micro_usd: int = 1_250_000
    chat_floor_micro_usd: int = 750_000
    poll_seconds: int = 15
    # Owner decision 2026-11-19: settle in 5% steps of the issued allowance, about
    # $0.10 at the approved $2 window, so the wallet and the balance the owner reads
    # follow the burn instead of dropping roughly $1 at a time. A step never exceeds
    # the allowance itself, so the exposure bound limit()/replenishment_due enforce
    # is unchanged; only the settlement cadence is finer.
    replenish_percent: int = 5
    # A window thinned by a nearly empty wallet must not turn every poll into a
    # sub-cent settlement. The step is the larger of the percentage and this floor,
    # and never more than the allowance itself.
    replenish_floor_micro_usd: int = 50_000

    def __post_init__(self):
        if not 0 < self.allowance_micro_usd <= 2_000_000:
            raise ValueError('allowance above owner-approved $2 requires a new decision')
        if (self.video_allowance_micro_usd < 0 or self.chat_floor_micro_usd < 0
                or self.video_allowance_micro_usd + self.chat_floor_micro_usd != 2_000_000):
            raise ValueError('funding shares must partition the owner-approved $2')
        if not 15 <= self.poll_seconds <= 30 or not 1 <= self.replenish_percent <= 100:
            raise ValueError('invalid billing cadence or threshold')
        if type(self.replenish_floor_micro_usd) is not int or not 0 <= self.replenish_floor_micro_usd <= 2_000_000:
            raise ValueError('invalid replenishment floor')


def retry_delay(failures, poll_seconds):
    return min(60, poll_seconds * 2 ** min(max(0, failures-1), 3))


def replenish_step(allowance, config):
    """One settlement step of the currently issued allowance, in micro-USD.

    Bounded below by the configured floor and above by the allowance, so a thin
    wallet settles what it has left instead of stalling below its own step.
    """
    share = (allowance*config.replenish_percent + 99)//100
    return min(allowance, max(config.replenish_floor_micro_usd, share))


def replenishment_due(state, usage, config):
    allowance = max(0, state.applied_limit-state.settled)
    return units(str(usage))-state.settled >= replenish_step(allowance, config)


class OpenRouterManagement:
    def __init__(self, token, *, client: httpx.Client | None = None):
        self.token = token
        self._owns_client = client is None
        self._client = client if client is not None else httpx.Client(
            follow_redirects=False,
            timeout=20.0,
        )

    def close(self):
        if self._owns_client and self._client is not None and not self._client.is_closed:
            self._client.close()

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()
        return False

    def _send(self, method, url, *, content=None, headers=None):
        req_headers = {'Authorization': 'Bearer ' + self.token}
        if headers:
            req_headers.update(headers)
        with self._client.stream(method, url, content=content, headers=req_headers, follow_redirects=False) as response:
            response.raise_for_status()
            body = bytearray()
            for chunk in response.iter_bytes():
                if len(body) + len(chunk) > 1_048_576:
                    raise ValueError('management response too large')
                body.extend(chunk)
            return json.loads(body, parse_float=Decimal)

    def read(self, key):
        if not re.fullmatch(r'[a-fA-F0-9]{64}', key):
            raise ValueError('expected the provider key hash, never the secret key')
        return self._send('GET', 'https://openrouter.ai/api/v1/keys/' + key)['data']

    def write(self, key, limit_micro_usd, disabled):
        if not re.fullmatch('[a-f0-9]{64}', key):
            raise ValueError('invalid key hash')
        # Integer micro-USD serialized as an exact decimal JSON number.
        amount = format(Decimal(limit_micro_usd) / 1_000_000, 'f')
        body = ('{"limit":' + amount + ',"limit_reset":null,"disabled":' + str(disabled).lower() + '}').encode()
        return self._send(
            'PATCH',
            'https://openrouter.ai/api/v1/keys/' + key,
            content=body,
            headers={'Content-Type': 'application/json'},
        )['data']

    def request(self, method, path, body=None):
        return self._send(
            method,
            'https://openrouter.ai/api/v1/' + path,
            content=None if body is None else json.dumps(body).encode(),
            headers={'Content-Type': 'application/json'},
        )

    def owner_keys(self, name):
        offset = 0
        while True:
            rows = self.request('GET', 'keys?include_disabled=true&offset=' + str(offset))['data']
            for row in rows:
                if row['name'] == name:
                    yield row['hash']
            if not rows:
                break
            offset += len(rows)

    def create(self, name):
        # A lost response can never expose funded, unsealed credentials.
        return self.request('POST', 'keys', {'name': name, 'limit': 0,
                            'limit_reset': None, 'include_byok_in_limit': True})

    def guard(self, key, models, daily_cap, *, purpose="chat"):
        from urllib.parse import quote
        if purpose not in ('chat','video') or purpose == 'video' and models != ['minimax/hailuo-3-max'] or purpose == 'chat' and 'minimax/hailuo-3-max' in models:
            raise ValueError('invalid video policy')
        policy = dict(name='Atum ' + key, allowed_models=models,
                      **({} if daily_cap is None else dict(limit_usd=daily_cap, reset_interval='daily')))
        if purpose == 'chat':
            from .chat_key_policy import FLAGS
            policy.update(FLAGS)
        else:
            policy.update(enforce_zdr_anthropic=True, enforce_zdr_google=True,
                          enforce_zdr_openai=True, enforce_zdr_xai=True, enforce_zdr_other=False)
        guard = self.request('POST', 'guardrails', policy)['data']
        result = self.request('POST', 'guardrails/' + quote(guard['id'], safe='') + '/assignments/keys',
                             {'key_hashes': [key]})
        if result['assigned_count'] != 1:
            raise ValueError('guardrail assignment failed')


def model_allowlist(directory):
    import yaml
    directory = Path(directory)
    paths = (
        directory / 'atum-models.yaml',
        directory / 'config.yaml',
        directory / 'managed-media-policy.json',
    )
    stats = tuple((p.stat().st_mtime_ns, p.stat().st_size) for p in paths)
    cache_key = (str(directory.resolve()), stats)
    cached = _MODEL_ALLOWLIST_CACHE.get(cache_key)
    if cached is not None:
        return list(cached)
    aliases = yaml.safe_load(paths[0].read_text())
    routes = yaml.safe_load(paths[1].read_text())['model_list']
    models = sorted({row['litellm_params']['model'].removeprefix('openrouter/')
                     for row in routes if row['model_name'] in aliases
                     and row['model_name'] != 'google-protected'})
    # Host media calls use the same owner key and cumulative-USD settlement.
    # This checked-in policy is the single media allowlist extension point.
    media = json.loads(paths[2].read_text())
    models = sorted(set(models) | {row['providerModel'] for row in media['models'] if 'video' not in row.get('outputModalities', [])})
    if not models or any('/' not in model for model in models):
        raise ValueError('invalid model allowlist')
    if len(_MODEL_ALLOWLIST_CACHE) >= 32:
        _MODEL_ALLOWLIST_CACHE.clear()
    _MODEL_ALLOWLIST_CACHE[cache_key] = tuple(models)
    return models


def provision_budget(conn, payer, writes, *, emergency=False):
    # Persist attempts before HTTP, including unknown outcomes and cleanup.
    with conn.transaction():
        value(conn, "select pg_advisory_xact_lock(hashtextextended('hermes.write_budget',0))")
        used = value(conn, """select
            (select count(*) from atum_private.hermes_key_writes where created_at>=date_trunc('day',clock_timestamp() at time zone 'UTC') at time zone 'UTC') +
            (select coalesce(sum(writes),0) from atum_private.hermes_provision_writes where created_at>=date_trunc('day',clock_timestamp() at time zone 'UTC') at time zone 'UTC')""")
        if used + writes > (10000 if emergency else DAILY_RAISE_BUDGET):
            raise ValueError('provisioning write budget exhausted')
        conn.execute('insert into atum_private.hermes_provision_writes(payer,writes) values(%s,%s)', (payer,writes))


def require_running_runtime(conn, payer, agent, purpose):
    # Enrollment holds the principal row through its transaction. Provision
    # checks before the provider call and checks again at enrollment.
    active = value(conn, 'select atum_private.hermes_runtime_enrollment_allowed(%s,%s,%s)',
                   (payer, agent, purpose))
    if not active:
        raise ValueError('hermes_runtime_required')


def provision(conn, payer, agent, provider, custody, models, daily_cap=10, *, purpose="chat", audience_type="owner"):
    """Gateway-only creation. Owner lock spans recovery, HTTP and sealed enrollment."""
    if purpose not in ('chat','video') or purpose == 'video' and models != ['minimax/hailuo-3-max'] or purpose == 'chat' and 'minimax/hailuo-3-max' in models:
        raise ValueError('invalid video policy')
    if audience_type not in ('owner','company') or not models or (daily_cap is None and audience_type != 'company') or (daily_cap is not None and (type(daily_cap) is not int or not 0 < daily_cap <= 10)):
        raise ValueError('invalid provisioning policy')
    with locked(conn, 'owner:' + str(payer)), (consent_locked(conn, payer) if purpose == 'video' else nullcontext()):
        require_running_runtime(conn, payer, agent, purpose)
        if audience_type == 'company' and value(conn, 'select atum.company_bot_key_ready(%s,%s)', (payer,agent)) is not True:
            raise ValueError('company bot not configured')
        if purpose == 'video' and value(conn, 'select atum_private.video_consent_current(%s)', (payer,)) is not True:
            raise ValueError('video_consent_required')
        row = conn.execute("""select key_hash,sealed_key from atum_private.hermes_usage_keys
            where payer=%s and purpose=%s and audience_type=%s
            and (%s='owner' or agent=%s) and (state->>'final')::boolean is not true""",
            (payer,purpose,audience_type,audience_type,agent)).fetchone()
        if row:
            if not row[1]:
                raise ValueError('existing key requires sealed rotation')
            return row[0]
        # Existing CoS accounts keep their original provider recovery name. A
        # specialist must neither reuse that key nor disable it as an orphan.
        name = (value(conn, 'select atum.company_key_recovery_name(%s,%s)', (payer,agent))
                if audience_type == 'company' else 'atum-owner-' + str(payer))
        if not isinstance(name, str) or not name:
            raise ValueError('company recovery identity unavailable')
        name += '-video' if purpose == 'video' else ''
        # Also handles a provider commit whose create response was lost. Never
        # create another key until every orphan is confirmed disabled.
        for orphan in provider.owner_keys(name):
            provision_budget(conn, payer, 1, emergency=True)
            provider.write(orphan, 0, True)
            if validate_observation(orphan, provider.read(orphan)) != (0, True):
                raise ValueError('orphan disable unconfirmed')
        provision_budget(conn, payer, 3)
        created = provider.create(name)
        key = created['data']['hash']
        try:
            if purpose == 'video':
                provider.guard(key, models, daily_cap, purpose='video')
            else:
                provider.guard(key, models, daily_cap)
            sealed = custody.seal(created['key'], str(payer), key)
            with conn.transaction():
                if purpose == 'video' and value(conn, 'select atum_private.video_consent_current(%s)', (payer,)) is not True:
                    raise ValueError('video_consent_required')
                enroll(conn, key, payer, agent, purpose=purpose, audience_type=audience_type)
                conn.execute('update atum_private.hermes_usage_keys set sealed_key=%s where key_hash=%s', (sealed, key))
        except BaseException:
            provision_budget(conn, payer, 1, emergency=True)
            provider.write(key, 0, True)
            raise
        # The existing bounded writer is the sole authority for funded limits.
        drain(conn, key, provider)
        return key


def value(conn, sql, args=()):
    return conn.execute(sql, args).fetchone()[0]


def db_clock(conn):
    return int(value(conn, 'select extract(epoch from clock_timestamp())::bigint'))


def save(conn, state):
    if state.disable_reason in LOSS_STOPS - {'chat_key_policy_violated'} and state.purpose == 'chat':
        inserted=conn.execute('insert into atum_private.hermes_payer_stops(payer,reason) values(%s,%s) on conflict do nothing returning payer',
                     (state.payer,state.disable_reason)).fetchone()
        if inserted:
            conn.execute('update atum_private.hermes_cap_outbox set revision=revision+1 where payer=%s', (state.payer,))
    conn.execute("update atum_private.hermes_usage_keys set state=jsonb_set(%s::jsonb,'{desired_rev}',to_jsonb(greatest((state->>'desired_rev')::bigint,(%s::jsonb->>'desired_rev')::bigint))) where key_hash=%s",
                 (json.dumps(asdict(state)), json.dumps(asdict(state)), state.key_hash))


@contextmanager
def locked(conn, key):
    """Single key writer/settler; connection loss releases the session lock."""
    value(conn, "select pg_advisory_lock(hashtextextended('hermes.key:'||%s,0))", (key,))
    try:
        yield
    finally:
        value(conn, "select pg_advisory_unlock(hashtextextended('hermes.key:'||%s,0))", (key,))


@contextmanager
def consent_locked(conn, payer):
    # Same advisory key as the consent RPC; spans HTTP and enrollment commits.
    value(conn, "select pg_advisory_lock(hashtextextended('shell-connection:'||%s,0))", (str(payer),))
    try:
        yield
    finally:
        value(conn, "select pg_advisory_unlock(hashtextextended('shell-connection:'||%s,0))", (str(payer),))


def observed_unsettled(document):
    return money(max(0, units(document.get('raw_highwater', '0')) - document['settled']))


def _is_cacheable_connection(conn):
    info = getattr(conn, 'info', None)
    return isinstance(getattr(info, 'backend_pid', None), int)


def _schema_cache(conn):
    try:
        cache = _SCHEMA_CACHE.get(conn)
        if cache is None:
            cache = {}
            _SCHEMA_CACHE[conn] = cache
        return cache
    except TypeError:
        return None


def _probe_observation_columns(conn):
    row = conn.execute("""select
        count(*) filter (where attname in ('observed_micro_usd', 'observed_at')) = 2,
        count(*) filter (where attname = 'counter_state') = 1
        from pg_attribute
        where attrelid='atum_private.hermes_usage_keys'::regclass
        and attname in ('observed_micro_usd', 'observed_at', 'counter_state') and not attisdropped""").fetchone()
    return bool(row[0]), bool(row[1])


def observation_supported(conn):
    """0522's display cache may be absent: a worker can start before the migration,
    and an operator can roll it back without also restarting this process. On real
    connections the probe is cached per connection and invalidated on UndefinedColumn."""
    if _is_cacheable_connection(conn):
        cache = _schema_cache(conn)
        if cache is not None and cache.get('observation_supported'):
            return cache['observation_supported']
        obs, evidence = _probe_observation_columns(conn)
        if cache is not None:
            cache['observation_supported'] = obs
            cache['counter_evidence_supported'] = evidence
        return obs
    return value(conn, """select count(*) = 2 from pg_attribute
        where attrelid='atum_private.hermes_usage_keys'::regclass
        and attname in ('observed_micro_usd', 'observed_at') and not attisdropped""")


def counter_evidence_supported(conn):
    """0632's per-observation counter verdict may be absent, like 0522's cache: a
    worker can run before the migration or after its rollback. On real connections
    the probe is cached per connection and invalidated on UndefinedColumn."""
    if _is_cacheable_connection(conn):
        cache = _schema_cache(conn)
        if cache is not None and cache.get('counter_evidence_supported'):
            return cache['counter_evidence_supported']
        obs, evidence = _probe_observation_columns(conn)
        if cache is not None:
            cache['observation_supported'] = obs
            cache['counter_evidence_supported'] = evidence
        return evidence
    return value(conn, """select count(*) = 1 from pg_attribute
        where attrelid='atum_private.hermes_usage_keys'::regclass
        and attname = 'counter_state' and not attisdropped""")


def _is_undefined_column(exc):
    return getattr(exc, 'sqlstate', None) == '42703'


_OBSERVATION_UPDATE_SQL = """update atum_private.hermes_usage_keys
            set observed_micro_usd=%s, observed_at=clock_timestamp() where key_hash=%s"""


def record_observation(conn, key, usage, state=None):
    """Cache the last provider reading so the owner's balance can show the burn.

    Display only: settlement, limits and every money rule keep using `settled`,
    so a missing column degrades the balance and never the billing.

    With `state` (loaded under the key and row locks in this same transaction)
    and 0632 present, also record whether this exact reading passes settlement's
    counter check. The observation is written first; 0632's trigger clears any
    earlier verdict on that write, so the verdict below can only describe this
    reading, and both become visible at one commit.
    """
    if not observation_supported(conn):
        return
    verdict = None if state is None else (
        'decreased' if counter_regressed(state, str(usage)) else 'verified')
    micro_usage = units(str(usage))
    cached = _is_cacheable_connection(conn)
    if cached:
        try:
            with conn.transaction():
                conn.execute(_OBSERVATION_UPDATE_SQL, (micro_usage, key))
        except Exception as exc:
            if not _is_undefined_column(exc):
                raise
            cache = _schema_cache(conn)
            if cache is not None:
                cache.pop('observation_supported', None)
                cache.pop('counter_evidence_supported', None)
            return
        if verdict is not None and counter_evidence_supported(conn):
            try:
                with conn.transaction():
                    conn.execute('update atum_private.hermes_usage_keys set counter_state=%s where key_hash=%s',
                                 (verdict, key))
            except Exception as exc:
                if not _is_undefined_column(exc):
                    raise
                cache = _schema_cache(conn)
                if cache is not None:
                    cache.pop('counter_evidence_supported', None)
        return
    conn.execute(_OBSERVATION_UPDATE_SQL, (micro_usage, key))
    if verdict is not None and counter_evidence_supported(conn):
        conn.execute('update atum_private.hermes_usage_keys set counter_state=%s where key_hash=%s',
                     (verdict, key))


def funding_allowance(purpose, wallet, siblings, demand, config=BillingConfig()):
    """Partition one owner allowance; reserve chat first even before its tick."""
    exposure = sum(outstanding_headroom(d) for d in siblings)
    gateway = sum(d['gateway'] for d in siblings)
    remaining = max(0, config.allowance_micro_usd - sum(max(0, max(d['applied_limit'],
        d.get('sent_limit') or 0, units(d.get('raw_highwater', '0'))) - d['settled'])
        for d in siblings if not (d.get('final') and d.get('provider_disabled')
                                  and d.get('write_state') == 'idle')))
    video_share = min(config.video_allowance_micro_usd,
                      max(0, config.allowance_micro_usd-config.chat_floor_micro_usd))
    target = config.allowance_micro_usd - video_share if demand else config.allowance_micro_usd
    if purpose == 'video':
        if not demand:
            return 0
        target = video_share
        # Reserve the chat floor even when no chat key has been provisioned.
        # Existing/unknown chat exposure may exceed that floor during a lower.
        chat_floor = min(max(0, wallet-gateway), money(config.allowance_micro_usd-video_share))
        exposure = max(exposure, chat_floor)
    available = max(0, wallet-gateway-exposure)
    return min(target, remaining, int(Decimal(available) / RATES.protons_per_usd))


def outstanding_headroom(document):
    """Reserve paid capacity until settled, including unknown/lowering writes."""
    observed = units(document.get('raw_highwater', '0'))
    if document.get('final') and document.get('provider_disabled') and document.get('write_state') == 'idle':
        return money(max(0, observed - document['settled']))
    ceiling = max(document['applied_limit'], document.get('sent_limit') or 0, observed)
    return money(max(0, ceiling - document['settled']))


def guest_allowance(conn, payer, agent, contact, key, settled, allowance):
    ceiling = value(conn, 'select atum.guest_usage_ceiling(%s,%s,%s,%s)',
                    (payer,agent,contact,key))
    return min(allowance, max(0, int(ceiling or 0)-settled))


def stranger_allowance(conn, payer, agent, key, settled, allowance):
    ceiling = value(conn, 'select atum.stranger_usage_ceiling(%s,%s,%s)',
                    (payer, agent, key))
    return min(allowance, max(0, int(ceiling or 0)-settled))


def _json_value(raw):
    return json.loads(raw) if isinstance(raw, str) else raw


def load(conn, key, *, settling=False, config=BillingConfig()):
    # Lock order preserved: shared answering advisory lock -> exclusive wallet lock ->
    # key FOR UPDATE row lock. Consolidated from 12-13 sequential round-trips into 2.
    # Two independent LATERAL joins may be reordered. Materialize the
    # answering lock before invoking the wallet function on that row.
    record = conn.execute("""with answering as materialized (
            select k.payer, k.agent, k.audience_type, k.audience_scope_id,
                   pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||k.agent::text, 0)) as _l
            from atum_private.hermes_usage_keys k where k.key_hash=%s
        )
        select payer, agent, audience_type, audience_scope_id, atum_private.hermes_wallet_lock(payer)
        from answering""", (key,)).fetchone()
    if record is None:
        raise ValueError('unknown key')
    payer, agent, audience_type, audience_scope_id, raw_wallet = record
    ceiling_expr = 'select null'
    ceiling_args = ()
    if audience_type == 'guest':
        ceiling_expr = 'select atum.guest_usage_ceiling(%s,%s,%s,%s)'
        ceiling_args = (payer, agent, audience_scope_id, key)
    elif audience_type == 'stranger_pool':
        ceiling_expr = 'select atum.stranger_usage_ceiling(%s,%s,%s)'
        ceiling_args = (payer, agent, key)
    elif audience_type == 'company':
        ceiling_expr = 'select atum.company_usage_ceiling(%s,%s)'
        ceiling_args = (payer, agent)
    snapshot = conn.execute(f"""select k.state,
        k.purpose,
        atum_private.video_funding_current(%s),
        (select s.reason from atum_private.hermes_payer_stops s where s.payer=%s limit 1),
        extract(epoch from clock_timestamp())::bigint,
        coalesce((select jsonb_agg(sib.state) from atum_private.hermes_usage_keys sib
            where sib.payer=%s and sib.key_hash<>%s), '[]'::jsonb),
        coalesce((select jsonb_agg(jsonb_build_array(extract(epoch from u.created_at)::bigint, u.micro_protons))
            from atum_private.usage_overruns u
            where u.payer=%s and u.created_at>=clock_timestamp()-interval '30 days'
            and exists(select 1 from atum_private.hermes_usage_keys ku
                where ku.key_hash=u.key_hash
                and ku.purpose=case when k.purpose in ('chat','video') then k.purpose else 'chat' end)), '[]'::jsonb),
        ({ceiling_expr})
        from atum_private.hermes_usage_keys k
        where k.key_hash=%s
        for update of k""",
        (payer, payer, payer, key, payer, *ceiling_args, key)).fetchone()
    if snapshot is None:
        raise ValueError('unknown key')
    document, purpose, demand_raw, stop_reason, clock_raw, siblings_raw, losses_raw, ceiling = snapshot
    document = _json_value(document)
    state = replace(decode(document), purpose=purpose if purpose in ('chat', 'video') else 'chat')
    if (state.key_hash, state.payer, state.audience_type, state.audience_scope_id) != (key, str(payer), audience_type, str(audience_scope_id)):
        raise ValueError('key payer/audience binding mismatch')
    wallet = max(0, int(raw_wallet))
    documents = _json_value(siblings_raw) or []
    demand = demand_raw is True
    allowance = funding_allowance(state.purpose, wallet, documents, demand, config)
    stranger_disabled = False
    if audience_type == 'guest':
        allowance = min(allowance, max(0, int(ceiling or 0) - state.settled))
    elif audience_type == 'stranger_pool':
        if ceiling is None or int(ceiling) <= 0:
            allowance = 0
            stranger_disabled = True
        else:
            allowance = min(allowance, max(0, int(ceiling) - state.settled))
    elif audience_type == 'company':
        # Company turns have no parallel financial reservation. Their one active
        # receipt bounds the ordinary cumulative provider allowance per task.
        allowance = min(allowance, max(0, int(ceiling or 0) - state.settled))

    wallet = max(0, wallet - sum((observed_unsettled if settling else outstanding_headroom)(d) + d['gateway'] for d in documents))
    losses = _json_value(losses_raw) or []
    # Persisted wallet is a cache. Only the native ledger can fund a raise.
    if stop_reason:
        disable_reason = stop_reason
    elif stranger_disabled:
        disable_reason = state.disable_reason if state.disable_reason not in (None, 'wallet_empty') else 'stranger_pool_disabled'
    elif state.disable_reason in ('wallet_empty', 'stranger_pool_disabled'):
        disable_reason = None
    else:
        disable_reason = state.disable_reason
    clock = int(clock_raw)
    return replace(state, clock=clock, wallet=wallet, gateway=0 if state.purpose == 'video' else min(state.gateway, wallet),
                   allowance_micro_usd=allowance,
                   disable_reason=disable_reason,
                   losses=tuple(Loss(int(at), int(amount)) for at, amount in losses),
                   desired_rev=state.desired_rev + int(wallet != state.wallet or disable_reason != state.disable_reason))


_ORIGINAL_LOAD = load


def enroll(conn, key, payer, agent, *, purpose="chat", audience_type="owner", audience_scope_id=None):
    """Explicit trusted coordinator enrollment, after the G12 handover."""
    if not re.fullmatch('[a-f0-9]{64}', key) or audience_type not in ('owner','company','guest','stranger_pool'):
        raise ValueError('invalid key hash or audience')
    scope = audience_scope_id if audience_type in ('guest','stranger_pool') else payer
    if scope is None or audience_type in ('guest','stranger_pool') and purpose != 'chat':
        raise ValueError('scoped pool requires chat purpose and scope id')
    if audience_type == 'stranger_pool' and str(scope) != str(agent):
        raise ValueError('stranger pool scope must match agent')
    with locked(conn, key), conn.transaction():
        if audience_type == 'guest' and value(conn, 'select exists(select 1 from atum_private.guest_contacts where id=%s and owner=%s and agent=%s and enabled)', (scope,payer,agent)) is not True:
            raise ValueError('guest contact not configured')
        if audience_type == 'stranger_pool' and value(conn, "select exists(select 1 from atum_private.agent_public_access where agent=%s and owner=%s and audience_mode in ('anyone_requests','anyone_front_desk') and stranger_monthly_micro_usd>0)", (agent,payer)) is not True:
            raise ValueError('stranger pool not configured')
        if audience_type == 'company' and value(conn, 'select atum.company_bot_key_ready(%s,%s)', (payer,agent)) is not True:
            raise ValueError('company bot not configured')
        value(conn, "select pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||%s,0))", (str(agent),))
        require_running_runtime(conn, payer, agent, purpose)
        loss = value(conn, "select coalesce(sum(u.micro_protons),0) from atum_private.usage_overruns u join atum_private.hermes_usage_keys k using(key_hash) where u.payer=%s and k.purpose='chat' and u.created_at>=clock_timestamp()-interval '30 days'", (payer,))
        stopped = value(conn, 'select exists(select 1 from atum_private.hermes_payer_stops where payer=%s)', (payer,))
        if stopped or loss >= 405000000000:
            raise ValueError('owner_loss_review_required')
        wallet = max(0, int(value(conn, "select atum_private.hermes_wallet_lock(%s)", (payer,))))
        state = State(str(payer), audience_type, str(scope), key, wallet, purpose=purpose, gateway=0 if purpose == 'video' or audience_type in ('company','guest','stranger_pool') else min(2_000_000_000, wallet))
        conn.execute('insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose) values(%s,%s,%s,%s,%s,%s::jsonb,%s) on conflict(key_hash) do nothing',
                     (key, payer, agent, audience_type, scope, json.dumps(asdict(state)),purpose))
        binding = conn.execute('select payer,agent,audience_type,audience_scope_id from atum_private.hermes_usage_keys where key_hash=%s', (key,)).fetchone()
        if tuple(map(str, binding)) != (str(payer),str(agent),audience_type,str(scope)):
            raise ValueError('key enrollment conflict')
        conn.execute('insert into atum_private.hermes_cap_outbox(key_hash,payer,audience_type,audience_scope_id) values(%s,%s,%s,%s) on conflict do nothing', (key, payer, audience_type, scope))


def _usage_model_charge_supported(conn):
    cache = _schema_cache(conn)
    if cache is not None and cache.get('usage_model_charge') is True:
        return True
    supported = bool(value(conn, "select position('usage_model' in prosrc)>0 from pg_proc where oid='ledger.charge(uuid,bigint,text,text,text)'::regprocedure"))
    if supported and cache is not None:
        cache['usage_model_charge'] = True
    return supported


def _provision_writes_available(conn):
    cache = _schema_cache(conn)
    if cache is not None and cache.get('provision_writes_available') is True:
        return True
    available = bool(value(conn, "select to_regclass('atum_private.hermes_provision_writes') is not null"))
    if available and cache is not None:
        cache['provision_writes_available'] = True
    return available


def settlement(conn, key, usage, at=None, *, final=False, fault=lambda: None):
    with locked(conn, key), conn.transaction():
        state = load(conn, key, settling=True)
        at = state.clock
        if not _usage_model_charge_supported(conn):
            raise RuntimeError('usage_model charge lineage lost')
        result, audit = settle(state, usage, at, final=final)
        audit['mode'] = 'ledger'
        if state.hold and result.hold is None:
            value(conn, 'select ledger.release(%s,%s)', (state.hold.id, 'hermes-priority:' + state.hold.id))
            if state.hold.kind == 'gateway_refill':
                finish_refill_receipt(conn, key, state.hold.id, dict(result.completed_debits)[state.hold.id])
        debit = audit.get('debit_micro_protons', 0)
        operation = None
        if debit:
            operation = value(conn, 'select ledger.charge(%s,%s,\'usage_model\',%s,%s)->>\'operation\'',
                              (state.payer, debit, key, 'hermes:' + key + ':' + str(result.settled)))
        fault()  # Native harness injects a crash after debit, before state/outbox.
        absorbed = audit.get('absorbed_micro_protons', 0)
        daily = value(conn, "select coalesce(sum(micro_protons),0) from atum_private.usage_overruns where created_at>=date_trunc('day',clock_timestamp() at time zone 'UTC') at time zone 'UTC'")
        audit['page_required'] = bool(result.disable_reason in LOSS_STOPS or daily + absorbed >= 202500000000)
        save(conn, result)
        conn.execute("update atum_private.hermes_usage_keys set last_usage_at=case when %s then clock_timestamp() else last_usage_at end, retired_at=case when %s then coalesce(retired_at,clock_timestamp()) else retired_at end where key_hash=%s", (result.settled>state.settled,result.final,key))
        if audit['event'] == 'settlement':
            conn.execute('insert into atum_private.hermes_usage_receipts values(%s,%s,%s,%s,%s,%s::jsonb,%s,clock_timestamp()) on conflict(key_hash,usage_micro_usd) do nothing',
                         (key, result.settled, state.payer, state.audience_type, state.audience_scope_id, json.dumps(audit), operation))
            absorbed = audit['absorbed_micro_protons']
            if absorbed:
                conn.execute('insert into atum_private.usage_overruns(key_hash,usage_micro_usd,payer,audience_type,audience_scope_id,micro_protons) values(%s,%s,%s,%s,%s,%s)',
                             (key, result.settled, state.payer, state.audience_type, state.audience_scope_id, absorbed))
        # Settlement normally changes no cap. Wake only for a loss/reserve change.
        if result.disable_reason != state.disable_reason or result.absorbed != state.absorbed:
            conn.execute('update atum_private.hermes_cap_outbox set revision=revision+1 where key_hash=%s', (key,))
        return audit


def validate_observation(key, data):
    if data['hash'] != key or type(data['disabled']) is not bool:
        raise ValueError('invalid provider key observation')
    return (None if data.get('limit_reset') is not None or data['limit'] is None else units(str(data['limit']))), data['disabled']


def observe(state, observed, disabled):
    if observed is None:
        # Never trust a cleared/resetting limit. Persist emergency disable intent
        # before returning to the existing bounded writer.
        return replace(state, disable_reason=state.disable_reason if state.disable_reason in LOSS_STOPS else 'provider_limit_drift', provider_disabled=disabled,
                       write_state='idle', sent_limit=None, sent_rev=None)
    if state.disable_reason == 'provider_limit_drift':
        state = replace(state, disable_reason=None)
    return readback(state, observed, disabled)


def _needs_write(state, at, general_budget):
    """Pure fast-path predicate mirroring begin_write() so no-op ticks skip the
    global hermes.write_budget advisory lock and 5 aggregate scans."""
    target = limit(state, at)
    disabling = state.disable_reason is not None and not state.provider_disabled
    if not disabling and target == state.applied_limit and state.provider_disabled == bool(state.disable_reason):
        return False
    if not disabling and at - state.last_write_at < 10:
        return False
    if target > state.applied_limit and not general_budget and not disabling:
        return False
    return True


def _drain(conn, key, provider, at=None, *, general_budget=True, config=BillingConfig(), _already_locked=False):
    lock_ctx = nullcontext() if _already_locked else locked(conn, key)
    with lock_ctx:
        with conn.transaction():
            state = load(conn, key, config=config)
            effective_at = state.clock if at is None else at
            if state.write_state != 'idle':
                # in_flight survived a process crash. Both cases require readback.
                observed, disabled = validate_observation(key, provider.read(key))
                state = observe(state, observed, disabled)
            if state.provider_disabled and (state.final or state.disable_reason):
                save(conn, state)
                conn.execute('update atum_private.hermes_cap_outbox set delivered=revision where key_hash=%s',(key,))
                return None, state
            if state.final and not state.provider_disabled:
                state = replace(state, disable_reason=state.disable_reason or 'retired')
            if not _needs_write(state, effective_at, general_budget):
                state, _ = begin_write(state, effective_at, general_budget=general_budget)
                save(conn, state)
                return None, state
            active = value(conn, "select exists(select 1 from atum_private.agent_runtime r join atum_private.hermes_usage_keys k on k.payer=r.owner and ((k.purpose='video' and atum_private.video_funding_current(k.payer)) or (k.purpose='chat' and k.agent=r.agent)) where k.key_hash=%s and r.runtime='hermes' and r.state='active')", (key,))
            if not active and limit(state, state.clock) > state.applied_limit and not state.disable_reason:
                save(conn, state)
                return None, state
            conn.execute("delete from atum_private.hermes_key_writes where created_at < clock_timestamp()-interval '2 days'")
            # Budget includes attempts with unknown outcomes. Disable capacity is
            # held back for lowers/disables after general raises stop.
            value(conn, "select pg_advisory_xact_lock(hashtextextended('hermes.write_budget',0))")
            key_writes = value(conn, "select count(*) from atum_private.hermes_key_writes where created_at>=date_trunc('day',clock_timestamp() at time zone 'UTC') at time zone 'UTC'")
            count = key_writes
            if _provision_writes_available(conn):
                count += value(conn, "select coalesce(sum(writes),0) from atum_private.hermes_provision_writes where created_at>=date_trunc('day',clock_timestamp() at time zone 'UTC') at time zone 'UTC'")
            total_loss = value(conn, "select coalesce(sum(u.micro_protons),0) from atum_private.usage_overruns u where u.created_at>=date_trunc('day',clock_timestamp() at time zone 'UTC') at time zone 'UTC'")
            owner_loss = value(conn, "select exists(select 1 from atum_private.usage_overruns u join atum_private.hermes_usage_keys k using(key_hash) where u.payer=%s and u.created_at>=date_trunc('day',clock_timestamp() at time zone 'UTC') at time zone 'UTC')", (state.payer,))
            hourly = value(conn, "select count(*) from atum_private.hermes_key_writes where key_hash=%s and created_at>=clock_timestamp()-interval '1 hour'", (key,))
            # 360 raise attempts/key/hour at the existing ten-second floor.
            # Emergency disables retain priority over ordinary capacity.
            if hourly >= 360 and limit(state, state.clock) > state.applied_limit and not state.disable_reason:
                return None, state
            previous_limit = state.applied_limit
            state, request = begin_write(state, effective_at, general_budget=general_budget and count<DAILY_RAISE_BUDGET and not (total_loss>=2025000000000 and owner_loss))
            if request and count >= (10000 if request['disabled'] or request['limit_micro_usd'] < previous_limit else DAILY_RAISE_BUDGET):
                return None, state
            sent_revision = value(conn, 'select revision from atum_private.hermes_cap_outbox where key_hash=%s', (key,))
            if request:
                conn.execute('insert into atum_private.hermes_key_writes(key_hash,payer,audience_type,audience_scope_id,disabled) values(%s,%s,%s,%s,%s)',
                             (key,state.payer,state.audience_type,state.audience_scope_id,request['disabled']))
            save(conn, state)
        if request is None:
            return None, state
        # Report only booked attempts, after committing the budget reservation.
        # Report the highest threshold reached, including provisioning in the
        # shared budget and retaining the key-write count as its own field.
        daily_writes = count + 1
        if daily_writes >= DAILY_RAISE_BUDGET * 50 // 100:
            threshold = 80 if daily_writes >= DAILY_RAISE_BUDGET * 80 // 100 else 50
            log.warning(json.dumps(dict(event='hermes_raise_budget', threshold_percent=threshold,
                                        key_writes_today_utc=key_writes + 1, shared_writes_today_utc=daily_writes,
                                        daily_raise_budget=DAILY_RAISE_BUDGET)))
        try:
            data = provider.write(key, request['limit_micro_usd'], request['disabled'])
            observed, disabled = validate_observation(key, data)
        except Exception:
            with conn.transaction():
                save(conn, write_result(state, confirmed=False))
            raise
        with conn.transaction():
            state = observe(state, observed, disabled)
            save(conn, state)
            conn.execute('update atum_private.hermes_cap_outbox set delivered=greatest(delivered,%s) where key_hash=%s', (sent_revision,key))
        return request, state


def drain(conn, key, provider, at=None, *, general_budget=True, config=BillingConfig()):
    return _drain(conn, key, provider, at, general_budget=general_budget, config=config)[0]


_ORIGINAL_DRAIN = drain


_READ_WIDTH = 8


def _prefetch_reads(keys, provider):
    """Bounded-concurrency OpenRouter read prefetch before the serial DB pass.

    Per-key failures are caught and omitted so sibling keys keep their prefetched
    observations while the failed key falls back to live provider.read inside tick().
    """
    if len(keys) <= 1:
        return {}

    def _read_one(key):
        try:
            return key, provider.read(key)
        except Exception:
            return key, None

    prefetched = {}
    with ThreadPoolExecutor(max_workers=min(_READ_WIDTH, len(keys))) as pool:
        for key, data in pool.map(_read_one, keys):
            if data is not None:
                prefetched[key] = data
    return prefetched


def _ready_reads(rows, provider):
    # Bound the age and memory of observations. Never wait for the entire
    # fleet before servicing the first (possibly emergency) cap change.
    for start in range(0, len(rows), _READ_WIDTH):
        batch = rows[start:start + _READ_WIDTH]
        started = time.monotonic()
        reads = _prefetch_reads([key for key, _ in batch], provider)
        for key, version in batch:
            yield key, (version, started, reads[key]) if key in reads else None


def tick(conn, key, provider, at=None, *, config=BillingConfig(), _prefetched_read=None):
    """Read → settle → raise; invoke recent-use keys every config.poll_seconds."""
    with locked(conn, key):
        with conn.transaction():
            state = load(conn, key, config=config)
            clock = state.clock if at is None else at
            if state.audience_type in ('guest', 'stranger_pool'):
                from .guest_billing import reconcile_month
                reconcile_month(conn, key, clock)
        if state.hold and clock-state.hold.at >= 600:
            complete_debit(conn, key, state.hold.id, state.raw_highwater, clock)
        if state.gateway_holds:
            stale = conn.execute("select hold::text from atum_private.hermes_consumer_holds where key_hash=%s and created_at <= to_timestamp(%s)-interval '10 minutes'", (key, clock)).fetchall()
            for (hold,) in stale:
                if hold in dict(state.gateway_holds):
                    gateway_complete(conn, key, hold, release=True)
        # Idle alone cannot rule out a complete write or a newer settlement
        # between due_keys and this lock. Only reuse the same row version.
        data = None
        if _prefetched_read is not None and state.write_state == 'idle':
            version, started, reading = _prefetched_read
            if (value(conn, 'select xmin::text from atum_private.hermes_usage_keys where key_hash=%s', (key,)) == version
                    and time.monotonic() - started < config.poll_seconds):
                data = reading
        if data is None:
            data = provider.read(key)
        observed, disabled = validate_observation(key, data)
        with conn.transaction():
            loaded = load(conn, key, config=config)
            state = observe(loaded, observed, disabled)
            save(conn, state)
            record_observation(conn, key, data['usage'], loaded)
            pending = value(conn, 'select revision>delivered from atum_private.hermes_cap_outbox where key_hash=%s', (key,))
        # Debit wakeups, losses and counter decreases must reconcile immediately.
        # Otherwise wait until one step of the issued allowance is used.
        drift = state.disable_reason == 'provider_limit_drift'
        due = replenishment_due(state, data['usage'], config)
        needs_settlement = bool(
            due or pending or state.final or state.disable_reason
            or Decimal(str(data['usage'])) < Decimal(state.raw_highwater)
            or sum(loss.micro_protons for loss in state.losses) >= money(10*MICRO)
        )
        if needs_settlement:
            audit = settlement(conn, key, str(data['usage']), at)
            with conn.transaction():
                state = load(conn, key, config=config)
                save(conn, replace(state, allowance_micro_usd=min(state.allowance_micro_usd, config.allowance_micro_usd)))
        else:
            audit = dict(event='poll', payer=state.payer)
            if state.allowance_micro_usd > config.allowance_micro_usd:
                with conn.transaction():
                    state = load(conn, key, config=config)
                    save(conn, replace(state, allowance_micro_usd=min(state.allowance_micro_usd, config.allowance_micro_usd)))
        try:
            if request_gateway_refill is _ORIGINAL_REQUEST_GATEWAY_REFILL:
                request_gateway_refill(conn, key, at=clock, _loaded_state=state)
            else:
                request_gateway_refill(conn, key, at=clock)
        except Exception as exc:
            # The refill's transaction rolled back. Recompute/write the current
            # ledger-backed cap anyway; never let optional allocation work mute
            # a lower/disable. Only the exception class is safe to report.
            audit['gateway_refill_error'] = type(exc).__name__
        if drain is _ORIGINAL_DRAIN:
            _, state = _drain(conn, key, provider, at, config=config, _already_locked=True)
        else:
            drain(conn, key, provider, at, config=config)
            with conn.transaction():
                state = load(conn, key, config=config)
        if state.hold and clock-state.hold.at >= 30:
            data = provider.read(key)  # usage is read AFTER the confirmed lower
            validate_observation(key, data)
            complete_debit(conn, key, state.hold.id, str(data['usage']), clock)
        audit['provider_limit_retry'] = drift
        audit['owner_notice'] = value(conn, 'select atum.hermes_wallet_notice(%s,false)', (key,))
        audit['wallet_notice'] = 'add_protons' if state.wallet-reserve(state,state.clock)-state.gateway <= 0 and not state.final else None
        return audit


def start_debit(conn, key, amount, request_id, at=None, *, refill=False, operation=None):
    """Hold first. The native ledger and core hold share one durable identity."""
    at = db_clock(conn) if at is None else at
    with locked(conn, key), conn.transaction():
        state = load(conn, key)
        if refill:
            if state.purpose == 'video':
                raise ValueError('video keys do not use gateway earmarks')
            if operation is not None or not isinstance(request_id, str) or not 1 <= len(request_id) <= 120:
                raise ValueError('invalid refill identity or consumer operation')
            if type(amount) is not int or amount <= 0:
                raise ValueError('refill amount must be positive integer micro-Protons')
            if not gateway_refill_available(conn):
                raise ValueError('gateway_refill_schema_pending')
            receipt = conn.execute('select hold::text,amount from atum_private.hermes_gateway_refills where key_hash=%s and request_id=%s',
                                   (key, request_id)).fetchone()
            if receipt:
                if receipt[1] != amount:
                    raise ValueError('refill replay conflict')
                return receipt[0]
            active = value(conn, "select exists(select 1 from atum_private.agent_runtime where owner=%s and exists(select 1 from atum_private.hermes_usage_keys k where k.key_hash=%s and ((k.purpose='video' and atum_private.video_funding_current(k.payer)) or (k.purpose='chat' and k.agent=agent_runtime.agent))) and runtime='hermes' and state='active')", (state.payer, key))
            if not active:
                raise ValueError('hermes_runtime_required')
            # Validate against W before creating the real hold (load() thereafter
            # excludes it). Native hold + receipt + transition commit together.
            open_debit(state, request_id, amount, at, refill=True)
            hold = value(conn, "select ledger.hold(%s,%s,'usage',%s)->>'hold'",
                         (state.payer, amount, 'hermes-refill:' + key + ':' + request_id))
            conn.execute('insert into atum_private.hermes_gateway_refills(key_hash,request_id,hold,amount,payer,audience_type,audience_scope_id) values(%s,%s,%s,%s,%s,%s,%s)',
                         (key, request_id, hold, amount, state.payer, state.audience_type, state.audience_scope_id))
            save(conn, open_debit(state, hold, amount, at, refill=True))
            return hold
        operation = consumer_operation(operation)
        if operation['kind'] == 'agent_seat_cron' and state.hold is None:
            # The cron fee may need the whole wallet. Retire only the portion
            # of exclusive gateway allocation needed by this lower-first hold.
            state = replace(state, gateway=min(state.gateway, max(0, state.wallet-amount)))
        hold = value(conn, "select ledger.hold(%s,%s,%s,%s)->>'hold'",
                     (state.payer, amount, 'purchase' if operation['kind']=='purchase' else 'usage', 'hermes-debit:' + request_id))
        bind_consumer(conn, key, hold, operation)
        result = open_debit(state, hold, amount, at, refill=refill)
        save(conn, result)
        return hold


def gateway_refill_available(conn):
    cache = _schema_cache(conn)
    if cache is not None and cache.get('gateway_refill_available') is True:
        return True
    available = bool(value(conn, "select to_regclass('atum_private.hermes_gateway_refills') is not null"))
    if available and cache is not None:
        cache['gateway_refill_available'] = True
    return available


def _refill_eligible(state):
    if state.audience_type in ('company', 'guest', 'stranger_pool') or state.purpose == 'video' or state.final or state.disable_reason or state.hold or state.write_state != 'idle':
        return False
    if state.gateway >= GATEWAY_REFILL_BELOW or state.wallet - state.gateway < GATEWAY_TARGET - state.gateway:
        return False
    return True


def request_gateway_refill(conn, key, *, at=None, _loaded_state=None):
    """The billing tick queues exhausted G through the existing single writer.

    A short wallet simply waits for funding. A pending hold is resumed, never
    duplicated; gateway_use still refuses amounts not yet confirmed into G.
    """
    if _loaded_state is not None and not _refill_eligible(_loaded_state):
        return None
    with locked(conn, key), conn.transaction():
        state = load(conn, key)
        if not _refill_eligible(state):
            return None
        if not gateway_refill_available(conn):
            return None
        active = value(conn, "select exists(select 1 from atum_private.agent_runtime r join atum_private.hermes_usage_keys k on k.payer=r.owner and ((k.purpose='video' and atum_private.video_funding_current(k.payer)) or (k.purpose='chat' and k.agent=r.agent)) where k.key_hash=%s and r.runtime='hermes' and r.state='active')", (key,))
        if not active:
            return None
        return start_debit(conn, key, GATEWAY_TARGET-state.gateway,
                           'auto:' + str(state.desired_rev), at, refill=True)


_ORIGINAL_REQUEST_GATEWAY_REFILL = request_gateway_refill


def finish_refill_receipt(conn, key, hold, outcome):
    conn.execute('update atum_private.hermes_gateway_refills set outcome=%s where key_hash=%s and hold=%s and outcome is null',
                 (outcome, key, hold))


def complete_debit(conn, key, hold_id, usage, at=None):
    at = db_clock(conn) if at is None else at
    with locked(conn, key), conn.transaction():
        state = load(conn, key)
        active = value(conn, "select exists(select 1 from atum_private.agent_runtime r join atum_private.hermes_usage_keys k on k.payer=r.owner and ((k.purpose='video' and atum_private.video_funding_current(k.payer)) or (k.purpose='chat' and k.agent=r.agent)) where k.key_hash=%s and r.runtime='hermes' and r.state='active')", (key,))
        if state.hold and state.hold.id == hold_id and state.hold.kind == 'gateway_refill' and not active:
            result, outcome = cancel_debit(state, 'refused_retired', at)
        else:
            result, outcome = finish_debit(state, usage, at, hold_id=hold_id)
        if outcome.startswith('waiting'):
            save(conn, result)
            return outcome
        if state.hold is None or state.hold.id != hold_id:
            return outcome  # already committed
        # Release and invoke the native operation in the same locked transaction.
        # Both priority and ordinary completion preserve its native attribution.
        operation = (value(conn, 'select operation from atum_private.hermes_consumer_holds where hold=%s', (hold_id,))
                     if state.hold.kind != 'gateway_refill' else None)
        value(conn, 'select ledger.release(%s,%s)', (hold_id, 'hermes-debit-release:' + hold_id))
        if result.settled > state.settled:
            save(conn, replace(state, hold=None, wallet=state.wallet + state.hold.amount))
            settlement(conn, key, usage, at)
        if outcome == 'charged':
            execute_consumer(conn, state.payer, state.hold.amount, hold_id, operation)
        if state.hold.kind == 'gateway_refill':
            # A native clawback may have made W negative while the hold was
            # pending. Its release repays that debt first, not a fictional G.
            wallet = max(0, int(value(conn, 'select atum_private.hermes_wallet_lock(%s)', (state.payer,))))
            gateway = result.gateway
            if outcome == 'refilled' and gateway > wallet:
                outcome = 'refused_insufficient'
                gateway = min(state.gateway, wallet)
                result = replace(result, completed_debits=result.completed_debits[:-1] + ((hold_id, outcome),))
            result = replace(result, wallet=wallet, gateway=min(gateway, wallet))
        if state.hold.kind == 'gateway_refill':
            finish_refill_receipt(conn, key, hold_id, outcome)
        save(conn, result)
        return outcome


def gateway_use(conn, key, amount, request_id, *, operation=None):
    with locked(conn, key), conn.transaction():
        state = load(conn, key)
        hold = value(conn, "select ledger.hold(%s,%s,'usage',%s)->>'hold'",
                     (state.payer, amount, 'hermes-gateway:' + request_id))
        bind_consumer(conn, key, hold, consumer_operation(operation))
        save(conn, gateway_hold(state, hold, amount))
        return hold


def gateway_complete(conn, key, hold_id, *, release=False):
    with locked(conn, key), conn.transaction():
        state = load(conn, key)
        if hold_id in state.completed_gateway:
            return
        amount = dict(state.gateway_holds)[hold_id]
        result = gateway_finish(state, hold_id, release=release)
        if release:
            value(conn, 'select ledger.release(%s,%s)', (hold_id, 'hermes-gateway-release:' + hold_id))
        else:
            operation = value(conn, 'select operation from atum_private.hermes_consumer_holds where hold=%s', (hold_id,))
            value(conn, 'select ledger.release(%s,%s)', (hold_id, 'hermes-gateway-release:' + hold_id))
            execute_consumer(conn, state.payer, amount, hold_id, operation)
        save(conn, result)


def consumer_operation(operation):
    operation = dict(operation or {'kind': 'usage_embedding'})
    if operation['kind'] not in {'usage_pet', 'usage_embedding', 'agent_hire', 'agent_hire_renewal',
                                  'company_member_transfer', 'purchase', 'agent_seat_cron'}:
        raise ValueError('unsupported consumer operation')
    if operation['kind'] in {'company_member_transfer', 'purchase'} and not operation.get('destination'):
        raise ValueError('consumer destination required')
    return operation


def bind_consumer(conn, key, hold, operation):
    conn.execute('insert into atum_private.hermes_consumer_holds(hold,key_hash,operation) values(%s,%s,%s::jsonb) on conflict do nothing',
                 (hold, key, json.dumps(operation)))
    stored = value(conn, 'select operation from atum_private.hermes_consumer_holds where hold=%s and key_hash=%s', (hold,key))
    if stored != operation:
        raise ValueError('consumer replay conflict')


def execute_consumer(conn, payer, amount, hold, operation):
    kind = operation['kind']
    identity = 'hermes-consumer:' + hold
    if kind == 'agent_seat_cron':
        value(conn, 'select atum_private.hermes_renew_seat(%s,%s,%s,%s)',
              (operation['key'], operation['seat'], operation['period'], amount))
    elif kind == 'company_member_transfer':
        if amount % 1_000_000:
            raise ValueError('company funding requires whole Protons')
        value(conn, 'select atum.company_wallet_fund_from_member(%s,%s,%s::jsonb)',
              (payer, operation['destination'], json.dumps(dict(schemaVersion=2, requestId=hold, protons=amount//1_000_000))))
    elif kind == 'agent_hire_renewal' and operation.get('assistant'):
        value(conn, 'select atum.agent_hire_renew(%s,%s,%s)', (payer, operation['assistant'], hold))
    elif kind == 'purchase':
        purchase = value(conn, "select ledger.hold(%s,%s,'purchase',%s)->>'hold'", (payer, amount, identity))
        value(conn, 'select ledger.settle_purchase(%s,%s,%s,%s)',
              (purchase, operation['destination'], operation.get('reference', hold), identity))
    else:
        value(conn, 'select ledger.charge(%s,%s,%s,%s,%s)',
              (payer, amount, kind, operation.get('reference', hold), identity))


def renew_due_seats(conn, key, at=None):
    """Queue one due cron seat through the same committed lower-first hold.

    A pending hold survives worker restarts. tick() confirms the lower, reads
    usage, and completes the exact native seat period and fee atomically.
    """
    import uuid
    with locked(conn, key):
        with conn.transaction():
            state = load(conn, key)
            if state.final or state.disable_reason or state.hold:
                return
            seats = value(conn, 'select atum_private.hermes_due_seats(%s)', (key,))
        if not seats:
            return
        seat = seats[0]
        if state.wallet < seat['amount']:
            value(conn, 'select atum_private.hermes_seat_shortfall(%s,%s)', (key, seat['seat']))
            return
        operation = dict(kind='agent_seat_cron', key=key, **seat)
        # A new reservation may be needed after a released/expired attempt.
        # The native seat-period key remains the actual debit identity.
        start_debit(conn, key, seat['amount'], 'seat-cron:' + str(uuid.uuid4()),
                    at, operation=operation)


def mark_account_deletion_key_verified(conn, key):
    conn.execute(
        'update atum_private.hermes_usage_keys set account_deletion_verified_at=clock_timestamp() where key_hash=%s',
        (key,),
    )


def retire(conn, key, provider, reason='rotation', at=None):
    """Disable, read back, resolve holds and final-settle before releasing the fence."""
    with locked(conn, key):
        with conn.transaction():
            state = load(conn, key)
            if reason == 'account_deleted' and state.final and state.provider_disabled:
                try:
                    data = provider.read(key)
                except HTTPError as exc:
                    if exc.code != 404:
                        raise
                    exc.close()
                    mark_account_deletion_key_verified(conn, key)
                    return
                except httpx.HTTPStatusError as exc:
                    if exc.response.status_code != 404:
                        raise
                    mark_account_deletion_key_verified(conn, key)
                    return
                observed, disabled = validate_observation(key, data)
                if disabled:
                    mark_account_deletion_key_verified(conn, key)
                    return
                # Keep final settlement history while reconciling provider drift.
                save(conn, replace(observe(state, observed, disabled), disable_reason=reason))
            elif not state.final:
                save(conn, replace(state, disable_reason=state.disable_reason or reason))
        drain(conn, key, provider, at)
        data = provider.read(key)
        observed, disabled = validate_observation(key, data)
        if not disabled:
            raise ValueError('retirement requires confirmed disable')
        with conn.transaction():
            state = readback(load(conn, key), observed, disabled)
            if state.hold:
                value(conn, 'select ledger.release(%s,%s)', (state.hold.id, 'hermes-retire:' + state.hold.id))
                if state.hold.kind == 'gateway_refill':
                    finish_refill_receipt(conn, key, state.hold.id, 'refused_retired')
                state = replace(state, hold=None, completed_debits=state.completed_debits + ((state.hold.id, 'refused_retired'),))
            save(conn, state)
            for hold, _ in state.gateway_holds:
                gateway_complete(conn, key, hold, release=True)
            state = load(conn, key)
            save(conn, replace(state, gateway=0))
            result = settlement(conn, key, str(data['usage']), at, final=True)
            if reason == 'account_deleted':
                mark_account_deletion_key_verified(conn, key)
            return result


def rotate(conn, key, new_key, provider, at=None):
    payer, agent, purpose, audience = conn.execute('select payer,agent,purpose,audience_type from atum_private.hermes_usage_keys where key_hash=%s', (key,)).fetchone()
    if audience in ('guest','stranger_pool'):
        raise ValueError('guest/stranger rotation requires month reconciliation')
    retire(conn, key, provider, 'rotation', at)
    enroll(conn, new_key, payer, agent, purpose=purpose, audience_type=audience)


def page_once(conn, event, key):
    """Durable reason/key/day deduplication survives scheduler restarts."""
    if event == 'hermes_money_page_required':
        reason=value(conn,"select state->>'disable_reason' from atum_private.hermes_usage_keys where key_hash=%s",(key,))
        event += ':' + (reason if reason in LOSS_STOPS else 'platform_daily_loss')
    return conn.execute('insert into atum_private.hermes_billing_pages(event,key_hash) values(%s,%s) on conflict do nothing returning key_hash',
                        (event, key)).fetchone() is not None


def due_keys(conn, config=BillingConfig()):
    # Reads do not spend the write budget. Every live key stays fast; a
    # confirmed retired key is reconciled hourly for 30 days, then leaves polling.
    return conn.execute("""select k.key_hash, k.xmin::text from atum_private.hermes_usage_keys k
      join atum_private.hermes_cap_outbox o using(key_hash)
      where (k.retired_at is null or k.retired_at>clock_timestamp()-interval '30 days')
      and (o.revision>o.delivered or k.last_polled_at is null or
        k.last_polled_at <= clock_timestamp()-case
          when k.retired_at is not null and (k.state->>'final')::boolean is true
          then interval '1 hour' else make_interval(secs=>%s) end)
      order by k.purpose asc,(k.state->>'disable_reason') is null,k.key_hash""", (config.poll_seconds,)).fetchall()


def main():
    """One-shot or continuous billing job; recent-use cadence defaults to 15s."""
    import argparse
    import os
    import psycopg
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dsn-env', required=True)
    parser.add_argument('--management-token-env', required=True)
    parser.add_argument('--config', required=True, help='billing-job JSON config (no secrets)')
    parser.add_argument('--sealing-key-file', help='gateway-only 32-byte sealing key')
    parser.add_argument('--models-directory', default='/app/atum')
    parser.add_argument('--guest-model', help='single approved model through Atum for enabled guest contacts')
    parser.add_argument('--loop', action='store_true', help='poll continuously at the configured cadence')
    args = parser.parse_args()
    with open(args.config) as source:
        config = BillingConfig(**json.load(source))
    dsn = os.environ[args.dsn_env]
    connection_options = psycopg.conninfo.conninfo_to_dict(dsn)
    if str(connection_options.get('port', '5432')) == '6543':
        raise ValueError('billing requires direct or session-mode DSN')
    with OpenRouterManagement(os.environ[args.management_token_env]) as provider:
        custody = None
        if args.sealing_key_file:
            from .model_key import Custody
            custody = Custody(Path(args.sealing_key_file).read_bytes())
        from .chat_key_policy import attestation_loop, configured_sweep
        policy_stop = None
        if args.loop:
            import threading
            policy_stop = threading.Event()
            threading.Thread(target=attestation_loop, args=(dsn, provider,
                args.models_directory, policy_stop), daemon=True).start()
        conn_ctx = None
        conn = None
        refill_checked = False
        company_turns = False
        db_errors = tuple(
            err for err in (
                getattr(psycopg, 'OperationalError', None),
                getattr(psycopg, 'InterfaceError', None),
            )
            if isinstance(err, type) and issubclass(err, BaseException)
        )

        def close_conn():
            nonlocal conn_ctx, conn
            if conn_ctx is not None:
                try:
                    conn_ctx.__exit__(None, None, None)
                except Exception:
                    pass
                conn_ctx = None
                conn = None

        try:
            retries = {}
            while True:
                try:
                    if conn is None or getattr(conn, 'closed', False) is True or getattr(conn, 'broken', False) is True:
                        close_conn()
                        conn_ctx = psycopg.connect(dsn, **BILLING_CONNECTION)
                        conn = conn_ctx.__enter__()
                        if not refill_checked:
                            refill_checked = True
                            if not gateway_refill_available(conn):
                                print(json.dumps(dict(event='hermes_gateway_refill_schema_pending')))
                        if not args.loop:
                            configured_sweep(conn, provider, args.models_directory)
                        company_turns = value(conn, "select to_regprocedure('atum_private.s2_company_turn_expire_one()') is not null")
                    if company_turns:
                        # Bound each poll so receipt recovery cannot starve per-key metering.
                        for _ in range(20):
                            if not value(conn, 'select atum_private.s2_company_turn_expire_one()'):
                                break
                    if custody:
                        pending = conn.execute("""select r.owner,r.agent,p.kind from atum_private.agent_runtime r join atum.principals p on p.id=r.owner
                            where r.runtime='hermes' and r.state='active' and r.desired='running'
                            and (p.kind='human' or (p.kind='organization' and atum.company_bot_key_ready(r.owner,r.agent)))
                            and not exists(select 1 from atum_private.hermes_usage_keys k
                                where k.payer=r.owner and (k.audience_type='owner' or (k.audience_type='company' and k.agent=r.agent)) and k.purpose='chat' and (k.state->>'final')::boolean is not true)
                            order by r.owner,r.agent""").fetchall()
                        for payer, agent, kind in pending:
                            try:
                                provision(conn, payer, agent, provider, custody, model_allowlist(args.models_directory), daily_cap=None if kind=='organization' else 10, audience_type='company' if kind=='organization' else 'owner')
                                value(conn, 'select atum_private.hermes_provision_notice(%s,%s,true)', (payer,agent))
                            except Exception as exc:
                                value(conn, 'select atum_private.hermes_provision_notice(%s,%s,false)', (payer,agent))
                                print(json.dumps(dict(event='hermes_provision_failure', error=type(exc).__name__)), flush=True)
                    if custody:
                        video_pending = conn.execute("""select distinct on (r.owner) r.owner,r.agent
                            from atum_private.agent_runtime r
                            where r.runtime='hermes' and r.state='active' and r.desired='running'
                            and atum_private.video_consent_current(r.owner)
                            and not exists(select 1 from atum_private.hermes_usage_keys k
                                where k.payer=r.owner and k.audience_type not in ('guest','stranger_pool') and k.purpose='video' and (k.state->>'final')::boolean is not true)
                            order by r.owner,r.agent""").fetchall()
                        for payer, agent in video_pending:
                            try:
                                provision(conn, payer, agent, provider, custody, ['minimax/hailuo-3-max'], purpose='video')
                            except Exception as exc:
                                print(json.dumps(dict(event='hermes_video_provision_failure', error=type(exc).__name__)), flush=True)
                    if custody and args.guest_model:
                        from .guest_billing import provision as provision_guest, provision_stranger_pool
                        contacts = conn.execute("""select c.owner,c.agent,c.id from atum_private.guest_contacts c
                            join atum_private.agent_runtime r on r.owner=c.owner and r.agent=c.agent
                            where c.enabled and r.runtime='hermes' and r.state='active' and r.desired='running'
                            and not exists(select 1 from atum_private.hermes_usage_keys k
                                where k.audience_type='guest' and k.audience_scope_id=c.id
                                and (k.state->>'final')::boolean is not true)""").fetchall()
                        for owner, agent, contact in contacts:
                            try:
                                provision_guest(conn, owner, agent, contact, provider, custody,
                                    args.guest_model, model_allowlist(args.models_directory))
                            except Exception as exc:
                                print(json.dumps(dict(event='hermes_guest_provision_failure', error=type(exc).__name__)), flush=True)
                        stranger_pools = conn.execute("""select a.owner,a.agent from atum_private.agent_public_access a
                            join atum_private.agent_runtime r on r.owner=a.owner and r.agent=a.agent
                            where a.audience_mode in ('anyone_requests','anyone_front_desk') and a.stranger_monthly_micro_usd>0
                            and r.runtime='hermes' and r.state='active' and r.desired='running'
                            and not exists(select 1 from atum_private.hermes_usage_keys k
                                where k.audience_type='stranger_pool' and k.audience_scope_id=a.agent
                                and (k.state->>'final')::boolean is not true)""").fetchall()
                        for owner, agent in stranger_pools:
                            try:
                                provision_stranger_pool(conn, owner, agent, provider, custody,
                                    args.guest_model, model_allowlist(args.models_directory))
                            except Exception as exc:
                                print(json.dumps(dict(event='hermes_stranger_pool_provision_failure', error=type(exc).__name__)), flush=True)
                    keys = due_keys(conn,config)
                    failures = []
                    now_mono = time.monotonic()
                    ready_keys = [
                        (key, version) for key, version in keys
                        if now_mono >= retries.get(key, (0, 0))[1]
                    ]
                    for key, reading in _ready_reads(ready_keys, provider):
                        attempt, _deadline = retries.get(key, (0, 0))
                        try:
                            audit = tick(conn, key, provider, config=config, _prefetched_read=reading)
                            if audit.get('provider_limit_retry'):
                                retries[key] = (attempt+1, time.monotonic()+retry_delay(attempt+1,config.poll_seconds))
                                if page_once(conn, 'hermes_provider_limit_retry_page_required', key):
                                    print(json.dumps(dict(event='hermes_provider_limit_retry_page_required',key_hash=key)))
                            else:
                                retries.pop(key, None)
                            writes = value(conn, """update atum_private.hermes_usage_keys
                                set last_polled_at=clock_timestamp() where key_hash=%s
                                returning (select count(*) from atum_private.hermes_key_writes
                                where key_hash=%s and created_at>=clock_timestamp()-interval '1 hour')""", (key, key))
                            print(json.dumps(dict(event='hermes_billing_poll', key_hash=key,
                                                   poll_seconds=config.poll_seconds, writes_last_hour=writes,
                                                   raise_attempts_per_hour_max=360,
                                                   regular_writes_per_hour_max=3600//config.poll_seconds,
                                                   replenish_percent=config.replenish_percent,
                                                   replenish_floor_micro_usd=config.replenish_floor_micro_usd,
                                                   gateway_refill_error=audit.get('gateway_refill_error'),
                                                   wallet_notice=audit.get('wallet_notice'))))
                            if audit.get('gateway_refill_error') and page_once(conn, 'hermes_gateway_refill_retry_page_required', key):
                                print(json.dumps(dict(event='hermes_gateway_refill_retry_page_required', key_hash=key,
                                                      error=audit['gateway_refill_error'])))
                            if audit.get('page_required') and page_once(conn, 'hermes_money_page_required', key):
                                print(json.dumps(dict(event='hermes_money_page_required', payer=audit['payer'],
                                                      audience_type=audit['audience_type'],
                                                      audience_scope_id=audit['audience_scope_id'], key_hash=key)))
                        except Exception as exc:
                            # QueryCanceled and DeadlockDetected are OperationalError
                            # too. A rolled-back key must not starve every later payer.
                            if isinstance(exc, db_errors) and (conn.closed or conn.broken):
                                raise
                            # Continue other owners and report failure, never credentials or
                            # provider response bodies which can contain private metadata.
                            retries[key] = (attempt+1, time.monotonic()+retry_delay(attempt+1,config.poll_seconds))
                            failures.append((key, type(exc).__name__))
                            if page_once(conn, 'hermes_settlement_failure_page_required', key):
                                print(json.dumps(dict(event='hermes_settlement_failure_page_required', key_hash=key, error=type(exc).__name__)))
                    if failures and not args.loop:
                        raise RuntimeError('Hermes billing failed for keys ' + repr(failures))
                except db_errors as exc:
                    close_conn()
                    if not args.loop:
                        raise
                    print(json.dumps(dict(event='hermes_billing_db_reconnect', error=type(exc).__name__)), flush=True)
                if not args.loop:
                    break
                time.sleep(config.poll_seconds)
        finally:
            if policy_stop is not None:
                policy_stop.set()
            close_conn()




if __name__ == '__main__':
    main()

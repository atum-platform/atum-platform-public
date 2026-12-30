"""Contact keys use the native custody, writer, payer lock and settlement.

A late month rollover conservatively uses the last reading before the boundary,
never today's meter as a fresh baseline (which would forgive this month's burn).
"""
from datetime import datetime, timezone
from . import usage_billing as b


def provision(conn, owner, agent, contact, provider, custody, model, models):
    if model not in models or not model or '/' not in model:
        raise ValueError('approved model through Atum required')
    with b.locked(conn, 'owner:' + str(owner)):
        if b.value(conn, '''select exists(select 1 from atum_private.guest_contacts
            where id=%s and owner=%s and agent=%s and enabled)''', (contact, owner, agent)) is not True:
            raise ValueError('guest contact unavailable')
        row = conn.execute('''select key_hash,sealed_key,guest_model from atum_private.hermes_usage_keys
            where audience_type='guest' and audience_scope_id=%s and (state->>'final')::boolean is not true''', (contact,)).fetchone()
        if row:
            if not row[1] or row[2] != model:
                raise ValueError('guest key requires reconciled rotation')
            return row[0]
        name = 'atum-guest-' + str(contact)
        for orphan in provider.owner_keys(name):
            b.provision_budget(conn, owner, 1, emergency=True)
            provider.write(orphan, 0, True)
            if b.validate_observation(orphan, provider.read(orphan)) != (0, True):
                raise ValueError('orphan disable unconfirmed')
        b.provision_budget(conn, owner, 3)
        created = provider.create(name)  # Native creation is cumulative, zero-limit.
        key = created['data']['hash']
        try:
            provider.guard(key, [model], None)
            sealed = custody.seal(created['key'], str(owner), key)
            with conn.transaction():
                b.enroll(conn, key, owner, agent, audience_type='guest', audience_scope_id=contact)
                conn.execute('update atum_private.hermes_usage_keys set sealed_key=%s,guest_model=%s where key_hash=%s', (sealed, model, key))
                conn.execute('''insert into atum_private.guest_key_months(key_hash,month,baseline)
                    values(%s,date_trunc('month',clock_timestamp() at time zone 'UTC')::date,0)''', (key,))
        except BaseException:
            b.provision_budget(conn, owner, 1, emergency=True)
            provider.write(key, 0, True)
            raise
        b.tick(conn, key, provider)
        return key


def provision_stranger_pool(conn, owner, agent, provider, custody, model, models):
    """Provision a dedicated cumulative stranger_pool key strictly when
    audience_mode in ('anyone_requests', 'anyone_front_desk') AND stranger_monthly_micro_usd > 0 (0604 isolation)."""
    if model not in models or not model or '/' not in model:
        raise ValueError('approved model through Atum required')
    with b.locked(conn, 'owner:' + str(owner)):
        if b.value(conn, '''select exists(select 1 from atum_private.agent_public_access
            where agent=%s and owner=%s and audience_mode in ('anyone_requests','anyone_front_desk')
            and stranger_monthly_micro_usd>0)''', (agent, owner)) is not True:
            raise ValueError('stranger pool unavailable')
        row = conn.execute('''select key_hash,sealed_key,guest_model from atum_private.hermes_usage_keys
            where audience_type='stranger_pool' and audience_scope_id=%s and (state->>'final')::boolean is not true''', (agent,)).fetchone()
        if row:
            if not row[1] or row[2] != model:
                raise ValueError('stranger pool key requires reconciled rotation')
            return row[0]
        name = 'atum-stranger-' + str(agent)
        for orphan in provider.owner_keys(name):
            b.provision_budget(conn, owner, 1, emergency=True)
            provider.write(orphan, 0, True)
            if b.validate_observation(orphan, provider.read(orphan)) != (0, True):
                raise ValueError('orphan disable unconfirmed')
        b.provision_budget(conn, owner, 3)
        created = provider.create(name)  # Native creation is cumulative, zero-limit.
        key = created['data']['hash']
        try:
            provider.guard(key, [model], None)
            sealed = custody.seal(created['key'], str(owner), key)
            with conn.transaction():
                b.enroll(conn, key, owner, agent, audience_type='stranger_pool', audience_scope_id=agent)
                conn.execute('update atum_private.hermes_usage_keys set sealed_key=%s,guest_model=%s where key_hash=%s', (sealed, model, key))
                conn.execute('''insert into atum_private.stranger_key_months(key_hash,month,baseline)
                    values(%s,date_trunc('month',clock_timestamp() at time zone 'UTC')::date,0)''', (key,))
        except BaseException:
            b.provision_budget(conn, owner, 1, emergency=True)
            provider.write(key, 0, True)
            raise
        b.tick(conn, key, provider)
        return key


def reconcile_month(conn, key, at):
    """Called under native key lock before tick overwrites the previous meter.

    Missing pre-boundary readings carry the previous baseline, reducing available
    budget instead of refunding unobserved usage. A baseline never moves in-month.
    """
    month = datetime.fromtimestamp(at, timezone.utc).date().replace(day=1)
    row = conn.execute('''select observed_micro_usd,observed_at from atum_private.hermes_usage_keys
        where key_hash=%s and audience_type='guest' ''', (key,)).fetchone()
    if row:
        previous = b.value(conn, 'select coalesce(max(baseline),0) from atum_private.guest_key_months where key_hash=%s and month<%s', (key, month))
        observed, when = row
        baseline = max(previous, observed or 0) if when and when.astimezone(timezone.utc).date() < month else previous
        conn.execute('''insert into atum_private.guest_key_months(key_hash,month,baseline)
            values(%s,%s,%s) on conflict do nothing''', (key, month, baseline))
        return
    pool = conn.execute('''select observed_micro_usd,observed_at from atum_private.hermes_usage_keys
        where key_hash=%s and audience_type='stranger_pool' ''', (key,)).fetchone()
    if not pool:
        return
    previous = b.value(conn, 'select coalesce(max(baseline),0) from atum_private.stranger_key_months where key_hash=%s and month<%s', (key, month))
    observed, when = pool
    baseline = max(previous, observed or 0) if when and when.astimezone(timezone.utc).date() < month else previous
    conn.execute('''insert into atum_private.stranger_key_months(key_hash,month,baseline)
        values(%s,%s,%s) on conflict do nothing''', (key, month, baseline))

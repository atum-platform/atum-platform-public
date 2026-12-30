from contextlib import nullcontext
from dataclasses import asdict
from unittest.mock import Mock, patch
import unittest
from atum_gateway import usage_billing as billing
from atum_gateway.model_key import pull, VideoConsentRequired
from atum_gateway.settlement import State, money, MICRO


class VideoTests(unittest.TestCase):
    def test_exact_video_guardrail_and_relaxed_chat(self):
        provider = billing.OpenRouterManagement('fake')
        bodies = []
        def request(method, path, body):
            bodies.append(body)
            return {'data':{'id':'fake'}} if path == 'guardrails' else {'assigned_count':1}
        provider.request = request
        for purpose in ('chat','video'):
            models=['minimax/hailuo-3-max'] if purpose=='video' else ['openai/fake']
            provider.guard('a'*64, models, 10, purpose=purpose)
            expected = dict(name='Atum '+'a'*64, allowed_models=models, limit_usd=10, reset_interval='daily')
            if purpose == 'chat':
                expected.update(enforce_zdr=False, enforce_zdr_anthropic=False, enforce_zdr_openai=False,
                    enforce_zdr_google=False, enforce_zdr_xai=False, enforce_zdr_other=False,
                    allow_safety_retention_google=False, allow_safety_retention_other=False,
                    enable_paid_model_training=False, enable_free_model_training=False, enable_free_model_publication=False)
            else:
                expected.update(enforce_zdr_anthropic=True, enforce_zdr_google=True,
                    enforce_zdr_openai=True, enforce_zdr_xai=True, enforce_zdr_other=False)
            self.assertEqual(bodies[-2], expected)
        with self.assertRaises(ValueError):
            provider.guard('a'*64, ['other/model'], 10, purpose='video')
        with self.assertRaises(ValueError):
            provider.guard('a'*64, ['minimax/hailuo-3-max'], 10, purpose='chat')

    def test_lazy_provision_consent_before_provider(self):
        conn, provider, custody = Mock(), Mock(), Mock()
        conn.transaction.return_value = nullcontext()
        conn.execute.return_value.fetchone.return_value = None
        provider.owner_keys.return_value = []
        provider.create.return_value = {'key':'sk-or-'+'x'*32,'data':{'hash':'a'*64}}
        # The payer and runtime stay eligible, so the missing consent is the refusal.
        runtime_only = lambda conn, sql, args=None: 'hermes_runtime_enrollment_allowed' in sql
        with patch.object(billing,'locked',return_value=nullcontext()), patch.object(billing,'value',side_effect=runtime_only):
            with self.assertRaisesRegex(ValueError,'video_consent_required'):
                billing.provision(conn,'owner','agent',provider,custody,['minimax/hailuo-3-max'],purpose='video')
            provider.create.assert_not_called()
            provider.owner_keys.assert_not_called()
        with patch.object(billing,'locked',return_value=nullcontext()), patch.object(billing,'value',return_value=True), \
             patch.object(billing,'enroll') as enroll, patch.object(billing,'drain'):
            billing.provision(conn,'owner','agent',provider,custody,['minimax/hailuo-3-max'],purpose='video')
            provider.guard.assert_called_once_with('a'*64,['minimax/hailuo-3-max'],10,purpose='video')
            self.assertEqual(enroll.call_args.kwargs, {'purpose':'video', 'audience_type':'owner'})
            self.assertEqual(provider.create.call_args.args, ('atum-owner-owner-video',))

    def test_headroom_reserves_applied_unknown_and_observed_exposure(self):
        document = asdict(State('owner','owner','owner','a'*64,money(10*MICRO), applied_limit=2*MICRO))
        self.assertEqual(billing.outstanding_headroom(document),money(2*MICRO))
        document.update(sent_limit=3*MICRO,write_state='unknown')
        self.assertEqual(billing.outstanding_headroom(document),money(3*MICRO))
        document.update(sent_limit=MICRO,settled=MICRO)
        self.assertEqual(billing.outstanding_headroom(document),money(MICRO))
        document.update(raw_highwater='4')
        self.assertEqual(billing.outstanding_headroom(document),money(3*MICRO))

    def test_both_keys_settle_same_wallet_exactly_once(self):
        conn = Mock()
        conn.transaction.return_value = nullcontext()
        states = {k:State('owner','owner','owner',k,money(10*MICRO), applied_limit=2*MICRO, applied_rev=0)
                  for k in ('a'*64,'b'*64)}
        debits = []
        def value(conn, sql, args=()):
            if sql.startswith('select ledger.charge'):
                debits.append(args)
                return 'operation'
            return True if 'usage_model' in sql else 0
        with patch.object(billing,'locked',return_value=nullcontext()), patch.object(billing,'db_clock',return_value=100), \
             patch.object(billing,'value',side_effect=value), patch.object(billing,'load',side_effect=lambda c,k,**kw:states[k]), \
             patch.object(billing,'save',side_effect=lambda c,s:states.update({s.key_hash:s})):
            for _ in range(2):
                for key in states: billing.settlement(conn,key,'0.1')
        self.assertEqual(len(debits),2)
        self.assertEqual(sum(d[1] for d in debits),money(200000))
        self.assertEqual({d[0] for d in debits},{'owner'})
        self.assertEqual(len({d[-1] for d in debits}),2)

    def test_pull_denies_before_unseal_and_keeps_chat_eligibility(self):
        binding = {k:'11111111-1111-4111-8111-111111111111' for k in ('owner','agent','computer','incarnation')}
        binding['generation'] = 1
        conn, custody = Mock(), Mock()
        conn.transaction.return_value = nullcontext()
        conn.execute.return_value.fetchone.return_value = ('a'*64,'sealed')
        def value(c,sql,args):
            if 'host_key_release' in sql:
                return {'scope': 'video'} if args[6] == 'video' else {'scope': 'legacy'}
            return False
        with patch.object(billing,'value',side_effect=value):
            with self.assertRaises(VideoConsentRequired): pull(conn,custody,{'authorization':'Bearer fake'},{**binding,'purpose':'video'})
            custody.open.assert_not_called()
            pull(conn,custody,{'authorization':'Bearer fake'},binding)
            custody.open.assert_called_once()
        def allow(c,sql,args):
            if 'host_key_release' in sql:
                return {'scope': 'video'} if args[6] == 'video' else {'scope': 'legacy'}
            return True
        with patch.object(billing,'value',side_effect=allow):
            conn.execute.return_value.fetchone.return_value = None
            with self.assertRaisesRegex(ValueError,'model key unavailable'):
                pull(conn,custody,{'authorization':'Bearer fake'},{**binding,'purpose':'video'})

    def test_load_subtracts_sibling_commitments_before_limit(self):
        from atum_gateway.settlement import limit
        owner, agent = 'owner','agent'
        state=State(owner,'owner',owner,'a'*64,money(3*MICRO),gateway=0,applied_rev=0)
        sibling=asdict(State(owner,'owner',owner,'b'*64,0,applied_limit=2*MICRO))
        conn=Mock()
        def execute(sql,args=()):
            result=Mock()
            if 'hermes_wallet_lock' in sql:
                result.fetchone.return_value=(owner,agent,'owner',owner,money(3*MICRO))
            elif 'for update of k' in sql:
                result.fetchone.return_value=(asdict(state),'chat',False,None,100,[sibling],[],None)
            return result
        conn.execute.side_effect=execute
        loaded=billing.load(conn,state.key_hash)
        self.assertEqual(loaded.wallet,money(MICRO))
        self.assertEqual(billing.load(conn,state.key_hash,settling=True).wallet,money(3*MICRO))
        self.assertEqual(limit(loaded,100)+sibling['applied_limit'],2*MICRO)
        sibling.update(sent_limit=3*MICRO,write_state='unknown')
        self.assertEqual(billing.load(conn,state.key_hash).wallet,0)

    def test_rotation_preserves_purpose(self):
        conn=Mock()
        conn.execute.return_value.fetchone.return_value=('owner','agent','video','owner')
        with patch.object(billing,'retire') as retire, patch.object(billing,'enroll') as enroll:
            billing.rotate(conn,'old','new',Mock())
            retire.assert_called_once()
            enroll.assert_called_once_with(conn,'new','owner','agent',purpose='video',audience_type='owner')

    def test_company_rotation_preserves_audience(self):
        conn=Mock()
        conn.execute.return_value.fetchone.return_value=('company','agent','chat','company')
        with patch.object(billing,'retire'), patch.object(billing,'enroll') as enroll:
            billing.rotate(conn,'old','new',Mock())
            enroll.assert_called_once_with(conn,'new','company','agent',purpose='chat',audience_type='company')

    def test_final_disabled_rotation_releases_unused_cap(self):
        document=asdict(State('owner','owner','owner','a'*64,0,applied_limit=2*MICRO,
                             final=True,provider_disabled=True,settled=MICRO,raw_highwater='1'))
        self.assertEqual(billing.outstanding_headroom(document),0)
        document.update(write_state='unknown',sent_limit=3*MICRO)
        self.assertEqual(billing.outstanding_headroom(document),money(2*MICRO))


    def test_google_latch_denies_current_consent_before_unseal(self):
        from atum_gateway.model_key import MediaProtectedRefused
        binding = {k:'11111111-1111-4111-8111-111111111111' for k in ('owner','agent','computer','incarnation')}
        binding.update(generation=1,purpose='video')
        conn, custody = Mock(), Mock()
        conn.transaction.return_value = nullcontext()
        def value(c, s, a):
            if 'host_key_release' in s:
                return {'scope': 'video'}
            return 'host_media_allowed' not in s
        with patch.object(billing,'value',side_effect=value):
            with self.assertRaises(MediaProtectedRefused):
                pull(conn,custody,{'authorization':'Bearer fake'},binding)
        custody.open.assert_not_called()

    def test_chat_priority_idle_video_and_owner_wide_bound(self):
        chat=asdict(State('owner','owner','owner','a'*64,money(4*MICRO),applied_limit=2*MICRO))
        self.assertEqual(billing.funding_allowance('video',money(4*MICRO),[chat],False),0)
        # Old full-chat cap must lower before the video share is released.
        self.assertEqual(billing.funding_allowance('video',money(4*MICRO),[chat],True),0)
        chat.update(applied_limit=750000)
        self.assertEqual(billing.funding_allowance('video',money(4*MICRO),[chat],True),1250000)

    def test_video_loss_stop_does_not_insert_payer_stop(self):
        for purpose in ('chat','video'):
            conn=Mock()
            state=State('owner','owner','owner','a'*64,0,purpose=purpose,disable_reason='tick_loss_over_2_usd')
            billing.save(conn,state)
            inserts=[c for c in conn.execute.call_args_list if 'insert into atum_private.hermes_payer_stops' in c.args[0]]
            self.assertEqual(bool(inserts),purpose=='chat')

    def test_settlement_sibling_usage_does_not_reserve_unused_cap(self):
        document=asdict(State('owner','owner','owner','b'*64,0,applied_limit=2*MICRO,raw_highwater='0.1'))
        self.assertEqual(billing.observed_unsettled(document),money(100000))
        self.assertEqual(billing.outstanding_headroom(document),money(2*MICRO))

    def test_revoke_next_tick_defunds_and_reconsent_can_refund(self):
        from dataclasses import replace
        conn, provider = Mock(), Mock()
        conn.transaction.return_value = nullcontext()
        conn.execute.return_value.fetchall.return_value=[]
        conn.execute.return_value.fetchone.return_value=None  # not a guest key
        key='a'*64
        state=State('owner','owner','owner',key,money(4*MICRO),purpose='video',
                    settled=100000,raw_highwater='0.1',applied_limit=1100000,applied_rev=0,
                    allowance_micro_usd=0,clock=100)
        provider.read.return_value={'hash':key,'usage':'0.1','limit':'1.1','disabled':False}
        provider.write.side_effect=lambda k,n,d:dict(hash=k,limit=str(n/MICRO),disabled=d)
        def value(c,sql,args=()):
            if 'extract(epoch' in sql: return 100
            if "state='active'" in sql: return True
            return 0
        def save(c,s):
            nonlocal state
            state=s
        with patch.object(billing,'locked',return_value=nullcontext()), \
             patch.object(billing,'load',side_effect=lambda *a,**kw:state), \
             patch.object(billing,'save',side_effect=save),patch.object(billing,'value',side_effect=value), \
             patch.object(billing,'request_gateway_refill'):
            billing.tick(conn,key,provider,100)
            provider.write.assert_called_once_with(key,100000,False)
            state=replace(state,clock=120,allowance_micro_usd=MICRO)
            billing.drain(conn,key,provider,120)
            self.assertEqual(provider.write.call_args.args,(key,1100000,False))

    def test_provision_lock_spans_provider_and_enrollment(self):
        conn,provider,custody=Mock(),Mock(),Mock()
        conn.transaction.return_value=nullcontext()
        conn.execute.return_value.fetchone.return_value=None
        provider.owner_keys.return_value=[]
        provider.create.return_value={'key':'fake','data':{'hash':'a'*64}}
        events=[]
        def value(c,sql,args=()):
            if 'shell-connection:' in sql:
                events.append('unlock' if 'pg_advisory_unlock' in sql else 'lock')
            return True
        provider.create.side_effect=lambda *a:(events.append('create') or {'key':'fake','data':{'hash':'a'*64}})
        with patch.object(billing,'locked',return_value=nullcontext()),patch.object(billing,'value',side_effect=value), \
             patch.object(billing,'enroll',side_effect=lambda *a,**kw:events.append('enroll')), \
             patch.object(billing,'drain'),patch.object(billing,'provision_budget'):
            billing.provision(conn,'owner','agent',provider,custody,['minimax/hailuo-3-max'],purpose='video')
        self.assertEqual(events,['lock','create','enroll','unlock'])

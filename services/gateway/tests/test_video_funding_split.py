"""Round-two money regressions. All provider and database operations are fake."""
from contextlib import nullcontext
from dataclasses import asdict, replace
from decimal import Decimal
from unittest import TestCase
from unittest.mock import Mock, patch
from atum_gateway import usage_billing as billing
from atum_gateway.settlement import State, MICRO, money, limit, begin_write, readback


class FundingSplit(TestCase):
    def state(self, purpose, **kwargs):
        return State('owner', 'owner', 'owner', ('a' if purpose == 'chat' else 'b')*64,
                     money(5*MICRO), purpose=purpose, **kwargs)

    def target(self, state, sibling, wallet, demand):
        docs = [asdict(sibling)]
        allowance = billing.funding_allowance(state.purpose, wallet, docs, demand)
        available = max(0, wallet-billing.outstanding_headroom(docs[0])-sibling.gateway)
        return replace(state, wallet=available, gateway=min(state.gateway, available),
                       allowance_micro_usd=allowance)

    def test_wallet_matrix_both_orders_with_and_without_demand(self):
        for dollars in ('0.50','1.00','2.05','5','50'):
            wallet = money(int(Decimal(dollars)*MICRO))
            for demand in (False, True):
                for order in (('chat','video'), ('video','chat')):
                    with self.subTest(wallet=dollars, demand=demand, order=order):
                        states = dict(chat=self.state('chat', gateway=2_000_000_000),
                                      video=self.state('video'))
                        for purpose in order:
                            sibling = states['video' if purpose == 'chat' else 'chat']
                            state = self.target(states[purpose], sibling, wallet, demand)
                            states[purpose] = replace(state, applied_limit=limit(state, 100))
                        chat, video = states['chat'].applied_limit, states['video'].applied_limit
                        self.assertLessEqual(chat, 750000 if demand else 2*MICRO)
                        self.assertLessEqual(video, 1250000 if demand else 0)
                        self.assertLessEqual(chat+video, 2*MICRO)
                        self.assertLessEqual(money(chat+video)+states['chat'].gateway, wallet)
                        expected_chat = min(750000 if demand else 2*MICRO,
                                            int(Decimal(wallet-2_000_000_000)/billing.RATES.protons_per_usd))
                        self.assertEqual(chat, expected_chat)
                        if demand and Decimal(dollars) >= Decimal('2.05'):
                            self.assertEqual((chat,video), (750000,1250000))
                        if demand and Decimal(dollars) < 1:
                            self.assertEqual(video, 0)

    def test_interleaved_unknown_lowers_reserve_until_readback(self):
        wallet=money(5*MICRO)
        chat=self.state('chat', applied_limit=2*MICRO, applied_rev=0, clock=100)
        video=self.state('video', clock=100)
        chat=self.target(chat,video,wallet,True)
        sent, request=begin_write(chat,100)
        self.assertEqual(request['limit_micro_usd'],750000)
        chat=replace(sent,write_state='unknown')
        self.assertEqual(limit(self.target(video,chat,wallet,True),100),0)
        chat=readback(chat,750000,False)
        video=self.target(video,chat,wallet,True)
        video, request=begin_write(video,100)
        self.assertEqual(request['limit_micro_usd'],1250000)
        video=replace(video,write_state='unknown')
        # Demand expires between committed send and provider confirmation.
        chat=self.target(chat,video,wallet,False)
        self.assertEqual(limit(chat,100),750000)
        video=readback(video,1250000,False)
        video=self.target(video,chat,wallet,False)
        video,request=begin_write(video,120)
        self.assertEqual(request['limit_micro_usd'],0)
        self.assertEqual(limit(self.target(chat,video,wallet,False),120),750000)
        video=readback(video,0,False)
        self.assertEqual(limit(self.target(chat,video,wallet,False),120),2*MICRO)

    def load_fake(self, purpose, sibling):
        state=self.state(purpose)
        conn=Mock()
        demand_flag=[False]
        def execute(sql,args=()):
            result=Mock()
            if 'hermes_wallet_lock' in sql:
                result.fetchone.return_value=('owner','agent','owner','owner',money(5*MICRO))
            elif 'for update of k' in sql:
                # Retired keys are intentionally included; filter is by purpose.
                self.assertIn('ku.purpose=',sql)
                self.assertNotIn('ku.key_hash=%s',sql)
                self.assertIn('video_funding_current',sql)
                self.assertEqual(args[0],'owner')
                result.fetchone.return_value=(
                    asdict(state),
                    purpose,
                    demand_flag[0],
                    None,
                    100,
                    [asdict(sibling)],
                    [[100,money(9*MICRO)]],
                    None,
                )
            return result
        conn.execute.side_effect=execute
        return conn,demand_flag

    def test_load_reserves_sibling_gateway_for_funding_and_settlement(self):
        sibling=self.state('chat',gateway=money(100000),applied_limit=MICRO,raw_highwater='0.2')
        conn,_=self.load_fake('video',sibling)
        self.assertEqual(billing.load(conn,'b'*64).wallet,money(3900000))
        self.assertEqual(billing.load(conn,'b'*64,settling=True).wallet,money(4700000))

    def test_rotated_video_losses_and_chat_losses_stay_in_own_scope(self):
        for purpose in ('chat','video'):
            conn,_=self.load_fake(purpose,self.state('chat' if purpose=='video' else 'video'))
            loaded=billing.load(conn,('a' if purpose=='chat' else 'b')*64)
            self.assertEqual(sum(x.micro_protons for x in loaded.losses),money(9*MICRO))
            from atum_gateway.settlement import settle
            stopped, _ = settle(replace(loaded,wallet=0,gateway=0), '1.99', 101)
            self.assertEqual(stopped.disable_reason,'owner_loss_over_10_usd_30d')

    def test_chat_load_reads_fresh_owner_demand(self):
        conn,demand_flag=self.load_fake('chat',self.state('video'))
        demand_flag[0]=True
        self.assertEqual(billing.load(conn,'a'*64).allowance_micro_usd,750000)

    def test_video_never_requests_gateway_refill(self):
        conn=Mock();conn.transaction.return_value=nullcontext()
        with patch.object(billing,'locked',return_value=nullcontext()), \
             patch.object(billing,'load',return_value=replace(self.state('video'),wallet=money(5*MICRO))), \
             patch.object(billing,'start_debit') as start:
            self.assertIsNone(billing.request_gateway_refill(conn,'b'*64))
            start.assert_not_called()
        with patch.object(billing,'locked',return_value=nullcontext()), \
             patch.object(billing,'load',return_value=self.state('video')):
            with self.assertRaisesRegex(ValueError,'video keys do not use gateway earmarks'):
                billing.start_debit(conn,'b'*64,100,'fake',at=100,refill=True)

    def test_platform_daily_loss_brake_combines_purposes(self):
        for purpose in ('chat','video'):
            state=replace(self.state(purpose),wallet=money(5*MICRO),clock=100)
            conn=Mock();conn.transaction.return_value=nullcontext()
            def value(c,sql,args=()):
                if 'sum(u.micro_protons)' in sql:
                    self.assertNotIn('purpose',sql)
                    self.assertEqual(args,())
                    return 2025000000000  # Combined loss reaches the original brake.
                if 'usage_overruns u' in sql:
                    self.assertNotIn('purpose',sql)
                    return True
                if "state='active'" in sql: return True
                return 0
            with patch.object(billing,'locked',return_value=nullcontext()), \
                 patch.object(billing,'load',return_value=state),patch.object(billing,'value',side_effect=value), \
                 patch.object(billing,'save'), patch.object(billing,'begin_write',wraps=begin_write) as begin:
                self.assertIsNone(billing.drain(conn,state.key_hash,Mock(),100))
                self.assertFalse(begin.call_args.kwargs['general_budget'])

    def test_chat_provision_does_not_take_consent_lock(self):
        conn=Mock();conn.transaction.return_value=nullcontext()
        conn.execute.return_value.fetchone.return_value=('a'*64,'sealed')
        with patch.object(billing,'locked',return_value=nullcontext()), \
             patch.object(billing,'consent_locked') as consent:
            self.assertEqual(billing.provision(conn,'owner','agent',Mock(),Mock(),['openai/fake']),'a'*64)
            consent.assert_not_called()

    def test_tick_orders_chat_before_video(self):
        conn=Mock()
        billing.due_keys(conn)
        self.assertIn('k.purpose asc',conn.execute.call_args.args[0])

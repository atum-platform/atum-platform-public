from dataclasses import replace
from unittest import TestCase
from atum_gateway.settlement import State, Loss, MICRO, money, settle, credit, reserve

class ReviewMoney(TestCase):
    def test_empty_then_24_dollar_burst_then_topup_latches_loss(self):
        state=State('o','owner','o','a'*64,0,disable_reason='wallet_empty',applied_limit=MICRO)
        state,audit=settle(state,'25',100)
        self.assertEqual(state.disable_reason,'tick_loss_over_2_usd')
        self.assertEqual(credit(state,money(24*MICRO)).disable_reason,state.disable_reason)
    def test_corrected_database_clock_restores_rolling_window(self):
        state=State('o','owner','o','a'*64,0,clock=40*86400,losses=(Loss(100,money(9*MICRO)),))
        state,_=settle(state,'1.99',101)
        self.assertEqual(state.disable_reason,'owner_loss_over_10_usd_30d')
        self.assertEqual(reserve(state,101),money(MICRO))
    def test_retired_key_postfinal_burst_latches_loss(self):
        state=State('o','owner','o','a'*64,0,final=True,provider_disabled=True,disable_reason='rotation')
        state,_=settle(state,'24',100)
        self.assertEqual(state.disable_reason,'tick_loss_over_2_usd')
    def test_cleared_or_resetting_provider_limit_is_drift(self):
        from atum_gateway.usage_billing import validate_observation
        for data in ({'limit':None,'limit_reset':None},{'limit':'2','limit_reset':'daily'}):
            observed,_=validate_observation('k',dict(hash='k',disabled=False,**data))
            self.assertIsNone(observed)

    def test_loop_pages_failed_key_and_keeps_serving_other_keys(self):
        import sys, tempfile, json, types
        from psycopg import OperationalError, errors
        from pathlib import Path
        from unittest.mock import Mock, patch
        from atum_gateway import usage_billing as billing
        conn=Mock(closed=False, broken=False)
        conn.execute.return_value.fetchall.return_value=[('bad','1'),('good','2')]
        connection=Mock();connection.__enter__=Mock(return_value=conn);connection.__exit__=Mock(return_value=False)
        fake=types.SimpleNamespace(OperationalError=OperationalError,connect=Mock(return_value=connection),conninfo=types.SimpleNamespace(conninfo_to_dict=lambda _:{}))
        calls=[]
        def work(_conn,key,*args,**kwargs):
            calls.append(key)
            if key=='bad': raise errors.QueryCanceled('synthetic statement timeout')
            return {}
        with tempfile.TemporaryDirectory() as tmp:
            config=Path(tmp)/'config.json';config.write_text('{}')
            with patch.dict(sys.modules,{'psycopg':fake}), patch.dict('os.environ',{'TEST_DSN':'synthetic','TEST_TOKEN':'synthetic'}), patch.object(sys,'argv',['job','--dsn-env','TEST_DSN','--management-token-env','TEST_TOKEN','--config',str(config),'--loop']), patch.object(billing,'tick',side_effect=work),patch.object(billing,'value',return_value=0),patch.object(billing,'page_once',return_value=True) as page,patch.object(billing.time,'sleep',side_effect=[None,KeyboardInterrupt]),patch('builtins.print'):
                with self.assertRaises(KeyboardInterrupt): billing.main()
            self.assertEqual(calls,['bad','good','good'])
            self.assertEqual(page.call_count,1)
    def test_legacy_empty_page_cannot_suppress_later_loss_page(self):
        from unittest.mock import Mock
        from atum_gateway.usage_billing import page_once
        conn=Mock()
        old_event='hermes_money_page_required'
        recorded={(old_event,'k')}
        def execute(sql,args):
            result=Mock()
            if sql.startswith('select'):
                result.fetchone.return_value=('tick_loss_over_2_usd',)
            else:
                identity=tuple(args)
                result.fetchone.return_value=None if identity in recorded else ('k',)
                recorded.add(identity)
            return result
        conn.execute.side_effect=execute
        self.assertTrue(page_once(conn,old_event,'k'))
        self.assertFalse(page_once(conn,old_event,'k'))

    def test_live_idle_key_never_uses_hourly_cadence(self):
        from unittest.mock import Mock
        from atum_gateway.usage_billing import due_keys
        conn=Mock()
        due_keys(conn)
        sql=conn.execute.call_args.args[0]
        self.assertNotIn("k.last_usage_at<", sql)

    def test_provider_drift_recovers_but_confirmed_loss_stays_latched(self):
        from atum_gateway.usage_billing import observe
        from atum_gateway.settlement import LOSS_STOPS
        self.assertNotIn('provider_limit_drift', LOSS_STOPS)
        state=State('o','owner','o','a'*64,money(24*MICRO))
        drift=observe(state,None,False)
        self.assertEqual(drift.disable_reason,'provider_limit_drift')
        repaired=observe(drift,2*MICRO,True)
        self.assertIsNone(repaired.disable_reason)
        loss=replace(drift,disable_reason='tick_loss_over_2_usd')
        self.assertEqual(observe(loss,None,False).disable_reason,'tick_loss_over_2_usd')
        self.assertEqual(observe(loss,2*MICRO,True).disable_reason,'tick_loss_over_2_usd')

    def test_provider_retry_backoff_is_bounded_within_wait_window(self):
        from atum_gateway.usage_billing import retry_delay
        self.assertEqual([retry_delay(n,15) for n in range(1,7)], [15,30,60,60,60,60])

    def test_recovered_provider_is_reenabled_even_when_limit_matches(self):
        from atum_gateway.settlement import begin_write, limit
        state=State('o','owner','o','a'*64,money(24*MICRO),provider_disabled=True)
        state=replace(state,applied_limit=limit(state,15))
        _,request=begin_write(state,15)
        self.assertIsNotNone(request)
        self.assertFalse(request['disabled'])

"""Worker diagnostics must not turn a refill retry into a key-writer backoff."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import MagicMock, Mock, patch

from atum_gateway import usage_billing as billing


class RefillWorkerTests(unittest.TestCase):
    def run_job(self, work, *, loop=False):
        conn=MagicMock()
        connection=MagicMock()
        connection.__enter__.return_value=conn
        fake=types.SimpleNamespace(connect=Mock(return_value=connection),
                                   conninfo=types.SimpleNamespace(conninfo_to_dict=lambda _:{}))
        output=io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            config=Path(directory)/'billing.json'
            config.write_text('{}')
            argv=['billing','--dsn-env','TEST_DSN','--management-token-env','TEST_TOKEN','--config',str(config)]
            if loop:
                argv.append('--loop')
            with patch.dict(sys.modules,{'psycopg':fake}), patch.dict('os.environ',{'TEST_DSN':'synthetic','TEST_TOKEN':'synthetic'}), \
                 patch.object(sys,'argv',argv), patch.object(billing,'tick',side_effect=work) as tick, \
                 patch.object(billing,'due_keys',return_value=[('one','1'),('two','2')]), \
                 patch.object(billing,'value',return_value=0), patch.object(billing,'page_once',return_value=True) as page, \
                 patch.object(billing.time,'sleep',side_effect=[None,KeyboardInterrupt]), redirect_stdout(output):
                if loop:
                    with self.assertRaises(KeyboardInterrupt):
                        billing.main()
                else:
                    billing.main()
        return tick,page,[json.loads(line) for line in output.getvalue().splitlines()]

    def test_worker_before_0468_reports_schema_pending_but_runs_keys(self):
        tick,_,events=self.run_job(lambda *_args,**_kw:{})
        self.assertEqual(tick.call_count,2)
        self.assertIn('hermes_gateway_refill_schema_pending',[e['event'] for e in events])

    def test_refill_error_is_visible_without_delaying_next_limit_tick(self):
        keys=[]
        def work(_conn,key,*_args,**_kw):
            keys.append(key)
            return {'gateway_refill_error':'RaiseException'} if key=='one' else {}
        _,page,events=self.run_job(work,loop=True)
        self.assertEqual(keys,['one','two','one','two'])
        page.assert_any_call(unittest.mock.ANY,'hermes_gateway_refill_retry_page_required','one')
        polls=[e for e in events if e['event']=='hermes_billing_poll' and e['key_hash']=='one']
        self.assertEqual([e['gateway_refill_error'] for e in polls],['RaiseException','RaiseException'])


if __name__=='__main__':
    unittest.main()

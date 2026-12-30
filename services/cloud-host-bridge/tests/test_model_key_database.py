"""Real service-role provisioning, custody and fenced pull with a fake provider."""
import hashlib
from pathlib import Path
import sys
import unittest
import test_database as base
sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'gateway'))
from atum_gateway.usage_billing import provision, tick
from atum_gateway.model_key import Custody, pull


class Provider:
    def __init__(self):
        self.keys={}
        self.policy=None
    def owner_keys(self,name):
        return list(self.keys)
    def create(self,name):
        key=hashlib.sha256(str(len(self.keys)).encode()).hexdigest()
        self.keys[key]={'hash':key,'limit':0,'limit_reset':None,'disabled':False,'usage':0}
        return {'key':'sk-or-'+'s'*32,'data':dict(self.keys[key])}
    def guard(self,key,models,cap):
        self.policy=(models,cap)
    def write(self,key,limit,disabled):
        from decimal import Decimal
        self.keys[key].update(limit=Decimal(limit)/1_000_000,disabled=disabled)
        return dict(self.keys[key])
    def read(self,key):
        return dict(self.keys[key])


class ModelKeyDatabaseTests(unittest.TestCase):
    setUp=base.DatabaseTests.setUp
    tearDown=base.DatabaseTests.tearDown
    def test_service_role_provision_and_pull_with_seal_crash_recovery(self):
        self.conn.execute('select ledger.topup(%s,100000000000,%s,%s)',(self.owner,'s2 test','s2-provision-test'))
        self.conn.execute('set role service_role')
        custody=Custody(b'c'*32)
        provider=Provider()
        class Broken:
            def seal(self,*args): raise RuntimeError('synthetic seal crash')
        with self.assertRaises(RuntimeError):
            provision(self.conn,self.owner,self.agent,provider,Broken(),['test/model'])
        self.assertTrue(all(row['disabled'] for row in provider.keys.values()))
        key=provision(self.conn,self.owner,self.agent,provider,custody,['test/model'])
        self.assertFalse(provider.keys[key]['disabled'])
        self.assertEqual(provider.keys[key]['limit'],2)
        self.assertEqual(provision(self.conn,self.owner,self.agent,provider,custody,['test/model']),key)
        self.assertEqual(len(provider.keys),2)
        binding=dict(owner=self.owner,agent=self.agent,generation=1,computer=base.COMPUTER,incarnation=base.INC)
        result=pull(self.conn,custody,{'authorization':'Bearer '+base.TOKEN},binding)
        self.assertEqual(result,{'api_key':'sk-or-'+'s'*32,'key_hash':key})
        with self.assertRaises(Exception):
            pull(self.conn,custody,{'authorization':'Bearer '+base.TOKEN},{**binding,'generation':0})
        # Owner-approved money gate is one forced event, with a fake provider.
        from decimal import Decimal
        before=self.conn.execute('select atum_private.hermes_wallet_lock(%s)',(self.owner,)).fetchone()[0]
        provider.keys[key]['usage']=Decimal('1.1')
        tick(self.conn,key,provider)
        after=self.conn.execute('select atum_private.hermes_wallet_lock(%s)',(self.owner,)).fetchone()[0]
        self.assertEqual(before-after,44_550_000_000)
        receipts=self.conn.execute('select count(*) from atum_private.hermes_usage_receipts where key_hash=%s',(key,)).fetchone()[0]
        tick(self.conn,key,provider)
        self.assertEqual(self.conn.execute('select count(*) from atum_private.hermes_usage_receipts where key_hash=%s',(key,)).fetchone()[0],receipts)
        self.conn.execute('reset role')

import asyncio
import json
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch, AsyncMock
from errors import Failure
from ssh_relay import relay, custody_name, open_identity, relay_limit
from chatgpt_relay import MAX_RELAY_REQUEST_BYTES, MAX_RELAY_RESPONSE_BYTES
from test_http import OWNER, AGENT, KEY


class SshRelayTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        (self.root/'key').write_text('fixture-relay-key')
        self.bin = self.root/'ssh'
        self.bin.write_text('''#!/usr/bin/env python3
import os,sys,struct,json,time
from pathlib import Path
config=Path(sys.argv[sys.argv.index('-F')+1]).read_text()
Path(__file__).with_name('config').write_text(config)
known=next(line.strip().split(' ',1)[1] for line in config.splitlines() if line.strip().startswith('UserKnownHostsFile '))
Path(__file__).with_name('config.known').write_bytes(Path(known).read_bytes())
identity=next(line.strip().split(' ',1)[1] for line in config.splitlines() if line.strip().startswith('IdentityFile '))
assert Path(identity).stat().st_mode & 0o777 == 0o600
Path(__file__).with_name('pid').write_text(str(os.getpid()))
mode=Path(__file__).with_name('mode').read_text() if Path(__file__).with_name('mode').exists() else 'ok'
assert 'DATABASE_URL' not in os.environ
assert set(os.environ) <= {'PATH','HOME','LANG','TUNNEL_SERVICE_TOKEN_ID','TUNNEL_SERVICE_TOKEN_SECRET','LC_CTYPE','__CF_USER_TEXT_ENCODING'}
if mode=='pre': sys.exit(255)
sys.stderr.write('fixture banner\\n');sys.stderr.flush()
sys.stderr.write('ATUM_RELAY_SSH_READY\\n');sys.stderr.flush()
n=struct.unpack('!I',sys.stdin.buffer.read(4))[0]
data=sys.stdin.buffer.read(n)
Path(__file__).with_name('request').write_bytes(data)
if mode=='loss': sys.exit(1)
if mode=='hang': time.sleep(60)
response_path=Path(__file__).with_name('response')
response=response_path.read_bytes() if response_path.exists() else json.dumps({'status':200,'json':{'choices':[]}}).encode()
if mode=='large': sys.stdout.buffer.write(struct.pack('!I',16777217))
else: sys.stdout.buffer.write(struct.pack('!I',len(response))+response)
sys.stdout.buffer.flush()
if mode=='linger': time.sleep(60)
''')
        self.bin.chmod(0o700)
        self.body=dict(owner=OWNER,agent=AGENT,generation=1)
        self.payload=dict(owner=OWNER,agent=AGENT,generation=1,device_service_id=OWNER,request={})
        self.native=AsyncMock(return_value={'deviceServices':[{'deviceServiceId':OWNER,'nativeSsh':dict(host='mac-fixture.example.com',user='owner',knownHost='ssh-ed25519 fixture',epoch=1)}]})
        self.environ=patch.dict(os.environ,dict(PATH=str(self.root)+':'+os.environ['PATH'],ATUM_RELAY_CREDENTIALS_ROOT=str(self.root),ATUM_RELAY_GID='10010',ATUM_RELAY_MAX_BYTES=str(MAX_RELAY_REQUEST_BYTES),DATABASE_URL='must-not-leak'))
        self.environ.start();self.addCleanup(self.environ.stop)

    async def call(self):
        (self.root/'mode').write_text(os.environ.get('FAKE_MODE','ok'))
        # Production openat/ownership checks have independent tests below.
        with patch('ssh_relay.native_dispatch',self.native), patch('ssh_relay.open_identity',side_effect=lambda *args: os.open(self.root/'key',os.O_RDONLY)), patch('ssh_relay.Path.read_text',return_value='fixture-access'):
            return await relay(object(),{},self.body,self.payload)

    async def test_config_and_real_framing(self):
        self.assertEqual(await self.call(),{'status':200,'json':{'choices':[]}})
        config=(self.root/'config').read_text()
        for expected in ('HostName mac-fixture.example.com','User owner','StrictHostKeyChecking yes','GlobalKnownHostsFile /dev/null','IdentitiesOnly yes','IdentityAgent none','ForwardAgent no','ClearAllForwardings yes','ControlMaster no','ConnectTimeout 10','ProxyCommand cloudflared access ssh --hostname %h'):
            self.assertIn(expected,config)
        import subprocess
        parsed=subprocess.run(['/usr/bin/ssh','-G','-F',str(self.root/'config'),'atum-relay'],capture_output=True,text=True)
        self.assertEqual(parsed.returncode,0,parsed.stderr)
        self.assertNotIn('mac-ssh-key', config)
        identity=next(line.strip().split(' ',1)[1] for line in config.splitlines() if line.strip().startswith('IdentityFile '))
        self.assertFalse(Path(identity).exists())
        self.assertEqual((self.root/'config.known').read_text(),'mac-fixture.example.com ssh-ed25519 fixture\n')
        self.assertEqual(json.loads((self.root/'request').read_bytes()),self.payload)
        self.native.assert_awaited_once()

    async def test_nm_from_validated_registry_preserves_case_and_pin(self):
        from native_mac import validate
        case=json.loads((Path(__file__).parent/'fixtures/native-mac-list-positive.json').read_text())
        row=case['result']['deviceServices'][0]
        row['deviceServiceId']=OWNER
        row['nativeSsh']['user']='NM'
        self.native.return_value=validate(case['result'],case['body'],False)
        self.assertEqual(await self.call(),{'status':200,'json':{'choices':[]}})
        config=(self.root/'config').read_text()
        self.assertIn(' User NM\n',config)
        self.assertIn(' StrictHostKeyChecking yes\n',config)
        self.assertEqual((self.root/'config.known').read_text(),row['nativeSsh']['host']+' '+row['nativeSsh']['knownHost']+'\n')
        import subprocess
        parsed=subprocess.run(['/usr/bin/ssh','-G','-F',str(self.root/'config'),'atum-relay'],capture_output=True,text=True)
        self.assertEqual(parsed.returncode,0,parsed.stderr)
        self.assertIn('user NM\n',parsed.stdout)
        self.assertEqual(json.loads((self.root/'request').read_bytes()),self.payload)

    async def test_failure_boundary_no_replay(self):
        for mode,code,phase,retry in [('pre','subscription_relay_unavailable','admission',True),('loss','subscription_relay_expired','execution',False),('large','subscription_response_too_large','execution',False)]:
            with self.subTest(mode=mode), patch.dict(os.environ,FAKE_MODE=mode):
                with self.assertRaises(Failure) as caught: await self.call()
                self.assertEqual((caught.exception.code,caught.exception.phase,getattr(caught.exception,'retryable',False)),(code,phase,retry))
        self.assertEqual(self.native.await_count,3)

    async def test_cancel_kills_child(self):
        with patch.dict(os.environ,FAKE_MODE='hang'):
            task=asyncio.create_task(self.call())
            async with asyncio.timeout(10):
                while not (self.root/'request').exists():
                    await asyncio.sleep(.01)
            self.assertTrue((self.root/'request').exists())
            pid=int((self.root/'pid').read_bytes())
            task.cancel()
            with self.assertRaises(asyncio.CancelledError): await task
            with self.assertRaises(ProcessLookupError): os.kill(pid,0)

    async def test_dispatch_lease_and_failure_phases(self):
        from test_chatgpt_relay import RelayTests
        for mode,status,phase,retryable in [('ok',200,None,None),('pre',503,'admission',True),('loss',503,'execution',False)]:
            fixture=RelayTests();fixture.setUp()
            (self.root/'mode').write_text(mode)
            self.native.return_value['deviceServices'][0]['deviceServiceId']=KEY
            with patch.dict(os.environ,ATUM_RELAY_TRANSPORT='ssh',FAKE_MODE=mode), patch('ssh_relay.native_dispatch',self.native), patch('ssh_relay.open_identity',side_effect=lambda *args: os.open(self.root/'key',os.O_RDONLY)), patch('ssh_relay.Path.read_text',return_value='fixture-access'):
                actual,response=await fixture.post('runtime/chatgpt-relay',fixture.body)
            self.assertEqual(actual,status,response)
            self.assertEqual(fixture.actions[0],'admit')
            if status==200:
                self.assertGreaterEqual(fixture.actions.count('check'),1)
            self.assertEqual(fixture.actions[-1],'complete' if status==200 else 'release')
            if phase:
                self.assertEqual(response['error']['phase'],phase)
                self.assertEqual(response['error']['retryable'],retryable)
            self.assertEqual(fixture.calls,[])

    async def test_request_bound_and_route_ambiguity(self):
        for field in ('owner','agent'):
            original=self.payload[field]
            self.payload[field]='00000000-0000-4000-8000-000000000009'
            with self.assertRaises(Failure) as caught: await self.call()
            self.assertEqual(caught.exception.code,'binding_denied')
            self.payload[field]=original
        self.payload['request']={'text':'x'*MAX_RELAY_REQUEST_BYTES}
        with self.assertRaises(Failure) as caught: await self.call()
        self.assertEqual(caught.exception.code,'subscription_request_too_large')
        self.payload['request']={}
        self.native.return_value={'deviceServices':[]}
        with self.assertRaises(Failure) as caught: await self.call()
        self.assertTrue(caught.exception.retryable)
        self.assertFalse((self.root/'request').exists())

    def test_default_and_explicit_lower_limit(self):
        with patch.dict(os.environ):
            os.environ.pop('ATUM_RELAY_MAX_BYTES', None)
            self.assertEqual(relay_limit(), MAX_RELAY_REQUEST_BYTES)
        with patch.dict(os.environ, ATUM_RELAY_MAX_BYTES='800000'):
            self.assertEqual(relay_limit(), 800000)
        with patch.dict(os.environ, ATUM_RELAY_MAX_BYTES=str(MAX_RELAY_REQUEST_BYTES + 1)):
            self.assertEqual(relay_limit(), MAX_RELAY_REQUEST_BYTES)

    async def test_exact_utf8_request_frame_and_pre_io_overflow(self):
        self.payload['request'] = {'text': '漢' * 300000}
        raw = json.dumps(self.payload, ensure_ascii=False, separators=(',', ':')).encode()
        self.payload['request']['text'] += 'x' * (MAX_RELAY_REQUEST_BYTES - len(raw))
        await self.call()
        self.assertEqual(len((self.root/'request').read_bytes()), MAX_RELAY_REQUEST_BYTES)
        self.assertLess(len(json.dumps(self.payload['request'], ensure_ascii=False).encode()), MAX_RELAY_REQUEST_BYTES)
        self.native.reset_mock()
        self.payload['request']['text'] += 'x'
        with patch('ssh_relay.open_identity') as identity, patch('ssh_relay.asyncio.create_subprocess_exec') as spawn:
            with self.assertRaises(Failure) as caught:
                await relay(object(), {}, self.body, self.payload)
        self.assertEqual((caught.exception.code, caught.exception.phase), ('subscription_request_too_large', 'admission'))
        self.native.assert_not_awaited()
        identity.assert_not_called()
        spawn.assert_not_called()

    async def test_exact_response_frame_and_explicit_lower_cap(self):
        response = {'status': 200, 'json': {'choices': ['漢' * 300000]}}
        raw = json.dumps(response, ensure_ascii=False, separators=(',', ':')).encode()
        response['json']['choices'][0] += 'x' * (MAX_RELAY_RESPONSE_BYTES - len(raw))
        raw = json.dumps(response, ensure_ascii=False, separators=(',', ':')).encode()
        self.assertEqual(len(raw), MAX_RELAY_RESPONSE_BYTES)
        (self.root/'response').write_bytes(raw)
        self.assertEqual(await self.call(), response)
        with patch.dict(os.environ, ATUM_RELAY_MAX_BYTES='800000'):
            with self.assertRaises(Failure) as caught:
                await self.call()
        self.assertEqual((caught.exception.code, caught.exception.phase, caught.exception.retryable),
                         ('subscription_response_too_large', 'execution', False))
        self.payload['request'] = {'text': 'x' * 800000}
        self.native.reset_mock()
        with patch.dict(os.environ, ATUM_RELAY_MAX_BYTES='800000'):
            with self.assertRaises(Failure) as caught:
                await self.call()
        self.assertEqual(caught.exception.phase, 'admission')
        self.native.assert_not_awaited()

    async def test_http_native_large_utf8_and_complete_response_bound(self):
        import httpx
        from app import create_app, VERSION
        from test_chatgpt_relay import RelayTests
        for size in (900000, MAX_RELAY_RESPONSE_BYTES, MAX_RELAY_RESPONSE_BYTES + 1):
            with self.subTest(size=size):
                fixture = RelayTests()
                fixture.setUp()
                fixture.body['request']['messages'] = ['漢' * 300000]
                completion = {'choices': [{'message': {'content': '漢' * 200000}}]}
                envelope = {'contract_version': VERSION, 'data': {
                    'connection_id': KEY, 'relay_revision': 7, 'chatgpt_google_revision': 3,
                    'response': completion}}
                raw = json.dumps(envelope, ensure_ascii=False, separators=(',', ':')).encode()
                completion['choices'][0]['message']['content'] += 'x' * (size - len(raw))
                framed = json.dumps({'status': 200, 'json': completion}, ensure_ascii=False, separators=(',', ':')).encode()
                self.assertLess(len(framed), MAX_RELAY_RESPONSE_BYTES)
                (self.root/'response').write_bytes(framed)
                self.native.return_value['deviceServices'][0]['deviceServiceId'] = KEY
                self.native.reset_mock()
                with patch.dict(os.environ, ATUM_RELAY_TRANSPORT='ssh'), patch('ssh_relay.native_dispatch', self.native), patch('ssh_relay.open_identity', side_effect=lambda *args: os.open(self.root/'key', os.O_RDONLY)), patch('ssh_relay.Path.read_text', return_value='fixture-access'):
                    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(fixture.bridge)), base_url='http://bridge') as client:
                        raw_request = json.dumps(fixture.body, ensure_ascii=False, separators=(',', ':')).encode()
                        self.assertGreater(len(raw_request), 800000)
                        result = await client.post('/v1/runtime/chatgpt-relay', headers={**fixture.headers, 'content-type': 'application/json'}, content=raw_request)
                self.native.assert_awaited_once()
                self.assertGreater(len((self.root/'request').read_bytes()), 800000)
                if size <= MAX_RELAY_RESPONSE_BYTES:
                    self.assertEqual(result.status_code, 200, result.text[:200])
                    self.assertEqual(len(result.content), size)
                    self.assertEqual(result.json(), envelope)
                    self.assertEqual(fixture.actions[-1], 'complete')
                else:
                    self.assertEqual(result.status_code, 502)
                    self.assertEqual(result.json()['error'], {
                        'kind': 'refused', 'code': 'subscription_response_too_large',
                        'phase': 'execution', 'retryable': False})
                    self.assertNotIn('complete', fixture.actions)
                    self.assertEqual(fixture.actions[-1], 'release')
                self.assertEqual(fixture.calls, [])

    def test_custody_vector_and_unsafe_files(self):
        owner='00000000-0000-4000-8000-000000000001'
        agent='00000000-0000-4000-8000-000000000002'
        self.assertEqual(custody_name(owner,agent),'agent-2b5ca21ab84f03796b3e166ff7eb1c1337d32bed7b3daea6e66832f21e4bb497')
        binding=self.root/custody_name(owner,agent);binding.mkdir(mode=0o700)
        key=binding/'mac-relay-key';key.write_text('fixture');key.chmod(0o600)
        real_fstat=os.fstat
        def root_owned(fd):
            info=real_fstat(fd)
            values=list(info);values[4]=0;values[5]=10010
            return os.stat_result(values)
        with patch('ssh_relay.os.fstat',side_effect=root_owned):
            (binding/'mac-ssh-key').write_text('shell-must-never-be-read')
            fd=open_identity(self.root,owner,agent)
            self.assertEqual(os.read(fd,100),b'fixture')
            os.close(fd)
            with patch('ssh_relay.os.fstat',return_value=os.stat_result((stat.S_IFDIR|0o750,0,0,1,0,9999,0,0,0,0))):
                with self.assertRaises(OSError):open_identity(self.root,owner,agent)
            key.chmod(0o640)
            binding.chmod(0o750)
            fd=open_identity(self.root,owner,agent);os.close(fd)
            os.link(key,binding/'hardlink')
            with self.assertRaises(OSError):open_identity(self.root,owner,agent)
            (binding/'hardlink').unlink()
            key.chmod(0o660)
            with self.assertRaises(OSError):open_identity(self.root,owner,agent)
            key.chmod(0o644)
            with self.assertRaises(OSError):open_identity(self.root,owner,agent)
            key.unlink();key.symlink_to(__file__)
            with self.assertRaises(OSError):open_identity(self.root,owner,agent)
            key.unlink();os.mkfifo(key)
            with self.assertRaises(OSError):open_identity(self.root,owner,agent)
            key.unlink();(binding/'mac-ssh-key').unlink();binding.rmdir();binding.symlink_to(self.root,target_is_directory=True)
            with self.assertRaises(OSError):open_identity(self.root,owner,agent)
        binding.unlink();binding.mkdir(mode=0o700);key.write_text('fixture');key.chmod(0o600)
        # Foreign ownership fails before reading any key.
        with patch('ssh_relay.os.fstat',return_value=os.stat_result((stat.S_IFDIR|0o700,0,0,1,12345,0,0,0,0,0))):
            with self.assertRaises(OSError):open_identity(self.root,owner,agent)
        with self.assertRaises(Failure):custody_name(owner.upper().replace('00000000','AAAAAAAA',1),agent)

    async def test_single_route_must_match_admitted_device(self):
        self.payload['device_service_id']=AGENT
        with self.assertRaises(Failure) as caught: await self.call()
        self.assertTrue(caught.exception.retryable)
        self.assertFalse((self.root/'request').exists())

    async def test_child_reaped_before_cleanup_and_atomic_key_creation(self):
        real_tempdir = tempfile.TemporaryDirectory
        real_open = os.open
        case = self
        class CheckedDirectory(real_tempdir):
            def __exit__(self, *args):
                pid = int((case.root/'pid').read_bytes())
                with case.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)
                return super().__exit__(*args)
        with patch.dict(os.environ, FAKE_MODE='linger'), patch(
            'ssh_relay.tempfile.TemporaryDirectory', CheckedDirectory
        ), patch('ssh_relay.os.open', wraps=real_open) as opened:
            self.assertEqual((await self.call())['status'], 200)
        key_calls = [c for c in opened.call_args_list if Path(c.args[0]).name == 'identity']
        self.assertEqual(len(key_calls), 1)
        self.assertEqual(key_calls[0].args[1:], (
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600))

    async def test_cleanup_permission_error_preserves_success(self):
        import shutil
        real_rmtree = shutil.rmtree
        def failed_cleanup(name, **kwargs):
            # Exercise TemporaryDirectory's actual OSError handling.
            kwargs['onexc'](os.rmdir, name, OSError('fixture cleanup failure'))
            real_rmtree(name, **kwargs)
        with patch('tempfile._shutil.rmtree', side_effect=failed_cleanup) as cleanup:
            self.assertEqual((await self.call())['status'], 200)
        cleanup.assert_called_once()

    def test_custody_root_owner_and_write_bits(self):
        real_fstat = os.fstat
        for uid, mode in ((12345, 0o750), (0, 0o770), (0, 0o752)):
            def unsafe_root(fd):
                values = list(real_fstat(fd))
                values[0] = stat.S_IFDIR | mode
                values[4] = uid
                return os.stat_result(values)
            with self.subTest(uid=uid, mode=mode), patch('ssh_relay.os.fstat', side_effect=unsafe_root), patch(
                'ssh_relay.custody_name'
            ) as binding:
                with self.assertRaisesRegex(OSError, 'unsafe custody root'):
                    open_identity(self.root, OWNER, AGENT)
                binding.assert_not_called()

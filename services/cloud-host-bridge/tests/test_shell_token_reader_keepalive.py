"""Real loopback mTLS keep-alive pooling tests for ShellTokenReader."""
import asyncio
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from app import VERSION  # noqa: E402
from errors import Failure  # noqa: E402
from token_pull import ShellTokenReader  # noqa: E402


def _make_mtls_certs(directory: Path):
    """Create ephemeral CA, localhost server cert (SAN=127.0.0.1), and client cert."""
    ca_key = directory / 'ca.key'
    ca_cert = directory / 'ca.pem'
    srv_key = directory / 'srv.key'
    srv_csr = directory / 'srv.csr'
    srv_cert = directory / 'srv.pem'
    cli_key = directory / 'cli.key'
    cli_csr = directory / 'cli.csr'
    cli_cert = directory / 'cli.pem'
    ca_ext = directory / 'ca.ext'
    ca_ext.write_text(
        'basicConstraints=critical,CA:TRUE,pathlen:0\n'
        'keyUsage=critical,keyCertSign,cRLSign\n'
        'subjectKeyIdentifier=hash\n'
        'authorityKeyIdentifier=keyid:always,issuer\n'
    )
    srv_ext = directory / 'srv.ext'
    srv_ext.write_text(
        'basicConstraints=CA:FALSE\n'
        'keyUsage=digitalSignature,keyEncipherment\n'
        'extendedKeyUsage=serverAuth\n'
        'subjectKeyIdentifier=hash\n'
        'authorityKeyIdentifier=keyid,issuer\n'
        'subjectAltName=IP:127.0.0.1,DNS:localhost\n'
    )
    cli_ext = directory / 'cli.ext'
    cli_ext.write_text(
        'basicConstraints=CA:FALSE\n'
        'keyUsage=digitalSignature\n'
        'extendedKeyUsage=clientAuth\n'
        'subjectKeyIdentifier=hash\n'
        'authorityKeyIdentifier=keyid,issuer\n'
    )

    def run(*args):
        subprocess.run(['openssl', *args], check=True, capture_output=True)

    run('req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
        '-nodes', '-keyout', str(ca_key), '-out', str(ca_cert), '-days', '1',
        '-subj', '/CN=test-ca', '-addext', 'basicConstraints=critical,CA:TRUE,pathlen:0',
        '-addext', 'keyUsage=critical,keyCertSign,cRLSign',
        '-addext', 'subjectKeyIdentifier=hash',
        '-addext', 'authorityKeyIdentifier=keyid:always,issuer')
    run('req', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
        '-nodes', '-keyout', str(srv_key), '-out', str(srv_csr), '-subj', '/CN=127.0.0.1')
    run('x509', '-req', '-in', str(srv_csr), '-CA', str(ca_cert), '-CAkey', str(ca_key),
        '-CAcreateserial', '-out', str(srv_cert), '-days', '1', '-extfile', str(srv_ext))
    run('req', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
        '-nodes', '-keyout', str(cli_key), '-out', str(cli_csr), '-subj', '/CN=bridge-client')
    run('x509', '-req', '-in', str(cli_csr), '-CA', str(ca_cert), '-CAkey', str(ca_key),
        '-CAcreateserial', '-out', str(cli_cert), '-days', '1', '-extfile', str(cli_ext))
    return {
        'ca': str(ca_cert),
        'srv_cert': str(srv_cert),
        'srv_key': str(srv_key),
        'cli_cert': str(cli_cert),
        'cli_key': str(cli_key),
    }


class KeepAliveMTLSServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, certs):
        self.certs = certs
        self.lock = threading.Lock()
        self.accepts = 0
        self.requests = 0
        self.idempotency_keys = []
        self.active_sockets = set()
        self.next_status = 200
        self.force_close = False
        self.redirect_to = None
        self.oversized_bytes = 0
        self.paths_seen = []
        self.ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ssl_ctx.load_cert_chain(certs['srv_cert'], certs['srv_key'])
        self.ssl_ctx.load_verify_locations(cafile=certs['ca'])
        self.ssl_ctx.verify_mode = ssl.CERT_REQUIRED
        super().__init__(('127.0.0.1', 0), self._make_handler())
        self.port = self.server_address[1]

    def get_request(self):
        newsock, addr = super().get_request()
        tls_sock = self.ssl_ctx.wrap_socket(newsock, server_side=True)
        with self.lock:
            self.accepts += 1
            self.active_sockets.add(tls_sock)
        return tls_sock, addr

    def shutdown_request(self, request):
        with self.lock:
            self.active_sockets.discard(request)
        super().shutdown_request(request)

    def drop_idle_sockets(self):
        with self.lock:
            sockets = list(self.active_sockets)
        for sock in sockets:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass

    def _make_handler(self):
        srv = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def log_message(self, fmt, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get('Content-Length', '0'))
                raw = self.rfile.read(length) if length else b'{}'
                body = json.loads(raw.decode('utf-8'))
                with srv.lock:
                    srv.requests += 1
                    srv.paths_seen.append(self.path)
                    srv.idempotency_keys.append(self.headers.get('Idempotency-Key'))
                    status = srv.next_status
                    force_close = srv.force_close
                    redirect_to = srv.redirect_to
                    oversized_bytes = srv.oversized_bytes
                if body.get('phase') == 'delivery_claim':
                    # The gateway consumed the claim but its response was lost.
                    self.close_connection = True
                    return
                if redirect_to is not None:
                    self.send_response(302)
                    self.send_header('Location', redirect_to)
                    self.send_header('Content-Length', '0')
                    self.send_header('X-Atum-Host-Bridge-Contract', VERSION)
                    self.end_headers()
                    return
                if oversized_bytes > 0:
                    payload = b'x' * oversized_bytes
                else:
                    payload = json.dumps({'ok': True, 'seq': body.get('seq', 0)}).encode('utf-8')
                self.send_response(status)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(payload) + int(body.get('truncated', False))))
                self.send_header('X-Atum-Host-Bridge-Contract', VERSION)
                if force_close:
                    self.send_header('Connection', 'close')
                    self.close_connection = True
                self.end_headers()
                try:
                    self.wfile.write(payload)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    self.close_connection = True

        return Handler


class ShellTokenReaderKeepAliveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(prefix='atum-reader-mtls-')
        cls.addClassCleanup(cls._tmp.cleanup)
        cls.certs = _make_mtls_certs(Path(cls._tmp.name))

    def setUp(self):
        self.server = KeepAliveMTLSServer(self.certs)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True)
        self.thread.start()
        self.addCleanup(self._stop_server)

    def _stop_server(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)

    def make_reader(self, path='/v1/runtime/model-key'):
        reader = ShellTokenReader({
            'url': f'https://127.0.0.1:{self.server.port}{path}',
            'ca_file': self.certs['ca'],
            'cert_file': self.certs['cli_cert'],
            'key_file': self.certs['cli_key'],
        })
        self.addCleanup(reader.close)
        return reader

    def test_sequential_posts_reuse_single_mtls_keepalive_connection(self):
        reader = self.make_reader()
        for seq in range(5):
            result = reader.post({'authorization': 'Bearer secret'}, {'seq': seq})
            self.assertEqual(result, {'ok': True, 'seq': seq})
        self.assertEqual(self.server.requests, 5)
        self.assertEqual(self.server.accepts, 1)  # single TLS+TCP connection reused across all 5 calls
        self.assertEqual(reader.idle_connection_count(), 1)
        reader.close()
        self.assertEqual(reader.idle_connection_count(), 0)

    def test_async_calls_reuse_single_mtls_keepalive_connection(self):
        reader = self.make_reader()

        async def run():
            try:
                for seq in range(5):
                    result = await reader({'authorization': 'Bearer secret'}, {'seq': seq})
                    self.assertEqual(result, {'ok': True, 'seq': seq})
                self.assertEqual(self.server.requests, 5)
                self.assertEqual(self.server.accepts, 1)
                self.assertEqual(reader.idle_connection_count(), 1)
            finally:
                await reader.aclose()
            self.assertEqual(reader.idle_connection_count(), 0)

        asyncio.run(run())

    def test_concurrent_posts_are_thread_safe_and_bounded_by_max_idle(self):
        reader = self.make_reader()
        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(lambda i: reader.post({'authorization': 'Bearer secret'}, {'seq': i}), range(24)))
        self.assertEqual([r['seq'] for r in results], list(range(24)))
        self.assertEqual(self.server.requests, 24)
        self.assertLessEqual(reader.idle_connection_count(), ShellTokenReader.MAX_IDLE_CONNECTIONS)
        self.assertLess(self.server.accepts, 24)

    def test_stale_idle_socket_closed_by_peer_reconnects_cleanly(self):
        reader = self.make_reader()
        self.assertEqual(reader.post({'authorization': 'Bearer secret'}, {'seq': 1}), {'ok': True, 'seq': 1})
        self.assertEqual(self.server.accepts, 1)
        self.assertEqual(reader.idle_connection_count(), 1)

        # Peer closes the idle keep-alive socket (simulating Nginx/Shell idle timeout).
        self.server.drop_idle_sockets()
        time.sleep(0.05)

        # Next call detects stale socket, reconnects cleanly, and returns 200 (zero spurious 503).
        self.assertEqual(reader.post({'authorization': 'Bearer secret'}, {'seq': 2}), {'ok': True, 'seq': 2})
        self.assertEqual(self.server.accepts, 2)
        self.assertEqual(self.server.requests, 2)

    def test_connection_close_and_5xx_never_return_socket_to_pool(self):
        reader = self.make_reader()
        self.server.force_close = True
        self.assertEqual(reader.post({'authorization': 'Bearer secret'}, {'seq': 1}), {'ok': True, 'seq': 1})
        self.assertEqual(reader.idle_connection_count(), 0)

        self.server.force_close = False
        self.server.next_status = 500
        with self.assertRaises(Failure) as caught:
            reader.post({'authorization': 'Bearer secret'}, {'seq': 2})
        self.assertEqual(caught.exception.status, 503)
        self.assertEqual(reader.idle_connection_count(), 0)

    def test_mid_send_stale_reused_socket_retries_once_with_same_idempotency_key(self):
        reader = self.make_reader()
        seen_keys = []

        def handler(request):
            seen_keys.append(request.headers['Idempotency-Key'])
            if len(seen_keys) == 1:
                raise httpx.RemoteProtocolError('peer closed idle socket')
            return httpx.Response(
                200,
                content=json.dumps({'ok': True, 'seq': 9}).encode('utf-8'),
                headers={'X-Atum-Host-Bridge-Contract': VERSION},
            )

        reader._sync_transport = httpx.MockTransport(handler)
        with patch.object(ShellTokenReader, '_idle_count', return_value=1):
            result = reader.post({'authorization': 'Bearer secret'}, {'seq': 9})
        self.assertEqual(result, {'ok': True, 'seq': 9})
        self.assertEqual(len(seen_keys), 2)
        self.assertEqual(seen_keys[0], seen_keys[1])  # exact same Idempotency-Key preserved!

    def test_fresh_dial_error_never_retries(self):
        reader = self.make_reader()
        attempts = []

        def handler(_request):
            attempts.append(1)
            raise httpx.RemoteProtocolError('fresh connection failed')

        reader._sync_transport = httpx.MockTransport(handler)
        with self.assertRaises(httpx.RemoteProtocolError):
            reader.post({'authorization': 'Bearer secret'}, {'seq': 1})
        self.assertEqual(len(attempts), 1)

    def test_lost_guest_claim_response_is_never_replayed(self):
        reader = self.make_reader('/v1/runtime/guest')
        reader.post({}, {'phase': 'delivery_list'})
        with self.assertRaises(httpx.RemoteProtocolError):
            reader.post({}, {'phase': 'delivery_claim'})
        self.assertEqual(self.server.requests, 2)
        self.assertEqual(reader.idle_connection_count(), 0)

    def test_truncated_response_with_valid_json_is_refused_without_retry(self):
        reader = self.make_reader()
        reader.post({}, {})
        self.server.force_close = True
        with self.assertRaises(Failure):
            reader.post({}, {'truncated': True})
        self.assertEqual(self.server.requests, 2)
        self.assertEqual(reader.idle_connection_count(), 0)

    def test_async_concurrent_calls_are_safe_and_bounded_by_max_idle(self):
        reader = self.make_reader()

        async def run():
            try:
                results = await asyncio.gather(*(
                    reader({'authorization': 'Bearer secret'}, {'seq': i}) for i in range(24)
                ))
                self.assertEqual([r['seq'] for r in results], list(range(24)))
                self.assertEqual(self.server.requests, 24)
                self.assertLessEqual(reader.idle_connection_count(), ShellTokenReader.MAX_IDLE_CONNECTIONS)
                self.assertLess(self.server.accepts, 24)
            finally:
                await reader.aclose()
            self.assertEqual(reader.idle_connection_count(), 0)

        asyncio.run(run())

    def test_async_stale_idle_socket_closed_by_peer_reconnects_cleanly(self):
        reader = self.make_reader()

        async def run():
            try:
                self.assertEqual(await reader({'authorization': 'Bearer secret'}, {'seq': 1}), {'ok': True, 'seq': 1})
                self.assertEqual(self.server.accepts, 1)
                self.assertEqual(reader.idle_connection_count(), 1)
                self.server.drop_idle_sockets()
                await asyncio.sleep(0.05)
                self.assertEqual(await reader({'authorization': 'Bearer secret'}, {'seq': 2}), {'ok': True, 'seq': 2})
                self.assertEqual(self.server.accepts, 2)
                self.assertEqual(self.server.requests, 2)
            finally:
                await reader.aclose()

        asyncio.run(run())

    def test_async_lost_guest_claim_response_is_never_replayed(self):
        reader = self.make_reader('/v1/runtime/guest')

        async def run():
            try:
                await reader({}, {'phase': 'delivery_list'})
                with self.assertRaises(httpx.RemoteProtocolError):
                    await reader({}, {'phase': 'delivery_claim'})
                self.assertEqual(self.server.requests, 2)
                self.assertEqual(reader.idle_connection_count(), 0)
            finally:
                await reader.aclose()

        asyncio.run(run())

    def test_redirect_response_is_refused_and_never_followed(self):
        reader = self.make_reader()
        self.server.redirect_to = f'https://127.0.0.1:{self.server.port}/v1/runtime/other'
        with self.assertRaises(Failure) as sync_err:
            reader.post({'authorization': 'Bearer secret'}, {'seq': 1})
        self.assertEqual(sync_err.exception.status, 503)

        async def run():
            try:
                with self.assertRaises(Failure) as async_err:
                    await reader({'authorization': 'Bearer secret'}, {'seq': 2})
                self.assertEqual(async_err.exception.status, 503)
            finally:
                await reader.aclose()

        asyncio.run(run())
        self.assertEqual(self.server.paths_seen, ['/v1/runtime/model-key', '/v1/runtime/model-key'])

    def test_oversized_response_is_refused_and_drops_connection(self):
        reader = self.make_reader()
        self.server.oversized_bytes = ShellTokenReader.MAX_RESPONSE_BYTES + 128
        with self.assertRaises(Failure) as sync_err:
            reader.post({'authorization': 'Bearer secret'}, {'seq': 1})
        self.assertEqual(sync_err.exception.status, 503)
        self.assertEqual(reader.idle_connection_count(), 0)

        async def run():
            try:
                with self.assertRaises(Failure) as async_err:
                    await reader({'authorization': 'Bearer secret'}, {'seq': 2})
                self.assertEqual(async_err.exception.status, 503)
                self.assertEqual(reader.idle_connection_count(), 0)
            finally:
                await reader.aclose()

        asyncio.run(run())

    def test_trust_env_disabled_ignores_proxy_environment(self):
        reader = self.make_reader()
        with patch.dict(os.environ, {'HTTPS_PROXY': 'http://127.0.0.1:1', 'ALL_PROXY': 'http://127.0.0.1:1'}):
            self.assertEqual(reader.post({'authorization': 'Bearer secret'}, {'seq': 1}), {'ok': True, 'seq': 1})

            async def run():
                try:
                    self.assertEqual(await reader({'authorization': 'Bearer secret'}, {'seq': 2}), {'ok': True, 'seq': 2})
                finally:
                    await reader.aclose()

            asyncio.run(run())


if __name__ == '__main__':
    unittest.main()

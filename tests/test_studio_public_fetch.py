"""Tests for studio_public_fetch, anti-TOCTOU loader, SSRF/TLS pinning, and budgets."""
from __future__ import annotations

import gzip
import http.server
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / 'scripts') not in sys.path:
    sys.path.insert(0, str(ROOT / 'scripts'))

import studio_public_fetch_loader as loader  # noqa: E402


def _make_cert(tmp_dir: Path, san: str, cn: str = 'public.example.test') -> tuple[Path, Path]:
    cert = tmp_dir / f'{cn}.cert.pem'
    key = tmp_dir / f'{cn}.key.pem'
    subprocess.run(
        [
            'openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
            '-keyout', str(key), '-out', str(cert), '-days', '1',
            '-subj', f'/CN={cn}',
            '-addext', f'subjectAltName={san}',
        ],
        check=True,
        capture_output=True,
    )
    return cert, key


class _TLSEndpoint:
    def __init__(self, handler_cls, cert: Path, key: Path):
        self.httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), handler_cls)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=str(cert), keyfile=str(key))
        self.httpd.socket = ctx.wrap_socket(self.httpd.socket, server_side=True)
        self.port = self.httpd.server_port
        self._thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *_args):
        self.httpd.shutdown()
        self.httpd.server_close()


class PublicFetchTests(unittest.TestCase):
    def test_anti_toctou_loader_blocks_missing_or_tampered_module(self):
        mod = loader.load_studio_public_fetch(force_reload=True)
        self.assertTrue(hasattr(mod, 'fetch_rss'))

        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            fake_mod = t / 'studio_public_fetch.py'
            fake_sha = t / 'studio_public_fetch.py.sha256'
            fake_mod.write_text('x = 1\n', encoding='utf-8')
            fake_sha.write_text('0' * 64, encoding='utf-8')
            with (
                patch.object(loader, 'APPROVED_FETCH_PATH', fake_mod),
                patch.object(loader, 'APPROVED_SHA_PATH', fake_sha),
            ):
                with self.assertRaises(loader.PublicFetchLoadError):
                    loader.load_studio_public_fetch(force_reload=True)
                fake_mod.unlink()
                with self.assertRaises(loader.PublicFetchLoadError):
                    loader.load_studio_public_fetch(force_reload=True)

    def test_rejects_loopback_private_and_credentials_before_dialing(self):
        mod = loader.load_studio_public_fetch()
        for bad_url in (
            'http://example.com/feed.xml',
            'https://user:pass@example.com/feed.xml',
            'https://127.0.0.1/feed.xml',
            'https://10.0.0.1/feed.xml',
            'https://192.168.1.5/feed.xml',
            'https://[::1]/feed.xml',
            'https://[::ffff:127.0.0.1]/feed.xml',
            'https://localhost/feed.xml',
        ):
            with self.subTest(url=bad_url):
                with self.assertRaises(mod.PublicFetchError):
                    mod.validate_public_https_url(bad_url)

    def test_literal_public_ip_tls_sni_wrapper_with_local_tls_fixture(self):
        mod = loader.load_studio_public_fetch()

        class OkHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'ok')

            def log_message(self, *_args):
                pass

        with tempfile.TemporaryDirectory() as tmp:
            cert, key = _make_cert(Path(tmp), 'IP:93.184.216.34', cn='93.184.216.34')
            with _TLSEndpoint(OkHandler, cert, key) as ep:
                ctx = ssl.create_default_context(cafile=str(cert))
                sock = socket.create_connection(('127.0.0.1', ep.port), timeout=3)
                try:
                    wrapped = mod.wrap_validated_tls(sock, '93.184.216.34', ssl_context=ctx)
                    wrapped.close()
                except Exception:
                    sock.close()
                    raise

                sock2 = socket.create_connection(('127.0.0.1', ep.port), timeout=3)
                try:
                    with self.assertRaises(mod.PublicFetchError):
                        mod.wrap_validated_tls(sock2, '93.184.216.35', ssl_context=ctx)
                finally:
                    sock2.close()

    def test_controlled_dns_single_resolution_and_redirect_limits(self):
        mod = loader.load_studio_public_fetch()
        public_ip = '93.184.216.34'
        dns_calls = 0

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path.startswith('/redir/'):
                    hop = int(self.path.rsplit('/', 1)[-1])
                    self.send_response(302)
                    self.send_header('Location', f'https://public.example.test:{self.server.server_port}/redir/{hop + 1}')
                    self.end_headers()
                    return
                if self.path == '/downgrade':
                    self.send_response(302)
                    self.send_header('Location', 'http://public.example.test/plain')
                    self.end_headers()
                    return
                if self.path == '/bomb':
                    payload = gzip.compress(b'A' * (4 * 1024 * 1024 + 64))
                    self.send_response(200)
                    self.send_header('Content-Encoding', 'gzip')
                    self.send_header('Content-Length', str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                self.send_response(200)
                self.send_header('Content-Type', 'application/rss+xml')
                self.end_headers()
                self.wfile.write(b'<rss><channel></channel></rss>')

            def log_message(self, *_args):
                pass

        with tempfile.TemporaryDirectory() as tmp:
            cert, key = _make_cert(Path(tmp), 'DNS:public.example.test', cn='public.example.test')
            with _TLSEndpoint(Handler, cert, key) as ep:
                real_getaddrinfo = socket.getaddrinfo
                real_socket_cls = socket.socket
                real_ctx = ssl.create_default_context

                class _MappedSocket(real_socket_cls):
                    def __init__(self, *args, **kwargs):
                        super().__init__(*args, **kwargs)
                        self._mapped = None

                    def connect(self, addr):
                        if isinstance(addr, tuple) and addr[0] == public_ip:
                            self._mapped = addr
                            return super().connect(('127.0.0.1', addr[1]))
                        return super().connect(addr)

                    def getpeername(self):
                        return self._mapped if self._mapped is not None else super().getpeername()

                def controlled_dns(host, port, *args, **kwargs):
                    nonlocal dns_calls
                    if host == 'public.example.test':
                        dns_calls += 1
                        if dns_calls == 1:
                            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', (public_ip, int(port)))]
                        return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('10.0.0.2', int(port)))]
                    return real_getaddrinfo(host, port, *args, **kwargs)

                def test_ctx(*args, **kwargs):
                    c = real_ctx(*args, **kwargs)
                    c.load_verify_locations(cafile=str(cert))
                    return c

                with (
                    patch('socket.getaddrinfo', side_effect=controlled_dns),
                    patch('socket.socket', _MappedSocket),
                    patch('ssl.create_default_context', side_effect=test_ctx),
                ):
                    resp = mod.fetch_rss(f'https://public.example.test:{ep.port}/ok')
                    self.assertEqual(resp.status, 200)
                    self.assertEqual(dns_calls, 1)
                    self.assertEqual(resp.hops[0].connected_ip, public_ip)

                    # Second DNS call returns private IP -> rejected.
                    with self.assertRaises(mod.PublicFetchError):
                        mod.fetch_rss(f'https://public.example.test:{ep.port}/ok')

                # Reset DNS to always return public IP for redirect & gzip bomb tests.
                def always_public_dns(host, port, *args, **kwargs):
                    if host == 'public.example.test':
                        return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', (public_ip, int(port)))]
                    return real_getaddrinfo(host, port, *args, **kwargs)

                with (
                    patch('socket.getaddrinfo', side_effect=always_public_dns),
                    patch('socket.socket', _MappedSocket),
                    patch('ssl.create_default_context', side_effect=test_ctx),
                ):
                    with self.assertRaises(mod.PublicFetchError):
                        mod.fetch_rss(f'https://public.example.test:{ep.port}/redir/0')
                    with self.assertRaises(mod.PublicFetchError):
                        mod.fetch_rss(f'https://public.example.test:{ep.port}/downgrade')
                    with self.assertRaises(mod.PublicFetchError):
                        mod.fetch_rss(f'https://public.example.test:{ep.port}/bomb')


if __name__ == '__main__':
    unittest.main()

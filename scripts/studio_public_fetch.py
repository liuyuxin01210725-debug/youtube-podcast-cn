"""Restricted public HTTPS fetcher with per-hop DNS/IP/TLS pinning and streaming budgets."""
from __future__ import annotations

from dataclasses import dataclass
import hashlib
import http.client
import ipaddress
import os
from pathlib import Path
import socket
import ssl
import time
from typing import Callable
from urllib.parse import urljoin, urlsplit
import xml.parsers.expat
import zlib

MAX_REDIRECTS = 3

RSS_CONNECT_TIMEOUT_S = 3.0
RSS_TOTAL_TIMEOUT_S = 15.0
RSS_MAX_WIRE_BYTES = 1 * 1024 * 1024
RSS_MAX_DECODED_BYTES = 4 * 1024 * 1024

VTT_MAX_WIRE_BYTES = 2 * 1024 * 1024
VTT_MAX_DECODED_BYTES = 2 * 1024 * 1024

AUDIO_CONNECT_TIMEOUT_S = 10.0
AUDIO_READ_TIMEOUT_S = 30.0
AUDIO_TOTAL_TIMEOUT_S = 30 * 60.0
AUDIO_MAX_BYTES = 2 * 1024 * 1024 * 1024

PODCAST_NS = 'https://podcastindex.org/namespace/1.0'


class PublicFetchError(RuntimeError):
    """Raised when a restricted public HTTPS fetch fails validation or budget."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


@dataclass(frozen=True)
class FetchBudget:
    connect_timeout_s: float
    read_timeout_s: float
    total_timeout_s: float
    max_wire_bytes: int
    max_decoded_bytes: int
    allow_gzip: bool = True
    max_redirects: int = MAX_REDIRECTS


RSS_BUDGET = FetchBudget(
    connect_timeout_s=RSS_CONNECT_TIMEOUT_S,
    read_timeout_s=RSS_TOTAL_TIMEOUT_S,
    total_timeout_s=RSS_TOTAL_TIMEOUT_S,
    max_wire_bytes=RSS_MAX_WIRE_BYTES,
    max_decoded_bytes=RSS_MAX_DECODED_BYTES,
    allow_gzip=True,
)

PAGE_BUDGET = RSS_BUDGET

VTT_BUDGET = FetchBudget(
    connect_timeout_s=RSS_CONNECT_TIMEOUT_S,
    read_timeout_s=RSS_TOTAL_TIMEOUT_S,
    total_timeout_s=RSS_TOTAL_TIMEOUT_S,
    max_wire_bytes=VTT_MAX_WIRE_BYTES,
    max_decoded_bytes=VTT_MAX_DECODED_BYTES,
    allow_gzip=True,
)

AUDIO_BUDGET = FetchBudget(
    connect_timeout_s=AUDIO_CONNECT_TIMEOUT_S,
    read_timeout_s=AUDIO_READ_TIMEOUT_S,
    total_timeout_s=AUDIO_TOTAL_TIMEOUT_S,
    max_wire_bytes=AUDIO_MAX_BYTES,
    max_decoded_bytes=AUDIO_MAX_BYTES,
    allow_gzip=False,
)


@dataclass(frozen=True)
class HopRecord:
    url: str
    host: str
    port: int
    resolved_ips: tuple[str, ...]
    connected_ip: str
    peer_ip: str
    sni_hostname: str
    http_host: str
    status: int


@dataclass(frozen=True)
class FetchResponse:
    final_url: str
    status: int
    content_type: str
    content_encoding: str
    wire_bytes: int
    decoded_bytes: int
    body: bytes
    headers: dict[str, str]
    hops: tuple[HopRecord, ...]


@dataclass(frozen=True)
class AudioFetchResult:
    final_url: str
    status: int
    content_type: str
    wire_bytes: int
    disk_bytes: int
    sha256: str
    path: Path
    hops: tuple[HopRecord, ...]


def _normalize_ip(raw_ip: str) -> ipaddress.IPv4Address | ipaddress.IPv6Address:
    ip = ipaddress.ip_address(raw_ip.split('%', 1)[0])
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        return ip.ipv4_mapped
    return ip


def is_global_unicast_ip(raw_ip: str) -> bool:
    try:
        ip = _normalize_ip(raw_ip)
    except ValueError:
        return False
    return bool(
        ip.is_global
        and not ip.is_private
        and not ip.is_loopback
        and not ip.is_link_local
        and not ip.is_multicast
        and not ip.is_reserved
        and not ip.is_unspecified
    )


def validate_public_https_url(url: str) -> tuple[str, str, int, str]:
    """Validate HTTPS URL without credentials or non-public literal IPs.

    Returns (normalized_url, hostname, port, http_host_authority).
    """
    if not isinstance(url, str):
        raise PublicFetchError('invalid_url', 'URL 必须是字符串')
    text = url.strip()
    if not text or len(text) > 2000 or any(ch.isspace() for ch in text):
        raise PublicFetchError('invalid_url', 'URL 格式无效或包含空白')
    try:
        parsed = urlsplit(text)
    except ValueError as exc:
        raise PublicFetchError('invalid_url', 'URL 解析失败') from exc
    if parsed.scheme.lower() != 'https':
        raise PublicFetchError('non_https', '仅允许 HTTPS 链接')
    if parsed.username or parsed.password:
        raise PublicFetchError('credentials_forbidden', '禁止在 URL 中携带凭据')
    host = (parsed.hostname or '').rstrip('.').casefold()
    if not host or host in {'localhost', 'localhost.localdomain'} or host.endswith('.local'):
        raise PublicFetchError('non_public_host', '禁止访问本地或内网主机')
    try:
        port = parsed.port or 443
    except ValueError as exc:
        raise PublicFetchError('invalid_port', 'URL 端口无效') from exc
    if not 1 <= port <= 65535:
        raise PublicFetchError('invalid_port', 'URL 端口超出范围')
    try:
        ipaddress.ip_address(host)
        is_literal_ip = True
    except ValueError:
        is_literal_ip = False
    if is_literal_ip and not is_global_unicast_ip(host):
        raise PublicFetchError('non_public_ip', '禁止访问非公网字面量 IP 地址')
    return text, host, port, parsed.netloc


def resolve_and_validate_hop(host: str, port: int) -> list[tuple[int, str, int]]:
    """Resolve all A/AAAA records once for this hop; reject if any is non-global."""
    try:
        infos = socket.getaddrinfo(host, port, socket.AF_UNSPEC, socket.SOCK_STREAM)
    except OSError as exc:
        raise PublicFetchError('dns_failed', f'域名解析失败: {host}') from exc
    if not infos:
        raise PublicFetchError('dns_empty', f'域名未返回任何地址: {host}')
    validated: list[tuple[int, str, int]] = []
    seen: set[tuple[int, str, int]] = set()
    for family, _socktype, _proto, _canonname, sockaddr in infos:
        if family not in (socket.AF_INET, socket.AF_INET6):
            continue
        ip_str = sockaddr[0].split('%', 1)[0]
        if not is_global_unicast_ip(ip_str):
            raise PublicFetchError('non_public_ip', '目标域名解析到非公网或保留地址')
        item = (family, ip_str, int(sockaddr[1]))
        if item not in seen:
            seen.add(item)
            validated.append(item)
    if not validated:
        raise PublicFetchError('dns_empty', '未解析到可用的公网 IPv4/IPv6 地址')
    return validated


def wrap_validated_tls(
    sock: socket.socket,
    server_hostname: str,
    *,
    ssl_context: ssl.SSLContext | None = None,
) -> ssl.SSLSocket:
    """Wrap an already-connected TCP socket with strict hostname and chain verification."""
    ctx = ssl_context if ssl_context is not None else ssl.create_default_context()
    ctx.check_hostname = True
    ctx.verify_mode = ssl.CERT_REQUIRED
    try:
        return ctx.wrap_socket(sock, server_hostname=server_hostname)
    except ssl.SSLCertVerificationError as exc:
        raise PublicFetchError('tls_cert_failed', 'TLS 证书或主机名校验失败') from exc
    except ssl.SSLError as exc:
        raise PublicFetchError('tls_failed', 'TLS 握手失败') from exc


class PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection that connects directly to pre-validated numeric IPs."""

    def __init__(
        self,
        host: str,
        port: int,
        *,
        validated_addrs: list[tuple[int, str, int]],
        sni_hostname: str,
        timeout: float,
        ssl_context: ssl.SSLContext | None = None,
    ):
        super().__init__(host, port=port, timeout=timeout, context=ssl_context)
        self._validated_addrs = validated_addrs
        self._sni_hostname = sni_hostname
        self._ssl_context = ssl_context
        self.connected_ip: str | None = None
        self.peer_ip: str | None = None

    def connect(self) -> None:
        last_err: Exception | None = None
        for family, ip_str, port in self._validated_addrs:
            sock: socket.socket | None = None
            try:
                sock = socket.socket(family, socket.SOCK_STREAM)
                sock.settimeout(self.timeout)
                sock.connect((ip_str, port))
                peer = sock.getpeername()
                peer_ip = str(peer[0]).split('%', 1)[0]
                if _normalize_ip(peer_ip) != _normalize_ip(ip_str):
                    sock.close()
                    raise PublicFetchError('peer_mismatch', '实际连接对端 IP 与已验地址不一致')
                tls_sock = wrap_validated_tls(
                    sock,
                    self._sni_hostname,
                    ssl_context=self._ssl_context,
                )
                self.sock = tls_sock
                self.connected_ip = ip_str
                self.peer_ip = peer_ip
                return
            except PublicFetchError:
                if sock is not None:
                    try:
                        sock.close()
                    except OSError:
                        pass
                raise
            except OSError as exc:
                last_err = exc
                if sock is not None:
                    try:
                        sock.close()
                    except OSError:
                        pass
        raise PublicFetchError('connect_failed', '无法连接已验证的公网地址') from last_err


def _request_target(url: str) -> str:
    parsed = urlsplit(url)
    path = parsed.path or '/'
    if parsed.query:
        return f'{path}?{parsed.query}'
    return path


def _parse_content_encoding(raw: str | None, *, allow_gzip: bool) -> str:
    if not raw or not raw.strip():
        return 'identity'
    parts = [p.strip().lower() for p in raw.split(',') if p.strip()]
    if parts == ['identity']:
        return 'identity'
    if allow_gzip and parts == ['gzip']:
        return 'gzip'
    raise PublicFetchError('unsupported_encoding', f'不支持的响应压缩编码: {raw}')


def _check_deadline(deadline: float) -> float:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise PublicFetchError('timeout', '请求总时间预算耗尽')
    return remaining


def _open_pinned_response(
    url: str,
    budget: FetchBudget,
    *,
    headers: dict[str, str] | None = None,
    ssl_context: ssl.SSLContext | None = None,
    cancel_check: Callable[[], None] | None = None,
) -> tuple[PinnedHTTPSConnection, http.client.HTTPResponse, str, tuple[HopRecord, ...], float]:
    deadline = time.monotonic() + budget.total_timeout_s
    current_url = url
    hops: list[HopRecord] = []
    req_headers = {'Accept-Encoding': 'gzip' if budget.allow_gzip else 'identity'}
    if headers:
        req_headers.update(headers)

    for hop_index in range(budget.max_redirects + 1):
        if cancel_check is not None:
            cancel_check()
        norm_url, host, port, authority = validate_public_https_url(current_url)
        remaining = _check_deadline(deadline)
        validated_addrs = resolve_and_validate_hop(host, port)
        remaining = _check_deadline(deadline)
        connect_timeout = min(budget.connect_timeout_s, remaining)
        conn = PinnedHTTPSConnection(
            host,
            port,
            validated_addrs=validated_addrs,
            sni_hostname=host,
            timeout=connect_timeout,
            ssl_context=ssl_context,
        )
        try:
            conn.connect()
            if conn.sock is not None:
                conn.sock.settimeout(min(budget.read_timeout_s, _check_deadline(deadline)))
            send_headers = dict(req_headers)
            send_headers['Host'] = authority
            conn.request('GET', _request_target(norm_url), headers=send_headers)
            resp = conn.getresponse()
        except PublicFetchError:
            conn.close()
            raise
        except TimeoutError as exc:
            conn.close()
            raise PublicFetchError('timeout', '请求连接或响应超时') from exc
        except (OSError, http.client.HTTPException) as exc:
            conn.close()
            raise PublicFetchError('transport_error', '网络传输失败') from exc

        hops.append(
            HopRecord(
                url=norm_url,
                host=host,
                port=port,
                resolved_ips=tuple(addr[1] for addr in validated_addrs),
                connected_ip=conn.connected_ip or '',
                peer_ip=conn.peer_ip or '',
                sni_hostname=host,
                http_host=authority,
                status=resp.status,
            )
        )

        if resp.status in (301, 302, 303, 307, 308):
            location = resp.getheader('Location')
            conn.close()
            if not location:
                raise PublicFetchError('redirect_missing_location', '重定向响应缺少 Location')
            if hop_index >= budget.max_redirects:
                raise PublicFetchError('too_many_redirects', f'重定向超过 {budget.max_redirects} 跳限制')
            current_url = urljoin(norm_url, location.strip())
            continue

        return conn, resp, norm_url, tuple(hops), deadline

    raise PublicFetchError('too_many_redirects', f'重定向超过 {budget.max_redirects} 跳限制')


def fetch_text_bytes(
    url: str,
    budget: FetchBudget,
    *,
    headers: dict[str, str] | None = None,
    ssl_context: ssl.SSLContext | None = None,
    cancel_check: Callable[[], None] | None = None,
) -> FetchResponse:
    """Fetch bounded text/XML/HTML/VTT resource over restricted HTTPS."""
    conn, resp, final_url, hops, deadline = _open_pinned_response(
        url,
        budget,
        headers=headers,
        ssl_context=ssl_context,
        cancel_check=cancel_check,
    )
    try:
        resp_headers = {k.lower(): v for k, v in resp.getheaders()}
        if resp.status == 304:
            return FetchResponse(
                final_url=final_url,
                status=304,
                content_type=resp_headers.get('content-type', ''),
                content_encoding='identity',
                wire_bytes=0,
                decoded_bytes=0,
                body=b'',
                headers=resp_headers,
                hops=hops,
            )
        if not 200 <= resp.status < 300:
            raise PublicFetchError('http_status', f'远端返回非成功状态码: HTTP {resp.status}')
        encoding = _parse_content_encoding(resp.getheader('Content-Encoding'), allow_gzip=budget.allow_gzip)
        content_len_raw = resp.getheader('Content-Length')
        declared_len: int | None = None
        if content_len_raw is not None:
            try:
                declared_len = int(content_len_raw.strip())
            except ValueError as exc:
                raise PublicFetchError('invalid_content_length', '响应 Content-Length 无效') from exc
            if declared_len < 0 or declared_len > budget.max_wire_bytes:
                raise PublicFetchError('wire_budget_exceeded', '响应声明长度超过传输上限')

        decompressor = zlib.decompressobj(16 + zlib.MAX_WBITS) if encoding == 'gzip' else None
        wire_bytes = 0
        decoded_chunks: list[bytes] = []
        decoded_bytes = 0

        while True:
            if cancel_check is not None:
                cancel_check()
            remaining = _check_deadline(deadline)
            if conn.sock is not None:
                conn.sock.settimeout(min(budget.read_timeout_s, remaining))
            try:
                chunk = resp.read(16384)
            except TimeoutError as exc:
                raise PublicFetchError('timeout', '读取响应超时') from exc
            except (OSError, http.client.HTTPException) as exc:
                raise PublicFetchError('incomplete_read', '读取响应中断') from exc
            if not chunk:
                break
            wire_bytes += len(chunk)
            if wire_bytes > budget.max_wire_bytes:
                raise PublicFetchError('wire_budget_exceeded', '响应传输字节超过上限')
            if decompressor is not None:
                max_out = budget.max_decoded_bytes - decoded_bytes
                try:
                    out = decompressor.decompress(chunk, max_length=max_out)
                except zlib.error as exc:
                    raise PublicFetchError('gzip_decode_error', 'gzip 解压失败') from exc
                decoded_bytes += len(out)
                decoded_chunks.append(out)
                if decompressor.unconsumed_tail:
                    raise PublicFetchError('decoded_budget_exceeded', '响应解压后字节超过上限')
            else:
                decoded_bytes += len(chunk)
                if decoded_bytes > budget.max_decoded_bytes:
                    raise PublicFetchError('decoded_budget_exceeded', '响应字节超过上限')
                decoded_chunks.append(chunk)

        if decompressor is not None:
            max_out = budget.max_decoded_bytes - decoded_bytes
            try:
                tail = decompressor.flush(max_out)
            except zlib.error as exc:
                raise PublicFetchError('gzip_decode_error', 'gzip 结束校验失败') from exc
            decoded_bytes += len(tail)
            if decoded_bytes > budget.max_decoded_bytes or not decompressor.eof:
                raise PublicFetchError('decoded_budget_exceeded', 'gzip 流未正常结束或超出上限')
            if tail:
                decoded_chunks.append(tail)

        if declared_len is not None and wire_bytes != declared_len:
            raise PublicFetchError('short_read', '响应实际字节与 Content-Length 不符')

        return FetchResponse(
            final_url=final_url,
            status=resp.status,
            content_type=resp_headers.get('content-type', ''),
            content_encoding=encoding,
            wire_bytes=wire_bytes,
            decoded_bytes=decoded_bytes,
            body=b''.join(decoded_chunks),
            headers=resp_headers,
            hops=hops,
        )
    finally:
        conn.close()


def fetch_rss(url: str, **kwargs) -> FetchResponse:
    return fetch_text_bytes(url, RSS_BUDGET, **kwargs)


def fetch_episode_page(url: str, **kwargs) -> FetchResponse:
    return fetch_text_bytes(url, PAGE_BUDGET, **kwargs)


def fetch_vtt(url: str, **kwargs) -> FetchResponse:
    return fetch_text_bytes(url, VTT_BUDGET, **kwargs)


def fetch_audio_to_file(
    url: str,
    dest_path: Path,
    *,
    budget: FetchBudget = AUDIO_BUDGET,
    ssl_context: ssl.SSLContext | None = None,
    cancel_check: Callable[[], None] | None = None,
) -> AudioFetchResult:
    """Download identity-encoded audio enclosure directly to dest_path under strict budgets."""
    dest = Path(dest_path)
    tmp_path = dest.with_suffix(dest.suffix + '.part')
    conn, resp, final_url, hops, deadline = _open_pinned_response(
        url,
        budget,
        ssl_context=ssl_context,
        cancel_check=cancel_check,
    )
    try:
        if not 200 <= resp.status < 300:
            raise PublicFetchError('http_status', f'音频下载返回 HTTP {resp.status}')
        encoding = _parse_content_encoding(resp.getheader('Content-Encoding'), allow_gzip=False)
        if encoding != 'identity':
            raise PublicFetchError('unsupported_encoding', '音频下载只接受 identity 编码')
        content_len_raw = resp.getheader('Content-Length')
        declared_len: int | None = None
        if content_len_raw is not None:
            try:
                declared_len = int(content_len_raw.strip())
            except ValueError as exc:
                raise PublicFetchError('invalid_content_length', '音频 Content-Length 无效') from exc
            if declared_len <= 0 or declared_len > budget.max_wire_bytes:
                raise PublicFetchError('audio_budget_exceeded', '音频大小超出 2 GiB 上限或为空')

        wire_bytes = 0
        digest = hashlib.sha256()
        with tmp_path.open('wb') as handle:
            while True:
                if cancel_check is not None:
                    cancel_check()
                remaining = _check_deadline(deadline)
                if conn.sock is not None:
                    conn.sock.settimeout(min(budget.read_timeout_s, remaining))
                try:
                    chunk = resp.read(65536)
                except TimeoutError as exc:
                    raise PublicFetchError('timeout', '音频读取超时') from exc
                except (OSError, http.client.HTTPException) as exc:
                    raise PublicFetchError('incomplete_read', '音频读取中断') from exc
                if not chunk:
                    break
                wire_bytes += len(chunk)
                if wire_bytes > budget.max_wire_bytes:
                    raise PublicFetchError('audio_budget_exceeded', '音频传输或落盘超过 2 GiB 上限')
                handle.write(chunk)
                digest.update(chunk)
            handle.flush()
            os.fsync(handle.fileno())

        if wire_bytes <= 0:
            raise PublicFetchError('empty_audio', '音频响应为空')
        if declared_len is not None and wire_bytes != declared_len:
            raise PublicFetchError('short_read', '音频下载字节数与 Content-Length 不符')

        tmp_path.replace(dest)
        return AudioFetchResult(
            final_url=final_url,
            status=resp.status,
            content_type=resp.getheader('Content-Type') or '',
            wire_bytes=wire_bytes,
            disk_bytes=wire_bytes,
            sha256=digest.hexdigest(),
            path=dest,
            hops=hops,
        )
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        dest.unlink(missing_ok=True)
        raise
    finally:
        conn.close()


@dataclass(frozen=True)
class RSSTranscriptDecl:
    url: str
    mime_type: str
    language: str
    rel: str


@dataclass(frozen=True)
class RSSItem:
    index: int
    title: str
    guid: str
    guid_present: bool
    pub_date: str
    link: str
    description: str
    language: str
    enclosure_urls: tuple[str, ...]
    enclosure_types: tuple[str, ...]
    transcripts: tuple[RSSTranscriptDecl, ...]


@dataclass
class RSSParseResult:
    channel_title: str
    channel_language: str
    items: list[RSSItem]
    stopped_reason: str  # 'eof' | 'max_items' | 'error'
    error_message: str | None = None


def parse_rss_items_streaming(
    raw_xml: bytes,
    *,
    max_items: int,
    on_item: Callable[[RSSItem], bool | None] | None = None,
) -> RSSParseResult:
    """Stream-parse RSS 2.0 XML with DTD/entity expansion forbidden.

    Stops immediately after max_items complete </item> elements or when on_item returns True.
    Partial <item> elements at EOF or error are never emitted.
    """
    parser = xml.parsers.expat.ParserCreate(namespace_separator=' ')

    def _forbid(*_args, **_kwargs):
        raise PublicFetchError('xml_dtd_forbidden', 'RSS 禁止 DTD、实体扩展或外部资源')

    parser.StartDoctypeDeclHandler = _forbid
    parser.EntityDeclHandler = _forbid
    parser.UnparsedEntityDeclHandler = _forbid
    parser.NotationDeclHandler = _forbid
    parser.ExternalEntityRefHandler = _forbid

    state = {
        'stack': [],
        'root_checked': False,
        'in_channel': False,
        'channel_title': [],
        'channel_language': [],
        'in_item': False,
        'item_depth': 0,
        'item': None,
        'current_text': [],
        'items': [],
        'stopped_reason': 'eof',
    }

    class _StopEarly(Exception):
        pass

    def _local(name: str) -> tuple[str, str]:
        if ' ' in name:
            ns, local = name.rsplit(' ', 1)
            return ns, local
        return '', name

    def start_element(name: str, attrs: dict[str, str]) -> None:
        ns, local = _local(name)
        stack = state['stack']
        if not state['root_checked']:
            state['root_checked'] = True
            if local != 'rss':
                raise PublicFetchError('not_rss', '响应根节点不是 RSS')
        stack.append((ns, local))
        if len(stack) == 2 and local == 'channel' and ns == '':
            state['in_channel'] = True
        elif state['in_channel'] and not state['in_item'] and len(stack) == 3 and local == 'item' and ns == '':
            state['in_item'] = True
            state['item_depth'] = len(stack)
            state['item'] = {
                'title': [],
                'guid': [],
                'guid_present': False,
                'pubDate': [],
                'link': [],
                'description': [],
                'language': [],
                'enclosure_urls': [],
                'enclosure_types': [],
                'transcripts': [],
            }
        elif state['in_item'] and len(stack) == state['item_depth'] + 1:
            item = state['item']
            if ns == '' and local == 'guid':
                item['guid_present'] = True
            elif ns == '' and local == 'enclosure':
                u = (attrs.get('url') or '').strip()
                t = (attrs.get('type') or '').strip()
                if u:
                    item['enclosure_urls'].append(u)
                    item['enclosure_types'].append(t)
            elif ns == PODCAST_NS and local == 'transcript':
                item['transcripts'].append(
                    RSSTranscriptDecl(
                        url=(attrs.get('url') or '').strip(),
                        mime_type=(attrs.get('type') or '').strip(),
                        language=(attrs.get('language') or '').strip(),
                        rel=(attrs.get('rel') or '').strip(),
                    )
                )
        state['current_text'] = []

    def char_data(data: str) -> None:
        state['current_text'].append(data)

    def end_element(name: str) -> None:
        ns, local = _local(name)
        text = ''.join(state['current_text']).strip()
        stack = state['stack']
        depth = len(stack)

        if state['in_item']:
            item = state['item']
            if depth == state['item_depth'] + 1:
                if ns == '' and local in ('title', 'guid', 'pubDate', 'link', 'description', 'language'):
                    item[local].append(text)
                elif local == 'language':
                    item['language'].append(text)
            elif depth == state['item_depth'] and ns == '' and local == 'item':
                completed = RSSItem(
                    index=len(state['items']),
                    title=''.join(item['title']).strip(),
                    guid=''.join(item['guid']).strip(),
                    guid_present=bool(item['guid_present']),
                    pub_date=''.join(item['pubDate']).strip(),
                    link=''.join(item['link']).strip(),
                    description=''.join(item['description']).strip(),
                    language=''.join(item['language']).strip(),
                    enclosure_urls=tuple(item['enclosure_urls']),
                    enclosure_types=tuple(item['enclosure_types']),
                    transcripts=tuple(item['transcripts']),
                )
                state['items'].append(completed)
                state['in_item'] = False
                state['item'] = None
                if on_item is not None and on_item(completed):
                    state['stopped_reason'] = 'matched'
                    stack.pop()
                    raise _StopEarly()
                if len(state['items']) >= max_items:
                    state['stopped_reason'] = 'max_items'
                    stack.pop()
                    raise _StopEarly()
        elif state['in_channel'] and depth == 3 and ns == '':
            if local == 'title':
                state['channel_title'].append(text)
            elif local == 'language':
                state['channel_language'].append(text)
        elif depth == 2 and local == 'channel' and ns == '':
            state['in_channel'] = False

        state['current_text'] = []
        stack.pop()

    parser.StartElementHandler = start_element
    parser.CharacterDataHandler = char_data
    parser.EndElementHandler = end_element

    try:
        for offset in range(0, len(raw_xml), 16384):
            parser.Parse(raw_xml[offset:offset + 16384], False)
        parser.Parse(b'', True)
    except _StopEarly:
        pass
    except PublicFetchError as exc:
        return RSSParseResult(
            channel_title=''.join(state['channel_title']).strip(),
            channel_language=''.join(state['channel_language']).strip(),
            items=state['items'],
            stopped_reason='error',
            error_message=str(exc),
        )
    except xml.parsers.expat.ExpatError as exc:
        return RSSParseResult(
            channel_title=''.join(state['channel_title']).strip(),
            channel_language=''.join(state['channel_language']).strip(),
            items=state['items'],
            stopped_reason='error',
            error_message=f'XML 解析错误: {exc}',
        )

    return RSSParseResult(
        channel_title=''.join(state['channel_title']).strip(),
        channel_language=''.join(state['channel_language']).strip(),
        items=state['items'],
        stopped_reason=state['stopped_reason'],
    )

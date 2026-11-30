"""Episode-level admission gates, bounded HTML/JSON-LD extraction, and RSS binding."""
from __future__ import annotations

from dataclasses import dataclass
import hashlib
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import stat
from urllib.parse import urlsplit

from studio_public_fetch_loader import PublicFetchLoadError, load_studio_public_fetch
from studio_rss_transcript import resolve_episode_vtt
from studio_urls import canonical_url, is_public_https

DEFAULT_ALLOWLIST_PATH = Path('/Users/liuyuxin/Documents/声间/new-episodes-inbox-20261130/work/feed-allowlist-v1.json')

MAX_STRUCTURED_DATA_BYTES = 256 * 1024
MAX_HTML_NESTING_DEPTH = 32
MAX_JSONLD_NESTING_DEPTH = 32
MAX_RSS_CREATE_ITEMS = 300

_N1130_04_GUID = 'substack:post:225548309'
_N1130_04_CARD_ID = 'N-1130-04'
_N1130_04_ALIASES = {
    'https://www.lennysnewsletter.com/p/coding-is-solvednow-what-do-we-do',
    'https://lennysnewsletter.com/p/coding-is-solvednow-what-do-we-do',
}

_CJK_RE = re.compile(r'[\u4e00-\u9fff]')
_FEED_PATH_RE = re.compile(r'(?:/feed/?|/rss/?|/podcast\.xml|\.rss|\.xml)$', re.IGNORECASE)
_FEED_MIME_PREFIXES = (
    'application/rss+xml',
    'application/atom+xml',
    'application/xml',
    'text/xml',
)
_YOUTUBE_HOSTS = {'youtube.com', 'www.youtube.com', 'm.youtube.com', 'youtu.be'}


def is_chinese_language_tag(value: str | None) -> bool:
    if not isinstance(value, str):
        return False
    tag = value.strip().casefold()
    return tag == 'zh' or tag.startswith(('zh-', 'zh_', 'cmn', 'yue'))


def has_chinese_metadata(*texts: str | None, language: str | None = None) -> bool:
    if is_chinese_language_tag(language):
        return True
    for text in texts:
        if isinstance(text, str) and _CJK_RE.search(text):
            return True
    return False


def is_youtube_non_single_url(url: str) -> bool:
    try:
        parsed = urlsplit(url.strip())
    except ValueError:
        return False
    host = (parsed.hostname or '').rstrip('.').casefold()
    if host not in _YOUTUBE_HOSTS:
        return False
    path = parsed.path or '/'
    lowered = path.casefold()
    if lowered in ('', '/'):
        return True
    if lowered.startswith(('/@', '/channel/', '/c/', '/user/', '/playlist', '/feeds/')):
        return True
    if host != 'youtu.be' and lowered == '/watch':
        from urllib.parse import parse_qs
        qs = parse_qs(parsed.query)
        if not qs.get('v'):
            return True
    return False


def _youtube_single_id(url: str) -> str | None:
    from studio_publish_icloud import youtube_id_from_url

    vid = youtube_id_from_url(url.strip())
    if vid:
        return vid
    if is_youtube_non_single_url(url):
        return None
    parsed = urlsplit(url.strip())
    host = (parsed.hostname or '').rstrip('.').casefold()
    if host == 'youtu.be':
        tail = parsed.path.strip('/').split('/')[0]
        return tail or None
    if host in _YOUTUBE_HOSTS and parsed.path == '/watch':
        from urllib.parse import parse_qs
        return (parse_qs(parsed.query).get('v') or [''])[0] or None
    return None


def _normalize_url_for_compare(url: str) -> str:
    canon = canonical_url(url)
    if canon:
        return canon.casefold()
    return url.strip().rstrip('/').casefold()


def check_n1130_04_blocked(source: dict, extra_urls: tuple[str, ...] = ()) -> None:
    card_id = str(source.get('card_id') or source.get('inbox_id') or '').strip().upper()
    guid = str(source.get('guid') or '').strip()
    if card_id == _N1130_04_CARD_ID or guid == _N1130_04_GUID:
        raise ValueError('N-1130-04 已由 T-18 制作，禁止重复建单')
    for candidate in (source.get('value'), source.get('episode_url'), source.get('link'), *extra_urls):
        if isinstance(candidate, str) and candidate.strip():
            if _normalize_url_for_compare(candidate) in _N1130_04_ALIASES:
                raise ValueError('N-1130-04 对应单集已由 T-18 制作，禁止重复建单')


def _read_allowlist(allowlist_path: Path) -> tuple[dict, str]:
    path = Path(allowlist_path)
    if path.is_symlink() or not path.is_file():
        raise ValueError('人工允许名单不存在或路径不安全')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as handle:
        st = os.fstat(handle.fileno())
        if not stat.S_ISREG(st.st_mode):
            raise ValueError('人工允许名单必须是普通文件')
        raw = handle.read()
    sha = hashlib.sha256(raw).hexdigest()
    try:
        data = json.loads(raw.decode('utf-8'))
    except (UnicodeDecodeError, ValueError) as exc:
        raise ValueError('人工允许名单 JSON 无效') from exc
    if not isinstance(data, dict):
        raise ValueError('人工允许名单格式无效')
    return data, sha


def _verify_allowlist_binding(source: dict, allowlist_path: Path) -> tuple[str, str]:
    show_id = source.get('show_id')
    submitted_sha = source.get('allowlist_sha256')
    feed_url = source.get('feed_url')
    guid = source.get('guid')
    enclosure_url = source.get('enclosure_url')

    if show_id is None or not isinstance(submitted_sha, str) or not re.fullmatch(r'[0-9a-f]{64}', submitted_sha):
        raise ValueError('已追单集必须提供节目 ID 与有效的允许名单 SHA-256')
    if not isinstance(feed_url, str) or not is_public_https(feed_url):
        raise ValueError('已追单集必须提供有效的 HTTPS feed 地址')
    if not isinstance(guid, str) or not guid.strip():
        raise ValueError('已追单集缺少有效 GUID')
    if not isinstance(enclosure_url, str) or not is_public_https(enclosure_url):
        raise ValueError('已追单集缺少有效 enclosure 地址')

    data, actual_sha = _read_allowlist(allowlist_path)
    if actual_sha != submitted_sha:
        raise ValueError('人工允许名单 SHA-256 与权威名单不一致')

    feeds = data.get('feeds')
    if not isinstance(feeds, dict):
        raise ValueError('人工允许名单尚未锁定任何官方源')
    entry = feeds.get(str(show_id))
    if not isinstance(entry, dict) or not entry.get('verified'):
        raise ValueError('该节目尚未完成人工官方源核实')
    verified_feed = entry.get('feed_url')
    if not isinstance(verified_feed, str) or verified_feed.strip() != feed_url.strip():
        raise ValueError('提交的 feed 地址与权威允许名单绑定不一致')
    return verified_feed.strip(), guid.strip()


def _check_json_nesting_depth(text: str, max_depth: int = MAX_JSONLD_NESTING_DEPTH) -> None:
    """Iterative structural depth check before json.loads so >max_depth aborts immediately."""
    depth = 0
    in_string = False
    escaped = False
    for ch in text:
        if in_string:
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_string = False
            continue
        if ch == '"':
            in_string = True
        elif ch in '{[':
            depth += 1
            if depth > max_depth:
                raise ValueError(f'JSON-LD 嵌套超过 {max_depth} 层限制')
        elif ch in '}]':
            depth = max(0, depth - 1)


class _BoundedJSONLDExtractor(HTMLParser):
    """Stream-parse HTML while enforcing 32-level HTML nesting and 256 KiB JSON-LD cap."""

    _VOID_TAGS = frozenset({
        'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
        'link', 'meta', 'param', 'source', 'track', 'wbr',
    })

    def __init__(self):
        super().__init__(convert_charrefs=False)
        self.depth = 0
        self.in_jsonld = False
        self.current_chunks: list[str] = []
        self.jsonld_blocks: list[str] = []
        self.total_jsonld_bytes = 0
        self.title_chunks: list[str] = []
        self.in_title = False
        self.html_lang = ''

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        lowered = tag.lower()
        if lowered not in self._VOID_TAGS:
            self.depth += 1
            if self.depth > MAX_HTML_NESTING_DEPTH:
                raise ValueError(f'HTML 元素嵌套超过 {MAX_HTML_NESTING_DEPTH} 层限制')
        attr_map = {k.lower(): (v or '') for k, v in attrs}
        if lowered == 'html' and attr_map.get('lang'):
            self.html_lang = attr_map['lang'].strip()
        if lowered == 'title':
            self.in_title = True
        if lowered == 'script':
            stype = attr_map.get('type', '').split(';', 1)[0].strip().lower()
            if stype == 'application/ld+json':
                self.in_jsonld = True
                self.current_chunks = []

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if self.depth + 1 > MAX_HTML_NESTING_DEPTH:
            raise ValueError(f'HTML 元素嵌套超过 {MAX_HTML_NESTING_DEPTH} 层限制')

    def handle_endtag(self, tag: str) -> None:
        lowered = tag.lower()
        if lowered == 'title':
            self.in_title = False
        if lowered == 'script' and self.in_jsonld:
            self.in_jsonld = False
            block = ''.join(self.current_chunks)
            self.current_chunks = []
            _check_json_nesting_depth(block, MAX_JSONLD_NESTING_DEPTH)
            self.jsonld_blocks.append(block)
        if lowered not in self._VOID_TAGS and self.depth > 0:
            self.depth -= 1

    def handle_data(self, data: str) -> None:
        if self.in_title:
            self.title_chunks.append(data)
        if self.in_jsonld:
            chunk_bytes = len(data.encode('utf-8'))
            self.total_jsonld_bytes += chunk_bytes
            if self.total_jsonld_bytes > MAX_STRUCTURED_DATA_BYTES:
                raise ValueError('网页结构化数据超过 256 KiB 上限')
            self.current_chunks.append(data)


def _extract_podcast_episodes(obj, out: list[dict]) -> None:
    if isinstance(obj, list):
        for item in obj:
            _extract_podcast_episodes(item, out)
        return
    if not isinstance(obj, dict):
        return
    raw_type = obj.get('@type')
    types = raw_type if isinstance(raw_type, list) else [raw_type]
    if any(isinstance(t, str) and t.strip() == 'PodcastEpisode' for t in types):
        out.append(obj)
        return
    if '@graph' in obj:
        _extract_podcast_episodes(obj['@graph'], out)
    if 'mainEntity' in obj:
        _extract_podcast_episodes(obj['mainEntity'], out)


def _extract_episode_audio_urls(episode: dict) -> list[str]:
    candidates: list[str] = []
    for key in ('associatedMedia', 'audio'):
        val = episode.get(key)
        items = val if isinstance(val, list) else [val]
        for item in items:
            if isinstance(item, str) and item.strip():
                candidates.append(item.strip())
            elif isinstance(item, dict):
                url = item.get('contentUrl') or item.get('url')
                if isinstance(url, str) and url.strip():
                    candidates.append(url.strip())
    return list(dict.fromkeys(candidates))


@dataclass(frozen=True)
class VerifiedEpisode:
    source: dict
    title: str
    dedup_key: tuple[str, ...]
    binding: dict
    official_subtitles: dict | None = None
    youtube_video_id: str | None = None


def verify_podcast_source(source: dict, *, allowlist_path: Path = DEFAULT_ALLOWLIST_PATH) -> VerifiedEpisode:
    """Validate a single podcast source before ID allocation or disk writes."""
    if not isinstance(source, dict):
        raise ValueError('不支持的来源')
    kind = source.get('kind')
    if kind not in ('youtube', 'web'):
        raise ValueError('不支持的来源')

    check_n1130_04_blocked(source)

    value = source.get('value')
    if not isinstance(value, str) or not value.strip():
        raise ValueError('来源地址不能为空')
    value = value.strip()

    if is_youtube_non_single_url(value):
        raise ValueError('仅支持单个 YouTube 视频链接，不支持频道主页或播放列表')

    from studio_publish_icloud import youtube_id_from_url

    if kind == 'youtube':
        vid = _youtube_single_id(value)
        if not is_public_https(value) or not vid:
            raise ValueError('请输入有效的 HTTPS YouTube 单视频链接')
        canon = canonical_url(value) or value
        return VerifiedEpisode(
            source={'kind': 'youtube', 'value': canon},
            title=vid,
            dedup_key=('youtube', vid),
            binding={'kind': 'youtube', 'video_id': vid, 'value': canon},
            youtube_video_id=vid,
        )

    # kind == 'web'
    if not is_public_https(value):
        raise ValueError('请输入公开的 HTTPS 链接')

    vid = youtube_id_from_url(value)
    if vid:
        canon = canonical_url(value) or value
        return VerifiedEpisode(
            source={'kind': 'youtube', 'value': canon},
            title=vid,
            dedup_key=('youtube', vid),
            binding={'kind': 'youtube', 'video_id': vid, 'value': canon},
            youtube_video_id=vid,
        )

    has_allowlist_claim = any(k in source for k in ('show_id', 'allowlist_sha256'))
    has_rss_claim = has_allowlist_claim or any(k in source for k in ('feed_url', 'guid'))

    try:
        fetch_mod = load_studio_public_fetch()
    except PublicFetchLoadError as exc:
        raise ValueError(str(exc)) from exc

    if has_rss_claim:
        if has_allowlist_claim:
            feed_url, guid = _verify_allowlist_binding(source, allowlist_path)
            show_id = str(source['show_id'])
        else:
            feed_url = str(source.get('feed_url') or '').strip()
            guid = str(source.get('guid') or '').strip()
            show_id = ''
            if not is_public_https(feed_url):
                raise ValueError('请输入有效的 HTTPS feed 地址')
            if not guid:
                raise ValueError('缺少单集 GUID')

        try:
            resp = fetch_mod.fetch_rss(feed_url)
        except Exception as exc:
            raise ValueError(f'读取官方 RSS 失败: {exc}') from exc

        matched_item = None

        def _on_item(item):
            nonlocal matched_item
            if item.guid == guid:
                matched_item = item
                return True
            return False

        parsed = fetch_mod.parse_rss_items_streaming(
            resp.body, max_items=MAX_RSS_CREATE_ITEMS, on_item=_on_item
        )
        if matched_item is None:
            if parsed.stopped_reason == 'max_items':
                raise ValueError('预算内未定位所选单集')
            if parsed.stopped_reason == 'eof':
                raise ValueError('官方 RSS 中未找到所选单集 GUID')
            raise ValueError(parsed.error_message or '官方 RSS 解析失败')

        check_n1130_04_blocked(source, extra_urls=(matched_item.link, *matched_item.enclosure_urls))

        if has_chinese_metadata(
            matched_item.title,
            parsed.channel_title,
            language=matched_item.language or parsed.channel_language,
        ):
            raise ValueError('仅支持英文播客单集，已拒绝中文元数据或中文源语种')

        if len(matched_item.enclosure_urls) != 1:
            raise ValueError('所选单集缺少唯一音频 enclosure')
        actual_enclosure = matched_item.enclosure_urls[0]
        if not is_public_https(actual_enclosure):
            raise ValueError('单集音频 enclosure 必须是公开 HTTPS 链接')

        submitted_enclosure = source.get('enclosure_url')
        if submitted_enclosure is not None and str(submitted_enclosure).strip() != actual_enclosure:
            raise ValueError('提交的 enclosure 与官方 RSS 单集记录不一致')
        if value != feed_url and value != actual_enclosure and matched_item.link and value != matched_item.link:
            if _normalize_url_for_compare(value) != _normalize_url_for_compare(matched_item.link):
                raise ValueError('提交的单集链接与官方 RSS 记录不一致')

        resolution = resolve_episode_vtt(matched_item.transcripts)
        official_subtitles: dict = {'status': resolution.status, 'reason': resolution.reason}
        if resolution.track is not None:
            official_subtitles['track'] = {
                'url': resolution.track.url,
                'language': resolution.track.language,
                'mime_type': resolution.track.mime_type,
            }

        binding = {
            'kind': 'rss_episode',
            'show_id': show_id,
            'feed_url': feed_url,
            'guid': guid,
            'enclosure_url': actual_enclosure,
        }
        return VerifiedEpisode(
            source={'kind': 'web', 'value': actual_enclosure},
            title=matched_item.title or guid,
            dedup_key=('rss', show_id, feed_url, guid),
            binding=binding,
            official_subtitles=official_subtitles,
        )

    # Generic web episode without RSS: reject feed URLs upfront and fetch page once.
    if _FEED_PATH_RE.search(urlsplit(value).path or ''):
        raise ValueError('禁止将 RSS/Feed 地址作为单集网页提交')

    try:
        resp = fetch_mod.fetch_episode_page(value)
    except Exception as exc:
        raise ValueError(f'读取单集网页失败: {exc}') from exc

    if _FEED_PATH_RE.search(urlsplit(resp.final_url).path or ''):
        raise ValueError('网页跳转到 RSS/Feed 地址，已拒绝')
    ctype = resp.content_type.split(';', 1)[0].strip().casefold()
    if any(ctype.startswith(prefix) for prefix in _FEED_MIME_PREFIXES):
        raise ValueError('响应类型为 RSS/XML Feed，已拒绝')
    head_text = resp.body[:512].lstrip().lower()
    if head_text.startswith((b'<rss', b'<feed', b'<?xml')):
        if b'<rss' in head_text or b'<feed' in head_text:
            raise ValueError('响应内容为 RSS/Atom Feed，已拒绝')

    try:
        html_text = resp.body.decode('utf-8', errors='replace')
    except Exception as exc:
        raise ValueError('网页编码无效') from exc

    extractor = _BoundedJSONLDExtractor()
    extractor.feed(html_text)
    extractor.close()

    episodes: list[dict] = []
    for block in extractor.jsonld_blocks:
        try:
            payload = json.loads(block)
        except ValueError as exc:
            raise ValueError('网页 JSON-LD 结构无效') from exc
        _extract_podcast_episodes(payload, episodes)

    if len(episodes) != 1:
        raise ValueError('网页未明确指向唯一单集 PodcastEpisode')
    ep = episodes[0]

    ep_url = ep.get('url') or ep.get('@id')
    if not isinstance(ep_url, str) or not is_public_https(ep_url):
        raise ValueError('网页单集缺少有效的 HTTPS URL')
    ep_norm = _normalize_url_for_compare(ep_url)
    if ep_norm not in {_normalize_url_for_compare(value), _normalize_url_for_compare(resp.final_url)}:
        raise ValueError('网页单集 URL 与所选记录不一致')

    audio_urls = _extract_episode_audio_urls(ep)
    if len(audio_urls) != 1 or not is_public_https(audio_urls[0]):
        raise ValueError('网页单集缺少唯一有效的 HTTPS 音频地址')

    ep_title = str(ep.get('name') or ep.get('headline') or '').strip()
    ep_lang = str(ep.get('inLanguage') or extractor.html_lang or '').strip()
    if not ep_title or has_chinese_metadata(ep_title, language=ep_lang):
        raise ValueError('网页单集缺少英文元数据或包含中文元数据')

    stable_ep_url = canonical_url(ep_url) or ep_url.strip()
    return VerifiedEpisode(
        source={'kind': 'web', 'value': audio_urls[0]},
        title=ep_title,
        dedup_key=('web', stable_ep_url),
        binding={'kind': 'web_episode', 'episode_url': stable_ep_url, 'enclosure_url': audio_urls[0]},
        official_subtitles={'status': 'none', 'reason': 'no_rss_transcript'},
    )

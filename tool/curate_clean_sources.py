"""Curate clean, reachable playback rules into a bootstrap v4 seed.

The module deliberately keeps discovery and policy separate.  The pure
functions are used by the offline test suite and by operators with a fixture,
while live fetching is opt-in from the command line.  Generated files belong
under ``output/source-curation`` (which is ignored by the repository).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import re
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence


DEFAULT_UPSTREAMS = {
    "kazumi": "https://raw.githubusercontent.com/Predidit/KazumiRules/main/index.json",
    "creamycake": "https://sub.creamycake.org/v1/css1.json",
    "animeko": "https://raw.githubusercontent.com/MajoSissi/animeko-source/refs/heads/main/dist/online.json",
    "lunatv": "https://raw.githubusercontent.com/hafrey1/LunaTV-config/main/jin18.json",
    "tvyuan": "https://raw.githubusercontent.com/25175/tvyuan/master/tvbox_collect.json",
}

BROWSER_USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)

MACCMS_SAMPLE_QUERIES = ("奥本海默", "葬送的芙莉莲")

AD_TOKENS_FOR_CONTENT_TYPE_ANIME = ("动漫", "番剧", "anime", "acg", "二次元", "新番")
AD_TOKENS_FOR_CONTENT_TYPE_SERIES = ("剧集", "电视剧", "美剧", "韩剧", "日剧", "连续剧")

ADULT_TOKENS = (
    "hanime1",
    "hanimeone",
    "hembed.com",
    "里番",
    "裏番",
    "倫理",
    "伦理",
    "福利",
    "成人",
    "18禁",
)
VIDEO_EXTENSIONS = (".mp4", ".mkv", ".webm", ".ts", ".m3u8", ".mov", ".avi")


def _mapping_value(item: Mapping[str, Any], *keys: str) -> Any:
    """Read common TVBox/Kazumi fields without relying on one casing."""

    normalized = {
        str(key).replace("_", "").lower(): value for key, value in item.items()
    }
    for key in keys:
        value = normalized.get(key.replace("_", "").lower())
        if value is not None:
            return value
    return None


# Host labels are intentionally patterns rather than a catalog of sites.  This
# is shared policy with the client route ranker and avoids embedding a source
# directory in the application.
AD_HOST_PATTERNS = (
    re.compile(r"(?:^|\.)modujx\d+(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)ukubf\d+(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)lz-?cdn\d*(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)cdnlz\d*(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)ffzy-?(?:play|online)\w*(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)dzzybf\d+(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)bdzybf\d+(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)bf(?:vvs|ikuncdn)(?:\.|$)", re.I),
    re.compile(
        r"(?:^|\.)(?:gsuus|guoluche|maowushi|xluuss|subokk|hhuus|kuktxu|jisuzyv|maoyanplay)(?:\.|$)",
        re.I,
    ),
    re.compile(r"(?:^|\.)yzzy\d*-play(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)hdzyk-cdn(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)play-cdn\d+(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)ryplay\d+(?:\.|$)", re.I),
    re.compile(r"(?:^|\.)dbokutv(?:\.|$)", re.I),
)


@dataclass
class SourceCandidate:
    """Normalized source record used by the curation pipeline."""

    name: str
    url: str
    engine: str = "tvbox-json-api"
    content_type: str = "anime"
    source: str = "tvbox"
    source_url: str = ""
    search_url: str = ""
    ttfb_ms: float | None = None
    status_code: int | None = None
    hls_text: str | None = None
    hls_url: str | None = None
    tags: list[str] = field(default_factory=list)
    raw: Mapping[str, Any] = field(default_factory=dict)
    reject_reason: str | None = None
    discontinuity_count: int | None = None
    ad_hosts_detected: list[str] = field(default_factory=list)

    @property
    def host(self) -> str:
        return canonical_host(self.url)

    @property
    def key(self) -> tuple[str, str, str]:
        return (self.host, self.engine.strip().lower(), self.content_type.strip().lower())


def _text(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, (str, int, float, bool)):
        return str(value)
    if isinstance(value, Mapping):
        return " ".join(_text(v) for v in value.values())
    if isinstance(value, (list, tuple, set)):
        return " ".join(_text(v) for v in value)
    return str(value)


def _bool(value: Any, default: bool = False) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        lowered = value.strip().lower()
        if lowered in {"1", "true", "yes"}:
            return True
        if lowered in {"0", "false", "no"}:
            return False
    return default


def is_adult_source(*values: Any) -> bool:
    """Return true when metadata contains an adult/explicit provider marker."""

    haystack = " ".join(_text(value) for value in values).casefold()
    return any(token.casefold() in haystack for token in ADULT_TOKENS)


def canonical_host(value: str) -> str:
    """Normalize a URL or hostname for deterministic de-duplication."""

    raw = (value or "").strip()
    if not raw:
        return ""
    parsed = urllib.parse.urlparse(raw if "://" in raw else f"//{raw}")
    host = (parsed.hostname or "").strip().lower().rstrip(".")
    if host.startswith("www."):
        host = host[4:]
    return host


def _origin_url(value: str) -> str:
    raw = (value or "").strip()
    if not raw or "://" not in raw:
        return raw
    parsed = urllib.parse.urlparse(raw)
    if not parsed.scheme or not parsed.netloc:
        return raw
    return f"{parsed.scheme}://{parsed.netloc}"


def is_ad_host(value: str) -> bool:
    host = canonical_host(value)
    return bool(host) and any(pattern.search(host) for pattern in AD_HOST_PATTERNS)


# Descriptive aliases used by CI jobs and downstream reports.
is_advertising_host = is_ad_host
is_burned_in_ad_host = is_ad_host


def parse_json_with_comments(text: str) -> Any:
    """Parse JSONC/TVBox JSON while preserving comment-like text in strings."""

    text = text.lstrip("\ufeff")
    output: list[str] = []
    in_string = False
    escaped = False
    in_line_comment = False
    in_block_comment = False
    index = 0
    while index < len(text):
        char = text[index]
        next_char = text[index + 1] if index + 1 < len(text) else ""
        if in_line_comment:
            if char in "\r\n":
                in_line_comment = False
                output.append(char)
            index += 1
            continue
        if in_block_comment:
            if char == "*" and next_char == "/":
                in_block_comment = False
                index += 2
            else:
                index += 1
            continue
        if in_string:
            output.append(char)
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                in_string = False
            index += 1
            continue
        if char == '"':
            in_string = True
            output.append(char)
        elif char == "/" and next_char == "/":
            in_line_comment = True
            index += 2
            continue
        elif char == "/" and next_char == "*":
            in_block_comment = True
            index += 2
            continue
        else:
            output.append(char)
        index += 1
    cleaned = "".join(output)
    cleaned = re.sub(r",\s*([}\]])", r"\1", cleaned)
    return json.loads(cleaned)


def _infer_tvbox_content_type(name: str, raw: Mapping[str, Any]) -> str:
    explicit = _text(_mapping_value(raw, "contentType", "content_type", "category")).strip().lower()
    if explicit in {"anime", "series", "movie"}:
        return explicit
    haystack = f"{name} {_text(raw.get('tags', ''))}".casefold()
    if any(token in haystack for token in AD_TOKENS_FOR_CONTENT_TYPE_ANIME):
        return "anime"
    if any(token in haystack for token in AD_TOKENS_FOR_CONTENT_TYPE_SERIES):
        return "series"
    return "movie"


def _infer_animeko_content_type(name: str, description: str) -> str:
    haystack = f"{name} {description}".casefold()
    if any(token in haystack for token in ("电影", "影视", "美剧", "韩剧", "剧集", "youknow", "优酷")):
        return "movie"
    return "anime"


def _animeko_candidate_from_media_source(
    item: Mapping[str, Any],
    source_url: str,
) -> SourceCandidate | None:
    factory_id = _text(item.get("factoryId")).strip()
    if factory_id != "web-selector":
        return None
    arguments = item.get("arguments")
    if not isinstance(arguments, Mapping):
        return None
    search_config = arguments.get("searchConfig")
    if not isinstance(search_config, Mapping):
        return None
    search_url = _text(search_config.get("searchUrl")).strip()
    raw_base_url = _text(search_config.get("rawBaseUrl")).strip()
    base_url = _origin_url(raw_base_url) if raw_base_url.startswith(("http://", "https://")) else _origin_url(search_url)
    if not base_url.startswith(("http://", "https://")):
        return None
    name = _text(arguments.get("name")).strip() or canonical_host(base_url)
    description = _text(arguments.get("description")).strip()
    content_type = _infer_animeko_content_type(name, description)
    return SourceCandidate(
        name=name,
        url=base_url,
        search_url=search_url,
        engine="animeko-web-selector",
        content_type=content_type,
        source="custom",
        source_url=source_url,
        tags=["Animeko", "CSS", "在线播放"],
        raw=item,
    )


def _kazumi_candidate_from_payload(
    payload: Mapping[str, Any],
    rule_url: str,
    fallback_name: str = "",
) -> SourceCandidate | None:
    base_url = _text(_mapping_value(payload, "baseURL", "baseUrl", "url")).strip()
    search_url = _text(_mapping_value(payload, "searchURL", "searchUrl")).strip()
    if not base_url.startswith(("http://", "https://")):
        base_url = _origin_url(search_url)
    if not base_url.startswith(("http://", "https://")):
        return None
    name = _text(_mapping_value(payload, "name")).strip() or fallback_name or canonical_host(base_url)
    raw_type = _text(_mapping_value(payload, "contentType", "content_type", "type")).strip().lower()
    content_type = raw_type if raw_type in {"anime", "series", "movie"} else "anime"
    return SourceCandidate(
        name=name,
        url=base_url,
        search_url=search_url,
        engine="native",
        content_type=content_type,
        source="kazumi",
        source_url=rule_url,
        tags=["kazumi", "番剧"],
        raw=payload,
    )


def _candidate_from_mapping(item: Mapping[str, Any], source_url: str = "") -> SourceCandidate | None:
    if item.get("factoryId") == "web-selector" and isinstance(item.get("arguments"), Mapping):
        return _animeko_candidate_from_media_source(item, source_url)
    if (
        _text(_mapping_value(item, "source")).strip().lower() == "kazumi"
        or "chapterRoads" in item
        or "searchApiConfig" in item
        or "baseURL" in item
    ):
        return _kazumi_candidate_from_payload(item, source_url)

    url = ""
    for key in (
        "api", "url", "baseUrl", "baseURL", "base_url", "siteUrl", "site_url",
        "searchUrl", "searchURL", "link",
    ):
        value = _mapping_value(item, key)
        if isinstance(value, str) and value.strip().lower().startswith(("http://", "https://")):
            url = value.strip()
            break
    if not url:
        return None
    name = next(
        (
            _text(_mapping_value(item, key)).strip()
            for key in ("name", "title", "key", "site")
            if _text(_mapping_value(item, key)).strip()
        ),
        canonical_host(url),
    )
    raw_engine = _text(_mapping_value(item, "engine")).strip()
    raw_type = _mapping_value(item, "type")
    if raw_engine:
        engine = raw_engine
    elif str(raw_type).strip() == "0":
        engine = "tvbox-xml-api"
    else:
        engine = "tvbox-json-api"

    explicit_ct = _text(
        _mapping_value(item, "contentType", "content_type", "category")
    ).strip().lower()
    if explicit_ct in {"tv", "电视剧"}:
        content_type = "series"
    elif explicit_ct in {"影视", "movie", "film"}:
        content_type = "movie"
    elif explicit_ct in {"anime", "series", "movie"}:
        content_type = explicit_ct
    else:
        content_type = "anime" if source_url.startswith("file:") else _infer_tvbox_content_type(name, item)

    return SourceCandidate(
        name=name,
        url=url,
        search_url=_text(_mapping_value(item, "searchUrl", "searchURL")).strip() or url,
        engine=engine,
        content_type=content_type,
        source=_text(_mapping_value(item, "source") or "tvbox").strip() or "tvbox",
        source_url=source_url or _text(_mapping_value(item, "sourceUrl", "source_url")),
        ttfb_ms=_number(
            _mapping_value(item, "ttfb_ms", "ttfbMs", "latencyMs", "latency")
        ),
        status_code=_integer(_mapping_value(item, "status_code", "statusCode", "status")),
        hls_text=_text(
            _mapping_value(item, "hls_text", "hlsText", "playlist")
        ) or None,
        hls_url=_text(_mapping_value(item, "hls_url", "hlsUrl")) or None,
        tags=[_text(tag) for tag in _mapping_value(item, "tags")]
        if isinstance(_mapping_value(item, "tags"), list)
        else [],
        raw=item,
    )


def _number(value: Any) -> float | None:
    try:
        return float(value) if value is not None and str(value).strip() else None
    except (TypeError, ValueError):
        return None


def _integer(value: Any) -> int | None:
    try:
        return int(value) if value is not None and str(value).strip() else None
    except (TypeError, ValueError):
        return None


def extract_candidates(payload: Any, source_url: str = "") -> list[SourceCandidate]:
    """Flatten common repository/Animeko/LunaTV/TVBox shapes into normalized candidates."""

    if isinstance(payload, Mapping):
        # 1. Animeko / Creamycake mediaSources envelope.
        exported = payload.get("exportedMediaSourceDataList")
        media_sources = (
            exported.get("mediaSources")
            if isinstance(exported, Mapping)
            else payload.get("mediaSources")
        )
        if isinstance(media_sources, list):
            result: list[SourceCandidate] = []
            for item in media_sources:
                if isinstance(item, Mapping):
                    candidate = _animeko_candidate_from_media_source(item, source_url)
                    if candidate is not None:
                        result.append(candidate)
            return result

        # 2. LunaTV / MoonTV api_site map.
        api_site = payload.get("api_site")
        if isinstance(api_site, Mapping):
            result = []
            for key, value in api_site.items():
                if not isinstance(value, Mapping):
                    continue
                merged = dict(value)
                merged.setdefault("key", key)
                merged.setdefault("name", key)
                merged.setdefault("engine", "tvbox-json-api")
                merged.setdefault("source", "tvbox")
                candidate = _candidate_from_mapping(merged, source_url)
                if candidate is not None:
                    result.append(candidate)
            return result

        # 3. TVBox sites list (keep only directly executable MacCMS JSON/XML APIs).
        sites = payload.get("sites")
        if isinstance(sites, list):
            result = []
            for item in sites:
                if not isinstance(item, Mapping):
                    continue
                site_type = item.get("type")
                api = _text(item.get("api")).strip()
                if site_type is not None and str(site_type).strip() not in {"0", "1"}:
                    continue
                if not api.startswith(("http://", "https://")):
                    continue
                candidate = _candidate_from_mapping(item, source_url)
                if candidate is not None:
                    result.append(candidate)
            return result

    found: list[SourceCandidate] = []
    seen_objects: set[int] = set()

    def walk(value: Any) -> None:
        if isinstance(value, Mapping):
            object_id = id(value)
            if object_id in seen_objects:
                return
            seen_objects.add(object_id)
            candidate = _candidate_from_mapping(value, source_url)
            if candidate is not None:
                found.append(candidate)
                return
            for child in value.values():
                walk(child)
        elif isinstance(value, list):
            for child in value:
                walk(child)

    walk(payload)
    return found


def _coerce_candidates(records: Iterable[SourceCandidate | Mapping[str, Any]]) -> list[SourceCandidate]:
    result: list[SourceCandidate] = []
    for item in records:
        if isinstance(item, SourceCandidate):
            result.append(item)
        elif isinstance(item, Mapping):
            candidate = _candidate_from_mapping(item, _text(item.get("sourceUrl")))
            if candidate is not None:
                result.append(candidate)
    return result


def dedupe_sources(records: Iterable[SourceCandidate | Mapping[str, Any]]) -> list[SourceCandidate]:
    """Drop adult records and keep one record for host/engine/content type."""

    selected: dict[tuple[str, str, str], SourceCandidate] = {}
    for candidate in _coerce_candidates(records):
        if is_adult_source(candidate.name, candidate.url, candidate.tags, candidate.raw):
            continue
        if not candidate.host:
            continue
        existing = selected.get(candidate.key)
        if existing is None or _sort_latency(candidate) < _sort_latency(existing):
            selected[candidate.key] = candidate
    return sorted(selected.values(), key=lambda item: (_sort_latency(item), item.name.casefold()))


deduplicate_sources = dedupe_sources


def _sort_latency(candidate: SourceCandidate) -> float:
    return candidate.ttfb_ms if candidate.ttfb_ms is not None else float("inf")


def count_discontinuities(text: str | None) -> int:
    return sum(1 for line in (text or "").splitlines() if line.strip().startswith("#EXT-X-DISCONTINUITY"))


def inspect_hls(text: str | None, *, playlist_url: str | None = None) -> dict[str, Any]:
    """Inspect HLS text (and optional playlist URL) for ad hosts and discontinuity insertion."""

    body = text or ""
    hosts: set[str] = set()
    if playlist_url:
        host = canonical_host(playlist_url)
        if host:
            hosts.add(host)
    for token in re.findall(r"https?://[^\s,\"'<>]+", body):
        host = canonical_host(token)
        if host:
            hosts.add(host)
    ad_hosts = sorted(host for host in hosts if is_ad_host(host))
    discontinuities = count_discontinuities(body)
    return {
        "discontinuities": discontinuities,
        "ad_hosts": ad_hosts,
        "clean": not ad_hosts and discontinuities <= 2,
    }


def hls_cleanliness(text: str | None) -> dict[str, Any]:
    return inspect_hls(text)


def _http_get_text(url: str, timeout: float = 6.0, max_bytes: int = 256 * 1024) -> tuple[int, str, float, str]:
    started = time.monotonic()
    request = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json, text/plain, application/vnd.apple.mpegurl, */*",
            "User-Agent": BROWSER_USER_AGENT,
        },
    )
    context = ssl.create_default_context()
    with urllib.request.urlopen(request, timeout=timeout, context=context) as response:
        ttfb_ms = (time.monotonic() - started) * 1000
        body = response.read(max_bytes).decode("utf-8", errors="replace")
        return response.status, body, round(ttfb_ms, 1), response.geturl()


def _extract_first_m3u8_from_vod_play_url(play_url: str) -> str | None:
    if not play_url:
        return None
    for group in play_url.split("$$$"):
        for episode in group.split("#"):
            parts = episode.split("$")
            url = parts[-1].strip() if parts else ""
            if url.lower().startswith(("http://", "https://")) and ".m3u8" in url.lower():
                return url
    return None


def _resolve_variant_m3u8(m3u8_url: str, body: str) -> str | None:
    if "#EXT-X-STREAM-INF" not in body:
        return None
    lines = [line.strip() for line in body.splitlines() if line.strip()]
    for index, line in enumerate(lines):
        if line.startswith("#EXT-X-STREAM-INF") and index + 1 < len(lines):
            nxt = lines[index + 1]
            if not nxt.startswith("#"):
                return urllib.parse.urljoin(m3u8_url, nxt)
    return None


def sample_maccms_hls(api_url: str, timeout: float = 6.0) -> dict[str, Any]:
    """Query a MacCMS JSON API, extract a real m3u8 URL, and fetch its variant playlist."""

    sep = "&" if "?" in api_url else "?"
    queries = [
        *(f"{api_url}{sep}ac=detail&wd={urllib.parse.quote(q)}" for q in MACCMS_SAMPLE_QUERIES),
        f"{api_url}{sep}ac=detail&pg=1",
    ]
    sample_m3u8: str | None = None
    for query_url in queries:
        try:
            status, body, _, _ = _http_get_text(query_url, timeout=timeout, max_bytes=512 * 1024)
            if status < 200 or status >= 400:
                continue
            data = parse_json_with_comments(body)
            items = data.get("list") if isinstance(data, Mapping) else None
            if not isinstance(items, list):
                continue
            for item in items[:5]:
                if not isinstance(item, Mapping):
                    continue
                found = _extract_first_m3u8_from_vod_play_url(_text(item.get("vod_play_url")))
                if found:
                    sample_m3u8 = found
                    break
            if sample_m3u8:
                break
        except Exception:  # noqa: BLE001
            continue

    if not sample_m3u8:
        return {"ok": False, "reason": "maccms-no-playable-hls"}

    if is_ad_host(sample_m3u8):
        return {
            "ok": False,
            "reason": "ad-host",
            "hls_url": sample_m3u8,
            "ad_hosts": [canonical_host(sample_m3u8)],
        }

    try:
        status, text, _, final_url = _http_get_text(sample_m3u8, timeout=timeout, max_bytes=512 * 1024)
        if status < 200 or status >= 400 or "#EXTM3U" not in text:
            return {"ok": False, "reason": "maccms-invalid-hls", "hls_url": sample_m3u8}
        if is_ad_host(final_url):
            return {
                "ok": False,
                "reason": "ad-host",
                "hls_url": final_url,
                "ad_hosts": [canonical_host(final_url)],
            }
        variant_url = _resolve_variant_m3u8(final_url, text)
        if variant_url:
            if is_ad_host(variant_url):
                return {
                    "ok": False,
                    "reason": "ad-host",
                    "hls_url": variant_url,
                    "ad_hosts": [canonical_host(variant_url)],
                }
            v_status, v_text, _, v_final = _http_get_text(variant_url, timeout=timeout, max_bytes=512 * 1024)
            if 200 <= v_status < 400 and "#EXTM3U" in v_text:
                text = v_text
                final_url = v_final
        return {"ok": True, "hls_url": final_url, "hls_text": text}
    except Exception as error:  # noqa: BLE001
        return {
            "ok": False,
            "reason": f"hls-{type(error).__name__.lower()}",
            "hls_url": sample_m3u8,
        }


def probe_url(url: str, timeout: float = 5.0) -> dict[str, Any]:
    """Perform a bounded GET probe and return status plus TTFB."""

    started = time.monotonic()
    request = urllib.request.Request(
        url,
        headers={
            "Accept": "text/html, application/json, text/plain, */*",
            "User-Agent": BROWSER_USER_AGENT,
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            ttfb_ms = (time.monotonic() - started) * 1000
            response.read(512)
            return {
                "ok": 200 <= response.status < 400,
                "status_code": response.status,
                "ttfb_ms": round(ttfb_ms, 1),
            }
    except urllib.error.HTTPError as error:
        return {
            "ok": False,
            "status_code": error.code,
            "ttfb_ms": round((time.monotonic() - started) * 1000, 1),
            "reason": f"http-{error.code}",
        }
    except Exception as error:  # noqa: BLE001 - probe must never abort a batch
        return {
            "ok": False,
            "status_code": None,
            "ttfb_ms": round((time.monotonic() - started) * 1000, 1),
            "reason": type(error).__name__.lower(),
        }


def _probe_single_candidate(
    candidate: SourceCandidate,
    timeout: float,
    *,
    sample_hls: bool = True,
) -> dict[str, Any]:
    target = candidate.url
    if candidate.engine in {"native", "animeko-web-selector"}:
        target = _origin_url(candidate.url)
    result = probe_url(target, timeout=timeout)
    if not result.get("ok"):
        return result
    if sample_hls and candidate.engine == "tvbox-json-api":
        hls_sample = sample_maccms_hls(candidate.url, timeout=timeout)
        result["hls_url"] = hls_sample.get("hls_url")
        result["hls_text"] = hls_sample.get("hls_text")
        if not hls_sample.get("ok"):
            result["ok"] = False
            result["reason"] = hls_sample.get("reason") or "maccms-hls-failed"
            if hls_sample.get("ad_hosts"):
                result["ad_hosts"] = hls_sample["ad_hosts"]
    return result


def probe_candidates(
    records: Iterable[SourceCandidate],
    timeout: float = 5.0,
    workers: int = 6,
    *,
    sample_hls: bool = True,
) -> list[SourceCandidate]:
    candidates = list(records)
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(workers, 6))) as executor:
        futures = {
            executor.submit(_probe_single_candidate, candidate, timeout, sample_hls=sample_hls): candidate
            for candidate in candidates
        }
        for future in concurrent.futures.as_completed(futures):
            candidate = futures[future]
            try:
                result = future.result()
            except Exception as error:  # pragma: no cover - defensive executor boundary
                result = {"ok": False, "reason": type(error).__name__.lower()}
            candidate.status_code = _integer(result.get("status_code"))
            candidate.ttfb_ms = _number(result.get("ttfb_ms"))
            if result.get("hls_url"):
                candidate.hls_url = _text(result.get("hls_url"))
            if result.get("hls_text"):
                candidate.hls_text = _text(result.get("hls_text"))
            if result.get("ad_hosts"):
                candidate.ad_hosts_detected = list(result["ad_hosts"])
            if not result.get("ok"):
                candidate.reject_reason = result.get("reason") or "unreachable"
    return candidates


def curate_sources(
    records: Iterable[SourceCandidate | Mapping[str, Any]],
    *,
    max_ttfb_ms: float = 4500.0,
) -> dict[str, Any]:
    """Apply adult, reachability, latency, ad-host and HLS gates with exact identity dedupe."""

    coerced = _coerce_candidates(records)
    winners_by_key: dict[tuple[str, str, str], SourceCandidate] = {}
    for candidate in coerced:
        if is_adult_source(candidate.name, candidate.url, candidate.tags, candidate.raw):
            continue
        if not candidate.host:
            continue
        existing = winners_by_key.get(candidate.key)
        if existing is None or _sort_latency(candidate) < _sort_latency(existing):
            winners_by_key[candidate.key] = candidate
    winner_ids = {id(item) for item in winners_by_key.values()}

    accepted: list[SourceCandidate] = []
    rejected: list[dict[str, Any]] = []
    for candidate in coerced:
        if is_adult_source(candidate.name, candidate.url, candidate.tags, candidate.raw):
            rejected.append({"name": candidate.name, "url": candidate.url, "reason": "adult-source"})
            continue
        if is_ad_host(candidate.url) or (candidate.hls_url and is_ad_host(candidate.hls_url)):
            rejected.append({
                "name": candidate.name,
                "url": candidate.url,
                "reason": "ad-host",
                "ad_hosts": candidate.ad_hosts_detected or [canonical_host(candidate.hls_url or candidate.url)],
            })
            continue
        if id(candidate) not in winner_ids:
            # A slower or identical duplicate is retained in the report for transparency.
            rejected.append({"name": candidate.name, "url": candidate.url, "reason": "duplicate"})
            continue
        if candidate.reject_reason:
            rejected.append({"name": candidate.name, "url": candidate.url, "reason": candidate.reject_reason})
            continue
        if candidate.status_code is not None and candidate.status_code in {
            401, 403, 404, 408, 429, 444, 456, 500, 502, 503, 504, 523,
        }:
            rejected.append({"name": candidate.name, "url": candidate.url, "reason": f"http-{candidate.status_code}"})
            continue
        if candidate.ttfb_ms is not None and candidate.ttfb_ms > max_ttfb_ms:
            rejected.append({"name": candidate.name, "url": candidate.url, "reason": "slow-ttfb"})
            continue
        if candidate.hls_text is not None:
            hls = inspect_hls(candidate.hls_text, playlist_url=candidate.hls_url)
            candidate.discontinuity_count = hls["discontinuities"]
            if hls["ad_hosts"]:
                rejected.append({
                    "name": candidate.name,
                    "url": candidate.url,
                    "reason": "ad-host",
                    "ad_hosts": hls["ad_hosts"],
                })
                continue
            if hls["discontinuities"] > 2:
                rejected.append({
                    "name": candidate.name,
                    "url": candidate.url,
                    "reason": "hls-discontinuity",
                    "count": hls["discontinuities"],
                })
                continue
        accepted.append(candidate)
    accepted.sort(key=lambda item: (0 if item.engine in {"native", "animeko-web-selector"} else 1, _sort_latency(item), item.name.casefold()))
    return {"accepted": accepted, "rejected": rejected, "stats": rejection_stats(rejected)}


def rejection_stats(rejected: Iterable[Mapping[str, Any]]) -> dict[str, int]:
    result: dict[str, int] = {}
    for item in rejected:
        reason = _text(item.get("reason")) or "unknown"
        result[reason] = result.get(reason, 0) + 1
    return dict(sorted(result.items()))


def _candidate_id(candidate: SourceCandidate) -> str:
    digest = hashlib.sha256(f"{candidate.key}|{candidate.url}".encode("utf-8")).hexdigest()[:16]
    return f"managed:curated:{digest}"


def _kazumi_config_json(raw: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "searchList": _text(raw.get("searchList")),
        "searchName": _text(raw.get("searchName")),
        "searchResult": _text(raw.get("searchResult")),
        "chapterRoads": _text(raw.get("chapterRoads")),
        "chapterResult": _text(raw.get("chapterResult")),
        "referer": _text(raw.get("referer")),
        "userAgent": _text(raw.get("userAgent")),
        "apiLevel": _text(raw.get("apiLevel") or raw.get("api")),
        "multipleSources": _bool(raw.get("multipleSources", raw.get("muliSources"))),
        "useWebView": _bool(raw.get("useWebView", raw.get("useWebview"))),
        "useNativePlayer": _bool(raw.get("useNativePlayer"), default=True),
        "usePost": _bool(raw.get("usePost")),
        "useLegacyParser": _bool(raw.get("useLegacyParser")),
        "adBlocker": _bool(raw.get("adBlocker")),
        "searchMode": _text(raw.get("searchMode")),
        "chapterMode": _text(raw.get("chapterMode")),
        "searchApiConfig": dict(raw["searchApiConfig"]) if isinstance(raw.get("searchApiConfig"), Mapping) else {},
        "chapterApiConfig": dict(raw["chapterApiConfig"]) if isinstance(raw.get("chapterApiConfig"), Mapping) else {},
        "antiCrawlerConfig": dict(raw["antiCrawlerConfig"]) if isinstance(raw.get("antiCrawlerConfig"), Mapping) else {},
    }


def _animeko_config_json(raw: Mapping[str, Any]) -> dict[str, Any]:
    args = raw.get("arguments") if isinstance(raw.get("arguments"), Mapping) else {}
    sc = args.get("searchConfig") if isinstance(args.get("searchConfig"), Mapping) else {}
    match_video = sc.get("matchVideo") if isinstance(sc.get("matchVideo"), Mapping) else {}
    headers = match_video.get("addHeadersToVideo") if isinstance(match_video.get("addHeadersToVideo"), Mapping) else {}
    return {
        "searchUrl": _text(sc.get("searchUrl")),
        "rawBaseUrl": _text(sc.get("rawBaseUrl")),
        "searchUseOnlyFirstWord": _bool(sc.get("searchUseOnlyFirstWord")),
        "searchRemoveSpecial": _bool(sc.get("searchRemoveSpecial")),
        "preferShortest": _bool(sc.get("preferShortest")),
        "subjectFormatId": _text(sc.get("subjectFormatId")) or "a",
        "channelFormatId": _text(sc.get("channelFormatId")) or "index-grouped",
        "defaultResolution": _text(sc.get("defaultResolution")),
        "subjectA": dict(sc["selectorSubjectFormatA"]) if isinstance(sc.get("selectorSubjectFormatA"), Mapping) else {},
        "subjectIndexed": dict(sc["selectorSubjectFormatIndexed"]) if isinstance(sc.get("selectorSubjectFormatIndexed"), Mapping) else {},
        "subjectJsonPathIndexed": dict(sc["selectorSubjectFormatJsonPathIndexed"]) if isinstance(sc.get("selectorSubjectFormatJsonPathIndexed"), Mapping) else {},
        "channelFlattened": dict(sc["selectorChannelFormatFlattened"]) if isinstance(sc.get("selectorChannelFormatFlattened"), Mapping) else {},
        "channelNoChannel": dict(sc["selectorChannelFormatNoChannel"]) if isinstance(sc.get("selectorChannelFormatNoChannel"), Mapping) else {},
        "enableNestedUrl": _bool(match_video.get("enableNestedUrl")),
        "matchNestedUrl": _text(match_video.get("matchNestedUrl")),
        "matchVideoUrl": _text(match_video.get("matchVideoUrl")),
        "cookies": "",
        "videoReferer": _text(headers.get("referer")),
        "videoUserAgent": _text(headers.get("userAgent")),
    }


def candidate_to_rule(candidate: SourceCandidate, index: int) -> dict[str, Any]:
    latency = candidate.ttfb_ms if candidate.ttfb_ms is not None else 1000.0
    priority = max(1, min(9999, int(round(latency))))
    rule: dict[str, Any] = {
        "id": _candidate_id(candidate),
        "name": candidate.name,
        "version": _text(candidate.raw.get("version")) or "4.0",
        "source": candidate.source or "tvbox",
        "contentType": candidate.content_type or "anime",
        "engine": candidate.engine or "tvbox-json-api",
        "updatedAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "qualityScore": max(1, min(100, 100 - min(90, int(latency / 100)))),
        "tags": sorted(set([*candidate.tags, "curated", "clean"])),
        "baseUrl": candidate.url,
        "searchUrl": candidate.search_url or candidate.url,
        "searchable": True,
        "quickSearch": True,
        "filterable": False,
        "installedByDefault": True,
        "managedInternal": True,
        "groupId": "clean-curated",
        "priority": priority,
        "note": f"Curated clean source, measured TTFB {round(latency)}ms",
        "rawConfig": {
            "curation": {
                "ttfbMs": candidate.ttfb_ms,
                "host": candidate.host,
                "discontinuities": candidate.discontinuity_count,
            }
        },
    }
    if candidate.engine == "native" and candidate.source == "kazumi":
        kazumi_cfg = _kazumi_config_json(candidate.raw)
        rule["kazumi"] = kazumi_cfg
        rule["requiresWebView"] = kazumi_cfg["useWebView"]
        rule["searchable"] = bool(
            rule["searchUrl"].strip() or kazumi_cfg["searchMode"].lower() == "api"
        )
    elif candidate.engine == "animeko-web-selector":
        animeko_cfg = _animeko_config_json(candidate.raw)
        rule["animeko"] = animeko_cfg
        rule["requiresWebView"] = True
        rule["searchable"] = bool(animeko_cfg["searchUrl"].strip())
    return rule


def build_bootstrap(accepted: Iterable[SourceCandidate], *, generated_at: str | None = None) -> dict[str, Any]:
    rules = [candidate_to_rule(candidate, index) for index, candidate in enumerate(accepted)]
    now = generated_at or datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    return {
        "schema": "zeluna-client-rules-v1",
        "version": 4,
        "generatedAt": now,
        "includeOptionalBuiltInRules": False,
        "subscriptions": [
            {
                "name": "Zeluna clean curated sources",
                "sourceUrl": "zeluna://managed/source-curation/v4",
                "managedInternal": True,
                "rules": rules,
            }
        ]
        if rules
        else [],
    }


def render_report(result: Mapping[str, Any], *, upstreams: Mapping[str, str] | None = None) -> str:
    accepted = list(result.get("accepted", []))
    rejected = list(result.get("rejected", []))
    stats = result.get("stats", {})
    lines = [
        "# Clean source curation report",
        "",
        f"Generated at {datetime.now(timezone.utc).isoformat()}",
        "",
        f"Summary: **{len(accepted)} accepted**, **{len(rejected)} rejected**.",
        "",
        "## Accepted sources",
        "",
        "| Name | Host | Engine | Content | TTFB (ms) | HLS Disc |",
        "| --- | --- | --- | --- | ---: | ---: |",
    ]
    for candidate in accepted:
        ttfb = round(candidate.ttfb_ms) if candidate.ttfb_ms is not None else "unknown"
        disc = candidate.discontinuity_count if candidate.discontinuity_count is not None else "-"
        lines.append(
            f"| {candidate.name} | {candidate.host} | {candidate.engine} | {candidate.content_type} | {ttfb} | {disc} |"
        )
    lines.extend(["", "## Rejection counts", ""])
    for reason, count in sorted(stats.items()):
        lines.append(f"- `{reason}`: {count}")
    lines.extend(["", "## Rejected sources", "", "| Name | URL | Reason |", "| --- | --- | --- |"])
    for item in rejected:
        reason = _text(item.get("reason"))
        if item.get("ad_hosts"):
            reason = f"{reason} ({', '.join(item['ad_hosts'])})"
        elif item.get("count") is not None:
            reason = f"{reason} (count={item['count']})"
        lines.append(f"| {_text(item.get('name'))} | {_text(item.get('url'))} | {reason} |")
    lines.extend([
        "",
        "## VPS synchronization checklist",
        "",
        "- Deploy the generated `rules_bootstrap_v4.json` to `https://api.zeluna.top/api/v3/rules/bootstrap` (bumps seed version 3 -> 4 so clients auto-prune stale v3 rules).",
        "- Remove adult providers (`hanime1`, `hanime1_1080p`, `hanime1_720p`, `hembed.com`, `里番`) from backend `crawler.animeko` aggregation.",
        "- Remove dead v3 hosts and ad-heavy MacCMS aggregators confirmed in the rejected table above.",
        "- Keep this generated output under gitignored `output/source-curation/` outside tracked source directories.",
    ])
    if upstreams:
        lines.extend(["", "## Upstream inputs", ""])
        lines.extend(f"- {name}: {url}" for name, url in upstreams.items())
    return "\n".join(lines) + "\n"


def fetch_json(url: str, timeout: float = 10.0) -> Any:
    request = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json, text/plain, */*",
            "User-Agent": BROWSER_USER_AGENT,
        },
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return parse_json_with_comments(response.read().decode("utf-8", errors="replace"))


def fetch_kazumi_rules(index: Any, index_url: str, timeout: float = 10.0) -> list[SourceCandidate]:
    """Fetch the rule JSON files referenced by a Kazumi index."""

    if not isinstance(index, list):
        return []
    base = index_url.rsplit("/", 1)[0] + "/"
    candidates: list[SourceCandidate] = []
    entries = [entry for entry in index if isinstance(entry, Mapping)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as executor:
        futures = {}
        for entry in entries[:256]:
            name = _text(entry.get("name")).strip()
            if not name or "/" in name or "\\" in name:
                continue
            rule_url = urllib.parse.urljoin(base, urllib.parse.quote(f"{name}.json"))
            futures[executor.submit(fetch_json, rule_url, timeout)] = (name, rule_url, entry)
        for future in concurrent.futures.as_completed(futures):
            name, rule_url, index_entry = futures[future]
            try:
                payload = future.result()
            except Exception:
                continue
            if not isinstance(payload, Mapping):
                continue
            merged = dict(payload)
            merged.setdefault("name", name)
            merged.setdefault("version", index_entry.get("version", ""))
            merged["source"] = "kazumi"
            candidate = _kazumi_candidate_from_payload(merged, rule_url, fallback_name=name)
            if candidate is not None:
                candidates.append(candidate)
    return candidates


def load_fixture(path: Path) -> list[SourceCandidate]:
    payload = parse_json_with_comments(path.read_text(encoding="utf-8"))
    return extract_candidates(payload, path.resolve().as_uri())


def run(
    *,
    fixture: Path | None = None,
    output_dir: Path = Path("output/source-curation"),
    timeout: float = 5.0,
    skip_probe: bool | None = None,
) -> dict[str, Any]:
    records: list[SourceCandidate] = []
    upstreams: Mapping[str, str] = {}
    if fixture is not None:
        records = load_fixture(fixture)
    else:
        upstreams = DEFAULT_UPSTREAMS
        for name, url in DEFAULT_UPSTREAMS.items():
            try:
                payload = fetch_json(url, timeout=timeout)
                if name == "kazumi":
                    records.extend(fetch_kazumi_rules(payload, url, timeout=timeout))
                else:
                    records.extend(extract_candidates(payload, url))
            except Exception as error:  # noqa: BLE001 - continue across independent upstreams
                records.append(
                    SourceCandidate(
                        name=name,
                        url=url,
                        source_url=url,
                        reject_reason=f"upstream-{type(error).__name__.lower()}",
                    )
                )
    if skip_probe is None:
        skip_probe = fixture is not None
    if not skip_probe:
        # Probe one representative per host/engine/content type (excluding
        # already-failed upstream placeholders), then copy measured results back.
        to_probe = [item for item in dedupe_sources(records) if not item.reject_reason]
        probed = probe_candidates(to_probe, timeout=timeout, sample_hls=True)
        metrics = {candidate.key: candidate for candidate in probed}
        for candidate in records:
            if candidate.reject_reason:
                continue
            measured = metrics.get(candidate.key)
            if measured is None:
                continue
            candidate.status_code = measured.status_code
            candidate.ttfb_ms = measured.ttfb_ms
            candidate.hls_url = measured.hls_url
            candidate.hls_text = measured.hls_text
            candidate.ad_hosts_detected = list(measured.ad_hosts_detected)
            candidate.reject_reason = measured.reject_reason
    result = curate_sources(records)
    output_dir.mkdir(parents=True, exist_ok=True)
    (output_dir / "rules_bootstrap_v4.json").write_text(
        json.dumps(build_bootstrap(result["accepted"]), ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    (output_dir / "source_curation_report.md").write_text(
        render_report(result, upstreams=upstreams),
        encoding="utf-8",
    )
    return result


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture", type=Path, help="Offline JSON/JSONC fixture")
    parser.add_argument("--output-dir", type=Path, default=Path("output/source-curation"))
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument(
        "--skip-probe",
        action="store_true",
        help="Use fixture latency/status values without network probes",
    )
    args = parser.parse_args(argv)
    result = run(
        fixture=args.fixture,
        output_dir=args.output_dir,
        timeout=args.timeout,
        skip_probe=True if args.skip_probe or args.fixture is not None else None,
    )
    print(f"accepted={len(result['accepted'])} rejected={len(result['rejected'])}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

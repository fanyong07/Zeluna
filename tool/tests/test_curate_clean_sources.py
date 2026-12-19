from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path


MODULE_PATH = Path(__file__).resolve().parents[1] / "curate_clean_sources.py"
SPEC = importlib.util.spec_from_file_location("curate_clean_sources", MODULE_PATH)
assert SPEC and SPEC.loader
curator = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = curator
SPEC.loader.exec_module(curator)


class CurateCleanSourcesTests(unittest.TestCase):
    def test_adult_provider_filter(self) -> None:
        self.assertTrue(curator.is_adult_source("hanime1_1080p"))
        self.assertTrue(curator.is_adult_source("里番"))
        self.assertFalse(curator.is_adult_source("clean anime source"))

    def test_ad_host_family_filter_does_not_match_gateway_or_clean_cdn(self) -> None:
        for host in (
            "play.modujx12.example",
            "ukzyvod3.ukubf5.example",
            "v.cdnlz18.example",
            "v.lzcdn26.example",
            "svip.ryplay13.example",
        ):
            self.assertTrue(curator.is_ad_host(host), host)
        for host in (
            "api.zeluna.top",
            "byteimg.com",
            "ana.girigirilove.com",
            "www.ppnix.com",
        ):
            self.assertFalse(curator.is_ad_host(host), host)

    def test_jsonc_comments_and_trailing_commas(self) -> None:
        parsed = curator.parse_json_with_comments(
            '{\n // source comment\n "sites": [{"name": "a", "api": "https://a.test",},],\n}'
        )
        self.assertEqual(parsed["sites"][0]["name"], "a")

    def test_kazumi_index_resolves_rule_json_and_casing_variants(self) -> None:
        original = curator.fetch_json
        payloads = {
            "https://rules.example/clean.json": {
                "name": "clean",
                "type": "anime",
                "baseURL": "https://clean.example/",
                "searchURL": "https://clean.example/search?wd=@keyword",
            },
        }

        def fixture_fetch(url: str, timeout: float = 10.0):
            return payloads[url]

        curator.fetch_json = fixture_fetch
        try:
            records = curator.fetch_kazumi_rules(
                [{"name": "clean", "version": "1.0"}],
                "https://rules.example/index.json",
            )
        finally:
            curator.fetch_json = original
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0].name, "clean")
        self.assertEqual(records[0].host, "clean.example")
        self.assertEqual(records[0].source, "kazumi")

    def test_hls_discontinuity_threshold_and_ad_host(self) -> None:
        clean = "#EXTM3U\n#EXT-X-DISCONTINUITY\nhttps://byteimg.com/a.ts\n"
        self.assertEqual(curator.count_discontinuities(clean), 1)
        self.assertTrue(curator.inspect_hls(clean)["clean"])
        dirty = "\n".join(
            [
                "#EXTM3U",
                "#EXT-X-DISCONTINUITY",
                "#EXT-X-DISCONTINUITY",
                "#EXT-X-DISCONTINUITY",
                "https://v.cdnlz18.example/ad.ts",
            ]
        )
        inspected = curator.inspect_hls(dirty)
        self.assertEqual(inspected["discontinuities"], 3)
        self.assertFalse(inspected["clean"])
        self.assertEqual(inspected["ad_hosts"], ["v.cdnlz18.example"])

    def test_dedupe_uses_host_engine_content_type(self) -> None:
        records = [
            curator.SourceCandidate("slow", "https://www.clean.test/api", ttfb_ms=900),
            curator.SourceCandidate("fast", "https://clean.test/api2", ttfb_ms=120),
            curator.SourceCandidate("other", "https://clean.test/api3", engine="native", ttfb_ms=50),
        ]
        deduped = curator.dedupe_sources(records)
        self.assertEqual(len(deduped), 2)
        self.assertEqual({item.name for item in deduped}, {"fast", "other"})
        self.assertEqual(next(item for item in deduped if item.name == "other").engine, "native")

    def test_curate_rejects_dead_slow_ad_and_duplicate_records(self) -> None:
        records = [
            curator.SourceCandidate("good", "https://good.test", ttfb_ms=100, status_code=200),
            curator.SourceCandidate("dead", "https://dead.test", status_code=502),
            curator.SourceCandidate("slow", "https://slow.test", ttfb_ms=5000, status_code=200),
            curator.SourceCandidate("ad", "https://v.modujx16.test", ttfb_ms=20, status_code=200),
            curator.SourceCandidate("adult", "https://adult.test", raw={"name": "hanime1_720p"}),
            curator.SourceCandidate("duplicate", "https://www.good.test/other", ttfb_ms=200, status_code=200),
        ]
        result = curator.curate_sources(records)
        self.assertEqual([item.name for item in result["accepted"]], ["good"])
        reasons = {item["reason"] for item in result["rejected"]}
        self.assertTrue({"http-502", "slow-ttfb", "ad-host", "adult-source", "duplicate"} <= reasons)

    def test_bootstrap_schema_and_fixture_output(self) -> None:
        records = [curator.SourceCandidate("fast", "https://fast.test", ttfb_ms=25, status_code=200)]
        bootstrap = curator.build_bootstrap(records, generated_at="2026-12-19T00:00:00Z")
        self.assertEqual(bootstrap["version"], 4)
        self.assertIsInstance(bootstrap["subscriptions"], list)
        rule = bootstrap["subscriptions"][0]["rules"][0]
        self.assertTrue(rule["managedInternal"])
        self.assertEqual(rule["priority"], 25)
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / "fixture.json"
            fixture.write_text(
                json.dumps({"sites": [{"name": "fixture", "api": "https://fixture.test"}]}),
                encoding="utf-8",
            )
            loaded = curator.load_fixture(fixture)
        self.assertEqual(loaded[0].name, "fixture")

    def test_identical_duplicates_from_multiple_upstreams_never_double_accept(self) -> None:
        a = curator.SourceCandidate("same", "https://same.test", engine="animeko-web-selector", ttfb_ms=120, status_code=200)
        b = curator.SourceCandidate("same", "https://same.test", engine="animeko-web-selector", ttfb_ms=120, status_code=200)
        result = curator.curate_sources([a, b])
        self.assertEqual(len(result["accepted"]), 1)
        self.assertEqual(result["stats"].get("duplicate"), 1)

    def test_kazumi_and_animeko_rules_preserve_executable_configs(self) -> None:
        kazumi_candidate = curator._kazumi_candidate_from_payload(
            {
                "name": "clean-kazumi",
                "version": "1.2",
                "baseURL": "https://clean.example",
                "searchURL": "https://clean.example/search?wd=@keyword",
                "searchList": "//li",
                "searchName": "//a",
                "searchResult": "//a/@href",
                "chapterRoads": "//ul",
                "chapterResult": "//li/a",
                "useWebview": True,
            },
            "https://rules.example/clean-kazumi.json",
        )
        assert kazumi_candidate is not None
        kazumi_candidate.ttfb_ms = 1234.0
        kazumi_rule = curator.candidate_to_rule(kazumi_candidate, 0)
        self.assertEqual(kazumi_rule["engine"], "native")
        self.assertEqual(kazumi_rule["source"], "kazumi")
        self.assertEqual(kazumi_rule["searchUrl"], "https://clean.example/search?wd=@keyword")
        self.assertEqual(kazumi_rule["kazumi"]["searchList"], "//li")
        self.assertTrue(kazumi_rule["requiresWebView"])
        self.assertEqual(kazumi_rule["priority"], 1234)

        animeko_payload = {
            "schemaVersion": 2,
            "mediaSources": [
                {
                    "factoryId": "web-selector",
                    "version": 2,
                    "arguments": {
                        "name": "干净番剧",
                        "description": "直连",
                        "searchConfig": {
                            "searchUrl": "https://css.example/search?wd={keyword}",
                            "rawBaseUrl": "https://css.example",
                            "subjectFormatId": "indexed",
                        },
                    },
                },
                {
                    "factoryId": "rss",
                    "version": 1,
                    "arguments": {
                        "name": "BT Feed",
                        "searchConfig": {"searchUrl": "https://bt.example/rss"},
                    },
                },
            ],
        }
        extracted = curator.extract_candidates(animeko_payload, "https://sub.example/css.json")
        self.assertEqual(len(extracted), 1)
        self.assertEqual(extracted[0].name, "干净番剧")
        self.assertEqual(extracted[0].engine, "animeko-web-selector")
        animeko_rule = curator.candidate_to_rule(extracted[0], 0)
        self.assertEqual(animeko_rule["animeko"]["searchUrl"], "https://css.example/search?wd={keyword}")
        self.assertTrue(animeko_rule["searchable"])

    def test_maccms_play_url_extraction_and_hls_ad_host_rejection(self) -> None:
        m3u8 = curator._extract_first_m3u8_from_vod_play_url(
            "第1集$https://play.modujx14.example/2026/index.m3u8#第2集$https://play.modujx14.example/2026/2.m3u8"
        )
        self.assertEqual(m3u8, "https://play.modujx14.example/2026/index.m3u8")
        candidate = curator.SourceCandidate(
            "魔都资源",
            "https://mdzyapi.example/api.php/provide/vod",
            engine="tvbox-json-api",
            content_type="movie",
            ttfb_ms=300,
            status_code=200,
            hls_url=m3u8,
        )
        result = curator.curate_sources([candidate])
        self.assertEqual(result["accepted"], [])
        self.assertEqual(result["stats"].get("ad-host"), 1)

    def test_ad_labeled_and_inline_ad_stream_detection(self) -> None:
        self.assertTrue(curator.has_ad_label("中国动漫网(可能有广告)"))
        self.assertFalse(curator.has_ad_label("森之屋动漫"))
        ad_hosts = curator._check_inline_stream_cleanliness(
            'var player_aaaa={"url":"https:\\/\\/play.modujx10.com\\/2026\\/index.m3u8"}'
        )
        self.assertEqual(ad_hosts, ["play.modujx10.com"])
        candidate = curator.SourceCandidate(
            "中国动漫网(可能有广告)",
            "https://zgacgn.example",
            engine="animeko-web-selector",
            ttfb_ms=200,
            status_code=200,
        )
        result = curator.curate_sources([candidate])
        self.assertEqual(result["accepted"], [])
        self.assertEqual(result["stats"].get("ad-labeled"), 1)


if __name__ == "__main__":
    unittest.main()

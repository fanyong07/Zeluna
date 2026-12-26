from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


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
            "svip.yzzy-play22.online",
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
        self.assertEqual(bootstrap["version"], 6)
        self.assertIsInstance(bootstrap["subscriptions"], list)
        self.assertEqual(bootstrap["subscriptions"][0]["sourceUrl"], "zeluna://managed/curated-anime-v6")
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

    def test_kazumi_search_api_rejects_empty_data_error_json_and_accepts_unicode_escaped_hit(self) -> None:
        original = curator._http_get_text
        candidate = curator.SourceCandidate(
            "api-rule",
            "https://api.example",
            engine="native",
            source="kazumi",
            raw={
                "searchMode": "api",
                "searchApiConfig": {"request": {"url": "https://api.example/search?q=@keyword"}},
            },
        )
        try:
            curator._http_get_text = lambda *args, **kwargs: (
                200,
                '{"code":404,"message":"not found or empty result","data":[]}',
                50.0,
                "https://api.example/search",
            )
            empty_result = curator.verify_kazumi_rule_live(candidate)
            self.assertFalse(empty_result["ok"])
            self.assertEqual(empty_result["reason"], "search-api-empty")

            curator._http_get_text = lambda *args, **kwargs: (
                200,
                json.dumps({"code": 200, "data": [{"title": "葬送的芙莉莲", "id": 1}]}),
                45.0,
                "https://api.example/search",
            )
            hit_result = curator.verify_kazumi_rule_live(candidate)
            self.assertTrue(hit_result["ok"])
        finally:
            curator._http_get_text = original

    def test_search_echo_and_incomplete_rows_never_become_curated_rules(self) -> None:
        for rows in ([], [{"name": "葬送的芙莉莲"}, {"id": 5}], [{"name": "另一部", "id": 2}]):
            with self.subTest(rows=rows):
                body = json.dumps({
                    "q": "葬送的芙莉莲", "message": "no matches for this query", "list": rows,
                }, ensure_ascii=False)
                with patch.object(curator, "_http_get_text", return_value=(
                    200, body, 20.0, "https://catalog.example/search",
                )), patch.object(curator, "probe_url", side_effect=AssertionError):
                    candidates = curator.probe_candidates(
                        [self._api_candidate(), self._indexed_candidate()], workers=1,
                    )
                self.assertTrue(all(candidate.reject_reason for candidate in candidates))
                accepted = curator.curate_sources(candidates)["accepted"]
                self.assertEqual(accepted, [])
                self.assertFalse(curator.build_bootstrap(accepted)["subscriptions"])

    def test_live_run_does_not_copy_verification_to_a_different_same_site_parser(self) -> None:
        stale, chosen = self._api_candidate(), self._api_candidate()
        stale.name, stale.ttfb_ms = "unprobed", 12.0
        stale.raw["searchApiConfig"]["listPath"] = "$.missing[*]"
        chosen.name, chosen.ttfb_ms = "chosen", 10.0
        search = json.dumps({"list": [{"name": "葬送的芙莉莲", "id": 7}]})
        detail = json.dumps({"urls": "第1集$https://cdn.example/a.m3u8"})
        with tempfile.TemporaryDirectory() as directory, patch.object(
            curator, "load_fixture", return_value=[stale, chosen],
        ), patch.object(curator, "_http_get_text", side_effect=[
            (200, search, 100.0, "https://catalog.example/search"),
            (200, detail, 45.0, "https://catalog.example/detail"),
        ]) as fetch:
            result = curator.run(fixture=Path("local.json"), output_dir=Path(directory), skip_probe=False)
            seed = json.loads((Path(directory) / "rules_bootstrap_v6.json").read_text(encoding="utf-8"))
        self.assertEqual(fetch.call_count, 2)
        self.assertEqual([item.name for item in result["accepted"]], ["chosen"])
        self.assertIsNone(stale.verified_episodes)
        self.assertEqual(seed["subscriptions"][0]["rules"][0]["name"], "chosen")

    @staticmethod
    def _api_candidate():
        return curator.SourceCandidate(
            "native", "https://catalog.example/", source="kazumi", engine="native",
            raw={
                "searchMode": "api", "chapterMode": "api",
                "searchApiConfig": {
                    "request": {"url": "https://catalog.example/search?q=@keyword"},
                    "listPath": "$.list[*]", "namePath": "$.name", "sourcePath": "$.id",
                },
                "chapterApiConfig": {
                    "request": {"url": "https://catalog.example/detail", "query": {"id": "@source"}},
                    "format": "delimited", "roadEpisodesPath": "$.urls",
                },
            },
        )

    @staticmethod
    def _indexed_candidate():
        return curator.SourceCandidate(
            "indexed", "https://catalog.example/", engine="animeko-web-selector",
            raw={"arguments": {"searchConfig": {
                "searchUrl": "https://catalog.example/search?q={keyword}",
                "rawBaseUrl": "https://catalog.example/",
                "subjectFormatId": "json-path-indexed",
                "selectorSubjectFormatJsonPathIndexed": {
                    "selectNames": "$.list[*]['name']", "selectLinks": "$.list[*].id",
                    "linkTemplate": "/detail/{value}",
                },
                "selectorChannelFormatFlattened": {
                    "selectEpisodeLists": ".playlist", "selectEpisodesFromList": "a",
                },
            }}},
        )

    def test_kazumi_requires_usable_detail_with_episodes_before_curation(self) -> None:
        search = json.dumps({"list": [{"name": "葬送的芙莉莲", "id": 7}]})
        for links, expected in (
            ("", 0), ("第1集$javascript:void(0)", 0), ("第1集$data:text/html,no", 0),
            ("第1集$//play.modujx14.example/a.m3u8", 0), ("第1集$https://cdn.example/a.m3u8", 1),
        ):
            with self.subTest(links=links):
                with patch.object(curator, "_http_get_text", side_effect=[
                    (200, search, 20.0, "https://catalog.example/search"),
                    (200, json.dumps({"urls": links}), 45.0, "https://catalog.example/detail"),
                ]) as fetch:
                    candidate, = curator.probe_candidates([self._api_candidate()])
                self.assertEqual(fetch.call_args.args[0], "https://catalog.example/detail?id=7")
                self.assertEqual(len(curator.curate_sources([candidate])["accepted"]), expected)
                if expected:
                    self.assertEqual(candidate.verified_episodes, expected)
                    self.assertNotIn("clean", curator.candidate_to_rule(candidate, 0)["tags"])

    def test_nested_kazumi_verifies_rendered_episode_page_and_risk_host(self) -> None:
        search = json.dumps({"list": [{"name": "葬送的芙莉莲", "id": 7}]})
        for template, expected in (
            ("/play/@source/@episodeUrl", 1), ("", 0),
            ("https://play.modujx14.example/@source/@episodeUrl", 0),
        ):
            with self.subTest(template=template):
                seed = self._api_candidate()
                seed.raw["chapterApiConfig"].update({
                    "format": "nested", "roadsPath": "$.roads[*]", "episodesPath": "$.items[*]",
                    "episodeNamePath": "$.name", "episodeUrlPath": "$.id",
                    "episodePage": {"url": template},
                })
                detail = {"roads": [{"items": [{"name": "第1集", "id": 42}, {"name": "第2集"}]}]}
                with patch.object(curator, "_http_get_text", side_effect=[
                    (200, search, 20.0, "https://catalog.example/search"),
                    (200, json.dumps(detail), 45.0, "https://catalog.example/detail"),
                ]):
                    candidate, = curator.probe_candidates([seed])
                self.assertEqual(len(curator.curate_sources([candidate])["accepted"]), expected)

    @unittest.skipUnless(importlib.util.find_spec("bs4"), "HTML verifier requires bs4")
    def test_animeko_uses_matching_json_row_then_checks_episode_links(self) -> None:
        search = json.dumps({"list": [{"id": 3}, {"name": "葬送的芙莉莲", "id": 7}]})
        for detail, expected in (('<div class="playlist"><a>1</a></div>', 0),
                                 ('<div class="playlist"><a href="/play/1">1</a></div>', 1)):
            with self.subTest(expected=expected):
                with patch.object(curator, "_http_get_text", side_effect=[
                    (200, search, 20.0, "https://catalog.example/search"),
                    (200, detail, 45.0, "https://catalog.example/detail/7"),
                    (200, "<video></video>", 55.0, "https://catalog.example/play/1"),
                ]) as fetch:
                    candidate, = curator.probe_candidates([self._indexed_candidate()])
                self.assertEqual(fetch.call_args_list[1].args[0], "https://catalog.example/detail/7")
                self.assertEqual(len(curator.curate_sources([candidate])["accepted"]), expected)
                if expected:
                    self.assertEqual(candidate.verified_episodes, expected)
                    self.assertNotIn("clean", curator.candidate_to_rule(candidate, 0)["tags"])

    def test_video_ad_fallback_keeps_movie_and_series_mirrors_without_polluting_anime(self) -> None:
        records = [
            curator.SourceCandidate(
                "clean-anime",
                "https://clean-anime.example",
                engine="animeko-web-selector",
                content_type="anime",
                ttfb_ms=150,
                status_code=200,
            ),
            curator.SourceCandidate(
                "dirty-anime",
                "https://dirty-anime.example",
                engine="tvbox-json-api",
                content_type="anime",
                ttfb_ms=50,
                status_code=200,
                hls_url="https://play.modujx14.example/ep1/index.m3u8",
            ),
            curator.SourceCandidate(
                "labeled-anime(可能有广告)",
                "https://labeled-anime.example",
                engine="animeko-web-selector",
                content_type="anime",
                ttfb_ms=80,
                status_code=200,
            ),
            curator.SourceCandidate(
                "clean-movie",
                "https://clean-movie.example/api.php/provide/vod",
                engine="tvbox-json-api",
                content_type="movie",
                ttfb_ms=300,
                status_code=200,
                hls_url="https://cdn.clean-video.example/m.m3u8",
            ),
            curator.SourceCandidate(
                "魔都电影",
                "https://modu-movie.example/api.php/provide/vod",
                engine="tvbox-json-api",
                content_type="movie",
                ttfb_ms=90,
                status_code=200,
                hls_url="https://play.modujx16.example/m/index.m3u8",
            ),
            curator.SourceCandidate(
                "量子剧集",
                "https://lz-series.example/api.php/provide/vod",
                engine="tvbox-json-api",
                content_type="series",
                ttfb_ms=110,
                status_code=200,
                hls_url="https://v.cdnlz21.example/s/index.m3u8",
            ),
            curator.SourceCandidate(
                "adult-movie",
                "https://adult-movie.example/api",
                engine="tvbox-json-api",
                content_type="movie",
                ttfb_ms=50,
                status_code=200,
                raw={"name": "成人伦理电影"},
            ),
            curator.SourceCandidate(
                "dead-movie",
                "https://dead-movie.example/api",
                engine="tvbox-json-api",
                content_type="movie",
                status_code=502,
                hls_url="https://play.modujx16.example/dead/index.m3u8",
            ),
        ]
        result = curator.curate_sources(records, allow_video_ad_fallback=True)
        self.assertEqual([c.name for c in result["accepted_anime"]], ["clean-anime"])
        # Clean movie sorts strictly before ad-fallback movie/series mirrors.
        self.assertEqual(
            [c.name for c in result["accepted_video"]],
            ["clean-movie", "魔都电影", "量子剧集"],
        )
        self.assertFalse(result["accepted_video"][0].ad_fallback)
        self.assertTrue(result["accepted_video"][1].ad_fallback)
        self.assertTrue(result["accepted_video"][2].ad_fallback)

        bootstrap = curator.build_bootstrap(result["accepted"], generated_at="2026-12-24T00:00:00Z")
        self.assertEqual(bootstrap["version"], 6)
        self.assertEqual(len(bootstrap["subscriptions"]), 2)
        anime_sub, video_sub = bootstrap["subscriptions"]
        self.assertEqual(anime_sub["sourceUrl"], "zeluna://managed/curated-anime-v6")
        self.assertEqual(video_sub["sourceUrl"], "zeluna://managed/curated-video-v6")
        self.assertEqual([r["name"] for r in anime_sub["rules"]], ["clean-anime"])
        self.assertTrue(all(r["contentType"] == "anime" for r in anime_sub["rules"]))
        self.assertTrue(all("ad-risk" not in r["tags"] for r in anime_sub["rules"]))
        self.assertEqual([r["name"] for r in video_sub["rules"]], ["clean-movie", "魔都电影", "量子剧集"])
        self.assertTrue(all(r["contentType"] in {"movie", "series"} for r in video_sub["rules"]))
        self.assertIn("video-fallback", video_sub["rules"][1]["tags"])
        self.assertIn("ad-risk", video_sub["rules"][1]["tags"])


if __name__ == "__main__":
    unittest.main()

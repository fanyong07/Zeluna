# Public playback checks

Use a Windows desktop and a network approved for sustained video traffic.
The opt-in runner sends the selected public title and episode to the
configured catalog and playback services. It uses disposable app storage
and mutes the player. A full movie may transfer several gigabytes. Do not
point it at a signed link, private library or user profile.

## Windows run

Use a public title and its exact catalog identifier. Choose an episode
with two more available for the switching sequence. For movies choose 1.

```powershell
$case = "$title/$catalogId/$episode/combined"
flutter test --no-pub -d windows --reporter expanded `
  --dart-define=ZELUNA_LIVE_SWITCH_QA=true `
  "--dart-define=ZELUNA_LIVE_CASES=$case" `
  --dart-define=ZELUNA_LIVE_WATCH=end `
  integration_test/production_episode_switching_test.dart
```

Use `bangumi:<id>`, `tmdb:tv:<id>` or `tmdb:movie:<id>`. The final field
selects `combined`, `server` or a one-based subscription number from the
current bootstrap. Check the active group order on every run. Results for
a specific group must be kept separate from normal combined selection.

| Check | Additional defines |
| --- | --- |
| Full episode or movie | `ZELUNA_LIVE_WATCH=end` |
| Natural advance into the next 90 seconds | Add `ZELUNA_LIVE_AUTONEXT=true` to a full episode |
| Pause, resume, next, previous and rapid taps | Omit the watch define |
| Switch source before episode changes | `ZELUNA_LIVE_CHANGE_ROUTE=true` without watch |
| Resume from a manual source change | `ZELUNA_LIVE_ROUTE_ONLY=true`, optionally `ZELUNA_LIVE_SEEK_PERCENT=35` |
| Mark and replace an ad source | `ZELUNA_LIVE_REPORT_AD=true`, optionally `ZELUNA_LIVE_SELECT_AD=true` for a targeted comparison |
| Verify a group with only ad-risk routes | `ZELUNA_LIVE_MANUAL_ONLY=true` alone. Check the warning, no automatic playback, then manually choose a row and resume at two minutes. |

## Interpreting a run

Rotate titles across animation, drama and film. Include a previous failure
when checking a fix. Record the revision, group, time, duration and whether
the selection was forced. Run long checks in real time without competing
bulk downloads. Distinguish a recovered segment transfer from a player
reopen. Check frame changes, audio timing, clock gaps, buffering, retries,
automatic changes and the final test exit. A stream that reached the end
after a switch failed uninterrupted playback.

Check runtime against the catalogue as well. A finite playlist can stop
after a few minutes even when every requested episode opens successfully.
The runner rejects grossly short episodes with a known hours/minutes/seconds
runtime. Two-field placeholders and missing runtimes require manual review.
For manual switches compare the picture and the duration on both sides as
well as the clock. A different edit can resume on a different scene.

The runner checks decoded pixels for change. It cannot determine the
meaning of on-screen text. Review the actual picture at intervals through
the programme for burned-in promotions, even when there are no subtitle
tracks or playlist breaks. A clean sample applies only to that rendition
and time window. Keep diagnostic summaries local and omit video frames,
media addresses, credentials, request headers and raw third-party errors.

The separate `production_rule_verification_test.dart` checks public rule
availability. Its totals count rule attempts and verified responses, not
independent videos, decoded frames or completed viewing sessions.

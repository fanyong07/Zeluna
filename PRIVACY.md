# Privacy policy

This document describes the data boundaries implemented by the current Zeluna
client and server. It is an engineering policy, not a promise that a future
deployment may change without updating the policy and release notes.

## Data used and why

- An account email is used for registration, login, verification, and account
  recovery. Passwords are verified server-side and are never logged or stored
  in plaintext.
- The client keeps account-scoped library, history, settings, downloads, and
  sync state locally. Session tokens are kept in platform secure storage.
- Cloud sync accepts only the six allowlisted local-first record families:
  favorites, following, settings, history, playback position, and tombstones.
  Downloaded media, cookies, private rule headers, signed URLs, and external
  service credentials never enter sync.
- Source requests are untrusted network operations governed by the rule and
  public-network policies. A rule's cookies and temporary headers are scoped to
  its session and are not written to logs or cloud data.
- A self-hosted administrator may store authorized remote playback URLs in the
  managed line registry together with stable content IDs, episode numbers,
  labels, non-sensitive Referer/Origin headers, rights references, review
  notes, and verification results. Managed lines never contain uploaded media,
  video segments, cookies, authorization credentials, or account tokens, and
  they are not copied into account sync or the aggregate playback cache.

## Playback diagnostics

The client playback trace uses an anonymous `attempt_id` and bounded timing,
format, cache, provider, and outcome fields. The server request layer adds a
short-lived `request_id` and process-local aggregate counters. Diagnostics do
not contain titles, account IDs, email, passwords, tokens, cookies, private
headers, or full signed media URLs. URL-shaped values are redacted.

Managed media URLs are returned only to playback clients and may contain
short-lived query values. Ordinary logs record operation status and error
categories without the full URL or query. Public service status never exposes
managed URLs, request headers, rights references, or operator notes. URL
verification of managed lines on the server reads bounded samples into
memory and discards them. This registry does not store or transcode video.
For supported sources, web clients may use the server's media proxy.

During playback the native app can pass requests through a temporary
loopback service on the same device. On Windows the player can also reuse
recently verified public playlists and read a few upcoming video segments
into memory. For public MP4 files with an index at the end, the player can
read the next episode's index when well buffered and keep up to three
indexes (2 MiB each) in player memory for reuse within five minutes.
The player checks the file version with the source on every open.
For certain public on-demand videos it can compare small samples
from the same media host to check timestamps and identify known inserted
clips. These buffers are separate from user-requested downloads.
They are not added to the library, written to cloud sync, or saved for
offline playback.

The player uses local timing estimates for media hosts to rank routes.
Marking a line as containing ads excludes the corresponding host or provider
from automatic selection on this device for seven days. These lines remain
available for manual selection. The ranking data excludes
media paths, query strings, request headers and video frames. Feedback is
not submitted to the video provider or synced to an account. Interrupted
streams are temporarily deprioritized in memory for five minutes.

The current build does not upload playback traces or crash logs to a telemetry
vendor. Local debug output is bounded and can be disabled by its owner. Any
future remote diagnostics must be opt-in, documented here, and covered by a
new retention and deletion review.

## Retention and deletion

- Access sessions expire after the configured 30-day lifetime; expired sessions
  and 10-minute verification codes are removed by the bounded privacy job.
- A confirmed cloud-account deletion freezes login, revokes sessions, and gives
  the owner a seven-day cancellation period. Finalization erases private
  library/history/interactions, sync records, sessions, verification artifacts,
  and the account.
- Authored public threads, comments, danmaku, and public thread images are
  retained as anonymous public content under the confirmed product policy.
  Author links and direct-reply labels owned by the deleted account are
  anonymized; unrelated users with the same nickname are not rewritten.
- Process-local observability counters reset on restart and contain no
  per-account rows. No production migration, deletion, or export is performed
  by repository tests or local builds.

Users may export the authenticated account data through the in-app export
action. Export files are created at the user's chosen local path and are not
uploaded by Zeluna.

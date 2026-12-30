# Zeluna local media_kit 1.2.6 patch

## Provenance and scope

- Upstream repository: <https://github.com/media-kit/media-kit>.
- Exact published package: <https://pub.dev/packages/media_kit/versions/1.2.6>.
- Imported from the already-installed `hosted/pub.dev/media_kit-1.2.6` package,
  not a moving Git branch. The global Pub cache is not modified.
- Published archive SHA-256, as recorded by the original application lockfile:
  `ae9e79597500c7ad6083a3c7b7b7544ddabfceacce7ae5c9709b0ec16a5d6643`.
- Original `lib/src/player/native/player/real.dart` SHA-256:
  `6286405e40d9102a7fbca968eb23a313a0735ce40355caa779f4767b06f8e032`.
- Original `pubspec.yaml` SHA-256:
  `baede349813578fd5c7f63b9883d520c09d66572ec93aaadafeb05f00ef0fbe3`.
- Application source context supplied for this investigation: `769ee519`.
  This is the application HEAD, not a claim about the upstream package Git SHA.
- Retained: `lib/`, `assets/web/`, original `pubspec.yaml`, `LICENSE`,
  `README.md`, and `CHANGELOG.md`. The original published metadata is unchanged;
  its promotional screenshot references are retained but their images are not
  vendored. No upstream examples, CI/tests, cache, build output or native binary
  is imported. Focused local tests live in the application test directory.
- Package version stays `1.2.6`; the investigation used app `1.3.1+87`, and
  the patch ships with app `1.4.0+88`. The root dependency override selects this
  directory without upgrading native/video dependencies.
- MIT license and original notices are retained. The package also retains its
  existing embedded FFI/isolate source notices without changing their licenses.

### Embedded FFI license restoration (2026-11-07)

The five Dart files under `lib/ffi/` retain Dart project copyright headers.
`lib/ffi/README.txt` identifies their upstream as `ffi 1.2.1`; that code uses
BSD-3-Clause, not the top-level media_kit MIT license. The upstream media_kit
package omitted the BSD license text referenced by those headers. This local
fork restores it as `lib/ffi/LICENSE`, and the root `THIRD_PARTY_NOTICES.md`
reproduces the full text because that notices file is already bundled with the
application. The original top-level MIT `LICENSE` and all embedded code remain
unchanged by this notice-only correction.

Verified public provenance:

- Version metadata: <https://pub.dev/api/packages/ffi/versions/1.2.1>.
- Exact archive: <https://pub.dev/api/archives/ffi-1.2.1.tar.gz>.
- Archive SHA-256 (downloaded bytes equal the registry metadata):
  `13a6ccf6a459a125b3fcdb6ec73bd5ff90822e071207c663bfd1f70062d51d18`.
- Original archive `LICENSE` SHA-256:
  `0371d1da6a57fb791db29d29b95333429205f51f3cb2eb3a0c12d91838a38744`.
- Restored `lib/ffi/LICENSE` SHA-256:
  `efa31b5ac790016736fa9761642b0af16d37cd4fb483de2905adb5258cb89722`.
  The sole text normalization removes the trailing space on the first line;
  copyright, conditions and disclaimer are unchanged.
- Corresponding version-tag text:
  <https://raw.githubusercontent.com/dart-lang/ffi/v1.2.1/LICENSE>.

The embedded code is media_kit's adapted copy, not claimed to be a byte-identical
copy of the ffi archive: `ffi.dart` matches; the other files retain upstream
media_kit import/API adjustments. This restoration does not upgrade ffi, alter
the runtime patch, change dependency-gate policy, or claim that the generated
package-level SBOM inventories every embedded source component.

### Import whitespace normalization

The import removes one trailing-space-only line in
`lib/src/player/native/core/initializer_native_callable.dart` and one extra blank
line at EOF in `lib/ffi/README.txt` so the newly tracked snapshot passes Git's
whitespace check. No executable statements change in these two files.

## Defect and minimal ownership fix

The published native `_screenshot` used
`calloc.allocate(args.join().length)` for `char **argv`. This is a byte count
based on command text, not the size of the pointer array. The normal arguments
`['screenshot-raw', 'video']` request 19 bytes. Two pointer entries plus the
required NULL terminator need 24 bytes on a 64-bit ABI (12 on a 32-bit ABI).
The `subtitles` variant requests 23 bytes and is also short on 64-bit. Zeroed
allocator memory is not a substitute for reserving a complete final pointer;
libmpv's terminator read can cross the allocation boundary.

The shared `lib/src/player/native/utils/screenshot.dart` helper now uses typed
`allocator<Pointer<Utf8>>(args.length + 1)`, with production `allocator = calloc`
(i.e. `calloc<Pointer<Utf8>>(args.length + 1)`), and explicitly writes
`arr[args.length] = nullptr`. It is used by the real screenshot worker, not just
by a test implementation. UTF-8 arguments, argv and result storage have a
try/finally owner, including partial allocation and result-reader exceptions.
On a negative `mpv_command_ret` return code, no result is read and the public
screenshot returns null. Per the generated libmpv API contract, node contents
are freed only after a successful command; the result struct itself is always
freed. Successful JPEG, PNG and raw-BGRA output behavior is unchanged.

## Local decoded-frame probe

`NativePlayer.hasDecodedVideoFrame({bool synchronized = true})` is a local
native-only extension, with a false-returning web compilation stub. It is not
an upstream `Player` API addition. It uses the same fixed screenshot-raw helper
inside `compute`, checks an actual returned node map for positive width/height,
BGRA row stride, non-null data and sufficient byte extent, then returns only a
bool. It performs no JPEG/PNG encoding, no Dart pixel buffer allocation/copy,
and no transfer of frame bytes back to the calling isolate. A failed command
or absent/invalid frame returns false. It does not infer a decoded frame from
playback clocks, reported track dimensions or other metadata.

This still requests a raw frame from libmpv, which may require decoder/GPU work
and native memory. It is not a zero-cost readiness query. Calling frequency,
in-flight suppression and timeout handling belong to the application. Timing
out a caller's Future does not cancel the isolate or native command.

## Raw frame layout

`NativePlayer.screenshotWithLayout()` returns a worker-owned BGRA copy,
width, height and stride from the same mpv result. The last row may omit
padding. The public screenshot, native frame probe and Windows QA frame
sampler now share the layout reader. The existing screenshot API still
returns bytes. Only the raw paths copy BGRA data. Encoded screenshots
convert to RGB while the native node is alive. The web stub returns null.

## Lock/lifecycle review (no lock rewrite)

The upstream `screenshot` wraps its async callback in the same static
`NativePlayer.lock` used by default `stop` and `dispose`. Returning the compute
Future from that callback retains the lock until the worker finishes;
`synchronized` 3.4.0+1 awaits the callback's Future before releasing the lock.
The new bool probe follows that exact pattern. The existing disposal guard,
initialization waits, stop/dispose flow and delayed native-handle destruction
are unchanged. Explicit `synchronized: false` callers still own serialization.
Hot-restart/native-reference cleanup and native operations outside that lock
are not newly covered by this patch. Existing global-lock contention can still
block other player operations for the duration of a native screenshot.

## Focused regression verification

From the application root:

```powershell
flutter pub get --offline
flutter test --no-pub test/media_kit_screenshot_allocation_test.dart
```

Tests exercise the actual helper with a recording/poisoning allocator and
post-allocation canaries: exact pointer-array allocation, explicit terminator,
both screenshot argument variants, command failure, command/reader/node-free
exceptions, each allocation failure, and cleanup without double frees. The
host pointer-slot count is also modeled for 32/64-bit ABI sizes (12/24 bytes).
The 32-bit size case is a layout model, not an ARMv7/native 32-bit execution.
Synthetic mpv node maps check the bool result reader, including missing data,
invalid dimensions/stride and insufficient bytes.

Observed local verification:

- `flutter pub get --offline`: success; every package version unchanged and
  lockfile content changed only in the media_kit entry (hosted to local path).
- Focused Flutter test command above: **21 tests passed** on the Windows x64
  host. No libmpv library or real video is required by those tests.
- Targeted `dart analyze` of the helper and test: **No issues found**. Including
  the existing real/stub player files produced only pre-existing upstream
  informational lints (doc comments and print calls), no errors or warnings.
- The JPEG/PNG/raw result-conversion body was compared with the installed
  upstream source and is byte-for-byte unchanged.
- All copied upstream files match their installed SHA-256 hashes except the
  intended real/stub player patches. The original global-cache source hash
  still matches the provenance hash above.

These focused tests do not execute libmpv or prove the reported physical
Android crash was caused by this defect. Subsequent application-level Android
API35 x86_64 Profile validation (null VO, locally generated raw AVI) passed
12 opens, 60 repeated bool probes, 12 JPEG screenshots and probe/stop/dispose
races; see `docs/android-stability-20261106.md` in the application. This checks
real libmpv ownership but not physical ARM GPU output. Further physical-device
validation remains required. API35 direct-surface behavior is not evidence that the physical
ARM screenshot path is safe. The separate native buffer length patch below
addresses the ABI of the screenshot byte array.

## Byte array length on 32-bit devices

The generated libmpv bindings use ffi.Size for the C size_t field of
mpv_byte_array. Retain this local correction when regenerating the bindings.
The Android NDK Clang layout check for ARMv7 puts the length at byte 4 in an
8-byte structure. The previous fixed unsigned 64-bit field started at byte 8
in a 16-byte structure. The length remains at byte 8 in a 16-byte structure
on Android ARM64, Android x86-64 and Windows x64. The native bridge test
checks the actual host Dart layout. ARM device playback is a separate check.

## Native event lifetime during player teardown

The wakeup handler can suspend while it owns an `mpv_event`. Removing its
registration did not cancel the current drain loop or another wakeup already
waiting on its lock. `test/media_kit_event_lifetime_test.dart` reproduced two
extra `mpv_wait_event` calls after deregistration using a recording backend.
This demonstrates late access, not a crash on any specific phone.

- `core/initializer_native_callable.dart` binds each callback to its original
  lock, checks registration before each poll, and exposes a drain future.
- `core/initializer_isolate.dart` drops unregistered messages and tracks the
  running host handler until its borrowed event is no longer in use.
- `core/initializer.dart` forwards retirement. `player/real.dart` waits for it
  before native destruction, outside the player command lock and in addition
  to the existing grace period. A handler that never returns can delay native
  destruction; freeing its borrowed memory on a timer is not a safe fallback.

Run the lifetime test above, `integration_test/native_player_retirement_test.dart`
(repeated page replacement, including opens interrupted before first frame),
and `integration_test/native_frame_probe_stability_test.dart` on supported
native QA targets. The Android rendered-output fixture uses the same generated
H.264 setup as `native_playback_validation_test.dart`. An x86 emulator does
not establish stability of ARM hardware decoding or a particular phone GPU.

## Property reads during online playback

`player/real.dart` releases the temporary property name on a missing value
and frees the returned mpv string even when UTF-8 decoding fails. The load
hook tolerates a missing path while a file is being replaced. Property reads
and writes recheck disposal after awaiting initialization. Exercise these
paths with the Windows live switching and continuity tests, including a
backward change while an episode is still opening.

## Native command and frame lifetime

The local bridge writes and reads MPV_FORMAT_FLAG as a C int. Borrowed node
decoders in utils/native_nodes.dart check format tags, collection bounds and
nullable buffers before accessing the matching union member.

core/native_requests.dart tracks work per handle, with up to 128 in-flight
requests and workers. Synchronous results and immediate submission failures
never wait for replies. An accepted command retains its terminated argument
array until the matching reply. Property setters copy their input on entry.
After 15 seconds without a result, the caller receives a timeout and further
work on that handle is rejected. Aborting an asynchronous command is best
effort. A timeout or abort does not authorize freeing the handle.

The first timeout on an initialized player also submits a best-effort
asynchronous `playlist-pos = -1`. This stops playback even when a frame
worker still holds the handle, provided that libmpv accepts and processes
the request. A raw load can play while the public playlist is empty, so
the request does not depend on the public state. The reserved reply ID
zero has no waiting caller. Its result
cannot retire any command or worker. A failed submission or a blocked
libmpv event loop can still prevent the stop from taking effect.

Raw property, observation and command calls that skip initialization fail
before entering libmpv if the handle is null. A negative seek submission
or reply fails the seek and preserves the previous completion state.
Replay from the end waits for a successful rewind and explicitly resumes
playback. Toggling pause after the rewind could leave the first frame paused.
For a bounded clip, the rewind targets the clip's start. Zeluna uses an
open-ended start offset for episode resume, so replaying that episode still
starts at zero. If the first entry is a different file it loads its own range.

Disposal blocks new commands under the command lock. Once replies have arrived
and workers have finished, video output callbacks can read the existing
handle during disposal. The lock stays available for other players while
outputs are released. External owners that could not detach may register
afterNativeDestroy to release a platform resource once native destruction
has returned. A permanently lost reply, worker or output acknowledgment
can keep its own resources alive. An optional isolate-wide allocation limit
covers these resources as well as active and starting players.

Zeluna enables PlayerConfiguration.nativeHandleLimit with a value of 16.
Use the same limit for all participating players. The default is unrestricted.
Before queuing for native startup each participant reserves a slot with an
opaque identity. A full pool fails that attempt through the existing error
stream and isCapacityExceeded, without allocating or holding the command lock.
A null allocation or confirmed mpv_destroy returns its slot. All other allocated
players retain their slots until mpv_terminate_destroy returns successfully.
A delayed success allows new players again. Failing to acknowledge all 16
releases can require a restart. The pool covers one UI isolate, excludes
nonparticipants and bounds handle count only, not the bytes used per handle.

On Windows with an attached video controller, a failed release callback
quarantines the player. Its output might still reference the render context.
Each overdue callback permits the next one to run after 15 seconds. Native
destruction still requires all callbacks to succeed, the event loop to drain
and the grace period to elapse. A late success can satisfy this requirement.
Failure clears callback registrations and detaches the event pump while
leaving the unconfirmed native handle intact. The callbacks are untyped, so
a failure in unrelated cleanup for the same video player can also retain it.
Only the active release callback may look up its handle during teardown.

The host-side test/media_kit_native_bridge_test.dart uses a recording mpv
backend and controlled time. Pair it with the existing lifetime and screenshot
tests and with device-level playback and retirement checks before release.

## Startup failure handling

Both native backends use core/native_handle.dart. A null handle cannot reach
an option setter. A failed initialization releases the handle before callback
registration. Failure to observe idle-active fails startup immediately. If
registration succeeded but no event arrives, the 15-second readiness deadline
starts once creation has finished, so another player's queue time does not
count. Attachment of the video controller uses the same ownership rules as
frame workers.

The tests in test/media_kit_native_startup_test.dart exercise the production
startup path through a fake C backend. They cover these four failure cases
and a delayed but valid initialization after waiting for the command lock.

## Media addresses

Native and web media finalizers drop the reference-count key together with
the metadata when the last reference is released. The cache shares only
`extras`. Each `Media` snapshots its own HTTP headers. Creating a new
`Media(uri)` does not inherit headers from another instance. Use
`copyWith` to retain existing headers when adjusting a playback range.
Platform-specific descriptor and file cleanup remain unchanged.

On native platforms the load hook matches the current player's playlist
position and path, then checks the same entry after any asynchronous load
callbacks. During shuffle, libmpv playlist entry IDs preserve the original
media objects even for identical paths. HTTP headers, start and end are
file-local options and expire on unload. This prevents one play request
from supplying options to another request for the same address. A successful
stop clears the matching list so a later raw load cannot reuse old headers.

The native bitrate history remembers the first sample per normalized URI
for up to 128 distinct addresses in insertion order. An evicted URI can
receive a fresh sample on its next event. The limit does not apply to
live playback metadata.

### Local HLS on Windows

For drive-letter paths ending in .m3u8, NativePlayer passes a forward-slash
path to libmpv. The extended Windows path prefix caused the bundled demuxer
to lose the drive when resolving a relative video or audio playlist. The
change applies at the native open boundary, including the load hook path
comparison. Other files, network shares and HTTP URLs keep their previous
handling. No protocol or extension permissions change.

# T30 live transcript layout

Scope: the user's 2026-12-02 report of disappearing/reappearing long live text
and vertical movement when STT interruption notices appear. Baseline dev is
`2cf7b3adfbdc8b8d6da11cc4ae0a76433dc35bb7`; branch
`task/t30-live-transcript-layout-stability`. The user authorized dev integration
after independent review on 2026-12-05; see the integration record below.
G1/T27 long physical checks remain unverified, and main stays unchanged.

## Reproduction and changes

- A native 480 × 350 NSHostingView fixture reproduced the status-layout defect
  against the baseline: its transcript viewport fell from 318 pt to 269.5 pt
  during recovery and 93 pt with combined STT/storage/delay warnings.
- With the initial native-anchor repair but lazy page layout retained, all 16
  long/short partial and final viewport captures were blank despite correct
  bottom coordinates. A pixel-content assertion now catches this counterexample.
  Measured VStack page layout renders the transcript; page observation/IDs remain
  stable. Eager view materialization trades additional resources for reliable
  heights; long-duration performance remains part of the deferred T27 matrix.
- The status area now reserves 48 pt. A compact summary remains visible, with
  full cause/action notices and recovery ranges in **상태 자세히**. No automatic
  popover opens, and status updates do not resize the transcript viewport.
- macOS 15 size-change anchors keep the measured latest content visible.
  Frequent partial/final updates no longer enqueue scrollTo after Task.yield,
  which was not a guarantee of completed lazy-page layout. The explicit Latest
  button remains, without changing header height when following changes.
- Existing page identities, bounded page updates, text, timestamps, STT
  processing, recording and persistence are unchanged. The user's running app
  is not replaced or automatically closed.

## Automated evidence

`ActiveRecordingUITests` includes the existing 10 tests and these five regressions:

| Requirement | Test |
| --- | --- |
| Healthy/recovering/failed notices, including storage and recovery ranges, preserve native viewport frame | `testT30NoticesDoNotResizeOrHideTranscriptViewport` |
| 180 variable-height final rows and repeated long/short partial-to-final transitions keep the measured bottom visible | `testT30LongTranscriptKeepsLatestVisibleAcrossPartialGrowthAndCommit` |
| Real mouse-wheel scrolling away from the bottom preserves reading position while new finals/partials arrive | `testT30MouseWheelReadingPositionSurvivesNewTranscription` |
| 10,047 initial rows, appends across a 64-row page boundary and a window resize keep actual content visible | `testT30LargeHistoryRemainsVisibleAcrossPageBoundaryAndResize` |
| Compact status retains priority warnings and pending/unresolved recovery counts | `testT30StatusSummaryRetainsFailureAndRecoveryInformation` |

The tests host actual SwiftUI/NSScrollView instances; they do not infer layout
from presentation state alone. The long transcript tests check both bottom
coordinates and rendered non-background pixels inside the viewport, excluding
status/header/scrollbars. Synthetic attachments cover a long transcript and
combined warnings. These do not establish every physical
trackpad/OS rendering behavior; verify the original report in the candidate app.

Validation commands (logs/results remain outside the repository):

```bash
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t27-review-8b3a1d8/DerivedData \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t30-final-full.xcresult \
  CODE_SIGNING_ALLOWED=NO build test
```

The focused run uses `-only-testing:LocalLectureSTTTests/ActiveRecordingUITests`.
Local arm64 Debug build and the full 719 app tests passed (697 unit + 22
integration; no failures or skips) on 2026-12-02. The 10,000-row native test
passed in 16.5 seconds in its focused run; this is a synthetic regression, not
a lecture-duration performance benchmark. The final delivery records the
Release/product check and exact-source CI outcomes; future success is not assumed.

## Manual check

1. Finish any current recording and quit the old app normally before opening
   the separately built candidate; use the same model/session root.
2. Record long enough for the transcript to exceed the viewport. Check long
   partial text, partial-to-final changes and appended rows without blank flashes.
3. Scroll upward while recognition continues. The reading position should stay;
   **최신 내용으로** should resume following. Repeat at the minimum window size
   and after resizing, with the trackpad as well as a mouse when available.
4. If STT pauses/recovers naturally, the status summary should change without
   moving the transcript. Open **상태 자세히** to inspect all warnings/ranges.
   Do not introduce a real model/storage failure merely for this visual check.
5. Confirm Stop, required save and session playback/text remain available.


## Independent review against latest dev — 2026-12-05

The coordinator independently reviewed `4c23ec0f2e33165c7b7897491da446199b8f2968` against dev `4223a61eea00e42dc28a426b33088bc0e017356b`. The reviewed three Swift files do not overlap later T31/T32 edits. A temporary combined tree passed unsigned arm64 Debug build and **780 app tests (758 unit + 22 integration)**, including all five native T30 regressions. Result: `/private/tmp/stt-t30-review-tzoyblid/combined-full.xcresult`. The source's [exact-commit CI](https://github.com/tjdals-dbs/local-lecture-stt/actions/runs/46815784539) also passed; that historical CI is distinct from current synchronization/integration CI.

A review-only parent-screen fixture passed at 460 × 440 and 740 × 680 with both inputs, actual bookmark controls, draft/save failure, long/short partials and healthy/failed/recovering STT notices. It checked viewport frame, bottom position, rendered content and model Stop dispatch; exported images confirmed the Stop button remained visible. Result: `/private/tmp/stt-t30-review-tzoyblid/parent-layout-2.xcresult`. The first harness could not discover SwiftUI's native Stop accessibility proxy; the final fixture used rendered images and dispatch verification instead, and does not claim an automated native button click. This extra fixture is review evidence outside the repository, not an added production regression.

An independent native scroll probe using the exact candidate presentation/view with DTO stubs preserved manual reading offsets across appends and resize, and resumed following after wheel scrolling back to the bottom. No blocking defect remained in the requested scope. Actual trackpad/click behavior and long-duration resource use remain manual; the fixed STT status bar does not imply every unrelated capture/storage warning in the parent has fixed height.

## Latest-dev synchronization

The user authorized integration on 2026-12-05. First synchronize latest dev `4223a61` into the existing T30 branch and validate its resulting commit/CI. Resolve the two append conflicts by preserving T30, T31 and T32 task/architecture sections, without changing product code from the reviewed combined tree. Completion/checklist updates and dev squash integration follow successful task validation; G1/T27 physical status and main remain unchanged.

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t32-rereview-788636d/DerivedData \
  -clonedSourcePackagesDirPath /Users/andyoon/stt/.build \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t30-sync-20261205.xcresult CODE_SIGNING_ALLOWED=NO build test
```

The final handoff reports actual synchronized-task and integration SHAs, tests and CI outcomes. No hardware recording, model installation or session-data migration is included. Only the T30 task branch may be removed after committed-dev verification; retain the incomplete T27 branch and unrelated user files.


## Authorized dev integration

On 2026-12-05 the user explicitly authorized integration of reviewed `4c23ec0`, the two documentation conflict resolutions, status/checklist updates, committed-dev build/tests/CI and cleanup of only the T30 task branch. This replaces the earlier candidate-only restriction for T30.

The synchronized source is `51fbb1dafdab6a2b2e1a73e57ae0b11fb6e78e88`, merging dev `4223a61eea00e42dc28a426b33088bc0e017356b` without changing the reviewed three Swift files. Independent staged-tree audit confirmed preservation of all later T31/T32 code, tests and specification/architecture sections. The synchronized tree passed **780 tests (758 unit + 22 integration)** locally at `/private/tmp/stt-t30-sync-20261205.xcresult` and [exact-task CI](https://github.com/tjdals-dbs/local-lecture-stt/actions/runs/47518788562). Candidate, synchronization and committed-dev results are separate evidence.

The dev squash commit adds only integration-status documentation to that synchronized tree. Its actual SHA, build/test result and exact-commit CI are reported in the final integration handoff. The committed-dev command is:

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t32-rereview-788636d/DerivedData \
  -clonedSourcePackagesDirPath /Users/andyoon/stt/.build \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t30-dev-20261205.xcresult CODE_SIGNING_ALLOWED=NO build test
```

The exact pushed dev SHA runs the complete macOS CI workflow, including package/vendor/helper/Sandbox/process-recovery checks, CLI and Release/product-engine verification. Branch cleanup waits for that success. No original recordings, transcripts, model stores or other session data are changed by this integration. G1 and T27 long physical checks remain unverified, T27 remains incomplete with its branch retained, and main/G4 stay unchanged. The manual UI/resource limits above remain in effect; no next feature is authorized.

# T31 bookmarks and notes — acceptance and integration

Scope authorized on 2026-12-03: recording/paused and completed-session bookmarks, important/question/replay categories, optional notes, confirmed deletion and playback from five seconds before the bookmark. [Specification](../MVP_SPEC.md#109-북마크와-메모-2026-12-03-추가-승인). Base: dev `2cf7b3adfbdc8b8d6da11cc4ae0a76433dc35bb7`; candidate branch `task/t31-bookmarks-and-notes`. T30 `4c23ec0` remains a separate candidate; its UI changes are not part of T31. G1 and T27 physical/long-duration tests remain unverified. The original candidate-only restrictions were superseded for T31 by the post-review [integration authorization](#authorized-dev-integration) below; main promotion remains excluded.

## Automated evidence map

| Requirement | Test / assertion |
| --- | --- |
| Value-only versioned contract, order, validation, 5-second pre-roll | `BookmarkTests.testValueContractValidationOrderingAndPreroll`: JSON round trip, negative/malformed values, duplicate IDs, future schema, sorted positions and clamped pre-roll |
| File-authoritative CRUD and retry | `testRealStoreCRUDReopenIdempotentRetryAndCoreBytesPreserved`: actual sidecar create/reopen/edit/delete, stale-delete rejection, duplicate-free retry, core file bytes unchanged |
| Read-only, corrupt and future files | `testInvalidRangeReadOnlyAndCorruptFutureSidecarsPreserved`: no initialization/overwrite of damaged data; reads succeed on read-only root; mutation failure preserves original bytes |
| Safe paths and resource release | `testSymlinkAndDirectoryReplacementNeverRedirectWrite`, `testExternalEditAndCancellationBeforePublishKeepAllDataAndReleaseOwnership`: pinned paths, external edits, cancellation, matching scope acquisition/release and released ownership |
| Live recording/playback coexistence and mutation exclusion | `testAnnotationOwnershipAllowsLiveAndPlaybackButExcludesTrashRecoveryAndConcurrentWrites`: pre-folder reservation rejection, promoted live owner, playback coexistence and Trash/recovery exclusion |
| Transcript independence | `testTranscriptManualEditAndCanonicalReplacementPreserveBookmarks`; `TranscriptionQualityTests.testRangeUIApplyAndFullAutoApplyUseRealStoreAndRemainEditable`: actual partial application, manual edit, full automatic application and backup handling leave bookmark bytes unchanged |
| Retry and explicit draft resolution | `BookmarkInteractionTests.testFailedSaveRetainsExactPointAndRetryDoesNotDuplicateOrClearAttentionEarly`, `testDurabilityFailureAfterPublicationCanRetryOrReadBackWithoutDuplicateOrUndo`: same accepted UUID/time, post-publication failure, retry/discard rereads durable bytes |
| Lifetime and cleanup | `testConcurrentQuiesceWaitsForAcceptedWriteAndCallerCancellationCannotAbandonIt`, `testNoteDraftQuiescenceSavesAndFailureRetainsDraftForExplicitResolution`: app-owned writes, joined quiescence, draft saving and retained failure attention |
| Real UI/store/player wiring | `testRealRepositoryDetailPlayerWiringAndBookmarkDraftBlocksNavigationOnly`: current playback position, real repository/player, seek+play, note draft navigation and auxiliary-group cleanup |
| Stable toolbar | `testToolbarHeightDoesNotChangeForCountsDraftsOrFailureMessages`: native SwiftUI fitting height remains 32 points at a 460-point width across saved counts, long draft and error |
| Shortened recovery audio | `BookmarkInteractionTests.testRecoveryShortenedAudioRetainsOutOfRangeNoteButDoesNotPlayIt`: range-exceeded note stays editable and persisted, playback is refused |
| Failed session selection | `testFailedSelectionCannotLeavePreviousSessionBookmarksEditable`: unavailable new root clears the old session annotation context; old bytes are preserved |
| Wrong-session target | `testTargetMismatchCannotSaveIntoAnotherSession`: delayed point for another session creates no sidecar |
| Actual active media position | `RecordingSessionCoordinatorTests.testT31BookmarksUseWrittenMediaClockExcludePauseAndRejectStaleSession`: accepted PCM duration, 900-second pause excluded, resume continuity, retained terminal target and rejected stale target |
| Recording remains independent | `testT31BookmarkPointDoesNotWaitForBlockedAudioAppend`, `testT31BookmarkWriteFailureDoesNotBlockStopAndRetainsSessionTarget`: no wait on blocked writer to read the point; bookmark I/O blocked/failing while Stop still finishes; pending mutation prevents reset until resolved |
| Idle cleanup preserves quit/sleep admission | `RecordingSessionCoordinatorTests.testReviewT31IdleQuiesceMustNotCreateNewAdmission`, `testReviewT31ProductionEssentialQuitWithIdleBookmarkOwners`, `testReviewT31ProductionSleepInterruptWithIdleBookmarkOwners`: two production bookmark owners, actual recording coordinator, essential-save quit and recording/paused sleep interruption; no-owner controls |
| Failed bookmark cleanup does not skip audio save | `testT31SleepSecuresAudioWhenPendingBookmarkRetryFails`: recording/paused variants, unchanged admission, durable interrupted audio state before test cleanup, exact pending mutation retained, explicit and automatic quit blocked until resolution |
| Cleanup does not weaken new-work guards | `BookmarkInteractionTests.testEssentialQuitSavesDraftButStillRejectsNewUserWorkDuringCleanup`: real sidecar persistence and core-file byte preservation; draft-only quit succeeds, but a separate owner's newly admitted and already-settled work still rejects the older quit |
| Failure before this owner's cleanup starts | `RecordingSessionCoordinatorTests.testReviewT31BookmarkFailureBeforeItsTurnInSleepCleanupStillSecuresAudio`: a preceding auxiliary await holds the sleep cleanup while an accepted bookmark write fails; recording/paused both secure interrupted audio, preserve admission/pending data and keep explicit/automatic quit blocked |
| In-flight write joined by cleanup | `testT31InFlightBookmarkFailureAfterOwnQuiesceStartsStillSecuresAudio`: snapshot acknowledgements place the first write failure after bookmark quiescence starts, in recording/paused variants; interrupted state, essential-save evidence, pending identity and lease release are asserted |
| Failure attention without a pending draft | `BookmarkInteractionTests.testReadFailureRejectsStaleAutomaticQuitWithoutCreatingAnotherAdmission`: a real corrupt sidecar load settles while an earlier automatic-exit gateway is delayed; one new-operation admission rejects the stale reply, attention blocks another automatic exit, explicit safe quit remains allowed and core/corrupt bytes are preserved |

## First lifecycle repair — 28721bd (2026-12-03)

Independent review of `849d3fe` found that idle bookmark quiescence admitted new work, invalidating the lifecycle generation captured for quit/sleep. The first repair made idle quiescence a no-op and suppressed failure invalidation only after bookmark quiescence began. That timing-limited fix was insufficient: re-review found the earlier-owner ordering described below. No lifecycle coordinator/recording generation guard was removed, and no data persistence format changed.

Before the production fix, the four new `RecordingSessionCoordinatorTests` above ran and failed with 12 assertions (`/private/tmp/stt-t31-repair-red.xcresult`). After the fix, the focused bookmark/storage/recording/lifecycle selection passed **118 tests**, zero failures (`/private/tmp/stt-t31-repair-focused.xcresult`). Existing concurrent-quiescence and draft-success/failure tests also assert admission stability. This evidence does not replace physical sleep/power-loss verification or independent re-review of the repaired commit.

That candidate passed the full Debug build and **738 app tests (716 unit + 22 integration), zero failures/skips**, with `/private/tmp/stt-t31-repair-full.xcresult`, and [exact-SHA CI](https://github.com/tjdals-dbs/local-lecture-stt/actions/runs/47064302347). Independent re-review repeated all 738 tests successfully, but the new ordering probe failed six assertions across recording/paused variants. Green existing tests/CI did not cover that ordering and did not approve integration.

## Accepted-work failure ordering repair (2026-12-03)

The re-review probe is now a permanent regression. Before the production change it failed six assertions in `/private/tmp/stt-t31-admission-repair-red.xcresult`: the shared generation advanced 3 to 4, capture stayed recording/paused, and essential-save evidence was nil. The probe uses the production lifecycle group/recording coordinator with controlled synthetic boundaries, not physical sleep.

`BookmarkViewModel.perform` now treats every failure as an outcome of already-admitted work. It sets failure/pending state before releasing an operation lease and does not obtain another admission in the catch path. This covers failures before sleep, during an earlier auxiliary owner's await, and after bookmark quiescence starts. Pending data retains its lease; attention still prevents automatic quit even when a failed read leaves no pending data. New user work still advances the admission at entry and invalidates old quit replies. Existing explicit-quit protection for unsaved mutations, caller-cancellation ownership, retry identities and all file formats are unchanged. The lifecycle/recording generation guards remain intact.

Focused validation passed **121 tests**, zero failures, in `/private/tmp/stt-t31-admission-repair-focused.xcresult`. This includes the new ordering and stale automatic-exit probes, normal quit, actual new work, draft retention, caller cancellation and real-file/core-byte preservation. The earlier failure-before-sleep/pending-retry test and the new in-flight test cover both sides of the discovered boundary. Full-test and final-SHA CI evidence are separate; no independent-review approval or physical G1/T27 result is inferred from these tests.

The final repaired source passed the full Debug build and **741 tests (719 unit + 22 integration), zero failures/skips**, in `/private/tmp/stt-t31-admission-repair-full.xcresult`. `xcrun xcresulttool get test-results summary --path /private/tmp/stt-t31-admission-repair-full.xcresult` confirmed those totals. The unchanged diagnostic/file-integration QoS warnings remain. The final delivery reports this repair commit's exact-SHA CI separately, including its CLI/vendor/package/process/Release checks; historical local tool runs below are not claimed as new runs.

## Earlier candidate commands and results

The final report identifies the tested candidate SHA and its exact-head CI. Runtime artifacts/logs remain outside Git.

- Focused development pass: 70 tests passed (`/private/tmp/stt-t31-focused-3.xcresult`), including existing recording regressions and the actual partial/full re-transcription preservation path. This preceded two additional bookmark interaction tests and final UI guard changes; it is not the final whole-tree evidence.
- Initial full app validation: 731 passed (709 unit + 22 integration), zero failures/skips, `/private/tmp/stt-t31-full-1.xcresult`.
- Pre-review candidate `849d3fe` whole-tree validation: **733 passed (711 unit + 22 integration), zero failures/skips**, `/private/tmp/stt-t31-full-final.xcresult`. Debug build passed; this run predates the lifecycle repair above.
- CLI `swift build --disable-automatic-resolution`: passed.
- `python3 -B tools/t29/verify_vendor.py`: 36 pinned files and four documented adaptations verified. `swift test --package-path Packages/FluidDiarization --scratch-path /private/tmp/stt-t31-speaker-tests`: three passed.
- `python3 -B -m unittest discover -s tools/t16`: four passed. `swiftc -O tools/t27/ProcessMonitor.swift -o /private/tmp/stt-t31-process-monitor` and `python3 -B tools/t27/test_validation_tools.py --monitor /private/tmp/stt-t31-process-monitor`: three passed. `python3 -B tools/t27/test_model_sandbox.py --probe .build/debug/stt-benchmark`: three passed. `python3 -B tools/t26/test_recovery_process.py --probe .build/debug/stt-benchmark --results /private/tmp/stt-t31-process-results.json`: eight cases passed. These are short automated tests, not the deferred long-duration G1/T27 evidence.
- Release: the same Xcode project/scheme/destination/derived-data command with `-configuration Release` and `build` passed. `python3 -B tools/verify_product_engine.py /private/tmp/stt-t27-review-8b3a1d8/DerivedData/Build/Products/Release/LocalLectureSTT.app` verified native linkage, bundle contents and pinned product catalog.
- No new T31 compiler warnings observed. Existing unrelated weak-capture/Swift diagnostics and AppIntents metadata notices remain outside this Task.

Full app command (latest repair):

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t27-review-8b3a1d8/DerivedData \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t31-admission-repair-full.xcresult \
  CODE_SIGNING_ALLOWED=NO build test
```

The recorded result bundle path is single use. Choose a fresh path to repeat. Relevant selectors are `LocalLectureSTTTests/BookmarkTests`, `LocalLectureSTTTests/BookmarkInteractionTests`, `LocalLectureSTTTests/RecordingSessionCoordinatorTests` and `LocalLectureSTTTests/TranscriptionQualityTests/testRangeUIApplyAndFullAutoApplyUseRealStoreAndRemainEditable`.

## Manual checks remaining

Use a disposable synthetic/test recording, leaving the user's lecture sessions and models untouched.

1. Start recording. Click **북마크 추가** and use **⇧⌘B** in the active app window. Each accepted action adds an important marker without opening a dialog. The count changes only after persistence; Stop remains available while saving or showing an error.
2. Pause for 20 seconds, add two bookmarks, resume and add another. Paused bookmarks share the frozen audio position; the resumed marker does not include the pause. Pause/resume transition disables Add until the position is stable.
3. Open the bookmark popover. Change category and add a multi-line note; save, cancel a later draft and confirm deletion of a disposable marker. Closing the popover does not discard a draft. A draft or failed accepted save keeps navigation/new recording blocked until save or explicit discard. **녹음 종료** still works.
4. Stop and wait for file finalization. Open session detail, add a bookmark while playing, select an existing marker and hear playback begin five seconds before it (or zero). Reopen the app and confirm persisted markers/notes. If recovered audio is shorter, retain out-of-range entries and disable their playback.
5. With a disposable completed session, run partial re-transcription/apply, edit transcript text, run full re-transcription and speaker analysis. Markers remain on their original audio positions with unchanged notes. An STT failure must not remove markers or prevent new live markers while recording continues.
6. In a disposable writable root, simulate a denied bookmark write and restore access. Confirm pending data stays visible and retry does not duplicate it; explicit discard reads the durable file, because a write may already have committed. Never corrupt a real lecture's data for this check.
7. Exercise window close/reopen, explicit quit with a note draft and sleep/wake. Confirm accepted saves are joined, unresolved failures prevent unattended exit, and no source audio/transcript is changed. Hardware/forced-process/power-loss checks remain manual; no new G1/T27 claim is made.

`bookmarks.json` is independent of canonical transcripts and is not currently included in TXT/Markdown exports. Search and Obsidian export remain later work. Full physical shortcut/popover/trackpad behavior has not been claimed from automated layout tests.

## Authorized dev integration

On 2026-12-03 the user requested integration after the independent re-review of `4da4e05521fb1a214a7c9c6b7dcd5e87991e9f5b`, plus preparation/listing of remaining work. The latest dev was still `2cf7b3adfbdc8b8d6da11cc4ae0a76433dc35bb7`, matching the reviewed base. [Exact-source CI](https://github.com/tjdals-dbs/local-lecture-stt/actions/runs/47070879157) passed every step. The separate re-review ran Debug build and 741 tests again (719 unit + 22 integration, no failures/skips), inspected production admission/gateway wiring and found no remaining blocker in T31.

An additional test in an archived, unchanged production tree exercised six deterministic variants: recording/paused crossed with explicit quit, sleep and power-off. Its first bookmark write failed while an earlier auxiliary owner was settling; the retry succeeded. Unchanged admission, interrupted capture, essential-save evidence, one accepted bookmark, exactly two write attempts, cleared attention/pending data, released leases and successful quit all passed. This probe did not alter the repository and does not establish physical lid/power behavior. Review artifacts: `/private/tmp/stt-t31-final-review-4da4e05-probe/T31_REVIEW.md`; full result: `/private/tmp/stt-t31-final-review-4da4e05.xcresult`.

The squash integration preserves the reviewed production/test/project tree. Only status/checklist/integration evidence and the requested remaining-work plan differ from the reviewed source. The committed dev must pass its own build/full tests, push and exact-SHA CI before T31 local/remote branch cleanup; the final delivery records these actual outcomes without a self-referential integration SHA or a claim of future CI success. T27 and T30 branches remain; G1/T27 physical checks, G4 and main remain unchanged. [Remaining work](REMAINING_WORK.md)

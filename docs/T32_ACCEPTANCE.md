# T32 system audio and separate tracks

Phase: authorized dev integration after independent re-review on 2026-12-05; committed-dev validation is distinct from candidate evidence (see below). Base dev: `65594507992f3f981e0938488cc1b7b1c95496f0`. Branch: `task/t32-system-audio-separated-tracks`. User accepted both recommendations on 2026-12-03. G1 and T27 long hardware trials remain **unverified**. T30 is a separate branch and main is unchanged.

## Acceptance traceability

| Requirement | Evidence |
| --- | --- |
| Mic/system/both; app/whole system; one STT source pinned | `RecordingInputConfiguration`, `SelectableAudioCapture`, `RecordingSessionViewModel`; `testConfigurationRoundTripAndWrongSourceRejected`, `testT32SystemOnlyDoesNotRequireMicrophoneButBothStillDoes`, existing view-model test extended with default source, selected source forwarding and stale-app refusal |
| Permission descriptions in actual build products | `testCapturePermissionDescriptionsAreInTheBuiltHostBundle`; `tools/verify_product_engine.py` checks both descriptions in the Release Info.plist, alongside engine/catalog checks |
| Shared time, offsets, silence, independent samples, bounded lag | `testCommonClockPreservesOffsetsMissingInputAndNeverMixesTracks`, `testMicrophoneSelectedStillKeepsSystemAsIndependentCompanionAndTailFlush` |
| Native 44.1/48 kHz stereo conversion | `testNativePCMConverterResamplesStereoAndKeepsContinuousPacketTime`: real CMSampleBuffer and AVAudioConverter; unequal same-phase channels, continuous packets and a real gap |
| Common pause/stop tail and old callback ownership | `testPauseAndStopDrainPendingFramesAndPreserveCompanionClock`, `testOldPauseFlushCannotPauseAReplacementCapture`; existing T24 regression suite |
| Two real AAC files, readable active MOVs, no mixing | `testRealSeparatedWritersDecodeDifferentSignalsAndRecoverIdempotently`: 22 seconds at 440/1320 Hz; both active snapshots contain multiple moof boxes and decode before stop; endpoint decode, duration, format and preserved bytes |
| Either writer failure; exact-once terminal/cleanup | `testEitherWriterFaultClosesBothOnceAndRetainsOneLateTerminalEvent`: both writers × start/append/flush/stop faults; late terminal subscription and balanced leases; `testConcurrentStartCannotCloseAcceptedRecordingAndStopIsIdempotent`; existing T06 backend fault suite |
| Original/future/collision/partial preservation | `testFutureManifestCollisionAndStartFailurePreserveExistingFiles`, `testFinalizationFailurePreservesPartialOutputAndRetriesWithoutClobber`, `testChangedManifestDuringExportAndUnequalTrackTailsPreserveAllSources` |
| Startup actually discovers and finalizes both | `testStartupScannerFinalizesBothAndCorruptSecondaryBlocksWholeSession`: actual scanner, root manager, SQLite reconciliation, shared queue and file transcript finalizer; corrupt secondary prevents false whole-session success |
| Cancelled finalization and read-only completed validation | `testCancelledFinalizationAndReadOnlyRevalidationDoNotMutateFiles` |
| Source-specific playback | `testT32PlaybackSelectionUsesSeparateFileAndRejectsChangedManifest`: actual file route, old player stopped once, changed manifest refusal, balanced scopes |
| Full/partial source-specific retranscription and history | `testT32SecondaryAudioFullAndPartialRetranscriptionKeepSourcesAndBackups`: decode actual secondary file through service, full auto-apply/partial explicit apply, source hash/provenance, original audio and canonical backups preserved |

## Validation record

Local final-source validation on 2026-12-03: **759 XCTest passed (737 unit + 22 integration), zero failures/skips**. Result: `/private/tmp/stt-t32-full-9.xcresult`; log: `/private/tmp/stt-t32-full-9.log`.

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t27-review-8b3a1d8/DerivedData \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t32-full-9.xcresult CODE_SIGNING_ALLOWED=NO build test
swift build --disable-automatic-resolution
python3 -B tools/t29/verify_vendor.py
swift test --package-path Packages/FluidDiarization --scratch-path /private/tmp/stt-t32-speaker-tests
python3 -B -m unittest discover -s tools/t16
swiftc -O tools/t27/ProcessMonitor.swift -o /private/tmp/stt-t32-process-monitor
python3 -B tools/t27/test_validation_tools.py --monitor /private/tmp/stt-t32-process-monitor
python3 -B tools/t27/test_model_sandbox.py --probe .build/debug/stt-benchmark
python3 -B tools/t26/test_recovery_process.py --probe .build/debug/stt-benchmark \
  --results /private/tmp/stt-t32-process-results.json
```

SwiftPM build passed; 36 pinned vendor files verified; FluidDiarization **3** tests, T16 **4**, T27 helpers **3**, Sandbox **3**, process recovery **8** passed. Existing macOS AppIntents/AudioQueue/Swift diagnostic output did not fail tests. Exact-commit CI and the signed Release candidate are reported separately after commit, not inferred from these local results.

The full-diff self-review checked input ownership, selected-source propagation, native-type boundaries, persisted source provenance, file collisions and async revalidation. It led to explicit native stereo downmix, delayed-start clock origin, final-packet arrival allowance, old-pause generation checks and serialized playback-source changes. Regressions now cover these deterministic boundaries. This is implementation self-review, **not the coordinator's independent approval**. Early focused failures from downmix and an empty fixture catalog were corrected; failed attempts are not counted as passing evidence.

One intermediate full run (`full-4`) hit the existing `ModelDownloadTests.testActualDelegateReceiptLifetimeDuplicateOutOfOrderAndErrorSettlement` race: the fixture's server-send barrier did not guarantee `URLSessionTask.response` was published before a manually injected receipt callback. The test now explicitly waits for its HTTP response precondition, with bounded failure cleanup. Production download behavior is unchanged. The final full run includes this test-only synchronization repair; the intermediate failure is not omitted from this record.

The repaired download delegate test additionally passed **10/10 iterations** using `xcodebuild test-without-building` with the same project/scheme/Debug destination/DerivedData, `-only-testing:LocalLectureSTTTests/ModelDownloadTests/testActualDelegateReceiptLifetimeDuplicateOutOfOrderAndErrorSettlement -test-iterations 10 -resultBundlePath /private/tmp/stt-t32-download-repeat.xcresult`.

The initial Release bundle audit found that Xcode omitted the screen permission description set solely via a build setting. `App/CaptureInfo.plist` now supplies it explicitly; host-bundle and Release-verifier assertions prevent a green source build from hiding a missing packaged value. The earlier CI run for `ce43472` was cancelled and must not be used as final-head evidence.

CI for `28d0eee` found a test comparison error: the separate-track test compared a MOV container duration with an M4A duration at one-sample tolerance; the macOS runner reported 22.000 versus 21.956 seconds. It now finalizes both outputs, compares like containers using the existing 150 ms AAC policy, and separately asserts each original/final encoded payload hash and packet count. The exact shared PCM frame-count checks remain unchanged; no production tolerance was relaxed. A subsequent local run (`full-8`) had 758/759 passes with the test host exiting with code 0 during the existing two-hour synthetic test; it is not counted as a successful full run and its cause was not established.

## Manual procedure — pending, not performed by automated tests

Use an isolated test session root and short self-created or authorized audio. Keep the existing running app/recording unchanged while building the candidate. Quit that app normally before launching the candidate; do not run two app copies against the same model/session store.

1. In the new recording screen select **system + microphone (separate)**. Refresh the application list; accept macOS screen/system-audio permission and microphone permission. Verify refusal of each permission shows an actionable issue; mic refusal must not prevent system-only mode. No silent whole-system fallback for a selected application that has exited.
2. Wear headphones. Select a browser or media app, leave STT source as system, play an authorized spoken clip and speak different words into the mic. Each meter should respond independently. No screen video is written. Confirm another app's audio is excluded with specific-app selection; verify whole-system mode separately. This app's own playback should be excluded from system capture.
3. Pause both for 5–10 seconds, resume, then stop. Check each source from the session-detail playback picker: common duration/alignment, pause excluded, no mixed speech. Confirm live transcript followed only the selected source. Repeat with mic as STT source and with each single-source mode.
4. Pause playback in the selected app (ordinary silence), then quit it (missing input); verify the other input continues and input loss is visible. No automatic STT-source switch. Test loss of microphone input separately. A failure of the shared OS capture service interrupts the session and preserves both recoverable files.
5. Verify `audio-tracks.json`, primary `audio.m4a`, the secondary `.m4a` and its retained recovery MOV. Change playback/retranscription source, run a full retranscription and one partial selection, and verify source provenance plus pre-apply transcript backups. Confirm legacy mic-only sessions still open/edit normally.
6. With disposable recordings only, kill the candidate after at least 25 seconds and reopen. Confirm both sources are recovered or a recoverable failure is reported without deleting either. Independently committed MOV fragments can leave unequal tails; these deliberately remain failed instead of claiming synchronized completion. Inspect both files before any manual repair. Do not use personal lecture files for this test.
7. Repeat screen-off, lid sleep, explicit quit, app exit after window close, and prolonged capture according to the existing lifecycle procedure. These steps are still unverified and do not pass G1/T27.

## Current limits

App selection is not tab selection. No echo cancellation, audio mixing, two concurrent STT engines or USB picker is included. Missing callback ranges use 20 ms resolution and a 250 ms arrival allowance; already published audio is never rewritten by late input. Sidecar checkpoints are one second. Source-level absence/conversion failure preserves the healthy source, while a shared stream/storage failure safely stops capture. Native TCC and hardware/API delivery behavior need the manual checks above.


## Independent-review repairs — 2026-12-03

The user authorized same-branch repairs of the four reproduced findings in `502897f`, full validation and task push/CI, **not dev integration or completion updates**. G1 and T27 long hardware trials remain unverified.

| Finding | Repair and regression |
| --- | --- |
| Paused buffered audio leaked on resume (0.8 s expected, 1.06 s observed) | Resume drains while intake remains paused. Native driver pins a cutoff, caps timer emission and performs the intake transition on its callback queue. `testT32ResumeMustExcludeAlreadyBufferedPausedAudio` asserts exactly 38,400 frames and no paused marker in either input. `testT32OldResumeFlushCannotResumeReplacementCapture` rejects a stale resume across stop/restart. Existing pause/stop generation tests remain. |
| Out-of-order initial callbacks lost the earlier 20 ms | Before first output, `SynchronizedAudioTimeline` rebases buffered stamps to the earliest input, without changing already published time. `testT32ReorderedInitialCallbacksPreserveEarlierTrackPrefix` injects actual CMSampleBuffers in both input orders, with/without fallback start time. `testT32InitialRebaseCapacityFailurePreservesBufferedInput` covers the bounded failure path. |
| Secondary file changed after initial verification but session became complete | Value-only `SessionAudioTracksEvidence` stays attached to the audio result through speech settlement and transcript publication. `testT32SecondaryChangeDuringSpeechSettlementCannotCompleteSession` uses the real media worker, transcript repository and SQLite catalog. `testT32TracksEvidenceIsCheckedAtTranscriptWriteBoundaries` changes manifest/secondary at opened and before-metadata boundaries and checks failure plus preserved originals/external bytes. |
| A microphone retranscript inherited a system speaker name | New replacements record exact segment IDs; existing records use conservative range matching. UI and direct speaker-edit API require the same recording source. `testT32SecondaryRetranscriptMustNotInheritPrimarySpeakerLabels` covers full/partial application, unchanged rows, manual text editing, source switching back, original audio, canonical backup and unchanged speaker-file bytes. `testT32ReplacementIDsPreserveOverlappingAndZeroDurationProvenance` covers overlapping rows, zero-ms endpoints and legacy records. |

Focused repair validation passed 95 tests using the four selectors `SeparatedAudioTests`, `TranscriptionQualityTests`, `SpeakerDiarizationTests` and `MicrophoneCaptureTests`. Result: `/private/tmp/stt-t32-repair-focused-3.xcresult`. One intermediate test compilation used the wrong fixture model field; it was corrected before this successful run. Full-source results are recorded below; exact-commit CI is reported in the final handoff after push. No physical capture was performed by these synthetic regressions.


Final repair source: unsigned arm64 Debug **767 tests passed (745 unit + 22 integration), zero failures/skips**. The final run includes the scope-lifetime self-review adjustment: all file validation completes while the root read lease is still held. Result `/private/tmp/stt-t32-repair-full-2.xcresult`; log `/private/tmp/stt-t32-repair-full-2.log`.

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t27-review-8b3a1d8/DerivedData \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t32-repair-full-2.xcresult CODE_SIGNING_ALLOWED=NO build test
swift build --disable-automatic-resolution
python3 -B tools/t29/verify_vendor.py
swift test --package-path Packages/FluidDiarization --scratch-path /private/tmp/stt-t32-speaker-tests
python3 -B -m unittest discover -s tools/t16
swiftc -O tools/t27/ProcessMonitor.swift -o /private/tmp/stt-t32-repair-process-monitor
python3 -B tools/t27/test_validation_tools.py --monitor /private/tmp/stt-t32-repair-process-monitor
python3 -B tools/t27/test_model_sandbox.py --probe .build/debug/stt-benchmark
python3 -B tools/t26/test_recovery_process.py --probe .build/debug/stt-benchmark \
  --results /private/tmp/stt-t32-repair-process-final-results.json
```

SwiftPM build and 36 pinned vendor-file checks passed. FluidDiarization 3, T16 helpers 4, T27 helpers 3, Sandbox 3 and process-recovery 8 tests passed (**21** total). SwiftPM/Sandbox/process-recovery were rerun after the final scope-lifetime change. No recordings, models or runtime stores were migrated. Exact-commit CI is reported in the final handoff after push. This remains a review candidate; next-task safety and dev integration require the coordinator's independent review and user authorization.

## Second independent-review repairs — 2026-12-05

The re-review of `788636d` passed its existing 767 tests and reproduced three additional failures in isolated synthetic fixtures. The user authorized their repair on the existing T32 branch, tests and task push/CI only. No completion/checklist, dev/main, G1 or T27 long-trial status is changed.

| Reproduced failure | Repair and regression evidence |
| --- | --- |
| A runtime error during the final input flush produced `.secured` and `captureOutcome = completed` | Synchronous first-error admission in the distributor precedes the actor hop. Stop also retains typed/untyped flush errors and finishes essential cleanup once. `testT32StopTailFailuresPreserveFirstErrorAndAcceptedPCMWithoutAnActorHop` runs 40 immediate failure variants; `testT32StopTailFailureRaceJoinsCleanupBeforeRestartAndRejectsOldCallbacks` covers first-error ordering, cleanup and old callbacks; `testT32NormalStopIgnoresRuntimeCallbacksAfterFinalIntakeBoundary` preserves intentional stop. `testT32StopTailFailurePreservesAudioButCannotPublishCompletedCapture` uses the real capture controller/coordinator, asserts preserved primary/companion PCM and one writer flush/stop, and checks interrupted metadata. Its writer/repository are test doubles; it is not a physical SCStream failure test. |
| A corrupt input manifest made microphone retranscripts display the system speaker | Unknown source is distinct from an absent legacy sidecar. `testT32DamagedManifestCannotRestorePrimarySpeakerLabelsForOtherInput` uses real files, full/partial application, detail store and view model; checks unknown labels, rejected annotation writes, preservation of the damaged bytes, both audio files, canonical backup and earlier manual speaker override. Restoring the synthetic manifest reveals the unchanged analysis. |
| Legacy partial history treated an untouched zero-ms end-point row as primary-source text | Without exact IDs, the end-point is ambiguous and cannot grant speaker assignment or fall through to an older source claim. `testT32LegacyPartialEndPointCannotAcquirePrimarySpeakerAssignment` uses real range resolution, partial apply, old-format serialization and API rejection while retaining text/manual changes and backups. `testT32ExactReplacementIDsKeepExplicitZeroEndPointSource` preserves explicit end-point assignment with current IDs; `testT32MissingLegacyTracksStillAllowsMicrophoneSpeakerEdits` retains genuine legacy behavior. No stored history or annotations are migrated or erased. |

The implementation and an additional read-only audit found no further actionable defect in this repair diff. The earlier four T32 regressions remain in the suite. Hardware permission, actual input routing, sleep and prolonged capture checks remain the pending manual procedure above, not results inferred from synthetic tests.

Initial local repair validation: **775 XCTest passed (753 unit + 22 integration), zero failures/skips**. The focused precursor passed 167 tests; the full run additionally includes the final extension of the exact-ID endpoint test to real annotation API/VM behavior. Result bundles: `/private/tmp/stt-t32-repair2-focused-1.xcresult` and `/private/tmp/stt-t32-repair2-full-1.xcresult` (matching `.log` files). SwiftPM build passed, 36 vendor files verified, and the same **21** package/helper/Sandbox/process tests passed. No package revision or verification tolerance was changed.

CI for `3dc83ea` passed the app build but failed while compiling the new test helper with Swift 6.1.2/Xcode 16.4: two lock-protected tuple snapshots shadowed their property names and lacked enough type context. The local Swift 6.4.2/Xcode 27.2 compiler had accepted them. The helper now uses explicit tuple/callback types, explicit `self` property access and distinct captured-value names; production behavior is unchanged. This failed CI run is not a passing final-commit result.

After that compatibility correction, the full local build/test passed again: **775 tests (753 unit + 22 integration), zero failures/skips**, at `/private/tmp/stt-t32-repair2-full-2.xcresult` and the matching `.log`. The final command is below. The production CLI/package/helper sources are unchanged from the successful validations above.

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t32-rereview-788636d/DerivedData \
  -clonedSourcePackagesDirPath /Users/andyoon/stt/.build \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t32-repair2-full-2.xcresult CODE_SIGNING_ALLOWED=NO build test
swift build --disable-automatic-resolution
python3 -B tools/t29/verify_vendor.py
swift test --package-path Packages/FluidDiarization --scratch-path /private/tmp/stt-t32-speaker-tests
python3 -B -m unittest discover -s tools/t16
swiftc -O tools/t27/ProcessMonitor.swift -o /private/tmp/stt-t32-repair2-process-monitor
python3 -B tools/t27/test_validation_tools.py --monitor /private/tmp/stt-t32-repair2-process-monitor
python3 -B tools/t27/test_model_sandbox.py --probe .build/debug/stt-benchmark
python3 -B tools/t26/test_recovery_process.py --probe .build/debug/stt-benchmark \
  --results /private/tmp/stt-t32-repair2-process-results.json
```

The focused command used the same build options with `-only-testing:LocalLectureSTTTests/` selectors for `MicrophoneCaptureTests`, `RecordingSessionCoordinatorTests`, `TranscriptionQualityTests`, `SeparatedAudioTests` and `SpeakerDiarizationTests`, and the focused result-bundle path above. The final task commit and its exact-SHA CI are reported after push; this section does not claim dev integration or official T32 completion.


## Authorized dev integration

On 2026-12-05, independent re-review approved `0a20968f3bddfe5cd5d1690743f45d5f5a17c483`. Fresh unsigned arm64 Debug build and **775 XCTest (753 unit + 22 integration)** passed at `/private/tmp/stt-t32-independent-0a20968-full-1.xcresult`; [exact-source CI](https://github.com/tjdals-dbs/local-lecture-stt/actions/runs/47507743538) succeeded. Independent probes reproduced the earlier stop-tail error on `788636d` and verified its repair, 500 stop/normal variants, and 128 source-provenance assertions. No blocking finding remained in the reviewed scope. Existing audio, canonical text/manual edits, speaker annotations and pre-application backups were preserved in the regression fixtures.

The user then explicitly authorized squash integration, status/checklist updates, committed-dev build/tests/CI and only T32 branch cleanup after successful verification. This supersedes the earlier candidate-only restrictions for this integration. Remote dev was refreshed and remained at `65594507992f3f981e0938488cc1b7b1c95496f0`. Production, tests, project and dependency files must match the approved source; integration adds only status/checklist/acceptance/remaining-work documentation.

The integration commit is tested with the following command; its actual SHA, results, CI URL and branch cleanup are reported in the final integration handoff, not inferred from candidate success. Its pushed SHA runs the full `macOS CI` workflow, including SwiftPM, vendor/package/helper/Sandbox/process recovery and Release product-engine checks.

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t32-rereview-788636d/DerivedData \
  -clonedSourcePackagesDirPath /Users/andyoon/stt/.build \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -resultBundlePath /private/tmp/stt-t32-dev-integration-20261205.xcresult CODE_SIGNING_ALLOWED=NO build test
```

No actual recording, model installation, session migration or hardware trial is part of this integration. G1 and T27 long-duration physical checks remain **unverified**, T27 is incomplete, T30 remains separate and main/G4 are unchanged. Only `task/t32-system-audio-separated-tracks` is eligible for deletion; T27/T30 and existing unrelated untracked prompts are preserved.

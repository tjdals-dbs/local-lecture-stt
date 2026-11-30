# T28 — Speech quality, range retranscription and original application

Phase: reviewed candidate integrated into dev under the user's post-review continuation instruction on 2026-11-30. The historical candidate-only restrictions below were superseded for T28 integration and verified branch cleanup only. G1 and T27 long physical validation remain unverified; main/G4 are unchanged. Base dev: `bdeaf7adc26634404a4fbdc953c7fa2265549ab9`; reviewed task source: `27e7060be3accb0c1ec2b63c1251037704c06c9a` (`task/t28-transcription-quality`).

The user requested moving vocabulary/accuracy settings and whole-recording retranscription forward on 2026-11-30. The user subsequently authorized partial selection/time ranges, optional partial application, and automatic original replacement after a successful user-started full run. Prior canonical text/manual edits are preserved in exact-byte backups before replacement; version and backup browsing are read-only, while current canonical text remains editable. [Product behavior](../MVP_SPEC.md#107-용어-힌트인식-설정과-전체-재전사-2026-11-30-추가-요청).

## Acceptance traceability

| Behavior | Automated evidence |
| --- | --- |
| Old options default to greedy/empty hints; Unicode hints fit the native budget without losing supplied terms | `TranscriptionQualityTests.testLegacyOptionsAndVocabularyBudget` |
| Actual native accuracy selection is beam search with beam size 5 and zero temperature fallback | `WhisperCppAdapterTests.testAccuracyPresetUsesNativeBeamFive` |
| Selected model and preferences are pinned before recording and retained in metadata | `RecordingSessionCoordinatorTests.testT21SelectedModelIsPinnedAndPersistedWithoutFallingBackToDefault` |
| First live request and subsequent confirmed-context requests include pinned hints | `LiveSTTCoordinatorTests.testT28VocabularyIsIncludedBeforeAnyFinalAndRetainedWithContext` |
| T27 gap repair retains the same hints/accuracy configuration | `SpeechRecoveryTests.testT28GapRepairUsesPinnedVocabularyAndAccuracyOptions` |
| Full success automatically replaces canonical text, retains exact edited-original backups and immutable audio/capture provenance; real AAC decode, history/reveal, model references and balanced scopes | `TranscriptionQualityTests.testWholeAudioAutomaticallyAppliesWithEditedOriginalBackupAndModelReferences` |
| Full 42-second synthetic AAC is actually decoded in 20/20/4-second windows, including the final tail; shared reconciler removes the repeated boundary text | `TranscriptionQualityTests.testComplete42SecondsDecodesAllWindowsAndReconcilesOverlap` |
| Inference failure after a saved window exposes a durable partial, preserving source and previous text | `TranscriptionQualityTests.testFullWindowsAndFailurePublishPartialWithoutChangingSource` |
| Cancellation and concurrent start: engine cleanup retains file/model-work ownership, recording admission stays blocked, partial survives, scopes release | `TranscriptionQualityTests.testCancellationJoinsEngineBeforeScopeAndActivityRelease` |
| Corrupt version JSON and symlink versions are reported and preserved | `TranscriptionQualityTests.testCorruptVersionAndSymlinkAreReportedAndPreserved` |
| Output replacement cannot overwrite original transcript or delete the retained partial | `TranscriptionQualityTests.testOutputReplacementFailsWithoutFollowingSymlinkOrDeletingPartial` |
| Checkpoint disk-full fault cannot invent success; fresh service reads last durable partial | `TranscriptionQualityTests.testDiskFullKeepsLastDurablePartialAndReleasesOwnership` |
| Final publication failure is failed, preserves the complete computed text and original files, and does not unload twice | `TranscriptionQualityTests.testFinalPublicationFailureDoesNotUnloadTwiceOrMarkComplete` |
| Detail view model is wired to the actual file service; preferences, version/edit controls, lifecycle cancellation, reopen and original preservation | `TranscriptionQualityTests.testDetailUIRunsRealStoreSwitchesVersionsAndQuiescesCancellation` |
| Quiesce before engine admission cancels optional work without inference or a false error | `TranscriptionQualityTests.testQuiesceBeforeEngineAdmissionIsNormalCancellationWithoutInference` |
| STT failure clears active work but retains lifecycle attention so automatic exit is blocked | `TranscriptionQualityTests.testRetranscriptionFailureRequiresAttentionWithoutHoldingWork` |

The synthetic media tests use the production AVFoundation decoder and safe file access with controlled STT responses. They do not establish recognition accuracy with real weights. The native parameter test checks the linked whisper.cpp API; no assertion claims beam search is universally more accurate.

## Validation record

Evidence directory: `/private/tmp/stt-t28-quality` (local only, not committed).

- Initial complete Debug build/test: 652 unit + 22 integration = 674 passed (`full.xcresult`).
- Final complete build/test after publication-cleanup and pre-admission cancellation repairs: **655 unit + 22 integration = 677 passed**, zero failures (`admission-final.xcresult`).
- Repeated pre-admission/in-flight UI cancellation: 2 tests × 20 iterations = 40 passed (`cancellation-repeat.log`).
- Developer CLI: `swift build --scratch-path /private/tmp/stt-t27-cancellation-repair/CLI --disable-automatic-resolution`.
- Python suites: T16 4, T27 validation helpers 3, model Sandbox 3, T26 process recovery 8; all 18 passed. Process evidence includes checkpoint boundaries, atomic writes, export/transcript interruption and recovery-loss measurements.
- Local Release build, ad-hoc signature, Sandbox entitlements and native product engine verification passed using `bash tools/t27/prepare_local_app.sh` (source `985afe1`; documentation follow-up `bbb03db`; final app rebuilt after the cancellation repair). Candidate commit CI and final app provenance are recorded in the final delivery. Source inspection or an earlier green run is not exact-candidate CI evidence.

Full local command:

```sh
xcodebuild -project LocalLectureSTT.xcodeproj -scheme LocalLectureSTT \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/stt-t27-review-8b3a1d8/DerivedData \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO -resultBundlePath /private/tmp/stt-t28-quality/admission-final.xcresult \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 60 \
  CODE_SIGNING_ALLOWED=NO build test
```

## Read-only self-review and remaining manual work

The candidate diff was checked for source-data writes, option/version compatibility, native strategy forwarding, failure/cancellation settlement and scopes, lifecycle attention, recording/recovery exclusion, and model references. The publication-failure double-unload and pre-admission quiesce/cancellation race found during this pass were repaired and given regression tests. This is implementation self-review, not coordinator approval to integrate.

Use a short existing lecture in the signed local app. Select the same installed model and compare (1) standard/no hints, (2) accuracy/no hints, (3) accuracy with a few course terms, using separate versions. Compare recognition errors and elapsed time on identical audio. Do not infer an accuracy gain from synthetic tests. Confirm playback/seek and Finder reveal, cancel a run, close/reopen the window, and quit during a run. Physical sleep/TCC and long lectures remain manual. Existing audio is not changed by these operations.

Limits: version/backup results are read-only; current original text remains editable. Resuming interrupted inference and restoring a backup as canonical are not included. Restarting explicitly creates another version from the beginning. Partial versions retain JSON; TXT/MD exports are only promised for successful runs. No background automatic retranscription, new model downloads, network inference, summary generation or Obsidian connection is included.

## User-authorized range/application extension

| Behavior | Automated evidence |
| --- | --- |
| Time entry expands to whole sentences, closes overlapping/non-monotonic display order, includes intervening selections, rejects invalid bounds | `testRangeExpansionClosesOverOverlappingAndNonMonotonicDisplayOrder` |
| Actual selected AAC range decodes at absolute times, completion alone keeps original untouched; explicit apply preserves outside text/IDs/times; manual edit and idempotent apply preserve new edits | `testPartialDecodeWaitsForApplyPreservesOutsideAndAllowsManualEditing` |
| A 36-second subrange decodes two absolute-time windows and remains unapplied until consent | `testPartialMultiWindowUsesAbsoluteTimesAndNeverAutoApplies` |
| Intervening manual edits or changed audio reject stale application | `testPartialApplyRejectsInterveningManualEditAndChangedAudio` |
| Before/after backup, canonical, TXT, Markdown, metadata and catalog injected failures preserve old/new data; fresh repository repairs without inference | `testApplyFailureBoundariesPreserveBackupAndFreshRepositoryRepairsWithoutInference` (12 boundaries) |
| Journal and gap-ledger replay retain applied canonical; healthy read-only finalization performs no session mutations | `testFullReplacementSurvivesJournalReplayAndReadOnlyFinalization` |
| Backup symlink rejects apply; failed runs cannot apply; corrupt backup remains visible as an issue | `testBackupSymlinkBlocksApplyAndFailedVersionCannotBeApplied` |
| Real view model/store handles multi-select, parsed timestamps, partial apply, full automatic apply, manual editing and backup reopen | `testRangeUIApplyAndFullAutoApplyUseRealStoreAndRemainEditable` |
| Quit during full application holds ownership until mandatory save; exact original backup and audio survive | `testQuitDuringFullApplicationJoinsMandatorySaveAndPreservesBackup` |
| UI distinguishes uncommitted results from committed canonical after application failure; regeneration clears attention | `testFullApplyFailureUISeparatesUnappliedResultFromCommittedCanonical` |
| Legacy versions decode without selection/hash and cannot overwrite current canonical without baseline evidence | `testLegacyRunRemainsReadableButCannotOverwriteCanonical` |

All names in this extension table belong to `TranscriptionQualityTests`. The original 677-test validation above is historical baseline evidence, not evidence for this extension. Current execution evidence is under `/private/tmp/stt-t28-range-application`; final candidate counts/commands and CI are recorded below after execution.

Manual extension check: choose several transcript rows, verify the displayed expanded interval, then try a time in the middle of a sentence. Run partial retranscription and inspect the result without applying; current original must be unchanged. Apply and verify surrounding sentences/playback positions, edit an applied sentence with the pencil, and inspect the read-only pre-application backup. Run a full retranscription: on success the current original is selected automatically and the manual edit remains in its backup. Actual recognition quality and physical sleep/TCC remain manual; no real lecture data is used by automated tests.

### Extension validation and self-review

- Complete arm64 Debug build/test after the persistence/lifecycle review: **666 unit + 22 integration = 688 passed**, zero failures (`review-final.xcresult`, `review-final.log`). Earlier extension runs also passed; they do not replace this record.
- Developer CLI rebuilt with `swift build --scratch-path /private/tmp/stt-t27-cancellation-repair/CLI --disable-automatic-resolution` (`cli-final.log`).
- Existing Python suites: T16 **4**, T27 validation helpers **3**, model Sandbox **3**, T26 process recovery **8**, all **18 passed**. Logs: `python-t16.log`, `python-validation.log`, `python-model-sandbox.log`, `python-process.log`; process measurements: `process-results.json`.
- A focused run after the final version-picker adjustment (`final-ui.log`) reported an unexpected host exit with **code 0**, not an assertion failure, during `testFullWindowsAndFailurePublishPartialWithoutChangingSource`. The xcresult recorded 22 passed/1 host-exit failure. That run is not counted as passed. The affected test then passed **20 consecutive iterations** (`host-exit-repeat.log`); the exit cause remains unconfirmed. A fresh full final-source run then passed **666 unit + 22 integration = 688 tests**, zero failures (`candidate.xcresult`/`candidate.log`). The final commit's CI re-runs the full matrix; its SHA/result and local Release app provenance are supplied in the delivery.
- Self-review checked range closure, unique result IDs, stale baseline rejection, backup-before-commit ordering, failure/retry idempotency, canonical replay, manual-edit provenance, session ownership through apply, normal cancellation, quit during mandatory save, and explicit UI recovery after a post-commit error. Prior-run progress is cleared at new admission. This is candidate self-review; dev integration still requires coordinator approval.

The full command above applies with `-resultBundlePath /private/tmp/stt-t28-range-application/review-final.xcresult`. No test asserted recognition accuracy, and no original lecture/model payload is committed. G1 and T27 long physical tests remain unverified. No deviation from the revised user-approved behavior; the original no-application policy was explicitly superseded by this request.

## Independent-review repairs (2026-11-30)

The review of `ea8429b` reproduced two gaps in three failing probes: view-disappearance cleanup erased inference/publication failure attention, and a checked zero-duration row at a partial range's end was omitted. The user authorized repairs and re-review on this task branch, without dev integration or completion updates.

`stopPlayback` now preserves attention/guidance while using the existing serialized operation and lifecycle lease. Explicit row IDs are persisted as optional selection seeds and revalidated against the original at both inference admission and application. Typed ranges retain the prior half-open policy; editing either time field clears old checkbox seeds. No endpoint padding is introduced that would include an unselected adjacent sentence.

| Regression / adjacent behavior | Automated evidence in `TranscriptionQualityTests` |
| --- | --- |
| Closing the view during inference failure retains guidance/attention and original bytes; subsequent cleanup/quiesce releases work | `testWindowClosePreservesRetranscriptionFailureAttention` |
| Closing during a post-canonical write failure retains regeneration guidance; successful regeneration clears attention while preserving canonical, exact original backup and audio | `testWindowClosePreservesPostCommitFailureAttention` |
| Checked `[0,1000]` plus `[1000,1000]` both reach actual decoding/application; separate consent, outside manual text/IDs/times and exact backup survive; typed input discards prior checks | `testExplicitSelectionIncludesZeroLengthFinalSegment` |
| Unselected adjacent sentence/zero endpoint excluded, recording-end zero included, legacy JSON readable, checked seeds round-trip; duplicate/unknown/out-of-envelope IDs rejected | `testExplicitEndpointSeedsPreserveTimeBoundariesAndLegacySelection` |
| Checked endpoints close over intervening, overlapping and non-monotonic display-order sentences | `testExplicitRowsCloseOverInterveningAndNonMonotonicSentences` |
| Success and normal cancellation remain non-error; cleanup retains the work lease until finished and releases scopes | `testWindowCloseAfterSuccessOrCancellationReleasesWorkWithoutAttention` |

Evidence: `/private/tmp/stt-t28-review-repair` (local only).

- Focused Debug build/test: **29 passed** (`focused.xcresult`).
- Full arm64 Debug build/test: **672 unit + 22 integration = 694 passed**, zero failures (`full.xcresult`, `full.log`). Use the full command above with this result-bundle path.
- Three `testWindowClose*` methods repeated with `-test-iterations 20` and their three `-only-testing:LocalLectureSTTTests/TranscriptionQualityTests/<method>` selectors: **60 passed** (`cleanup-repeat.xcresult`, `cleanup-repeat.log`).
- `swift build --scratch-path /private/tmp/stt-t27-cancellation-repair/CLI --disable-automatic-resolution`: passed (`cli.log`).
- `python3 -B -m unittest discover -s tools/t16`: **4 passed**; `swiftc -O tools/t27/ProcessMonitor.swift -o /private/tmp/stt-t28-review-repair/process-monitor` followed by `python3 -B tools/t27/test_validation_tools.py --monitor /private/tmp/stt-t28-review-repair/process-monitor`: **3 passed**.
- `python3 -B tools/t27/test_model_sandbox.py --probe /private/tmp/stt-t27-cancellation-repair/CLI/debug/stt-benchmark`: **3 passed**; `python3 -B tools/t26/test_recovery_process.py --probe /private/tmp/stt-t27-cancellation-repair/CLI/debug/stt-benchmark --results /private/tmp/stt-t28-review-repair/process-results.json`: **8 passed**.

After the repairs, a separate read-only pass in the same coordinator session checked the final source/test diff, the real UI callbacks, the lifecycle automatic/explicit quit distinction, range revalidation at both storage boundaries, unchanged backup-before-commit ordering, and existing cancellation/full-auto-apply/edit/idempotency tests. No remaining blocker was found in these reviewed paths. This is not a second-agent review or physical UI/recognition-quality evidence. Exact final-commit CI and signed local Release verification are reported in the delivery; they are not claimed from the earlier candidate run. G1/T27 long trials remain unverified, and dev/main/status/checklist remain unchanged.

## Authorized dev integration

- Reviewed source: `27e7060be3accb0c1ec2b63c1251037704c06c9a`. [Exact-source CI](https://github.com/tjdals-dbs/local-lecture-stt/actions/runs/46433997807) passed 672 unit + 22 integration tests, CLI build, all 18 Python/process tests and Release native-engine verification. The signed local candidate at `/private/tmp/stt-t28-repair-local/LocalLectureSTT.app` also passed ad-hoc signature/Sandbox/native checks with matching source provenance.
- After the repair/re-review verdict, the user requested the next step. This authorizes the T28 dev integration/verification/cleanup phase. Fresh fetch confirmed dev at `bdeaf7adc26634404a4fbdc953c7fa2265549ab9` and the task tip unchanged. The reviewed implementation/test/build tree is retained exactly; integration changes only this evidence, project status and the plan/checklist.
- Committed-dev verification uses the existing full `xcodebuild ... build test` command with `/private/tmp/stt-t28-dev-integration/full.xcresult`, the same pinned SwiftPM CLI scratch path and all four Python suites. Release signing/Sandbox/product checks use `bash tools/t27/prepare_local_app.sh /private/tmp/stt-t28-dev-local /private/tmp/stt-t27-review-8b3a1d8/DerivedData`. The final delivery records actual results, resulting dev SHA and its exact CI run without a self-referential commit amendment. The T28 branch is deleted only after pushed dev CI succeeds and its implementation tree is rechecked against the reviewed source.
- No functional specification deviation. Actual lecture accuracy, native UI/TCC and long physical validation are not established by the synthetic tests. T27 remains incomplete with its branch retained, G1 stays unverified, and main/G4 are unchanged. The remaining work is the documented manual quality and deferred validation matrix, not an automatically started new feature task.

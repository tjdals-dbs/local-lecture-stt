# T29 offline speaker diarization — candidate acceptance

Scope: specification 10.8; phase 1 on `task/t29-offline-speaker-diarization`, based on
dev `a2056762224843a84974598a8b1f43773cb80a56`. The original candidate authorization
excluded dev integration, completion and branch cleanup; the later explicit
[integration authorization](#authorized-dev-integration) supersedes that restriction
for reviewed T29 only. G1 and T27 long physical tests remain unverified; main is unchanged.

## Implemented contract

- Existing finalized sessions can be analyzed manually from session detail.
  Whisper/STT settings are independent of the separate speaker model.
- FluidAudio offline Community-1 Core ML/VBx is pinned to upstream
  `5be40c5efd544dfa8dcc6feea22c8068e5a10763`, with the documented
  `+local-offline.2` network-free source subset. See
  [vendor provenance](../Packages/FluidDiarization/README.md).
- Model revision `7eab74f3463c736418d0eb10296261ae581146c9`, package SHA-256
  `bd24d36e2aefd9d7949a8d753632a1667dd35605283a9dc9824a7449a0c596b1`:
  24 files, 21,626,800 bytes including model attribution/license files. Catalog
  download and selected-folder import use the existing verified/atomic repository.
- Audio is copied through a pinned descriptor into a private temporary snapshot.
  Models are copied and rehashed into a private tree. Backend calls return only
  after child workers join; model/session claims and scopes remain held until cleanup.
- `speakers-<uuid>.json` is a separately versioned annotation. No canonical text,
  audio, journal, metadata or TXT/MD modification participates in speaker analysis.
  Failed/cancelled/interrupted attempts and older completed analyses are retained.
- Current transcript rows use time intersections, including mixed/unknown labels.
  Names and manual per-row overrides persist atomically. Text edits retain a
  matching ID/time override; retranscribed replacement IDs/time do not inherit it.
  Selecting older analyses restores their own names/overrides; identities are not
  matched across analyses or sessions.

## Automated traceability

All selectors below are in `SpeakerDiarizationTests`:

| Requirement | Executed test selector |
| --- | --- |
| Stable first-appearance IDs, mixed/unknown, zero-duration/coverage, Codable | `testLabelsAreStableByFirstAppearanceAndMixedUnknownCoverageIsConservative` |
| Overlap union prevents invented coverage | `testOverlappingSameSpeakerTurnsDoNotFabricateCoverage` |
| Invalid output/name rejection | `testInvalidTurnsAndNamesAreRejectedWithoutPublishingComplete` |
| Real AAC snapshot decode, canonical bytes unchanged, rerun versions, model references | `testRealFilesAndAudioDecodePreservedThroughAnalysisRenameAssignmentAndRerun` |
| Text edit retains override; changed ID/time does not; stale row rejected | `testManualSpeakerSurvivesTextEditButNeverTransfersToReplacementIDOrTime` |
| Stale version and invalid speaker cannot overwrite | `testStaleAnalysisAndUnknownSpeakerEditsCannotOverwriteSavedNames` |
| Failure/cancel preserve older result/audio/text; scopes balance | `testFailureAndCancellationPreservePriorResultAndAllCanonicalBytes` |
| Cancellation joins; recording/recovery/edit/restart denied during worker | `testCancellationHoldsOwnershipUntilBackendActuallyJoins` |
| Terminal write failure retains processing record and older result | `testWriteFailureIsNotSuccessfulCompletionAndDoesNotOverwriteOldResult` |
| Corrupt/future/symlink/audio-mismatch are preserved/reported | `testCorruptFutureSchemaSymlinkAndMismatchedAudioArePreservedAndReported` |
| Legacy/no-model/read-only history; no migration | `testLegacyReadAndReadOnlyHistoryDoNotNeedMigrationOrModel` |
| Source replacement across inference blocks stale publication | `testSourceReplacementDuringInferenceDoesNotPublishStaleLabels` |
| Fixed catalog and PLDA validation | `testCatalogPinsCompleteOfflinePayloadAndModelValidatorRejectsWrongIdentity` |
| Publication rechecks source after fault-injection boundary | `testPublicationRechecksSourceAfterWriteHookAndRetainsInterruptedAnalysis` |
| Live owner/unfinished finalization denied before analysis file creation | `testFinalizationAndLiveSessionOwnershipBlockAnalysisBeforeFileCreation` |
| Invalid inference becomes failed; silence completes empty | `testInvalidModelOutputCannotPublishLabelsAndSilenceIsACompleteEmptyResult` |
| Actual store wired through detail VM, names/assignment/reload/text edit | `testDetailUIUsesRealStoreForAnalysisNamesSpeakerEditsAndReload` |
| Quiesce cancels and joins with no false failure attention | `testDetailQuiesceJoinsAnalysisAndCancellationDoesNotRequestAttention` |
| Failure attention survives window cleanup; old selection retained | `testDetailFailureSurvivesWindowCleanupAndKeepsPreviousSelection` |
| Missing model/draft blocks UI admission; STT picker excludes speaker models | `testUnavailableModelAndActiveDraftBlockAnalysisAdmission` |

The backend test seam fakes recognition only; session files, atomic writes,
repository/ownership, actual AAC decoding and detail view model are production code.
Actual Core ML evidence is separate below. Existing model-download/import/fault,
recording/recovery/lifecycle/retranscription suites remain required.

## Actual model smoke evidence

On 2026-12-01, the developer CLI imported the pinned 24-file payload into a
disposable repository, reverified/copy-loaded the same model through
`FluidSpeakerBackend`, and ran locally generated macOS speech. No real lectures
or public substitutes were used or committed.

- 9.787 seconds, Samantha voice: 1 speaker, 1 turn; about 2.47 seconds including
  the model load. Network denied. `/private/tmp/stt-t29-smoke/first-v2.json`.
- 41.210 seconds, Samantha/Daniel/Samantha/Daniel with silence gaps: 2 speakers,
  7 turns; about 3.18 seconds. Network denied by `sandbox-exec`.
  `/private/tmp/stt-t29-smoke/two-speakers-offline-v2.json`.
- 12 seconds digital silence: 0 speakers/turns, successful empty result;
  about 2.27 seconds. Network denied. `/private/tmp/stt-t29-smoke/silence-offline-v2.json`.

These results verify model compatibility and an offline execution path. They are
not Korean lecture accuracy/DER benchmarks or long-duration performance evidence.
Timings are one-off smoke observations, not product guarantees.

## Review and pending physical checks

Before submission, review the full diff and verify the commands in
[DEVELOPMENT](DEVELOPMENT.md#t29-speaker-diarization-validation), complete local
tests and Release checks, and confirm CI for the final task SHA. The final report
records the SHA and CI URL; a green report does not authorize dev integration.

Manual/Pending: actual Korean lecture (teacher + short student questions),
overlapping speech/distant microphone, 1–2 hour analysis memory/runtime, signed
app model download/folder dialog and UI appearance, actual sleep/quit during Core
ML calls, and interruption/reopen on a physical app process. G1/T27 are not passed.

Manual procedure:
1. In **모델 관리**, install `community-1-offline` (separate from large-v3). After
   installation disconnect the network and open an existing finalized session.
2. Open **화자 분리 → 화자 분석 시작 / 새로 분석**. Confirm A/B labels and mixed/
   unknown rows without changed text/order/time. Rename A to 교수님; assign one
   row to B or 미확인; restore automatic. Close/reopen and confirm persistence.
3. Edit transcript text and confirm the override persists. Run partial/full
   retranscription; new IDs/time should use automatic mapping while old analysis
   JSON remains intact. Original TXT/MD stay text exports, without speaker labels.
4. Analyze again; use the result picker to reopen the older names/assignments.
   Cancel another run and confirm the previous completed selection remains.
5. Compare original audio/canonical/backup hashes before/after analysis. Try a
   read-only root, unavailable model and deliberate copy of a damaged sidecar;
   confirm actionable failure and no automatic deletion/overwriting.

## Candidate local validation, 2026-12-01

- Full unsigned arm64 Debug build/test: **714 passed (692 unit + 22 integration)**,
  including all 20 T29 selectors. Command above without the test filter;
  `/private/tmp/stt-t29-final-full.xcresult` and `.log`.
- `swift build --scratch-path /private/tmp/stt-t27-cancellation-repair/CLI
  --disable-automatic-resolution`: passed; `/private/tmp/stt-t29-cli-final.log`.
- Existing Python/process suites: **18 passed** (T16 4, T27 helpers 3, model Sandbox
  3, process recovery 8); `/private/tmp/stt-t29-python.log` and
  `/private/tmp/stt-t29-process-results.json`.
- `python3 -B tools/t29/verify_vendor.py`: 36 source files and four documented
  adaptations verified. `git diff --check` passed.
- Read-only review covered the complete product/test diff, model/reference paths,
  annotation source and destination identity checks, cancellation/cleanup ownership,
  text replacement compatibility and the pinned upstream algorithms. It prompted
  a publication-boundary source recheck, covered by the corresponding new test.
- Initial verification caught outdated one-entry catalog assertions and the macOS
  path-alias issue; both were corrected before the passing full suite and actual
  model smoke. Initial failed attempts are not counted as passing evidence.
- Release/signing/product-check and final-commit CI outcomes are recorded in the
  final delivery after execution; no source CI or future success is assumed here.


### Follow-up: cancellation during PCM conversion

The initial candidate's upstream conversion stage did not check cancellation
between chunks. The `local-offline.2` adaptation now checks before/between chunks,
preserves CancellationError, removes partial output, and places PCM under the
backend's owned directory so cleanup failure can be reported by its owner. The
engine initializes from verified local models and explicitly processes this source.

`swift test --package-path Packages/FluidDiarization --scratch-path
/private/tmp/stt-t29-fluid-tests` passed **3 additional package tests**:
`testCancellationDuringConversionStopsAtNextChunkAndRemovesTemporaryPCM`,
`testConversionFailurePreservesInputAndRemovesPartialPCM`, and
`testSuccessfulConversionOwnsPCMUntilCleanupAndPreservesInput`.
These use actual 48 kHz CAF decoding/conversion and byte-compare the source.
CI executes the package tests before the app build. The offline model smoke above
was rerun with `local-offline.2` in a fresh disposable store, without networking.

After the conversion repair, the full Debug app build/test passed again:
**714 passed (692 unit + 22 integration)** at
`/private/tmp/stt-t29-cancellation-full.xcresult` / `.log`. The final SwiftPM CLI
build passed at `/private/tmp/stt-t29-cli-cancellation.log`. Together with the
three package tests this is **717 Swift tests**, plus the previously verified
18 unchanged Python/process checks (also required by the final commit's CI).

## Independent review of 9087e1c

The separate read-only review on 2026-12-01 found no blocking defect in speaker
assignment/editing, cancellation cleanup or original audio/transcript preservation.
The reviewed source is `9087e1c3a28225266185893af7feeb5a4461dc71`.

- Fresh unsigned arm64 Debug build/test: **714 passed (692 unit + 22 integration),
  0 failures, 0 skips**, `/private/tmp/stt-t29-independent.xcresult`.
- Fresh package tests: **3 passed**; vendor verification and diff check passed.
- A disposable source copy changed only the developer probe, leaving production
  code identical. With networking denied, actual engine cancellation at 100,
  1,000 and 2,500 ms returned CancellationError, joined, allowed model reuse and
  left no new model temporary directories. Synthetic input bytes were unchanged.
- The original CLI was rebuilt afterwards. Network-denied analysis of 41.210 s
  synthetic speech returned 2 speakers / 7 turns in about 3.04 s. This establishes
  compatibility/offline execution, not real lecture accuracy or a latency guarantee.
- [Exact source CI](https://github.com/tjdals-dbs/local-lecture-stt/actions/runs/46637097386)
  passed all jobs/steps. Review evidence: `/private/tmp/stt-t29-independent-review.json`.

## Authorized dev integration

On 2026-12-02, after the above independent review, the user instructed this session
to execute integration. This authorizes squash integration, project status and
checklist updates, committed-dev validation/CI and T29 branch cleanup after success.
G1 and T27 physical long-duration tests remain unverified; T27 remains incomplete
and its branch is retained. Main/G4 and later feature work are outside this scope.

- A fresh remote fetch confirmed dev at `a2056762224843a84974598a8b1f43773cb80a56`
  and the task branch at the reviewed source. No source adaptation was needed.
- The integration preserves the reviewed implementation, tests, dependencies and
  build configuration exactly. Only this evidence, project status and the plan /
  checklist differ from the reviewed candidate.
- Committed-dev verification uses the full documented Debug build/test, engine
  package tests, SwiftPM CLI, all four Python/process suites and Release ad-hoc
  signing/Sandbox/product checks. Artifacts are under
  `/private/tmp/stt-t29-dev-integration-20261202/`; the final delivery records actual
  results, dev SHA and exact CI URL without a self-referential commit amendment.
- Cleanup requires safely pushed dev, exact-dev CI success and a final source-tree
  comparison. No functional specification deviation is introduced. The pending
  Korean lecture/native UI/hardware/long-analysis checks above remain pending.

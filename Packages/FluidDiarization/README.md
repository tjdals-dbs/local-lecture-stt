# Pinned offline FluidAudio subset

Source: https://github.com/FluidInference/FluidAudio/tree/5be40c5efd544dfa8dcc6feea22c8068e5a10763

This local Swift package contains the offline Community-1/VBx pipeline, its
audio/Core ML/math helpers and FastClusterWrapper. It excludes online diarizers,
ASR engines, TTS, downloaded models, binary dependencies and network download
clients. Keeping the necessary source locally avoids cloning the upstream's
large binary history during every clean CI build. The app and developer CLI use
the same target and source. No model auto-update or fallback download exists.

`UPSTREAM.json` records upstream and vendored SHA-256 for each file. Engine
provenance is `<upstream commit>+local-offline.2`, distinct from the upstream
binary. Inference and clustering algorithms are unchanged. Local adaptations:

1. `OfflineDiarizerModels.swift`: retain its model fields and explicit initializer;
   remove repository search, model-loading and download convenience methods.
2. `OfflineDiarizerManager.swift`: automatic preparation fails with model-not-loaded;
   remove unused cache purge and preparation/prewarm methods. The caller must
   initialize all verified models. Structured child-task joining is retained.
3. `BlasIndex.swift`: map the bounds error to `OfflineDiarizationError` rather
   than the unrelated `ASRError`.
4. `AudioSourceFactory.swift`: check cancellation before and between conversion
   chunks; preserve CancellationError, remove partial PCM on failure and accept
   an owner-supplied temporary directory.

The package never receives model installation paths: the app verifies and copies
the selected model into an operation-owned directory before Core ML loads it.
The original store lease remains held through inference, cancellation and cleanup.

Licenses: FluidAudio [Apache-2.0](LICENSE); fastcluster
[BSD-2-Clause](fastcluster-LICENSE.md). Both notices are also included in the app's
`Contents/Resources/third-party-notices.txt`. Model licenses and attribution are
separate, preserved in the installed model's LICENSE/NOTICE/PROVENANCE files.

Run `python3 -B tools/t29/verify_vendor.py` from the repository root to verify the
checked-in source manifest, permitted adaptations and absence of network clients.
Updating this package requires an explicit engine-version change, new source
hashes, adapter/model compatibility verification and full app/CLI tests.

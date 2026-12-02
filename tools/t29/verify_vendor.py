"""Verify the reviewed offline source snapshot without contacting upstream."""
import hashlib
import json
from pathlib import Path

root = Path(__file__).resolve().parents[2]
package = root / "Packages/FluidDiarization"
manifest = json.loads((package / "UPSTREAM.json").read_text())
assert manifest["revision"] == "5be40c5efd544dfa8dcc6feea22c8068e5a10763"
assert manifest["patchVersion"] == "local-offline.2"
listed = {row["path"] for row in manifest["files"]}
actual = {str(p.relative_to(package)) for p in (package / "Sources").rglob("*") if p.is_file()}
assert listed == actual, (listed ^ actual)
changed = set()
for row in manifest["files"]:
    source = (package / row["path"]).read_bytes()
    assert hashlib.sha256(source).hexdigest() == row["vendoredSHA256"], row["path"]
    if row["upstreamSHA256"] != row["vendoredSHA256"]:
        changed.add(Path(row["path"]).name)
    if row["path"].endswith(".swift"):
        for marker in (b"URLSession", b"ModelHub", b"DownloadUtils", b"import Network"):
            assert marker not in source, (row["path"], marker)
assert changed == {"OfflineDiarizerModels.swift", "OfflineDiarizerManager.swift", "BlasIndex.swift", "AudioSourceFactory.swift"}, changed
models = (package / "Sources/FluidAudio/Diarizer/Offline/Core/OfflineDiarizerModels.swift").read_text()
manager = (package / "Sources/FluidAudio/Diarizer/Offline/Core/OfflineDiarizerManager.swift").read_text()
assert "static func load" not in models
assert "withThrowingTaskGroup" in manager
assert 'throw OfflineDiarizationError.modelNotLoaded("Only explicitly installed local models are supported")' in manager
assert ".binaryTarget" not in (package / "Package.swift").read_text()
assert (package / "LICENSE").is_file() and (package / "fastcluster-LICENSE.md").is_file()
print(f"Verified {len(actual)} offline vendor files and 4 documented adaptations.")

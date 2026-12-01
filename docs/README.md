# docs/ (research preservation only)

This folder keeps only the files that experiment code or experiment READMEs open by a fixed path.
They stay here because that code is part of the recorded E4 evidence: E4's run manifests store
SHA-256 hashes of `experiments/routing_research/algorithms/benchmark.py`. Moving these files would
mean editing hashed experiment source.

| File | Used by |
| --- | --- |
| `stage8/phase-b-phase-a-preservation.json` | `experiments/routing_research/algorithms/benchmark.py` (Phase A guard) |
| `research-preservation/e4/e4-7f5ddab6c0f94b20adffc878d3a97217.zip` | `experiments/routing_research/algorithms/tests/test_reproducibility.py` (historical benchmark byte comparison) |
| `research-preservation/e4/README.md` | `experiments/routing_research/README.md` |
| `research-preservation/phase-a-routing.zip`, `PHASE_A_ROUTING.md` | Phase A routing preservation package |
| `stage8/stage-b2/forward-migrations/20261104_spatial_endpoint_validation.sql` | `experiments/routing_research/diagnostics/summarize.py` |
| `stage8/stage-b3/REPORT.md`, `stage8/2026-10-24-phase-b-offline-routing.md` | referenced by `experiments/routing_research` |
| `LOCAL_ROUTING_WINDOWS.md` | link target in `experiments/routing_research/README.md`; now points to the root README |

Links inside these historical files may point to documents that are now in the external archive.
Everything else that used to be in `docs/` (stage proposals, investigations, audits and plans) is
archived outside this repository, with its original paths and SHA-256 manifests.

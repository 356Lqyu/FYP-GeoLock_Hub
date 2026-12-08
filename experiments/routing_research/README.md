# Routing research tools

Use the existing Windows Stage 8 Python environment. Run the commands from the repository root. These tools reuse the shared routing planner, CP-SAT optimiser and independent validator.

## Synthetic planning demonstration

```powershell
$python = '.\.venv-stage8\Scripts\python.exe'
& $python -B -m experiments.routing_research.phase_c2_demo --output results/stage8-phase-c2-local/synthetic-demo.json
```

Use a fresh output path. The demo plans synthetic routes for the three operational methods and checks them independently. It opens no database connection and grants no route authority. The demo imports the canonical matrix and orchestration APIs from `backend.routing.planner`.

## Offline reproducibility diagnostics

```powershell
& $python -B -m experiments.routing_research.diagnostics.reproducibility --help
& $python -B -m experiments.routing_research.diagnostics.reproducibility --output results/routing-research/new-diagnostic
& $python -B -m unittest experiments.routing_research.algorithms.tests.test_reproducibility
```

The diagnostic runs synthetic fixtures in fresh processes and writes only to the new output directory. The regression suite also checks the historical benchmark guard against a saved Stage B.3 copy. An exact-byte comparison requires the original line endings.

`summarize.py`, `finalize.py`, and `postgres_candidate_hashes.py` are retained Stage B.3 tools. The summary and finalisation workflows expect the original source paths and evidence layout. Use a restored historical checkout and the original inputs for that work, as described in the Stage B.3 report (`docs/stage8/stage-b3/REPORT.md`, removed from the working tree on 9 Dec 2026; restore it with `git show b759e646:docs/stage8/stage-b3/REPORT.md`). The PostgreSQL digest tool starts a disposable database and is outside the offline checks.

The historical E4 snapshot (run `7f5ddab6c0f94b20adffc878d3a97217`, formerly `docs/research-preservation/e4/`; restore it from commit `b759e646`) preserves the original diagnostic and demo paths. Current E4 uses the relocated benchmark adapter and the canonical optimiser and validator imports. For the operational Windows services, see the [Windows routing setup](../../README.md#running-planner-and-validator-on-another-windows-laptop) in the root README.

## Versioned benchmark adapter

The [v3.2 benchmark package](benchmark_v32/README.md) contains the standalone v3.2 runner and the adapter used by current E4. The standalone commands require the original v3.2 inputs. E4 uses its own v3.3 admission setup.

## Offline algorithms and tests

`algorithms/` contains the paired benchmark, synthetic scenarios, plan serializer, and alternate RoutingModel solver. E4 uses the plan serializer with the shared production CP-SAT optimiser and independent validator. The Windows service continues to use the method registry in `backend.routing.planner.methods`.

```powershell
& $python -B -m experiments.routing_research.algorithms.benchmark --help
& $python -B -m unittest discover -s experiments/routing_research/algorithms/tests -t .
```

Run this research test suite alongside routing test discovery. The benchmark still requires the exact historical Phase A inputs checked by its source-preservation guard. Use the original checkout if that guard reports `PHASE_A_CHANGED`. The historical E4 snapshot retains the original Phase B import paths. Since 9 Dec 2026 the Phase A preservation record and the E4 snapshot are no longer in the working tree, so the Phase A guard and the snapshot guard test need `docs/` restored from commit `b759e646`; the current E4 verification (`run_e4.py --verify-active`) does not use them.

# E4 — Plan routes after donations are claimed

E4 gives three planners the same 100 scenarios and 500 admitted pickups. It compares how many pickups they serve and how far they drive when they serve the same tasks. E4 runs locally without PostgreSQL, Supabase, or a live road service.

| Method | Rule |
| --- | --- |
| Nearest-Next | Pick the nearest feasible next stop. |
| First Come, First Served (FCFS) | Pick the oldest feasible task first. |
| Proposed OR-Tools CP-SAT | Maximize the number of served tasks, then minimize road distance at that coverage. |

The older routing diagnostic admitted 483 tasks because it applied a synthetic listing expiry. Current E4 ignores that benchmark-only field for post-claim planning and admits 500. Claim leases, ownership, task status, pickup windows, capacity, route limits, depot return, and directed road connectivity still apply. See the [experiment plan](EXPERIMENT_PLAN.md).

## Official result

The official active E4 result is run `ac0a37ac5be0479da31a52f8b4012294` (29 Nov 2026). Check it with `run_e4.py --verify-active`. All result files are in `baseline/`, `or_tools_route_optimiser/result/` and `experiment_result/`.

Planning time per snapshot:

| Method | Median | Maximum |
| --- | --- | --- |
| OR-Tools CP-SAT (proposed) | 41.1 ms | 1087.6 ms |
| Nearest-Next | 1.75 ms | 5.0 ms |
| FCFS | 1.6 ms | 5.5 ms |

Planning times are wall-clock measurements and vary between runs, so the table above stays the official timing. The verification rerun `e4e2eac044204967804b4658d316f754` (9 Dec 2026, same Windows environment) recorded medians of 53.3 ms (CP-SAT), 1.6 ms (Nearest-Next) and 1.6 ms (FCFS). Its task counts, coverage, distances, statistics and every route plan were identical to the official run. An earlier run with identical route plans is kept in `results/4b03c152c6224c9fa5f3321fc8d31d78/`; older runs are in Git history.

## How to run

**1. Set up Python.** Install Windows x64 CPython **3.13.9**, then run these commands from the repository root in PowerShell. Dependency installation normally needs internet access.

~~~powershell
py -3.13 --version
py -3.13 -m venv .venv-e4
$e4Python = '.\.venv-e4\Scripts\python.exe'
& $e4Python -m pip install -r experiments/e4/requirements.txt
& $e4Python -m pip check
~~~

Check that the version command reports `Python 3.13.9`. Keep the shared [routing package](../../backend/routing/), the [routing research package](../routing_research/) and the [frozen dataset](../../benchmark%20dataset/dataset/) in the checkout. E4 imports `experiments/routing_research/benchmark_v32` and `algorithms/benchmark.py`, and its source fingerprints include eight files from that folder.

**2. Check the setup offline.** In a new shell, set `$e4Python` again using the line above.

~~~powershell
& $e4Python -B experiments/e4/run_e4.py --preflight-only
& $e4Python -B -m unittest discover -s experiments/e4/test_harness
~~~

Preflight should report 100 snapshots, 500 admitted tasks, and 50 snapshots each for one-vehicle and two-vehicle fleets. The tests cover admission, matched comparisons, and safe publication.

**3. Run the full experiment.** This command replaces the managed active results only after successful validation. In this repository those are the official results, so to check reproducibility without replacing them, run it in a separate copy of the repository and compare the outputs. It automatically runs Nearest-Next, FCFS, and CP-SAT, validates their routes, and generates the comparison. All outputs share one run ID.

~~~powershell
& $e4Python -B experiments/e4/run_e4.py
~~~

A successful run prints `Published E4 run`, the new run ID, and the manifest path. Work is staged under `experiments/e4/.work/`. Failed stages can hold diagnostics.

**4. Open the results.**

~~~powershell
Invoke-Item -LiteralPath 'experiments/e4/experiment_result/summary.md'
~~~

| Folder or file | What it contains |
| --- | --- |
| [baseline/1_nearest_next/](baseline/1_nearest_next/) | Nearest-Next scenario results, routes, and manifest |
| [baseline/2_fcfs/](baseline/2_fcfs/) | FCFS scenario results, routes, and manifest |
| [or_tools_route_optimiser/result/](or_tools_route_optimiser/result/) | Proposed planner's scenario results, routes, and manifest |
| [experiment_result/](experiment_result/) | Summary, metrics, comparison CSVs, figures, and active run manifest |

Read coverage across all snapshots first. Use the matched-task figures to compare distance on the same pickups.

**5. Verify the saved outputs offline.** After a successful run replaces the active results, check that the active manifest is marked `completed`, lists exactly the required artifacts, and records the matching SHA-256 hash for each artifact.

~~~powershell
& $e4Python -B experiments/e4/run_e4.py --verify-active
~~~

**6. Recover an interrupted publication.** Use recovery only if publication was interrupted. Recovery can modify active result files to restore the previous result set. Keep `.work/` intact until recovery and subsequent verification both succeed.

~~~powershell
& $e4Python -B experiments/e4/run_e4.py --recover-publication
& $e4Python -B experiments/e4/run_e4.py --verify-active
~~~

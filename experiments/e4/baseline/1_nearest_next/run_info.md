# Run information: Nearest-Next (baseline 1)

| Item | Value |
| --- | --- |
| Run ID | ac0a37ac5be0479da31a52f8b4012294 |
| Run at | 2026-11-29T15:41:44+08:00 |
| Scenarios | 100 ROUTE_PLANNING snapshots (sealed, shared by all E4 methods) |
| Method | its own plan_routes(): each vehicle in turn drives to the nearest pickup it can still fit and finish in time |
| Execution policy | ExecutionConfig(fixed_cost_weight=1.0, distance_cost_weight=1.0, deterministic_seconds_per_pass=0.25) |
| Settings | 240 minute route, 10 min per stop, 360 minute lease, fixed cost 5 + 1 per km |
| Validator | backend.routing.validator.validate_plan (independent recomputation) |
| Python | 3.13.9 |

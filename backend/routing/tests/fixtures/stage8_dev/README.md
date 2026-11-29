# Stage 8 DEV fixtures (relocated)

These files were relocated byte-for-byte from `docs/stage8/...` on 2026-11-29. Their sub-layout
`docs/stage8/...` is kept on purpose:
- `integration/review_package.py` and `functional-routing/run_readonly_graph_probe.ps1` locate
  files relative to their own position.
- `integration/package-manifest.json` records the paths as `docs/stage8/...`.

| File | Used by |
| --- | --- |
| `docs/stage8/stage-a/deployment-preparation/routing-initialization/pg_service.proposed.conf` | `backend/routing/database/native_connection.py` (DEV mode only, SHA-256 pinned `01882460…`); `tests/service/test_probe_launcher.py` |
| `docs/stage8/functional-routing/run_readonly_graph_probe.ps1` | `tests/service/test_probe_launcher.py`, `test_native_service_connection.py`, `test_password_transport_check.py` |
| `docs/stage8/integration/` | `tests/test_sql_package.py`, `tests/service/test_solver_invocation.py` |
| `docs/stage8/phase-c1/proposed_migration_v2.sql` | `integration/review_package.py` |

NEW KLSEL does not use these files: its worker profile is outside Git, in
`%LOCALAPPDATA%\GeoLockHubRoutingKLSEL`.

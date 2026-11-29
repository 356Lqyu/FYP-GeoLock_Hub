# supabase/tests

These are the current database tests. None of them connect to a live Supabase project unless
their own README says so explicitly.

| Folder / files | What it checks | How to run |
| --- | --- | --- |
| `pickup_time_rules/` | routing policy v3 pickup-time rules, the policy guard, rollback; SQL vs Python parity | `run_pickup_time_rules_local_test.sh` (disposable local PostgreSQL) |
| `every_item_photo/` | every donation item must have a photo | `run_every_item_photo.sh` |
| `item_level_donation_photos/` | item-level photos, readers, rollback; contains the local harness | `run_all.sh` |
| `donation_information_readers_isolated_test.*`, `reconciliation_inbox_listing_join_isolated_test.sql` | donation information readers; reconciliation inbox join | disposable local PostgreSQL |
| `*_contract_test.py` | static contracts on the claim, recovery, lifecycle, onboarding and photo RPCs | `python -m unittest <file>` from this folder |
| `*_readiness.sql`, `*_preflight.sql` | read-only checks used before earlier deployments | run read-only, with approval |

The DEV-era isolated tests (which needed OLD DEV, `docs/stage8` proposals or `review-only/`
packages) and their fixtures are in the external repository archive, under their original
paths and with SHA-256 manifests.

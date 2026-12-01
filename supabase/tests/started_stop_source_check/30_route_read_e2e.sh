#!/bin/bash
# App-level read (get_my_authorized_route) as the owning NGO, clock = started_at + 10 min.
# Usage: 30_route_read_e2e.sh <db>   Prints one line per stop.
set -euo pipefail
DB=$1; P="psql -h /tmp/pgfc -p 55434 -U postgres -d $DB -X -At -F|"
for row in $($P -c "select route_id||','||ngo_id||','||extract(epoch from started_at)::bigint from routing_private.bindings where closed_at is null order by route_id"); do
  IFS=, read -r route ngo started <<<"$row"
  echo $(( started + 600 - $(date +%s) )) > /tmp/pgfake/offset
  $P -c "SET request.jwt.claim.sub='$ngo'; SET request.jwt.claim.role='authenticated';
    SELECT left('$route',8), s->>'stop_order', s->>'source_type', s->>'task_status', coalesce(s->>'projection_reason','-'), s->>'projected_feasible', s->>'can_complete', coalesce(s->>'can_detach','-'), r->'remaining_projection'->>'feasible'
    FROM (SELECT public.get_my_authorized_route('$route') r) x, jsonb_array_elements(r->'stops') s ORDER BY (s->>'stop_order')::int;" | grep '|'
done
echo 0 > /tmp/pgfake/offset

"""SQL side of the shared parity cases: evaluate routing_private.permitted_pickup_interval
for every case in pickup_time_rule_cases.json and compare with the expected interval.
The Python side is backend/routing/tests/test_pickup_time_rules.py (same JSON file)."""
import json, subprocess, sys
from datetime import datetime
db, cases_path = sys.argv[1], sys.argv[2]
cases = json.load(open(cases_path))
lit = "'" + json.dumps(cases).replace("'", "''") + "'"
sql = ("select c->>'name', coalesce(routing_private.permitted_pickup_interval(c->'observation',(c->>'start')::timestamptz,"
       "(c->>'end')::timestamptz,(c->>'service_minutes')::numeric)::text,'') from jsonb_array_elements(" + lit + "::jsonb) c")
out = subprocess.run(['psql', '-h', '/tmp/pgip', '-p', '55433', '-U', 'postgres', '-d', db, '-XAt', '-F', '\t', '-c', sql],
                     capture_output=True, text=True, check=True).stdout.strip().split('\n')
bad = 0
for c, line in zip(cases, out):
    name, value = line.split('\t')
    assert name == c['name']
    got, exp = (json.loads(value) if value else None), c['expected']
    ok = (got is None and exp is None) or (got is not None and exp is not None and
          datetime.fromisoformat(got['start']) == datetime.fromisoformat(exp[0]) and
          datetime.fromisoformat(got['end']) == datetime.fromisoformat(exp[1]))
    bad += not ok
    print(('PASS ' if ok else 'FAIL ') + name)
print(f'SQL parity: {len(cases) - bad}/{len(cases)} cases match')
sys.exit(1 if bad or len(out) != len(cases) else 0)

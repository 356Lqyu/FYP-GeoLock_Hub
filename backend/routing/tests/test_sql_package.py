"""Static package checks complement actual isolated PostgreSQL execution."""
from pathlib import Path
import hashlib
import json
import re
import unittest

ROOT=Path(__file__).resolve().parents[3]
HERE=ROOT/'backend/routing/tests/fixtures/stage8_dev/docs/stage8/integration'
C1=HERE.parent/'phase-c1'/'proposed_migration_v2.sql'

# SHA-256 of the files as Git stores them (LF). Each is the CR-stripped form of the
# file recorded in package-manifest.json; the test below proves that link.
LF_SHA256={
    '001_authority_proposal.sql':'b24875647037481ab80f5d205c79f56e583952feb15c03308e4975f9ec5b747d',
    '002_publication_proposal.sql':'b01ce0ce3be66abfef755b81a73aa84dde8a57d8d27400af9ccd19e9b5ddd831',
    '003_pickup_enforcement_proposal.sql':'2252afca985a0359534f02e92c7a16970001c818fb73492fc05b0b25c5dc53b6',
}
C1_LF_SHA256='f599b4d9765b78f7b291dd2db8e1da478139e5637a463338339afcd191771a7b'


def _sha(data): return hashlib.sha256(data).hexdigest()


def _lf(data): return data.replace(b'\r\n',b'\n')


def _with_captured_dev_bodies(lf):
    """003 as build_legacy.py wrote it: LF text whose embedded legacy bodies keep the
    CRLF line endings captured from DEV (same transformation, computed in memory)."""
    evidence=json.loads((HERE/'dev-preparation-evidence.json').read_text())
    chunks=[]
    for name in ('start_pickup','complete_pickup'):
        source=next(r['definition'] for r in evidence['functions'] if r['name']==name)
        source=source.replace('FUNCTION public.'+name,'FUNCTION routing_private.legacy_'+name,1)
        source=source.replace("SET search_path TO 'public', 'extensions', 'pg_temp'","SET search_path TO 'pg_catalog', 'pg_temp'")
        source=source.replace("SET search_path TO 'pg_catalog', 'pg_temp'","SET search_path TO 'pg_catalog', 'pg_temp'\n SET timezone TO 'UTC'\n SET extra_float_digits TO '0'")
        chunks.append(source+';\n')
    prefix=lf.decode('utf-8').split('-- LEGACY_BODIES_AND_COMMIT')[0]
    return (prefix+'-- LEGACY_BODIES_AND_COMMIT\n'+'\n'.join(chunks)
            +'REVOKE ALL ON ALL FUNCTIONS IN SCHEMA routing_private FROM PUBLIC,anon,authenticated,service_role;\nCOMMIT;\n').encode('utf-8')


RECORDED_FORM={
    '001_authority_proposal.sql':lambda lf:lf.replace(b'\n',b'\r\n'),
    '002_publication_proposal.sql':lambda lf:lf,
    '003_pickup_enforcement_proposal.sql':_with_captured_dev_bodies,
}


class PackageTests(unittest.TestCase):
    def test_manifest_matches_and_c1_is_unchanged(self):
        """The review package and the inherited C1 migration match the frozen manifest.

        package-manifest.json was generated on Windows from files with mixed line endings
        (001 and C1 CRLF, 002 LF, 003 LF with CRLF inside the embedded DEV bodies). Git
        stores all of them as LF, so no checkout reproduces those raw bytes on any OS.
        The test pins the stored content, proves the manifest's raw hashes are exactly the
        recorded line-ending form of that same content, and repeats the manifest's
        structural checks. The manifest and fixtures themselves are unchanged.
        """
        manifest=json.loads((HERE/'package-manifest.json').read_text())
        self.assertEqual(manifest['project_ref'],'rcgyuwiidqvrgbxswhqj')
        self.assertEqual(manifest['status'],'REVIEW_ONLY_NOT_AUTHORIZED_FOR_DEPLOYMENT')
        c1=_lf(C1.read_bytes())
        self.assertNotIn(b'\r',c1)
        self.assertEqual(_sha(c1),C1_LF_SHA256)
        self.assertEqual(_sha(c1.replace(b'\n',b'\r\n')),manifest['inherited_c1_sha256'])
        names=[Path(entry['path'].replace('\\','/')).name for entry in manifest['files']]
        self.assertEqual(names,list(LF_SHA256))
        for entry,name in zip(manifest['files'],names):
            data=_lf((HERE/name).read_bytes())
            self.assertNotIn(b'\r',data,name)
            self.assertEqual(_sha(data),LF_SHA256[name],name)
            recorded=RECORDED_FORM[name](data)
            self.assertEqual(_lf(recorded),data,name)
            self.assertEqual(_sha(recorded),entry['sha256'],name)
            sql=data.decode('utf-8')
            self.assertEqual(len(re.findall(r'^BEGIN;',sql,re.M)),1,name)
            self.assertTrue(sql.rstrip().endswith('COMMIT;'),name)
            self.assertIsNone(re.search(r'\b(CONCURRENTLY|VACUUM|ALTER SYSTEM|CREATE DATABASE)\b',sql),name)
            self.assertEqual(re.findall(r'CREATE (?:OR REPLACE )?FUNCTION\s+([\w.]+)\(',sql),entry['functions'],name)
            self.assertEqual(re.findall(r'CREATE TABLE\s+([\w.]+)\(',sql),entry['tables'],name)
            self.assertEqual(re.findall(r'CREATE (?:UNIQUE )?INDEX\s+(\w+)',sql),entry['indexes'],name)

    def test_only_three_existing_public_functions_are_replaced(self):
        import re
        sql='\n'.join(p.read_text() for p in HERE.glob('00*.sql'))
        self.assertEqual(set(re.findall(r'CREATE OR REPLACE FUNCTION public\.(\w+)',sql)),{'start_pickup','complete_pickup','assign_task_to_route'})

    def test_permit_is_internal_not_a_caller_guc(self):
        sql=(HERE/'003_pickup_enforcement_proposal.sql').read_text()
        self.assertIn('dispatch_xid=pg_current_xact_id()',sql)
        self.assertNotIn('set_config(',sql)
        self.assertIn('LOCK TABLE public.pickup_tasks IN SHARE ROW EXCLUSIVE MODE',sql)

    def test_publication_cannot_activate_before_cutover(self):
        self.assertIn('DISPATCH_CUTOVER_REQUIRED_BEFORE_AUTHORIZATION',(HERE/'002_publication_proposal.sql').read_text())

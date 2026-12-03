"""Small authenticated routing API (DEV by default; GEOLOCK_ENVIRONMENT selects another).
Default startup is disabled and performs no DB I/O."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import argparse
import hashlib
import json
import os
import secrets
import ssl
import threading
from datetime import datetime,timezone

from ..contract import ContractError
from .errors import WorkerError, check
from ..road_network.graph_cache import GraphCache
from .journal import Journal
from .planner_service import RoutingWorker
from .exact_pilot import ExactRouteWorkflow
from ..database.supabase_rpc import DEV, RoleRpc, SupabaseAuth, encode, uuid
from .safe_failure import safe_failure
from ..environment import active as active_environment
from .validator_service import Validator, RemoteValidator


_CONTRACT_FIELDS = {
    'INVALID_ROUTE_HORIZON': 'vehicle.max_route_duration_min',
    'INVALID_VEHICLE_CAPACITY': 'vehicle.payload_capacity_kg',
    'INVALID_VEHICLE_PRECISION': 'vehicle',
    'UNSUPPORTED_LEASE_ADMISSION': 'policy.lease_admission',
    'UNSUPPORTED_PICKUP_TIME_RULE': 'policy.pickup_time_rule',
    'UNSEALED_OR_WRONG_MATRIX': 'matrix',
    'OPERATIONAL_MATRIX_REQUIRED': 'matrix',
    'INPUT_DIGEST_MISMATCH': 'snapshot',
    'INVALID_SOLVER_RESULT': 'plan',
    'INDEPENDENT_VALIDATION_FAILED': 'plan',
    'INVALID_SOLVER_AUTHORITY': 'plan',
}
_OUTPUT_CONSTRAINTS = {
    'INVALID_SOLVER_RESULT', 'INDEPENDENT_VALIDATION_FAILED', 'INVALID_SOLVER_AUTHORITY',
}


def _public_contract_failure(error):
    # Messages and raw paths can echo untrusted values. Emit only fixed labels.
    stage = error.validation_stage
    if stage == 'evaluate_plans' and error.code in _OUTPUT_CONSTRAINTS:
        stage = 'validate_solver_output'
    if stage not in ('prepare_planning_input', 'evaluate_plans', 'validate_solver_output'):
        stage = 'worker_contract'
    detail = dict(category='ROUTING_CONTRACT', validation_stage=stage,
                  validation_code='UNCLASSIFIED_CONTRACT_ERROR')
    field = _CONTRACT_FIELDS.get(error.code)
    if field is not None:
        detail.update(validation_code=error.code, field=field)
    return detail


def request_event(value):
    # Fixed stage/error labels and UUIDs only. Never log headers, payloads or DSNs.
    safe={k:value[k] for k in ('stage','http_status','error_code','exception_type','role','rpc_phase',
                              'category','validation_stage','validation_code','field') if k in value}
    code=value.get('sqlstate')
    if isinstance(code,str) and len(code)==5 and code.isalnum():safe['sqlstate']=code
    # Fixed classification labels from safe_failure only; never raw error text.
    domain=value.get('failure_domain')
    if isinstance(domain,str) and domain.replace('_','').isalnum() and domain.isupper() and len(domain)<=60:
        safe['failure_domain']=domain
    markers=value.get('markers')
    if isinstance(markers,list) and all(isinstance(m,str) and m.endswith('_MARKER') and m.replace('_','').isalnum() and m.isupper() for m in markers):
        safe['markers']=markers
    for key in ('request_id','snapshot_id'):
        try:safe[key]=uuid(value[key])
        except (KeyError,WorkerError):pass
    try:print(encode(dict(event='routing_request',at=datetime.now(timezone.utc).isoformat(),**safe)),flush=True)
    except OSError:pass # Diagnostic output must not change transaction outcomes.


def body_json(raw):
    def pairs(items):
        result={}
        for k,v in items:
            check(k not in result,'DUPLICATE_REQUEST_FIELD',400); result[k]=v
        return result
    try:
        return json.loads(raw,object_pairs_hook=pairs,parse_constant=lambda _: (_ for _ in ()).throw(ValueError()))
    except WorkerError: raise
    except Exception: raise WorkerError('INVALID_JSON',400) from None


class Application:
    def __init__(self, *, auth=None, worker=None, validator=None, validator_token=None, active=False, combined_enabled=False, exact_enabled=False, project_ref=DEV):
        self.auth,self.worker,self.validator=auth,worker,validator
        self.project_ref=project_ref
        self._validator_token=validator_token
        self.active=active
        self.combined_enabled=combined_enabled
        self.exact_enabled=exact_enabled
        self._slots=threading.BoundedSemaphore(1)
        # Set only by verify_database_roles() before serving; reported by /health.
        self.database_verified=False

    def database_roles(self):
        """Every database login this process needs: (role, RoleRpc)."""
        if not self.active: return []
        if self.validator is not None: return [('geolock_validator',self.validator.rpc)]
        if self.worker is None: return []
        return [('geolock_planner',self.worker.planner),('geolock_graph_worker',self.worker.graph.rpc)]

    def health(self):
        """Lightweight: no database I/O per request; reports the startup check only."""
        return {'status':'ACTIVE' if self.active else 'DISABLED','project_ref':self.project_ref,
                'database_verified_at_start':self.database_verified is True}

    def dispatch(self,path,bearer,body):
        check(self.active,'WORKER_NOT_ACTIVATED',503)
        check(isinstance(body,dict),'INVALID_REQUEST',400)
        if self.validator is not None:
            check(path=='/v1/validate','NOT_FOUND',404)
            check(type(bearer) is str and type(self._validator_token) is str
                  and secrets.compare_digest(bearer,'Bearer '+self._validator_token),'VALIDATOR_AUTHENTICATION_REQUIRED',401)
            check(set(body)=={'candidate_id','snapshot_id','ngo_id'},'INVALID_REQUEST_FIELDS',400)
            return self.validator.validate(body['candidate_id'],body['snapshot_id'],body['ngo_id'])
        check(path in ('/v1/plan','/v1/authorize','/v1/planning-result','/v1/plan-and-authorize',
                      '/v1/authorization-result','/v1/authorization-capabilities',
                      '/v1/exact-route-plan','/v1/exact-route-authorize'),'NOT_FOUND',404)
        # Supabase validates the actual token; unverified JWT claims are unused.
        request_event(dict(stage='verify_ngo_jwt',**{k:body[k] for k in ('request_id','snapshot_id') if k in body}))
        session=self.auth.verify(bearer)
        request_event(dict(stage='ngo_authenticated',**{k:body[k] for k in ('request_id','snapshot_id') if k in body}))
        if path in ('/v1/exact-route-plan','/v1/exact-route-authorize'):
            check(self.exact_enabled,'EXACT_WORKFLOW_DISABLED',503)
            check(set(body)=={'request_id','scope'},'INVALID_REQUEST_FIELDS',400)
            uuid(body['request_id'])
            if not self._slots.acquire(blocking=False): raise WorkerError('WORKER_BUSY_RETRY_SAME_REQUEST',429,True)
            try:
                exact=ExactRouteWorkflow(self.worker)
                action=exact.plan if path=='/v1/exact-route-plan' else exact.authorize
                return action(session,body['request_id'],body['scope'])
            finally: self._slots.release()
        if path=='/v1/authorization-capabilities':
            check(set(body)=={'request_id'},'INVALID_REQUEST_FIELDS',400)
            return dict(self.worker.automatic_authorization_capabilities(session,body['request_id']),
                        combined_generation_enabled=self.combined_enabled,
                        exact_staged_enabled=self.exact_enabled)
        if path=='/v1/authorize':
            check(set(body)=={'request_id','candidate_id','departure_at'},'INVALID_REQUEST_FIELDS',400)
            return self.worker.authorize(session,body['request_id'],body['candidate_id'],body['departure_at'])
        expected={'request_id','snapshot_id','authorize_on_success'} if path=='/v1/plan-and-authorize' else {'request_id','snapshot_id'}
        check(set(body)==expected,'INVALID_REQUEST_FIELDS',400)
        if path=='/v1/plan-and-authorize':
            check(body['authorize_on_success'] is True,'EXPLICIT_AUTHORIZATION_INTENT_REQUIRED',400)
            check(self.combined_enabled,'COMBINED_WORKFLOW_DISABLED',503)
        uuid(body['request_id']);uuid(body['snapshot_id'])
        if path=='/v1/planning-result':
            return self.worker.saved_result(session,body['snapshot_id'],body['request_id'])
        if path=='/v1/authorization-result':
            return self.worker.authorization_result(session,body['snapshot_id'],body['request_id'])
        if not self._slots.acquire(blocking=False): raise WorkerError('WORKER_BUSY_RETRY_SAME_REQUEST',429,True)
        try:
            action=self.worker.plan_and_authorize if path=='/v1/plan-and-authorize' else self.worker.plan
            return action(session,body['snapshot_id'],body['request_id'])
        finally: self._slots.release()


def verify_database_roles(app, *, emit=print):
    """Startup gate: log in once with every required worker role before serving.

    Runs RoleRpc.now() (SET LOCAL ROLE, login safety check, SELECT clock_timestamp())
    with no writes. On failure, emits fixed labels only and raises; the server is
    never created and ACTIVE is never printed.
    """
    for role,rpc in app.database_roles():
        captured={}
        previous=getattr(rpc,'failure_observer',None)
        def observe(error,phase,captured=captured,previous=previous):
            captured.update(safe_failure(error,phase))
            if previous:
                try:previous(error,phase)
                except Exception:pass
        rpc.failure_observer=observe
        try:
            rpc.now()
        except WorkerError as error:
            failure={k:captured[k] for k in ('failed_operation','failure_domain','markers','sqlstate') if k in captured}
            emit(encode({'status':'DATABASE_VERIFICATION_FAILED','role':role,'error_code':error.code,'failure':failure,
                         'project_ref':app.project_ref,'serving':False}))
            raise WorkerError('DATABASE_VERIFICATION_FAILED',503) from None
        finally:
            rpc.failure_observer=previous
    app.database_verified=bool(app.database_roles())
    return app.database_verified


def isolated_state_root(value, environment):
    """Non-DEV environments: an explicit state folder stamped with its environment.

    Refuses a folder already used by another environment (its journal or graph cache),
    so DEV's journal and DEV's graph cache are never reused by another project."""
    check(bool(value) and Path(value).is_absolute(),'ENVIRONMENT_STATE_DIRECTORY_REQUIRED',503)
    root=Path(value);marker=root/'environment.json'
    identity={'environment':environment.name,'project_ref':environment.project_ref,'graph_id':environment.graph_id}
    if marker.exists():
        try:recorded=json.loads(marker.read_text(encoding='utf-8'))
        except ValueError:recorded=None
        check(recorded==identity,'STATE_DIRECTORY_BELONGS_TO_ANOTHER_ENVIRONMENT',503)
    else:
        check(not any((root/name).exists() for name in ('journal','graphs')),'STATE_DIRECTORY_BELONGS_TO_ANOTHER_ENVIRONMENT',503)
        root.mkdir(parents=True,exist_ok=True)
        marker.write_text(json.dumps(identity,sort_keys=True)+'\n',encoding='utf-8')
    return root


def application_from_env(mode, env=os.environ, *, rpc_factory=RoleRpc):
    # Import/startup alone cannot write to any project. An operator must explicitly
    # activate after deployment approval and provision scoped credentials.
    try:environment=active_environment(env)
    except ValueError:raise WorkerError('UNKNOWN_GEOLOCK_ENVIRONMENT',503) from None
    if env.get('GEOLOCK_ROUTING_ALLOW_DEV_WRITES')!='APPROVED':
        return Application(active=False,project_ref=environment.project_ref)
    check(bool(env.get('GEOLOCK_ROUTING_ACTIVATION_REF','').strip()),'ACTIVATION_RECEIPT_REQUIRED',503)
    check(env.get('GEOLOCK_PROJECT_REF')==environment.project_ref,
          'DEV_PROJECT_REQUIRED' if environment.is_dev else 'ENVIRONMENT_PROJECT_REQUIRED',503)
    try:
        def runtime_rpc(dsn,role):
            rpc=rpc_factory(dsn,role)
            def observe(error,phase):
                labels=safe_failure(error,phase)
                request_event(dict(stage='rpc_failed',role=role,rpc_phase=phase,exception_type=type(error).__name__,
                    sqlstate=getattr(error,'sqlstate',None),failure_domain=labels['failure_domain'],markers=labels['markers']))
            rpc.failure_observer=observe
            return rpc
        age=int(env.get('GEOLOCK_MAX_SNAPSHOT_AGE_SECONDS','300'))
        check(1<=age<=1800,'INVALID_FRESHNESS_LIMIT',503)
        token=env['GEOLOCK_VALIDATOR_TOKEN'];check(len(token)>=32,'VALIDATOR_SECRET_REQUIRED',503)
        if mode=='validator':
            dsn=env['GEOLOCK_VALIDATOR_DSN'];RoleRpc.validate_dsn(dsn)
            return Application(validator=Validator(runtime_rpc(dsn,'geolock_validator'),max_age_seconds=age),validator_token=token,active=True,
                               project_ref=environment.project_ref)
        gd,pd=env['GEOLOCK_GRAPH_DSN'],env['GEOLOCK_PLANNER_DSN']
        RoleRpc.validate_dsn(gd);RoleRpc.validate_dsn(pd)
        check(gd!=pd,'SEPARATE_DATABASE_LOGINS_REQUIRED',503)
        if environment.is_dev:
            root=Path(env.get('GEOLOCK_WORKER_STATE',str(Path(__file__).parent/'.state')))
            graph=GraphCache(runtime_rpc(gd,'geolock_graph_worker'),env['GEOLOCK_GRAPH_ID'],root/'graphs')
        else:
            check(env.get('GEOLOCK_GRAPH_ID')==environment.graph_id,'ENVIRONMENT_GRAPH_ID_MISMATCH',503)
            root=isolated_state_root(env.get('GEOLOCK_WORKER_STATE'),environment)
            graph=GraphCache(runtime_rpc(gd,'geolock_graph_worker'),environment.graph_id,root/'graphs',
                             expected=environment.graph_manifest())
        worker=RoutingWorker(runtime_rpc(pd,'geolock_planner'),graph,
            RemoteValidator(env['GEOLOCK_VALIDATOR_URL'],token),Journal(root/'journal'),max_age_seconds=age,observe=request_event)
        return Application(auth=SupabaseAuth(env['GEOLOCK_SUPABASE_PUBLISHABLE_KEY'],base=environment.supabase_url),worker=worker,active=True,
                           combined_enabled=env.get('GEOLOCK_COMBINED_ROUTE_ENABLED')=='APPROVED',
                           exact_enabled=env.get('GEOLOCK_EXACT_ROUTE_ENABLED')=='APPROVED',
                           project_ref=environment.project_ref)
    except WorkerError: raise
    except Exception: raise WorkerError('MISSING_OR_INVALID_WORKER_CONFIGURATION',503) from None


def make_handler(app, *, origins=()):
    class Handler(BaseHTTPRequestHandler):
        server_version='GeoLockRouting/1'
        def log_message(self,*args): pass  # never log JWTs, query strings or payloads
        def _send(self,status,value):
            raw=encode(value).encode()
            self.send_response(status)
            self.send_header('Content-Type','application/json')
            self.send_header('Cache-Control','no-store')
            self.send_header('Content-Length',str(len(raw)))
            self.send_header('Connection','close')
            origin=self.headers.get('Origin')
            if origin in origins: self.send_header('Access-Control-Allow-Origin',origin);self.send_header('Vary','Origin')
            self.end_headers();self.wfile.write(raw)
        def do_GET(self):
            self._send(200 if self.path=='/health' else 404,
              app.health() if self.path=='/health' else {'error':{'code':'NOT_FOUND'}})
        def do_OPTIONS(self):
            if self.headers.get('Origin') not in origins:
                self._send(403,{'error':{'code':'ORIGIN_NOT_ALLOWED'}});return
            self.send_response(204)
            self.send_header('Access-Control-Allow-Origin',self.headers['Origin'])
            self.send_header('Access-Control-Allow-Methods','POST, OPTIONS')
            self.send_header('Access-Control-Allow-Headers','Authorization, Content-Type')
            self.end_headers()
        def do_POST(self):
            correlation={}
            try:
                self.connection.settimeout(150)
                origin=self.headers.get('Origin')
                check(origin is None or origin in origins,'ORIGIN_NOT_ALLOWED',403)
                check(self.headers.get_content_type()=='application/json','JSON_CONTENT_TYPE_REQUIRED',415)
                check(self.headers.get('Transfer-Encoding') is None,'CHUNKED_REQUEST_NOT_SUPPORTED',400)
                n=int(self.headers.get('Content-Length','0'));check(0<n<=4096,'REQUEST_TOO_LARGE',413)
                check(len(self.headers.get_all('Authorization',[]))==1,'AUTHENTICATION_REQUIRED',401)
                body=body_json(self.rfile.read(n))
                if isinstance(body,dict):correlation={k:body[k] for k in ('request_id','snapshot_id') if k in body}
                request_event(dict(correlation,stage='http_received'))
                value=app.dispatch(self.path,self.headers.get('Authorization'),body)
                request_event(dict(correlation,stage='http_response',http_status=200))
                self._send(200,value)
            except WorkerError as e:
                request_event(dict(correlation,stage='http_rejected',http_status=e.status,error_code=e.code))
                self._send(e.status,{'error':{'code':e.code,'retryable':e.retryable},'dispatch_authority_issued':False})
            except ContractError as error:
                diagnostic = _public_contract_failure(error)
                code = 'ROUTING_INPUT_OR_OUTPUT_INVALID'
                request_event(dict(correlation, stage='http_rejected', http_status=422,
                                   error_code=code, **diagnostic))
                self._send(422, {'error': {'code': code, 'diagnostic': diagnostic},
                                 'dispatch_authority_issued': False})
            except Exception as error:
                request_event(dict(correlation,stage='http_failed',http_status=500,exception_type=type(error).__name__))
                self._send(500,{'error':{'code':'WORKER_REQUEST_FAILED'},'dispatch_authority_issued':False})
    return Handler


def main(*,rpc_factory=RoleRpc):
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mode',choices=('planner','validator'),default='planner')
    parser.add_argument('--host',default='127.0.0.1')
    parser.add_argument('--port',type=int)
    parser.add_argument('--check-config',action='store_true',help='No network calls or server startup')
    parser.add_argument('--warm-graph',action='store_true',help='Cache the existing frozen graph through read-only RPCs; no server startup')
    args=parser.parse_args()
    try:
        app=application_from_env(args.mode,rpc_factory=rpc_factory)
        if args.check_config:
            print(encode({'mode':args.mode,'project_ref':app.project_ref,'status':'CONFIGURED_NOT_CONNECTED' if app.active else 'DISABLED'}));return
        if args.warm_graph:
            check(app.active and app.worker is not None,'ACTIVATED_PLANNER_REQUIRED',503)
            manifest,nodes,edges=app.worker.graph.load()
            print(encode({'graph_export_cached':True,'node_count':len(nodes),'edge_count':len(edges)}));return
        cert,key=os.environ.get('GEOLOCK_TLS_CERT'),os.environ.get('GEOLOCK_TLS_KEY')
        check(args.host in ('127.0.0.1','localhost','::1') or bool(cert and key),'TLS_REQUIRED_FOR_EXTERNAL_BIND',503)
        origins=tuple(filter(None,os.environ.get('GEOLOCK_CORS_ORIGINS','').split(',')))
        check('*' not in origins,'EXPLICIT_CORS_ORIGINS_REQUIRED',503)
        # Never serve (or print ACTIVE) unless every required database login works.
        if app.active: verify_database_roles(app)
        server=ThreadingHTTPServer((args.host,args.port or (8788 if args.mode=='validator' else 8787)),make_handler(app,origins=origins))
        server.daemon_threads=True
        if cert and key:
            context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);context.minimum_version=ssl.TLSVersion.TLSv1_2
            context.load_cert_chain(cert,key);server.socket=context.wrap_socket(server.socket,server_side=True)
        print(encode({'mode':args.mode,'status':'ACTIVE' if app.active else 'DISABLED','project_ref':app.project_ref}),flush=True)
        try: server.serve_forever()
        finally: server.server_close()
    except WorkerError as e:
        parser.exit(2,e.code+'\n')


if __name__=='__main__': main()

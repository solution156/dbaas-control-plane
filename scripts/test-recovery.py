#!/usr/bin/env python3
"""No site arguments. Only creates/destroys two private PG17 containers by returned ID; no published ports."""
import datetime, hashlib,json,os,pathlib,re,subprocess as sp,sys,tempfile,time,uuid,shutil
P=pathlib.Path; ROOT=P(__file__).resolve().parents[1];OPS=P(os.environ.get('DBAAS_FIXTURE_OPS_DIR',ROOT/'ops')).resolve();IMG=os.environ.get('POSTGRES_TEST_IMAGE','');os.umask(0o077)
if os.environ.get('DOCKER_HOST') or not re.fullmatch(r'.+@sha256:[0-9a-f]{64}',IMG):sys.exit('local Docker + pinned cached image required')
def cmd(args,data=None,ok=True,env=None):
    z=sp.run(args,input=data,stdout=sp.PIPE,stderr=sp.PIPE,env=env)
    if (z.returncode==0)!=ok:raise RuntimeError(str(args[0])+': '+z.stderr.decode(errors='replace')[-550:])
    return z.stdout
if not cmd(['docker','context','inspect','--format','{{.Endpoints.docker.Host}}']).strip().startswith(b'unix://'):sys.exit('local Unix Docker endpoint required')
roles='CREATE ROLE dbaas_api LOGIN; CREATE ROLE dbaas_worker LOGIN; CREATE ROLE dbaas_backup_writer; CREATE ROLE dbaas_restore_operator; CREATE ROLE fixture_backup LOGIN IN ROLE dbaas_backup_writer; CREATE ROLE fixture_recover LOGIN IN ROLE dbaas_restore_operator; CREATE ROLE app_reader LOGIN; CREATE ROLE fixture_dbowner LOGIN;'
P1='10000000-0000-4000-8000-000000000001';I1='40000000-0000-4000-8000-000000000001';I2='40000000-0000-4000-8000-000000000002';I3='40000000-0000-4000-8000-000000000003';CL='20000000-0000-4000-8000-000000000001';point=str(uuid.uuid4());active=[]
def start(sock):
    sock.mkdir();cid=cmd(['docker','run','--rm','-d','--pull','never','--network','none','--tmpfs','/var/lib/postgresql/data:rw,nosuid,nodev,size=256m','--mount',f'type=bind,src={sock},dst=/var/run/postgresql','-e','POSTGRES_HOST_AUTH_METHOD=trust',IMG,'-c','listen_addresses=']).decode().strip();active.append(cid)
    for _ in range(80):
        if not sp.run(['docker','exec',cid,'sh','-c','test "$(cat /proc/1/comm)" = postgres && pg_isready -q -U postgres'],stdout=sp.DEVNULL,stderr=sp.DEVNULL).returncode:break
        time.sleep(.5)
    else:raise RuntimeError('PG startup timeout')
    assert sql(cid,'SHOW server_version_num').startswith(b'17');sql(cid,roles);return cid

def tool(cid,args,data=None,ok=True):return cmd(['docker','exec','-i',cid,*args],data,ok)
def sql(cid,q,db='postgres',user='postgres',args=(),ok=True):return tool(cid,['psql','-XAtq','-v','ON_ERROR_STOP=1','-U',user,'-d',db,*args],q.encode() if isinstance(q,str) else q,ok).strip()
def stop(cid):cmd(['docker','stop',cid]);active.remove(cid)
def fixed_spec():return {'componentSpecs':[{'name':'postgresql','replicas':1}],'terminationPolicy':'DoNotTerminate'}
def observed(i,uid,ns):
    spec=fixed_spec();return {'apiVersion':'apps.kubeblocks.io/v1','kind':'Cluster','metadata':{'name':'db-'+i,'namespace':ns,'uid':uid,'generation':1,'labels':{'dbaas.platform/instance':i},'annotations':{'dbaas.platform/intent-sha256':hashlib.sha256(json.dumps(spec,separators=(',',':'),sort_keys=True).encode()).hexdigest()}},'spec':spec,'status':{'phase':'Running','observedGeneration':1}}
def go(t):
    src=start(t/'src');dst=start(t/'dst');sql(src,'CREATE DATABASE meta; CREATE DATABASE app OWNER fixture_dbowner;');sql(dst,'CREATE DATABASE restored_meta; CREATE DATABASE new_app OWNER fixture_dbowner;');objs=[observed(I1,'fixture-uid-alice','fixture-db-a'),observed(I2,'fixture-uid-bob','fixture-db-b')];(t/'remote.json').write_text(json.dumps(objs[0]));(t/'observed.json').write_text(json.dumps({'items':objs}));
    for f in ['migrations/001_foundation.sql','tests/fixtures/seed.sql','tests/fixtures/legacy-instances.sql']:sql(src,(ROOT/f).read_bytes(),'meta')
    sql(src,b"CREATE TEMP TABLE wp2_domain_map(tenant_id uuid PRIMARY KEY,domain_id uuid NOT NULL,domain_name text NOT NULL);INSERT INTO wp2_domain_map SELECT id,'71000000-0000-4000-8000-000000000001','fixture-domain' FROM dbaas.tenants;"+(ROOT/'migrations/002_product_foundation.sql').read_bytes(),'meta');
    for f in ['migrations/003_catalog_access.sql','migrations/004_supervised_recovery.sql','tests/fixtures/protection-contract.sql']:sql(src,(ROOT/f).read_bytes(),'meta')
    sql(src,f"INSERT INTO dbaas.protection_grants VALUES ('{P1}','fixture_backup','backup'),('{P1}','fixture_recover','restore');",'meta');health=lambda:json.loads(sql(src,(OPS/'protection-health.sql').read_bytes(),'meta',args=['-v','max_backup_age_seconds=3600']));assert health()['unprotected']==1 and health()['blocked']==1
    marker=str(uuid.uuid4());sql(src,f"CREATE TABLE marker(id text PRIMARY KEY);INSERT INTO marker VALUES ('{marker}');GRANT SELECT ON marker TO app_reader;",'app','fixture_dbowner');snapshot=time.monotonic();saved=tool(src,['pg_dump','-U','fixture_dbowner','-d','app','-Fc']);(t/'data.dump').write_bytes(saved)
    cmd(['openssl','req','-x509','-newkey','rsa:3072','-nodes','-days','1','-subj','/CN=fixture','-keyout',t/'escrow','-out',t/'recipient']);cmd(['openssl','genpkey','-algorithm','ED25519','-out',t/'sign']);cmd(['openssl','pkey','-pubout','-in',t/'sign','-out',t/'pub']);protect=[sys.executable,str(OPS/'recovery.py')];cmd([*protect,'seal',t/'data.dump',t/'bundle',t/'recipient',t/'sign',P1,I1,point]);(t/'data.dump').unlink();(t/'sign').unlink();del saved
    digest=hashlib.sha256((t/'bundle/manifest.json').read_bytes()).hexdigest();sql(src,f"SELECT dbaas.register_backup('{point}','{I1}','{digest}',now()+interval '1 day')",'meta','fixture_backup');assert health()['unprotected']==0
    meta_point=str(uuid.uuid4());meta_src=str(uuid.uuid4());meta_target=str(uuid.uuid4());meta_scope=str(uuid.uuid4());(t/'meta.dump').write_bytes(tool(src,['pg_dump','-U','postgres','-Fc','meta']));cmd(['openssl','genpkey','-algorithm','ED25519','-out',t/'meta-sign']);cmd(['openssl','pkey','-pubout','-in',t/'meta-sign','-out',t/'meta-pub']);cmd([*protect,'seal',t/'meta.dump',t/'meta-bundle',t/'recipient',t/'meta-sign',meta_scope,meta_src,meta_point]);(t/'meta.dump').unlink();sql(src,"INSERT INTO marker VALUES ('written-after-backup')",'app','fixture_dbowner');loss=time.monotonic();stop(src)
    # Decryption uses the escrowed key on the recovery side, not source DB credentials.
    cmd([*protect,'open',t/'meta-bundle',t/'meta-recovered',t/'escrow',t/'meta-pub',meta_scope,meta_src,meta_point,meta_target]);tool(dst,['pg_restore','-U','postgres','--single-transaction','--exit-on-error','-d','restored_meta'],(t/'meta-recovered').read_bytes());sql(dst,(ROOT/'tests/fixtures/verify-legacy.sql').read_bytes(),'restored_meta');inv=sql(dst,(OPS/'placement-inventory.sql').read_bytes(),'restored_meta',args=['-v','cluster_id='+CL]);(t/'meta.json').write_bytes(inv);compare=[sys.executable,str(OPS/'compare-inventory.py'),t/'meta.json',t/'observed.json'];cmd(compare);(t/'bad.json').write_text(json.dumps({'items':[objs[0]]}));cmd([*compare[:-1],t/'bad.json'],ok=False)
    z=cmd(['go','test','-v','-race','-count=1','-tags','recovery','./internal/integration','-run','^TestReadoption$'],env={**os.environ,'WP4_SOCKET':str(t/'dst'),'WP4_SURVIVING_RESOURCE':str(t/'remote.json')});assert b'--- PASS: TestReadoption' in z
    # Fresh target registered through equivalent metadata hooks; never reuse the source DB.
    sql(dst,(ROOT/'tests/fixtures/recovery-target.sql').read_bytes(),'restored_meta');ticket=sql(dst,f"SELECT dbaas.authorize_restore('{point}','{I3}')",'restored_meta','fixture_recover');uuid.UUID(ticket.decode());plan=sql(dst,f"SELECT row_to_json(x) FROM dbaas.restore_plan('{ticket.decode()}') x",'restored_meta','fixture_recover');assert json.loads(plan)==dict(project=P1,source=I1,backup=point,target=I3,digest=digest);sql(dst,f"SELECT dbaas.authorize_restore('{point}','{I1}')",'restored_meta','fixture_recover',ok=False);sql(dst,f"SELECT dbaas.authorize_restore('{point}','{I2}')",'restored_meta','fixture_recover',ok=False)
    (t/'wrong.json').write_text(json.dumps({**json.loads(plan),'digest':'b'*64}));cmd([sys.executable,OPS/'open-ticket.py',t/'wrong.json',t/'bundle',t/'clear',t/'escrow',t/'pub'],ok=False);assert not (t/'clear').exists();(t/'approved.json').write_bytes(plan);cmd([sys.executable,OPS/'open-ticket.py',t/'approved.json',t/'bundle',t/'clear',t/'escrow',t/'pub']);preflight=lambda ok:sql(dst,(OPS/'empty-target.sql').read_bytes(),'new_app','fixture_dbowner',args=['-v','target_db=new_app','-v','restore_role=fixture_dbowner'],ok=ok);preflight(True);tool(dst,['pg_restore','--single-transaction','--exit-on-error','--no-owner','-U','fixture_dbowner','-d','new_app'],(t/'clear').read_bytes());preflight(False);assert sql(dst,'SELECT id FROM marker','new_app','app_reader').decode()==marker;assert sql(dst,"SELECT rolsuper FROM pg_roles WHERE rolname=current_user",'new_app','app_reader')==b'f';assert sql(dst,"SELECT count(*) FROM dbaas.access_audit WHERE action='restore_authorized'",'restored_meta')==b'1'
    print(json.dumps(dict(result='PASS',postgresMajor=17,scope='disposable logical restore; mock runtime',lostAfterSnapshotMarkers=1,recoveredMarkers=1,fixtureRPOSeconds=round(loss-snapshot,3),fixtureRTOSeconds=round(time.monotonic()-loss,3),sameUIDReads=1,runtimeWrites=0,sourceStopped=True,pitr=False)))
if __name__=='__main__':
    os.chdir(ROOT)
    with tempfile.TemporaryDirectory(prefix='wp4.') as tmp:
        try:go(P(tmp))
        finally:
            for c in active[:]:stop(c)

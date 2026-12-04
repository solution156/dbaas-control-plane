#!/usr/bin/env python3
"""Offline, after an authorized recovery login obtains the plan directly from metadata (not from bundle storage)."""
import argparse,hashlib,json,os,pathlib,re,subprocess,sys,uuid
p=argparse.ArgumentParser(description=__doc__)
for n in ('plan','bundle','output','private_key','verify_key'):p.add_argument(n,type=pathlib.Path)
a=p.parse_args();os.umask(0o077)
try:
    plan=json.loads(a.plan.read_text()); m=a.bundle/'manifest.json'; expected=plan['digest']; ids=[str(uuid.UUID(plan[k])) for k in ('project','source','backup','target')]
    if len(set(ids))!=4 or not re.fullmatch('[0-9a-f]{64}',expected) or hashlib.sha256(m.read_bytes()).hexdigest()!=expected:sys.exit('plan/manifest mismatch')
    subprocess.run([sys.executable,str(pathlib.Path(__file__).with_name('recovery.py')),'open',a.bundle,a.output,a.private_key,a.verify_key,*ids],check=True)
except (ValueError,KeyError,OSError,subprocess.CalledProcessError):sys.exit('ticket rejected; no restore authorized')

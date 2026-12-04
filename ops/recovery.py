#!/usr/bin/env python3
"""Seal/open a PG custom archive, offline. IDs: project, source instance, backup, [target instance].
Input signing/recipient/verifier keys are provisioned separately by their owners. No DB/registry access.
"""
import argparse, datetime, hashlib, json, os, pathlib, subprocess, sys, tempfile, uuid
P=pathlib.Path

def sha(path):
    with path.open('rb') as f:return hashlib.file_digest(f,'sha256').hexdigest()

def openssl(*args):
    if subprocess.run(['openssl',*map(str,args)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode:raise ValueError('cryptographic check failed')

def fmt(path):
    with path.open('rb') as f:
        if f.read(5)!=b'PGDMP':raise ValueError('not a PostgreSQL custom archive')

def main():
    os.umask(0o077);p=argparse.ArgumentParser(description=__doc__);sub=p.add_subparsers(dest='mode',required=True)
    for k in ['seal','open']:
        a=sub.add_parser(k)
        for n in (['dump','bundle','recipient','signer'] if k=='seal' else ['bundle','output','key','verify']):a.add_argument(n,type=P)
        for n in ['project','source','backup']+(['target'] if k=='open' else []):a.add_argument(n,type=uuid.UUID)
    a=p.parse_args();d=a.bundle;scope={k:str(getattr(a,k)) for k in ('project','source','backup')};m=d/'manifest.json';sig=d/'manifest.sig';c=d/'archive.cms'
    if a.mode=='seal':
        fmt(a.dump);d.mkdir(mode=0o700,exist_ok=False)
        openssl('cms','-encrypt','-binary','-aes-256-gcm','-in',a.dump,'-outform','DER','-out',c,a.recipient)
        m.write_text(json.dumps(dict(**scope,format='postgres-custom-cms-v1',sealedAt=datetime.datetime.now(datetime.timezone.utc).isoformat(),cipherSha256=sha(c)),sort_keys=True)+'\n');openssl('pkeyutl','-sign','-rawin','-inkey',a.signer,'-in',m,'-out',sig);return
    if a.target==a.source or a.output.exists():raise ValueError('restore requires a new target and new output')
    openssl('pkeyutl','-verify','-rawin','-pubin','-inkey',a.verify,'-in',m,'-sigfile',sig);v=json.loads(m.read_text())
    if v.get('format')!='postgres-custom-cms-v1' or any(v.get(k)!=w for k,w in scope.items()) or sha(c)!=v.get('cipherSha256'):raise ValueError('scope or digest mismatch')
    with tempfile.NamedTemporaryFile(dir=a.output.parent) as tmp:
        openssl('cms','-decrypt','-binary','-inform','DER','-in',c,'-inkey',a.key,'-out',tmp.name);fmt(P(tmp.name));os.link(tmp.name,a.output)
if __name__=='__main__':
    try:main()
    except (ValueError,OSError) as exc:sys.exit('Recovery refused: '+str(exc))

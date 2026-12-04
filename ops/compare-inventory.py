#!/usr/bin/env python3
"""Read-only metadata/observed reconciliation for a drained recovery scope. Never issues a Kubernetes request."""
import argparse,json,pathlib,sys,uuid

def compare(expected,clusters):
    def index(rows,convert):
        out={}
        for r in rows:
            k,v=convert(r)
            if k in out or not v[0]:raise ValueError('duplicate identity or missing UID')
            out[k]=v
        return out
    def runtime(obj):
        m=obj['metadata'];i=str(uuid.UUID(m['labels']['dbaas.platform/instance']))
        if m.get('deletionTimestamp') or obj.get('kind')!='Cluster' or obj.get('apiVersion')!='apps.kubeblocks.io/v1':raise ValueError('resource invalid or deleting')
        return i,(m['uid'],m['namespace'],m['name'])
    db=index(expected,lambda p:(str(uuid.UUID(p['instance'])),(p['uid'],p['namespace'],p['name'])))
    kb=index(clusters['items'],runtime)
    if not db:raise ValueError('empty recovery inventory; verify independent expected scope')
    if db!=kb:raise ValueError('identity, UID, placement or population mismatch; keep write fence')
    return len(db)
if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('metadata',type=pathlib.Path);p.add_argument('observed',type=pathlib.Path);a=p.parse_args()
    try:print('Inventory matched:',compare(json.loads(a.metadata.read_text()),json.loads(a.observed.read_text())), '; writes remain fenced')
    except (KeyError,TypeError,OSError,ValueError) as e:sys.exit('Reconciliation refused: '+str(e))

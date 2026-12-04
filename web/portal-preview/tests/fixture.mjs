// Loopback-only OIDC and DBaaS contract fixture. No live service access.
import { createServer } from 'node:https';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { createHash, randomUUID } from 'node:crypto';

export const allowed='11111111-1111-4111-8111-111111111111';
export const denied='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
export const offer='postgresql-dev@1';
export const endpoint='postgresql.lab.example.invalid';
export async function fixture({dist,key,cert,port=0,dropFirstCreateResponseFor}) {
  const hits=[], sessions=new Map(), access=new Set(), operations=new Map(), instances=new Map(), intents=new Map();
  const dropCreateResponses = dropFirstCreateResponseFor ? [dropFirstCreateResponseFor] : [];
  let replays=0, rejectNextOfferings=0;
  const operationResult = record => ({id:record.id,instanceId:record.instanceId,state:record.opReads>1?'succeeded':'provisioning',createdAt:'2026-12-04T00:00:00Z'});
  let origin;
  const server=createServer({key:await readFile(key),cert:await readFile(cert)},async (req,res)=>{
    const url=new URL(req.url,origin); const path=url.pathname, method=req.method;
    const send=(status,data) => {hits.push({method,path,status});res.writeHead(status,{'content-type':'application/json','cache-control':'no-store','referrer-policy':'no-referrer'}).end(JSON.stringify(data));};
    const issuer=origin+'/oidc', redirect=origin+'/portal-preview/';
    try {
      if (method==='GET' && path==='/portal-preview/config.json') return send(200,{mode:'portal',issuer,redirect,client:'fixture-portal',scope:'openid dbaas'});
      if (method==='GET' && path==='/oidc/.well-known/openid-configuration') return send(200,{issuer,authorization_endpoint:issuer+'/authorize',token_endpoint:issuer+'/token'});
      if (method==='GET' && path==='/oidc/authorize') {
        const q=url.searchParams;
        if (q.get('redirect_uri')!==redirect || q.get('client_id')!=='fixture-portal' || q.get('response_type')!=='code' || q.get('code_challenge_method')!=='S256' || !q.get('state') || !q.get('code_challenge')) return send(400,{code:'invalid_request'});
        const code=randomUUID();sessions.set(code,q.get('code_challenge'));hits.push({method,path,status:302});
        return res.writeHead(302,{location:`${redirect}?${new URLSearchParams({code,state:q.get('state')})}`,'referrer-policy':'no-referrer','cache-control':'no-store'}).end();
      }
      if (method==='POST' && path==='/oidc/token') {
        const data=new URLSearchParams(await body(req)), code=data.get('code');
        const challenge=sessions.get(code); sessions.delete(code);
        if (!challenge || challenge!==createHash('sha256').update(data.get('code_verifier')??'').digest('base64url') || data.get('grant_type')!=='authorization_code' || data.get('redirect_uri')!==redirect || data.get('client_id')!=='fixture-portal') return send(400,{code:'invalid_request'});
        const value=randomUUID();access.add(`Bearer ${value}`); return send(200,{access_token:value,token_type:'Bearer'});
      }
      const match=/^\/v1\/projects\/([a-f0-9-]+)\/(.+)$/.exec(path);
      if (match) {
        if (!access.has(req.headers.authorization)) return send(401,{code:'unauthorized'});
        if (match[1]!==allowed) return send(404,{code:'not_found'});
        const rest=match[2];
        if (method==='GET' && rest==='offerings') {
          if (rejectNextOfferings) {rejectNextOfferings--;return send(401,{code:'unauthorized'});}
          return send(200,[{code:offer,engine:'postgresql',version:'17.5.0',revision:'a'.repeat(64)}]);
        }
        if (method==='POST' && rest==='instances') {
          const data=JSON.parse(await body(req)), key=req.headers['idempotency-key'];
          if (Object.keys(data).sort().join()!=='name,offering' || !/^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$/.test(data.name) || !key) return send(400,{code:'invalid_request'});
          if (data.offering!==offer || data.name==='offering-disabled') return send(422,{code:'offering_unavailable'});
          if (data.name==='quota-db') return send(409,{code:'quota_exceeded'});
          const payload=JSON.stringify({name:data.name,offering:data.offering}), previous=intents.get(key);
          // The fixture has one authorized project and one synthetic actor for all issued tokens.
          if (previous) {
            if (previous.payload!==payload) return send(409,{code:'conflict'});
            replays++;
            return send(202,operationResult(previous));
          }
          const record={id:randomUUID(),instanceId:randomUUID(),name:data.name,payload,opReads:0,connReads:0};
          intents.set(key,record); operations.set(record.id,record); instances.set(record.instanceId,record);
          if (dropCreateResponses[0]===data.name) {
            dropCreateResponses.shift();
            hits.push({method,path,status:null,result:'response_lost'});
            // An empty close on a reused socket can cause Chromium to retry internally.
            // Send the start of the response, then break delivery before the operation ID.
            res.writeHead(202,{'content-type':'application/json','content-length':128,'cache-control':'no-store'});
            res.write('{"id":',()=>res.destroy());
            return;
          }
          return send(202,operationResult(record));
        }
        if (method==='GET' && rest.startsWith('operations/')) {
          const record=operations.get(rest.slice('operations/'.length));
          if (record) {record.opReads++;return send(200,operationResult(record));}
        }
        const instanceRoute=/^instances\/([a-f0-9-]+)(\/connection)?$/.exec(rest);
        const record=instanceRoute && instances.get(instanceRoute[1]);
        if (method==='GET' && record) {
          if (instanceRoute[2]) {
            if (++record.connReads===1)return send(409,{code:'not_attested'});
            return send(200,{host:endpoint,port:5432,sslmode:'verify-full',brokerRef:record.instanceId,caRef:record.id});
          }
          return send(200,{id:record.instanceId,name:record.name,offering:offer,revision:'a'.repeat(64),reservation:'used',placement:record.opReads>1?'serving':'assigned',runtime:record.opReads>1?'operator_ready':'converging',sql:'not_tested'});
        }
        return send(404,{code:'not_found'});
      }
      if (method==='GET' && ['/favicon.ico','/portal-preview/favicon.ico'].includes(path)) return res.writeHead(204).end();
      const file=path==='/portal-preview/'?'index.html':/^\/portal-preview\/(assets\/[\w.-]+\.(?:js|css)|ATTRIBUTION\.md|LICENSE-Cozystack\.txt)$/.exec(path)?.[1];
      if (method==='GET' && file) {
        const type=file.endsWith('.js')?'application/javascript':file.endsWith('.css')?'text/css':file.endsWith('.html')?'text/html':'text/plain';
        return res.writeHead(200,{'content-type':type,'cache-control':'no-store','referrer-policy':'no-referrer','content-security-policy':"default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; frame-ancestors 'none'; base-uri 'none'"}).end(await readFile(join(dist,file)));
      }
      send(404,{code:'not_found'});
    } catch {if (!res.headersSent) send(400,{code:'invalid_request'});else res.end();}
  });
  await new Promise((resolve,reject)=>{server.once('error',reject);server.listen(port,'127.0.0.1',resolve);});
  origin=`https://127.0.0.1:${server.address().port}`;
  return {
    origin,hits,
    createStats:()=>({operations:operations.size,replays}),
    operationIds:()=>[...operations.keys()],
    dropNextCreateResponseFor:name=>dropCreateResponses.push(name),
    denyNextOfferings:()=>{rejectNextOfferings++;},
    close:()=>new Promise(resolve=>server.close(resolve)),
  };
}
async function body(req) {let out='';for await(const part of req){out+=part;if(out.length>4096)throw Error('body too large');}return out;}
if (process.argv[1] && new URL(import.meta.url).pathname===process.argv[1]) {
  const [dist,key,cert,p='8443']=process.argv.slice(2);
  if (!dist || !key || !cert) throw Error('usage: node tests/fixture.mjs DIST KEY CERT [PORT]');
  const app=await fixture({dist,key,cert,port:Number(p)});
  console.log(`Local contract fixture: ${app.origin}/portal-preview/ — project ${allowed}`);
}

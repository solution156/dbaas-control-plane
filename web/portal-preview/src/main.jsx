import { useEffect, useMemo, useRef, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { flow, apiRequest } from '../../client.mjs';
import { AppShell } from './cozystack/components/layout/AppShell.tsx';
import { Section } from './cozystack/components/Section.tsx';
import { Button } from './cozystack/components/ui/button.tsx';
import './cozystack/index.css';
import { portalApi, formErrors, isUUID, readLocation, routeHash, readPendingCreates, addPendingCreate, removePendingCreate } from './api.mjs';
import { Alert, Loading, Field, Catalog, Details, input } from './presentation.jsx';

const resume = 'dbaas.portal-preview.route';
const authFailure = 'Đăng nhập không thành công. Thử lại hoặc liên hệ quản trị.';
const apiFailure = e => ({401:'Phiên đăng nhập không còn hợp lệ.',404:'Không tìm thấy hoặc bạn không có quyền truy cập.',409:'Yêu cầu xung đột. Kiểm tra lại trước khi gửi.',422:'Offering không còn khả dụng.'})[e.status] ?? 'Không thể lấy dữ liệu từ DBaaS. Thử lại.';
function saveRoute(project, operation) {
  history.replaceState(null, '', location.pathname + routeHash(project, operation));
}
function fieldProps(id, error) { return {id,'aria-invalid':!!error,'aria-describedby':error ? `${id}-error` : undefined}; }

function CreateForm({project,offerings,selected,submit,projectPending,pendingState,setPendingState}) {
  const [name,setName] = useState(''), [offering,setOffering] = useState(selected || ''), [errors,setErrors] = useState({}), [failure,setFailure] = useState(''), [busy,setBusy] = useState(false);
  const [uncertain,setUncertain] = useState(null);
  const intent = useRef(null), submission = useRef(false);
  useEffect(() => { setOffering(selected || ''); setErrors(e => ({...e,offering:undefined})); }, [selected]);
  async function create(e) {
    e.preventDefault();
    if (submission.current) return;
    // Until the outcome is known, only replay the captured request in this mounted form.
    if (pendingState.error) { setFailure('Dấu chờ tạo database không đọc an toàn được. Mọi yêu cầu tạo bị khóa.'); return; }
    if (pendingState.projects.includes(project.toLowerCase()) && !uncertain) { setFailure('Đã có yêu cầu tạo chưa xác định cho project này. Không gửi lại.'); return; }
    const payload = uncertain ?? {name,offering};
    const fields = formErrors(payload.name, payload.offering);
    if (!offerings.some(o => o.code === payload.offering)) fields.offering ||= 'Chọn offering PostgreSQL được cấp.';
    setErrors(fields); setFailure('');
    if (Object.keys(fields).length) { document.getElementById(fields.name ? 'db-name' : 'db-offering')?.focus(); return; }
    const fingerprint = JSON.stringify(payload);
    if (!uncertain && intent.current?.fingerprint !== fingerprint) intent.current = {fingerprint,key:crypto.randomUUID()};
    try { setPendingState(addPendingCreate(undefined,project,!!uncertain)); }
    catch (err) {
      setPendingState(readPendingCreates());
      setFailure(err.message === 'pending_marker_exists' ? 'Đã có yêu cầu tạo chưa xác định cho project này. Không gửi lại.' : 'Không thể lưu dấu chờ. Yêu cầu chưa được gửi.');
      return;
    }
    submission.current = true; setBusy(true);
    let markerClearFailed = false;
    try {
      const accepted = await submit(payload, intent.current.key);
      if (accepted !== true) throw Error('create response not confirmed');
      try { setPendingState(removePendingCreate(undefined,project)); }
      catch { setPendingState(readPendingCreates()); markerClearFailed = true; }
      setUncertain(null);
    } catch (err) {
      if (err.status >= 400 && err.status < 500) {
        setUncertain(null);
        try { setPendingState(removePendingCreate(undefined,project)); }
        catch { setPendingState(readPendingCreates()); markerClearFailed = true; }
      } else setUncertain(payload);
      if (err.code === 'offering_unavailable') { setErrors({offering:'Offering không còn khả dụng. Tải lại danh mục.'}); document.getElementById('db-offering')?.focus(); }
      else if (err.code === 'quota_exceeded') setFailure('Project đã hết quota.');
      else if (err.code === 'invalid_request') setFailure('DBaaS từ chối yêu cầu. Kiểm tra lại thông tin đã nhập.');
      else setFailure(apiFailure(err));
    } finally { submission.current = false; setBusy(false); }
    if (markerClearFailed) setFailure('Không thể xóa dấu chờ an toàn. Không gửi lại; tiếp tục theo dõi operation nếu có UUID.');
  }
  const pendingBlocked = pendingState.projects.includes(project.toLowerCase()) && !uncertain;
  const storageBlocked = !!pendingState.error;
  return <Section title="Tạo PostgreSQL" description="DBaaS cấp phát theo offering được phép của project.">
    <form noValidate onSubmit={create} className="max-w-lg space-y-4">
      <Field id="db-offering" label="Offering" error={errors.offering}><select {...fieldProps('db-offering',errors.offering)} className={input} value={uncertain?.offering ?? offering} disabled={!!uncertain || pendingBlocked || storageBlocked} onChange={e => {setOffering(e.target.value);setErrors({...errors,offering:undefined});}}><option value="">Chọn offering</option>{offerings.map(o => <option key={o.code} value={o.code}>{o.code} · {o.version}</option>)}</select></Field>
      <Field id="db-name" label="Tên database" error={errors.name}><input {...fieldProps('db-name',errors.name)} autoComplete="off" className={input} placeholder="metrics-db" value={uncertain?.name ?? name} disabled={!!uncertain || pendingBlocked || storageBlocked} onChange={e => {setName(e.target.value);setErrors({...errors,name:undefined});}} /></Field>
      {uncertain && <Alert>Chưa xác định kết quả tạo database. Bạn chỉ có thể thử lại đúng yêu cầu này trong phiên hiện tại.</Alert>}
      {pendingBlocked && <Alert>Đã có yêu cầu tạo chưa xác định cho project này. Không gửi lại. Dùng UUID operation đã xác nhận ở tab Theo dõi yêu cầu hoặc liên hệ vận hành đối soát.</Alert>}
      {storageBlocked && <Alert>Dấu chờ tạo database không đọc an toàn được. Mọi yêu cầu tạo bị khóa; không gửi lại.</Alert>}
      {failure && <Alert>{failure}</Alert>}<Button type="submit" variant="primary" disabled={busy || projectPending || pendingBlocked || storageBlocked}>{busy ? 'Đang gửi…' : uncertain ? 'Thử lại yêu cầu' : 'Tạo database'}</Button>
    </form>
  </Section>;
}

function Tracking({api,project,operation,onDenied}) {
  const [data,setData] = useState(null), [error,setError] = useState(''), [loading,setLoading] = useState(true), [reload,setReload] = useState(0);
  useEffect(() => {
    const controller = new AbortController(), signal = controller.signal; let timer;
    async function poll() {
      setLoading(true);
      try {
        const op = await api.operation(project,operation,signal);
        if (op.id !== operation || !isUUID(op.instanceId)) throw Error('unexpected operation');
        const instance = await api.instance(project,op.instanceId,signal);
        if (instance.id !== op.instanceId) throw Error('unexpected instance');
        let connection = null, connectionPending = true;
        if (op.state === 'succeeded') {
          try { connection = await api.connection(project,op.instanceId,signal); }
          catch (err) { if (err.status !== 409) throw err; }
          connectionPending = !connection;
        }
        if (signal.aborted) return;
        setData({op,instance,connection,connectionPending}); setError('');
        if (['pending','provisioning'].includes(op.state) || (op.state === 'succeeded' && connectionPending)) timer = setTimeout(poll,2500);
      } catch (err) {
        if (signal.aborted) return;
        setData(null); setError(apiFailure(err));
        if (err.status === 401) onDenied(err);
      } finally { if (!signal.aborted) setLoading(false); }
    }
    poll();
    return () => {controller.abort();clearTimeout(timer);};
  }, [api,project,operation,reload,onDenied]);
  return <>{loading && !data && <Loading>Đang tải operation…</Loading>}{error && <><Alert>{error}</Alert><Button type="button" size="sm" variant="outline" onClick={() => setReload(x=>x+1)}>Thử lại</Button></>}{data && <Details data={data} connection={data.connection} connectionPending={data.connectionPending} loading={loading} refresh={() => setReload(x=>x+1)} />}</>;
}

function ProjectConsole({api,selection,select,tab,setTab,onDenied,pendingState,setPendingState}) {
  const {project,operation} = selection;
  const [draft,setDraft] = useState(project), [badProject,setBadProject] = useState(''), [attempt,setAttempt] = useState(0);
  const [result,setResult] = useState(null), [offering,setOffering] = useState(''), [track,setTrack] = useState(operation), [trackError,setTrackError] = useState('');
  const request = useRef(null);
  useEffect(() => {setDraft(project);setTrack(operation);}, [project,operation]);
  useEffect(() => {
    if (!project) return;
    const controller = new AbortController();
    request.current = controller.signal;
    setResult(null); setOffering('');
    api.offerings(project,controller.signal).then(value => {
      if (!controller.signal.aborted) setResult({project,offers:value.filter(o=>o.engine==='postgresql')});
    }).catch(err => {
      if (controller.signal.aborted) return;
      if (err.status === 401) onDenied(err);
      else setResult({project,error:apiFailure(err)});
    });
    return () => controller.abort();
  }, [api,project,attempt,onDenied]);
  const current = result?.project === project ? result : null;
  function choose(e) {
    e.preventDefault(); const id = draft.trim().toLowerCase();
    if (!isUUID(id)) {setBadProject('Nhập UUID project hợp lệ.');return;}
    setBadProject(''); setResult(null); setTrackError(''); select(id); setTab('catalog'); setAttempt(x=>x+1);
  }
  async function create(payload,key) {
    const signal = request.current;
    try {
      const op = await api.create(project,payload,key,signal);
      if (signal.aborted) throw Error('create response arrived after project change');
      if (!isUUID(op.id) || !isUUID(op.instanceId)) throw Error('unexpected create response');
      select(project,op.id); setTab('tracking');
      return true;
    } catch (err) {
      if (signal.aborted) throw err;
      if (err.status === 401) onDenied(err);
      if (err.status === 404) setResult({project,error:apiFailure(err)});
      throw err;
    }
  }
  return <div className="mx-auto max-w-6xl space-y-5 p-4 md:p-6">
    <div><p className="text-xs font-semibold uppercase tracking-wider text-slate-500">Cơ sở dữ liệu</p><h1 className="text-xl font-semibold text-slate-900">PostgreSQL</h1></div>
    {pendingState.error && <Alert>Dấu chờ tạo database không đọc an toàn được. Mọi yêu cầu tạo bị khóa; bạn vẫn có thể nhập UUID operation đã xác nhận để theo dõi.</Alert>}
    <Section title="Project" description="Nhập UUID đã được cấp. DBaaS kiểm tra quyền truy cập.">
      <form noValidate onSubmit={choose} className="flex max-w-2xl flex-wrap items-end gap-2"><div className="min-w-52 flex-1"><Field id="project" label="UUID project" error={badProject}><input {...fieldProps('project',badProject)} value={draft} className={input} autoComplete="off" onChange={e => {setDraft(e.target.value);setBadProject('');}} /></Field></div><Button type="submit" variant="outline">Mở project</Button></form>
    </Section>
    {project && !current && <Loading>Đang kiểm tra project…</Loading>}
    {current?.error && <Alert>{current.error}</Alert>}
    {current?.offers && tab === 'catalog' && <><Catalog offerings={current.offers} pick={code => {setOffering(code);document.getElementById('db-name')?.focus();}} />{current.offers.length > 0 && <CreateForm key={project} project={project} offerings={current.offers} selected={offering} submit={create} projectPending={!current} pendingState={pendingState} setPendingState={setPendingState} />}</>}
    {current?.offers && tab === 'tracking' && <><Section title="Mở operation" description="Có thể mở lại operation đã biết trong cùng project."><form noValidate onSubmit={e=>{e.preventDefault();const id=track.trim().toLowerCase();if(!isUUID(id)){setTrackError('Nhập UUID operation hợp lệ.');return;}setTrackError('');select(project,id);}} className="flex max-w-2xl flex-wrap items-end gap-2"><div className="min-w-52 flex-1"><Field id="operation" label="UUID operation" error={trackError}><input {...fieldProps('operation',trackError)} value={track} className={input} autoComplete="off" onChange={e=>{setTrack(e.target.value);setTrackError('');}} /></Field></div><Button type="submit" variant="outline">Kiểm tra operation</Button></form></Section>{operation && <Tracking key={`${project}:${operation}`} api={api} project={project} operation={operation} onDenied={onDenied} />}</>}
  </div>;
}

function Portal() {
  const [initial] = useState(() => readLocation(location.hash));
  const [selection,setSelection] = useState(initial), [tab,setTab] = useState(initial.operation ? 'tracking' : 'catalog');
  const [pendingState,setPendingState] = useState(() => readPendingCreates());
  const [access,setAccess] = useState(''), [auth,setAuth] = useState(null), [error,setError] = useState(''), [loading,setLoading] = useState(true);
  const expired = useMemo(() => () => {setAccess('');setError('Phiên đăng nhập không còn hợp lệ. Đăng nhập lại.');}, []);
  const api = useMemo(() => portalApi((path,options) => apiRequest(path,access,options)), [access]);
  const select = (project,operation='') => {saveRoute(project,operation);setSelection({project,operation});};
  useEffect(() => {
    function followLink() {
      const next = readLocation(location.hash);
      setSelection(next);
      setTab(next.operation ? 'tracking' : 'catalog');
    }
    addEventListener('hashchange',followLink);
    return () => removeEventListener('hashchange',followLink);
  }, []);
  useEffect(() => {
    async function boot() {
      try {
        const resp = await fetch('./config.json',{cache:'no-store',credentials:'omit',redirect:'error'});
        if (!resp.ok) throw Error('config missing');
        const cfg = await resp.json();
        if (cfg.mode !== 'portal' || cfg.redirect !== location.origin + location.pathname) throw Error('bad portal callback');
        const oidc = flow(cfg,sessionStorage); setAuth(oidc);
        if (location.search) {
          const query = new URLSearchParams(location.search), previous = readLocation(sessionStorage.getItem(resume) ?? '');
          sessionStorage.removeItem(resume); select(previous.project,previous.operation);
          if (previous.operation) setTab('tracking');
          setAccess(await oidc.finish(query));
        }
      } catch { history.replaceState(null,'',location.pathname + location.hash); setError(authFailure); }
      finally {setLoading(false);}
    }
    boot();
  }, []);
  const actions = access ? <Button type="button" size="sm" variant="outline" onClick={() => {setAccess('');setError('');select('');setTab('catalog');sessionStorage.removeItem(resume);}}>Kết thúc phiên</Button> : <Button type="button" size="sm" variant="primary" disabled={!auth || loading} onClick={async()=>{setError('');setLoading(true);try{sessionStorage.setItem(resume,routeHash(selection.project,selection.operation));location.assign(await auth.begin());}catch{sessionStorage.removeItem(resume);setLoading(false);setError(authFailure);}}}>Đăng nhập</Button>;
  const sections = access ? [{title:'PostgreSQL',items:[{id:'catalog',label:'Danh mục & tạo',active:tab==='catalog',onSelect:()=>{if(selection.operation)select(selection.project);setTab('catalog');}},{id:'tracking',label:'Theo dõi yêu cầu',active:tab==='tracking',onSelect:()=>setTab('tracking')}]}] : [];
  return <AppShell sections={sections} actions={actions} subtitle="DBaaS / PostgreSQL">
    {error && <div className="mx-auto max-w-6xl p-4 md:p-6"><Alert>{error}</Alert></div>}
    {access ? <ProjectConsole key={selection.project} {...{api,selection,select,tab,setTab,pendingState,setPendingState}} onDenied={expired} /> : <div className="mx-auto max-w-6xl p-4 md:p-6"><Section title="Customer Portal" description="Quản lý PostgreSQL theo project.">{loading ? <Loading>Đang chuẩn bị phiên…</Loading> : <p className="text-sm text-slate-600">Đăng nhập để mở project. Dữ liệu chỉ được tải sau khi DBaaS kiểm quyền.</p>}</Section></div>}
  </AppShell>;
}
createRoot(document.getElementById('root')).render(<Portal />);

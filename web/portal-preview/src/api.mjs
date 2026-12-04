const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
export const isUUID = value => typeof value === 'string' && uuid.test(value);

export const pendingCreateStorageKey = 'dbaas.portal-preview.pending-create';
const emptyPendingState = error => ({projects:[],error});
function pendingStorage(storage) {
  const value = storage ?? globalThis.sessionStorage;
  if (!value || typeof value.getItem !== 'function') throw Error('pending_marker_unavailable');
  return value;
}
export function readPendingCreates(storage) {
  try {
    const raw = pendingStorage(storage).getItem(pendingCreateStorageKey);
    if (raw === null) return emptyPendingState('');
    const marker = JSON.parse(raw);
    if (!marker || typeof marker !== 'object' || Array.isArray(marker) ||
        Object.keys(marker).sort().join(',') !== 'projects,v' || marker.v !== 1 ||
        !Array.isArray(marker.projects) || marker.projects.length === 0 || marker.projects.some(id => !isUUID(id) || id !== id.toLowerCase()) ||
        new Set(marker.projects).size !== marker.projects.length) return emptyPendingState('invalid');
    return {projects:[...marker.projects],error:''};
  } catch {
    return emptyPendingState('unavailable');
  }
}
export function addPendingCreate(storage, project, allowExisting = false) {
  const state = readPendingCreates(storage);
  if (state.error) throw Error('pending_marker_unreadable');
  if (!isUUID(project)) throw Error('pending_marker_invalid_project');
  const id = project.toLowerCase();
  const exists = state.projects.includes(id);
  if (exists && !allowExisting) throw Error('pending_marker_exists');
  const projects = exists ? state.projects : [...state.projects,id];
  if (!exists) {
    try { pendingStorage(storage).setItem(pendingCreateStorageKey,JSON.stringify({v:1,projects})); }
    catch { throw Error('pending_marker_write_failed'); }
  }
  return {projects,error:''};
}
export function removePendingCreate(storage, project) {
  const state = readPendingCreates(storage);
  if (state.error) throw Error('pending_marker_unreadable');
  const id = isUUID(project) ? project.toLowerCase() : '';
  const projects = state.projects.filter(value => value !== id);
  if (projects.length !== state.projects.length) {
    try {
      const target = pendingStorage(storage);
      if (projects.length) target.setItem(pendingCreateStorageKey,JSON.stringify({v:1,projects}));
      else target.removeItem(pendingCreateStorageKey);
    } catch { throw Error('pending_marker_remove_failed'); }
  }
  return {projects,error:''};
}

const projectPath = id => `/v1/projects/${requireUUID(id)}`;
function requireUUID(id) {
  if (!isUUID(id)) throw new TypeError('Invalid UUID');
  return id;
}
export function portalApi(request) {
  const send = async (path, options) => {
    try { return await request(path, options); }
    catch (err) {
      const match = /^(\d{3}): ([a-z_]+)$/.exec(err?.message ?? '');
      throw Object.assign(new Error('DBaaS request failed'), {status: Number(match?.[1] ?? 0), code: match?.[2] ?? 'unavailable'});
    }
  };
  return Object.freeze({
    offerings: (p, signal) => send(`${projectPath(p)}/offerings`, {signal}),
    create: (p, {name, offering}, key, signal) => send(`${projectPath(p)}/instances`, {
      method:'POST', headers:{'Content-Type':'application/json','Idempotency-Key':key},
      body: JSON.stringify({name, offering}), signal,
    }),
    operation: (p, id, signal) => send(`${projectPath(p)}/operations/${requireUUID(id)}`, {signal}),
    instance: (p, id, signal) => send(`${projectPath(p)}/instances/${requireUUID(id)}`, {signal}),
    connection: (p, id, signal) => send(`${projectPath(p)}/instances/${requireUUID(id)}/connection`, {signal}),
  });
}
export function formErrors(name, offering) {
  const fields = {};
  if (!/^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$/.test(name)) fields.name = 'Dùng 1–63 ký tự, bắt đầu bằng chữ thường, chỉ gồm chữ thường, số hoặc dấu gạch ngang; không kết thúc bằng dấu gạch ngang.';
  if (!/^[a-z][a-z0-9-]{0,62}@[1-9][0-9]{0,8}$/.test(offering)) fields.offering = 'Chọn offering PostgreSQL được cấp.';
  return fields;
}
export function routeHash(project, operation = '') {
  if (!project) return '';
  return `#project=${requireUUID(project)}${operation ? '&operation='+requireUUID(operation) : ''}`;
}
export function readLocation(hash) {
  const match = /^#project=([0-9a-f-]+)(?:&operation=([0-9a-f-]+))?$/i.exec(hash);
  if (!match || !isUUID(match[1]) || (match[2] && !isUUID(match[2]))) return {project:'',operation:''};
  return {project:match[1],operation:match[2] ?? ''};
}

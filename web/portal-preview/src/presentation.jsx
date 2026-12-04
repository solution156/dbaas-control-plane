// Adapted presentation from Cozystack Console (Apache-2.0); see ATTRIBUTION.md.
import { Section } from './cozystack/components/Section.tsx';
import { StatusBadge } from './cozystack/components/StatusBadge.tsx';
import { Spinner } from './cozystack/components/Spinner.tsx';
import { Button } from './cozystack/components/ui/button.tsx';

export const input = 'w-full rounded-lg border border-slate-200 bg-white px-3 py-2 text-sm text-slate-900 shadow-sm outline-none focus:border-blue-500 focus:ring-2 focus:ring-blue-500/20 aria-invalid:border-red-500';
export function Loading({children}) { return <p role="status" className="flex items-center gap-2 text-sm text-slate-500"><Spinner /> {children}</p>; }
export function Alert({children}) { return <p role="alert" className="rounded-md border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-800">{children}</p>; }
export function Field({id, label, error, children}) { return <div className="space-y-1"><label htmlFor={id} className="block text-sm font-medium text-slate-900">{label}</label>{children}{error && <p id={`${id}-error`} role="alert" className="text-sm text-red-700">{error}</p>}</div>; }

// AppCard media tile and hover language; DBaaS offering data only; no icons from discovery.
function OfferingCell({code}) { return <div className="group flex items-center gap-3"><div aria-hidden="true" className="flex size-11 shrink-0 items-center justify-center rounded-md bg-slate-100 text-sm font-semibold text-slate-600">PG</div><div><h3 className="text-sm font-semibold text-slate-900 group-hover:text-blue-700">PostgreSQL</h3><p className="break-all text-xs text-slate-600">{code}</p></div></div>; }
export function Catalog({offerings, pick}) {
  if (!offerings.length) return <div className="rounded-lg border border-dashed border-slate-300 bg-white p-8 text-center text-sm text-slate-600">Project chưa có offering PostgreSQL.</div>;
  return <Section title="Danh mục PostgreSQL" bodyClassName="p-0 overflow-x-auto"><table className="w-full text-sm"><thead><tr className="border-b border-slate-200 bg-slate-50 text-left text-xs font-medium uppercase tracking-wider text-slate-600">{['Offering','Phiên bản','Thao tác'].map(col => <th key={col} scope="col" className="px-4 py-3">{col}</th>)}</tr></thead><tbody className="divide-y divide-slate-100">{offerings.map(o => <tr key={o.code} className="transition-colors hover:bg-slate-50"><td className="px-4 py-3"><OfferingCell code={o.code} /></td><td className="px-4 py-3 font-mono text-xs">{o.version}</td><td className="px-4 py-3"><Button variant="outline" size="sm" type="button" onClick={() => pick(o.code)}>Chọn</Button></td></tr>)}</tbody></table></Section>;
}

// OverviewTab details grid: no raw Kubernetes spec, namespace, or workload condition.
const opStates = {pending:['muted','Đang chờ'],provisioning:['info','Đang cấp phát'],succeeded:['ok','Đã hội tụ ở operator'],blocked:['error','Bị chặn']};
const runtime = {unknown:'Chưa quan sát',stale:'Quan sát đã cũ',operator_ready:'Operator báo sẵn sàng',converging:'Operator đang hội tụ'};
const placements = {assigned:'Đã gán',serving:'Đang phục vụ theo placement',unassigned:'Chưa gán'};
function Detail({label, children}) { return <div className="flex flex-wrap items-center justify-between gap-2"><dt className="text-slate-600">{label}</dt><dd className="min-w-0 break-all font-medium text-slate-800">{children}</dd></div>; }
export function Details({data, connection, connectionPending, refresh, loading}) {
  const {op, instance} = data;
  const [tone, title] = opStates[op.state] ?? ['muted','Chưa rõ'];
  return <div className="grid gap-4 xl:grid-cols-2">
    <Section title="Theo dõi yêu cầu" actions={<Button size="sm" type="button" variant="outline" disabled={loading} onClick={refresh}>Làm mới</Button>}>
      <dl className="space-y-2.5 text-sm"><Detail label="Operation"><code>{op.id}</code></Detail><Detail label="Cấp phát"><StatusBadge tone={tone}>{title}</StatusBadge></Detail><Detail label="Database">{instance.name}</Detail><Detail label="Placement">{placements[instance.placement] ?? 'Chưa rõ'}</Detail><Detail label="Runtime">{runtime[instance.runtime] ?? 'Chưa rõ'}</Detail><Detail label="Kiểm tra SQL"><StatusBadge tone="muted">SQL chưa được kiểm tra</StatusBadge></Detail></dl>
    </Section>
    <Section title="Kết nối PostgreSQL"><dl className="space-y-2.5 text-sm">
      {connection && <><Detail label="Endpoint"><code>{connection.host}:{connection.port}</code></Detail><Detail label="TLS">{connection.sslmode}</Detail><Detail label="CA"><code>{connection.caRef}</code></Detail><Detail label="Mã yêu cầu credential"><code>{connection.brokerRef}</code></Detail></>}
    </dl>{connection ? <p className="mt-3 border-t border-slate-100 pt-3 text-sm text-slate-600">Lấy credential ở secret manager của site. Portal không hiển thị mật khẩu.</p> : <p className="text-sm text-slate-600">{connectionPending ? 'Endpoint chưa được xác nhận. Không dùng trạng thái operator làm bằng chứng SQL.' : 'Endpoint chưa khả dụng trong lần kiểm này.'}</p>}</Section>
  </div>;
}

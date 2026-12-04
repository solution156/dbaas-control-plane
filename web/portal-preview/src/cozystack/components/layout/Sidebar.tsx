// Adapted from Cozystack Sidebar, Apache-2.0. Portal-only navigation props.
import { cn } from "../../lib/utils.ts"
export interface SidebarSection {
  title: string
  items: { id: string; label: string; active: boolean; onSelect: () => void }[]
}
export function Sidebar({sections}: {sections: SidebarSection[]}) {
  return <aside className="flex shrink-0 flex-col border-b border-slate-200 bg-white md:w-52 md:border-r md:border-b-0">
    <nav aria-label="Điều hướng Portal" className="flex-1 overflow-y-auto py-3">
      {sections.map(({title,items}) => <div key={title} className="mb-1">
        <h2 className="px-4 py-1.5 text-xs font-semibold uppercase tracking-wider text-slate-500">{title}</h2>
        <div className="mt-0.5 flex flex-wrap gap-0.5 px-2 md:block md:space-y-0.5">{items.map(item =>
          <button key={item.id} type="button" onClick={item.onSelect} aria-current={item.active ? 'page' : undefined}
            className={cn("flex w-auto items-center gap-2 rounded-md px-3 py-2 text-left text-sm md:w-full", item.active ? "bg-blue-50 font-semibold text-blue-700" : "text-slate-600 hover:bg-slate-100 hover:text-slate-900")}>
            <span className="flex-1 truncate">{item.label}</span>
          </button>)}</div>
      </div>)}
    </nav>
  </aside>
}

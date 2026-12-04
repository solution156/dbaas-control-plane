// Adapted from Cozystack Header, Apache-2.0. Removed search, settings and platform auth.
import type { ReactNode } from "react"
import { cn } from "../../lib/utils.ts"
export function Header({scrolled, actions}: {scrolled: boolean; actions?: ReactNode}) {
  return <header className={cn("flex h-14 shrink-0 items-center justify-between gap-2 border-b border-slate-200 bg-white px-4 transition-shadow duration-200", scrolled && "shadow-sm")}>
    <div className="flex items-center gap-3"><span className="rounded-md bg-slate-900 px-2 py-1 text-sm font-semibold text-white">DBaaS</span><span className="text-sm text-slate-600">Customer Portal</span></div>
    <div className="flex items-center gap-1">{actions}</div>
  </header>
}

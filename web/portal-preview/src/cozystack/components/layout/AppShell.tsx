// Adapted from Cozystack AppShell, Apache-2.0. See ATTRIBUTION.md.
import { useState, type ReactNode } from "react"
import { Header } from "./Header.tsx"
import { Sidebar, type SidebarSection } from "./Sidebar.tsx"

interface AppShellProps {
  sections: SidebarSection[]
  /** Small breadcrumb-like bar below the header (tenant selector, etc.). */
  subtitle?: ReactNode
  actions?: ReactNode
  children: ReactNode

}

export function AppShell({
  sections,
  subtitle,
  actions,
  children,
}: AppShellProps) {
  const [scrolled, setScrolled] = useState(false)

  return (
    <div className="flex h-screen flex-col bg-slate-50">
      <Header scrolled={scrolled} actions={actions} />
      <div className="flex min-h-0 flex-1 flex-col overflow-hidden md:flex-row">
        <Sidebar sections={sections} />
        <div className="flex flex-1 flex-col overflow-hidden">
          {subtitle && (
            <div className="flex items-center gap-1.5 border-b border-slate-200 bg-white px-6 py-2 text-sm text-slate-600">
              {subtitle}
            </div>
          )}
          <main
            className="flex-1 overflow-auto"
            onScroll={(e) => setScrolled((e.currentTarget as HTMLElement).scrollTop > 0)}
          >
            {children}
          </main>
        </div>
      </div>
    </div>
  )
}

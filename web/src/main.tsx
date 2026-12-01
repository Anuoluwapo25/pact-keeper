import { lazy, StrictMode, Suspense, useEffect, useRef } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import { AppProvider } from './lib/app'
import { Link, usePath } from './lib/router'
import { Shell } from './components/Shell'
import { ErrorBoundary } from './components/ErrorBoundary'
import Landing from './Landing'
import Explore from './pages/Explore'
import Curators, { CuratorProfilePage } from './pages/Curators'
import League from './pages/League'
import { Empty, Loading } from './ui'

const VaultPage = lazy(() => import('./pages/VaultPage'))
const CreateVault = lazy(() => import('./pages/CreateVault'))
const CuratorHub = lazy(() => import('./pages/CuratorHub'))

const TITLES: [RegExp, string][] = [
  [/^\/app$/, 'Vaults'],
  [/^\/league$/, 'Curator league'],
  [/^\/vaults\//, 'Vault'],
  [/^\/curators\/.+/, 'Curator'],
  [/^\/curators$/, 'Curators'],
  [/^\/create$/, 'Create a vault'],
  [/^\/curator$/, 'Curator hub'],
]

function Routes() {
  const path = usePath().replace(/\/+$/, '') || '/'
  const legacyVault = new URLSearchParams(location.search).get('vault')
  // A new page drops focus to the body, or leaves it on the nav link that was clicked; start keyboard focus and screen
  // readers on the page instead, unless it already moved focus into itself (a link to a proposal, say).
  const shown = useRef(path)
  useEffect(() => {
    if (shown.current === path) return
    shown.current = path
    const main = document.querySelector('main')
    if (main && !main.contains(document.activeElement)) main.focus({ preventScroll: true })
  }, [path])
  document.title = path === '/' ? 'Pact · Delegated liquidity on Uniswap v4' : `${TITLES.find(([r]) => r.test(path))?.[1] ?? 'Pact'} · Pact`

  if (path === '/' && !legacyVault) return <ErrorBoundary><Landing /></ErrorBoundary>
  let page
  if (legacyVault) page = <VaultPage address={legacyVault} />
  else if (path === '/app') page = <Explore />
  else if (path === '/league') page = <League />
  else if (path.startsWith('/vaults/')) page = <VaultPage address={path.split('/')[2]} />
  else if (path === '/curators') page = <Curators />
  else if (path.startsWith('/curators/')) page = <CuratorProfilePage address={path.split('/')[2]} />
  else if (path === '/create') page = <CreateVault />
  else if (path === '/curator') page = <CuratorHub />
  else page = <Empty title="Page not found" action={<Link className="btn btn-secondary btn-sm" to="/app">Go to vaults</Link>} />
  return <Shell><Suspense fallback={<Loading what="page" className="sk-chart" />}>{page}</Suspense></Shell>
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <AppProvider>
      <Routes />
    </AppProvider>
  </StrictMode>,
)

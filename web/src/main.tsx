import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import { AppProvider } from './lib/app'
import { Link, usePath } from './lib/router'
import { Shell } from './components/Shell'
import Landing from './Landing'
import Explore from './pages/Explore'
import VaultPage from './pages/VaultPage'
import Curators, { CuratorProfilePage } from './pages/Curators'
import CreateVault from './pages/CreateVault'
import CuratorHub from './pages/CuratorHub'
import League from './pages/League'
import { Empty } from './ui'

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
  document.title = path === '/' ? 'Pact · Delegated liquidity on Uniswap v4' : `${TITLES.find(([r]) => r.test(path))?.[1] ?? 'Pact'} · Pact`

  if (path === '/' && !legacyVault) return <Landing />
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
  return <Shell>{page}</Shell>
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <AppProvider>
      <Routes />
    </AppProvider>
  </StrictMode>,
)

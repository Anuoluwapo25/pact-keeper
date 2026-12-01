import { useMemo, useState } from 'react'
import { bondAmount, bondSymbol, listVaults, MODE_NAME, MODE_SHORT, type Mode, type VaultSummary } from '../lib/data'
import type { Market } from '../lib/market'
import { UptimeCell, fmtPct } from '../components/Perf'
import { useLoad } from '../lib/app'
import { Link, navigate } from '../lib/router'
import { PageHead } from '../components/Shell'
import { Avatar, Badge, Empty, Icon, Loading, PairIcon, ReadError, Stat } from '../ui'
import { fmtNum, fmtPrice } from '../format'
import { approvalsText, vaultStatus } from '../status'

const FILTERS: { value: 'all' | Mode; label: string }[] = [
  { value: 'all', label: 'All' },
  { value: 0, label: 'Autonomous' },
  { value: 1, label: 'Approval' },
  { value: 2, label: 'Collaborative' },
]

export default function Explore() {
  const load = useLoad('vaults', listVaults, 15_000)
  const vaults = load.data
  const [filter, setFilter] = useState<'all' | Mode>('all')
  const [query, setQuery] = useState('')

  const counts = useMemo(() => {
    const c: Record<'all' | Mode, number> = { all: 0, 0: 0, 1: 0, 2: 0 }
    for (const v of vaults ?? []) {
      c.all++
      c[v.config.mode]++
    }
    return c
  }, [vaults])

  const shown = useMemo(() => {
    const q = query.trim().toLowerCase()
    return (vaults ?? []).filter((v) => {
      if (filter !== 'all' && v.config.mode !== filter) return false
      if (!q) return true
      const pair = `${v.market.base}/${v.market.quote}`.toLowerCase()
      const curatorNames = v.curators.map((c) => (c.name ?? c.address).toLowerCase()).join(' ')
      return v.name.toLowerCase().includes(q) || pair.includes(q) || curatorNames.includes(q)
    })
  }, [vaults, filter, query])
  const pools = useMemo(() => groupPools(vaults ?? []), [vaults])
  const curators = new Set((vaults ?? []).flatMap((v) => v.curators.filter((c) => c.active).map((c) => c.address.toLowerCase())))
  const quotes = new Set((vaults ?? []).map((v) => v.market.quote))
  const tvl = (vaults ?? []).reduce((s, v) => s + v.tvl, 0)
  const bonded = (vaults ?? []).reduce((s, v) => s + v.curators.filter((c) => c.active).reduce((t, c) => t + bondAmount(v, c.bond), 0), 0)
  const bondSyms = new Set((vaults ?? []).map(bondSymbol))

  return (
    <>
      <PageHead
        title="Vault directory"
        lede="Compare vaults by management rules, time in range, and fees."
        action={<Link className="btn btn-primary" to="/create">Create a vault</Link>}
      />

      <section className="figures" aria-label="Protocol">
        <Stat label="Vaults" value={vaults ? vaults.length : '—'} sub={vaults ? `${pools.length} pool${pools.length === 1 ? '' : 's'}` : 'Across Pact pools'} />
        <Stat label="Value in vaults" value={vaults ? (quotes.size === 1 ? `${fmtNum(tvl)} ${[...quotes][0]}` : `${quotes.size} quote tokens`) : '—'} sub="At current pool prices" />
        <Stat label="Active curators" value={vaults ? curators.size : '—'} sub="Across all vaults" />
        <Stat label="Curator bonds at stake" value={vaults ? (bondSyms.size === 1 ? `${fmtNum(bonded)} ${[...bondSyms][0]}` : '—') : '—'} sub="Slashable for negligence" />
      </section>

      {vaults && <div className="toolbar">
        <div className="chips" role="group" aria-label="Filter by management mode">
          {FILTERS.map((f) => (
            <button key={String(f.value)} type="button" aria-pressed={filter === f.value} className={filter === f.value ? 'chip active' : 'chip'} onClick={() => setFilter(f.value)}>
              <span>{f.label}</span>
              <span className="chip-count">{counts[f.value]}</span>
            </button>
          ))}
        </div>
        <label className="workspace-search">
          <Icon name="search" size={17} />
          <input
            type="search"
            className="search"
            placeholder="Vault, pair, or curator"
            aria-label="Search vaults"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />
        </label>
      </div>}

      <ReadError what="vaults" load={load} />

      {!vaults ? (load.error ? null :
        <div className="card"><Loading what="vaults" className="sk-chart" /></div>
      ) : shown.length === 0 ? (
        query.trim() ? (
          <Empty title="No matching vaults" action={<button type="button" className="btn btn-secondary btn-sm" onClick={() => setQuery('')}>Clear search</button>}>
            No vault, pair or curator matches “{query.trim()}”{filter === 'all' ? '' : ` in ${MODE_NAME[filter]} vaults`}.
          </Empty>
        ) : (
          <Empty title={vaults.length ? `No ${MODE_NAME[filter as Mode]} vaults yet` : 'No vaults here yet'} action={<Link className="btn btn-secondary btn-sm" to="/create">{vaults.length ? 'Create a vault' : 'Create the first one'}</Link>}>
            Anyone can create a vault with their own mandate and curators.
          </Empty>
        )
      ) : (
        <div className="table-card card directory-table">
          <table className="table" role="table" aria-label="Vault directory">
            <thead role="rowgroup">
              <tr role="row">
                <th scope="col" role="columnheader">Vault</th>
                <th scope="col" role="columnheader">Management</th>
                <th scope="col" role="columnheader">Curators</th>
                <th scope="col" role="columnheader">Uptime</th>
                <th scope="col" role="columnheader" className="num-col">Fee APR</th>
                <th scope="col" role="columnheader" className="num-col">Value</th>
                <th scope="col" role="columnheader">Status</th>
                <th aria-hidden="true" />
              </tr>
            </thead>
            <tbody role="rowgroup">
              {shown.map((v) => (
                <tr role="row" key={v.address} onClick={() => navigate(`/vaults/${v.address}`)} className="clickable">
                  <td role="cell">
                    <Link to={`/vaults/${v.address}`} className="vault-cell" onClick={(e) => e.stopPropagation()}>
                      <PairIcon a={v.market.base} b={v.market.quote} size={32} />
                      <span>
                        <strong>{v.market.base} / {v.market.quote}</strong>
                        <span className="subtle">{v.name}</span>
                      </span>
                    </Link>
                  </td>
                  <td role="cell" data-label="Management">
                    <ModeLabel v={v} />
                  </td>
                  <td role="cell" data-label="Curators"><CuratorStack v={v} /></td>
                  <td role="cell" data-label="Uptime"><UptimeCell v={v} /></td>
                  <td role="cell" data-label="Fee APR" className="num-col num">{fmtPct(v.perf.feeApr)}</td>
                  <td role="cell" data-label="Value" className="num-col num"><strong>{fmtNum(v.tvl)}</strong> <span className="subtle">{v.market.quote}</span></td>
                  <td role="cell" data-label="Status"><StatusBadge v={v} /></td>
                  <td role="cell" className="num-col">
                    <span className="row-arrow" aria-hidden="true">
                      <svg width="16" height="16" viewBox="0 0 16 16" fill="none"><path d="M6 3.5L10.5 8 6 12.5" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" /></svg>
                    </span>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}

      {pools.length > 0 && (
        <section className="section">
          <h2 className="section-h">Pact pools</h2>
          <p className="card-lede">Uniswap v4 pools created with the Pact hook. Anyone can provide liquidity or swap, like in any other pool. Pact vaults add curation on top: each holds its own position, bound by its mandate and measured by the hook.</p>
          <div className="pool-grid">
            {pools.map((p) => (
              <div className="card pool-card" key={p.poolId}>
                <div className="pool-card-head">
                  <PairIcon a={p.market.base} b={p.market.quote} size={28} />
                  <strong>{p.market.base} / {p.market.quote}</strong>
                  <span className="pool-fee">{(p.fee / 10000).toFixed(2)}% fee</span>
                </div>
                <div className="pool-stats">
                  <div className="pool-stat">
                    <span>Pool price</span>
                    <strong>{fmtPrice(p.market.price(p.tick))} {p.market.quote}</strong>
                  </div>
                  <div className="pool-stat">
                    <span>Vault slots</span>
                    <strong>{p.count} of 8</strong>
                    <div className="pool-cap-bar" aria-hidden="true"><div style={{ width: `${(p.count / 8) * 100}%` }} /></div>
                  </div>
                </div>
              </div>
            ))}
          </div>
        </section>
      )}
    </>
  )
}

export function ModeLabel({ v }: { v: VaultSummary }) {
  const mode = v.config.mode
  return (
    <span className="mode-label">
      <span>
        <span className={`mode-pill mode-pill-${mode}`}>
          <span className={`mode-dot mode-${mode}`} aria-hidden="true" style={{ marginTop: 0, width: 7, height: 7, borderRadius: '50%' }} />
          {MODE_NAME[mode]}{v.seat ? ' · open seat' : ''}
        </span>
        <span className="subtle" style={{ marginTop: 4 }}>
          {v.seat ? 'Seat for sale' : mode === 0 ? MODE_SHORT[0] : `Each move needs ${approvalsText(v)}`}
        </span>
      </span>
    </span>
  )
}

export function StatusBadge({ v }: { v: VaultSummary }) {
  const s = vaultStatus(v)
  return <Badge tone={s.tone}>{s.label}</Badge>
}

function CuratorStack({ v }: { v: VaultSummary }) {
  const active = v.curators.filter((c) => c.active)
  return (
    <span className="avatar-stack" title={active.map((c) => c.name ?? c.address).join(', ')}>
      {active.slice(0, 4).map((c) => (
        <span key={c.address} className={c.suspended ? 'suspended' : undefined}><Avatar address={c.address} size={22} /></span>
      ))}
      <span className="subtle">{active.length === 1 ? active[0].name ?? '1 curator' : `${active.length} curators`}</span>
    </span>
  )
}

function groupPools(vaults: VaultSummary[]) {
  const map = new Map<string, { poolId: string; symbols: [string, string]; market: Market; fee: number; tick: number; count: number }>()
  for (const v of vaults) {
    const p = map.get(v.poolId)
    if (p) p.count++
    else map.set(v.poolId, { poolId: v.poolId, symbols: v.symbols, market: v.market, fee: v.key.fee, tick: v.tick, count: 1 })
  }
  return [...map.values()]
}

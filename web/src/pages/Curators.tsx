import { useMemo, useState } from 'react'
import { isAddress, type Address } from 'viem'
import { bondAmount, bondSymbol, listCurators, listVaults, readActivity, readCuratorProfile, seatsByCurator, MODE_NAME, type CuratorProfile, type VaultSummary } from '../lib/data'
import { useLoad, useNow } from '../lib/app'
import { Link, navigate } from '../lib/router'
import { AddrLink, PageHead } from '../components/Shell'
import { Avatar, Badge, Card, Empty, Icon, Loading, PairIcon, ReadError, Stat, Tag } from '../ui'
import { fmtDuration, fmtNum, shortAddr } from '../format'
import { sameAddr } from '../lib/chain'

type Row = CuratorProfile & { seats: { vault: VaultSummary; seat: VaultSummary['curators'][number] }[] }

type SortKey = 'activity' | 'rebalances' | 'bond' | 'slashes'

export default function Curators() {
  const load = useLoad('curators', listCurators, 20_000)
  const curators = load.data
  const { data: vaults } = useLoad('vaults', listVaults, 20_000)
  const [sort, setSort] = useState<SortKey>('activity')
  const [q, setQ] = useState('')

  const rows: Row[] = useMemo(() => {
    const seats = seatsByCurator(vaults ?? [])
    return (curators ?? []).map((c) => ({ ...c, seats: seats.get(c.address.toLowerCase()) ?? [] }))
  }, [curators, vaults])

  const shown = rows
    .filter((r) => !q || r.name.toLowerCase().includes(q.toLowerCase()) || r.address.toLowerCase().includes(q.toLowerCase()))
    .sort((a, b) => {
      if (sort === 'rebalances') return b.stats.rebalances - a.stats.rebalances
      if (sort === 'slashes') return a.stats.slashes - b.stats.slashes
      if (sort === 'bond') return totalBond(b).value - totalBond(a).value
      return b.stats.lastActionAt - a.stats.lastActionAt
    })

  return (
    <>
      <PageHead
        title="Curators"
        lede="Review each curator’s active vaults, bond, and on-chain history."
        action={<Link className="btn btn-secondary" to="/curator">Become a curator</Link>}
      />

      <div className="legend-row">
        <Tag kind="onchain" /> <span className="subtle">Activity recorded by Pact contracts.</span>
        <Tag kind="self" /> <span className="subtle">Profile details supplied by the curator.</span>
      </div>

      {curators && <div className="toolbar">
        <label className="workspace-search">
          <Icon name="search" size={17} />
          <input type="search" className="search" placeholder="Search by name or address" value={q} onChange={(e) => setQ(e.target.value)} aria-label="Search curators" />
        </label>
        <label className="sort">
          <span className="subtle">Sort by</span>
          <select value={sort} onChange={(e) => setSort(e.target.value as SortKey)}>
            <option value="activity">Most recently active</option>
            <option value="rebalances">Most rebalances</option>
            <option value="bond">Most bond at stake</option>
            <option value="slashes">Fewest slashes</option>
          </select>
        </label>
      </div>}

      <ReadError what="curators" load={load} />

      {!curators ? (
        !load.error && <div className="card"><Loading what="curators" className="sk-chart" /></div>
      ) : shown.length === 0 ? (
        q ? (
          <Empty title="No matching curators" action={<button type="button" className="btn btn-secondary btn-sm" onClick={() => setQ('')}>Clear search</button>}>
            No curator’s name or address matches “{q}”.
          </Empty>
        ) : (
          <Empty title="No curators yet" action={<Link className="btn btn-secondary btn-sm" to="/curator">Register as a curator</Link>} />
        )
      ) : (
        <div className="curator-grid">
          {shown.map((c) => (
            <article key={c.address} className="card curator-card">
              <header className="curator-card-head">
                <Avatar address={c.address} size={40} />
                <div>
                  <Link to={`/curators/${c.address}`} className="curator-name">{c.name}</Link>
                  <span className="subtle mono">{shortAddr(c.address)}</span>
                </div>
                {c.stats.slashes > 0 ? <Badge tone="negative">Slashed {c.stats.slashes}×</Badge> : <Badge tone="positive">Never slashed</Badge>}
              </header>
              {c.metadataURI && <p className="curator-bio"><Tag kind="self" /> {c.metadataURI}</p>}
              <dl className="curator-stats">
                <div><dt>Active vaults</dt><dd>{c.stats.activeVaults}</dd></div>
                <div><dt>Rebalances</dt><dd>{c.stats.rebalances}</dd></div>
                <div><dt>Proposals</dt><dd>{c.stats.proposals}</dd></div>
                <div><dt>Approvals</dt><dd>{c.stats.approvals}</dd></div>
              </dl>
              <footer className="curator-card-foot">
                <span><span className="subtle">Bond at stake</span> <strong className="num">{totalBond(c).label}</strong></span>
                <span className="subtle">{c.stats.lastActionAt ? `Last action ${new Date(c.stats.lastActionAt * 1000).toLocaleDateString()}` : 'No actions yet'}</span>
              </footer>
            </article>
          ))}
        </div>
      )}
    </>
  )
}

/** Bond at stake across a curator's active seats. Labelled with the token when every vault uses the same one. */
function totalBond(r: { seats: Row['seats'] }) {
  const active = r.seats.filter((s) => s.seat.active)
  const value = active.reduce((t, s) => t + bondAmount(s.vault, s.seat.bond), 0)
  const syms = new Set(active.map((s) => bondSymbol(s.vault)))
  return { value, label: active.length === 0 ? '0' : syms.size === 1 ? `${fmtNum(value)} ${[...syms][0]}` : 'Mixed tokens' }
}

export function CuratorProfilePage({ address }: { address: string }) {
  const valid = isAddress(address)
  const load = useLoad(`profile:${address}`, async () => ({ p: valid ? await readCuratorProfile(address as Address) : undefined }), 20_000)
  const loaded = load.data
  const profile = loaded?.p
  const { data: vaults } = useLoad('vaults', listVaults, 20_000)
  const now = useNow()

  const seats = useMemo(() => (vaults ?? []).flatMap((v) => v.curators.filter((c) => sameAddr(c.address, address)).map((seat) => ({ vault: v, seat }))), [vaults, address])
  const managers = useMemo(() => seats.map((s) => ({ vault: s.vault.address, manager: s.vault.manager })), [seats])
  const activityLoad = useLoad(`activity:${address}:${managers.map((m) => m.manager).join()}`, () => readActivity(managers, address as Address), 30_000)
  const activity = activityLoad.data

  if (!valid) return <Empty title="That isn’t an address" />
  if (!loaded) return load.error ? <ReadError what="this curator" load={load} /> : <div className="card"><Loading what="this curator" className="sk-chart" /></div>
  if (!profile) return <Empty title="Not a registered curator" action={<Link className="btn btn-secondary btn-sm" to="/curators">All curators</Link>}>No profile exists for {shortAddr(address)}.</Empty>

  const active = seats.filter((s) => s.seat.active)
  const bond = totalBond({ seats })
  const managedValue = active.reduce((t, s) => t + s.vault.tvl, 0)
  const quote = new Set(active.map((s) => s.vault.market.quote))
  const outOfRangeNow = active.filter((s) => !s.vault.inRange)

  return (
    <>
      <ReadError what="this curator" load={load} />
      <PageHead
        crumbs={[{ to: '/curators', label: 'Curators' }, { label: profile.name }]}
        title={
          <span className="profile-title">
            <Avatar address={profile.address} size={44} />
            <span>
              <span>{profile.name} <Tag kind="self">Name is self-reported</Tag></span>
              <span className="subtle mono profile-addr"><AddrLink a={profile.address} label={profile.address} /></span>
            </span>
          </span>
        }
      />

      {profile.metadataURI && (
        <Card className="bio-card">
          <div className="bio-head"><Tag kind="self" /><span className="subtle">In the curator’s own words</span></div>
          <p>{profile.metadataURI}</p>
        </Card>
      )}

      <h2 className="section-h">On-chain record <Tag kind="onchain" /></h2>
      <section className="figures figures-6">
        <Stat label="Active vaults" value={profile.stats.activeVaults} sub={`${profile.stats.vaultsJoined} ever`} />
        <Stat label="Rebalances executed" value={profile.stats.rebalances} />
        <Stat label="Proposals" value={profile.stats.proposals} />
        <Stat label="Approvals given" value={profile.stats.approvals} />
        <Stat label="Times slashed" value={profile.stats.slashes} sub={profile.stats.slashes ? 'See vault history for amounts' : 'Never'} />
        <Stat label="Registered" value={fmtDuration(Math.max(0, now - profile.registeredAt))} sub="ago" />
      </section>

      <section className="figures figures-3">
        <Stat label="Bond at stake now" value={bond.label} sub="Across active vaults" />
        <Stat label="Value under management" value={quote.size === 1 ? `${fmtNum(managedValue)} ${[...quote][0]}` : active.length ? 'Mixed pairs' : '0'} sub="Vaults they currently manage" />
        <Stat label="Vaults out of range now" value={outOfRangeNow.length} sub={outOfRangeNow.length ? 'See risk below' : 'All in range'} />
      </section>

      <div className="layout">
        <div className="main-col">
          <Card title="Vaults">
            {seats.length === 0 ? (
              <p className="fine">Not a curator of any vault yet.</p>
            ) : (
              <div className="workspace-table-scroll" role="region" aria-label="Vaults managed by this curator" tabIndex={0}>
                <table className="table">
                  <thead><tr><th>Vault</th><th>Mode</th><th>Status</th><th className="num-col">Bond</th></tr></thead>
                  <tbody>
                    {seats.map(({ vault, seat }) => (
                      <tr key={vault.address} className="clickable" onClick={() => navigate(`/vaults/${vault.address}`)}>
                        <td><Link to={`/vaults/${vault.address}`} className="vault-cell" onClick={(e) => e.stopPropagation()}><PairIcon a={vault.market.base} b={vault.market.quote} size={22} /><span><strong>{vault.name}</strong></span></Link></td>
                        <td>{MODE_NAME[vault.config.mode]}</td>
                        <td>
                          {!seat.active ? <Badge tone="neutral">Left</Badge> : seat.suspended ? <Badge tone="negative">Suspended</Badge> : seat.slashable ? <Badge tone="negative">Slashable</Badge> : vault.inRange ? <Badge tone="positive">In range</Badge> : <Badge tone="warning">Out of range</Badge>}
                        </td>
                        <td className="num-col num">{fmtNum(bondAmount(vault, seat.bond))} {bondSymbol(vault)}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </Card>
          <Card title="Activity" action={<Tag kind="onchain">From events</Tag>}>
            {!activity ? (
              activityLoad.error ? (
                <p className="fine">History isn’t available from this RPC right now. <button type="button" className="text-btn" onClick={activityLoad.reload}>Try again</button></p>
              ) : (
                <Loading what="activity" className="sk-line" />
              )
            ) : activity.length === 0 ? (
              <p className="fine">No management actions yet.</p>
            ) : (
              <ul className="activity">
                {activity.slice(0, 20).map((a) => {
                  const id = /^#(\d+)/.exec(a.detail ?? '')?.[1]
                  const hash = id && (a.kind === 'proposed' || a.kind === 'approved' || a.kind === 'cancelled') ? `#proposal-${id}` : a.kind === 'seatBought' || a.kind === 'seatPriced' || a.kind === 'taxPaid' ? '#curators' : ''
                  return (
                    <li key={`${a.tx}-${a.kind}-${a.detail}`}>
                      <span className={`status-dot ${a.kind === 'slashed' ? 'error' : 'ok'}`} aria-hidden="true" />
                      <span className="activity-label">{ACT[a.kind]}</span>
                      <span className="activity-detail">
                        <Link to={`/vaults/${a.vault}${hash}`}>{vaults?.find((v) => sameAddr(v.address, a.vault))?.name ?? shortAddr(a.vault)}</Link>
                        {a.kind === 'proposed' || a.kind === 'rebalanced' || a.kind === 'approved' ? ` · ${a.detail}` : ''}
                      </span>
                      <span className="mono subtle">#{String(a.block)}</span>
                    </li>
                  )
                })}
              </ul>
            )}
          </Card>
        </div>
        <aside className="side-col">
          <Card title="Reading this profile">
            <ul className="bullets small">
              <li>Counts come from the CuratorRegistry. Only managers created by the Pact factory can write to it, as a side effect of real actions.</li>
              <li>A slash means a vault stayed out of range past its limit while this curator did nothing about it. Market losses never count as a slash.</li>
              <li>There is no score, and no number here predicts returns.</li>
            </ul>
          </Card>
        </aside>
      </div>
    </>
  )
}

const ACT = { rebalanced: 'Rebalanced', proposed: 'Proposed', approved: 'Approved', cancelled: 'Cancelled', slashed: 'Slashed', bonded: 'Posted bond', added: 'Joined', removed: 'Removed', seatBought: 'Bought seat', seatPriced: 'Set seat price', taxPaid: 'Paid seat tax' } as const

import { useMemo, useState } from 'react'
import { bondAmount, bondSymbol, listVaults, type VaultSummary } from '../lib/data'
import { useLoad } from '../lib/app'
import { Link, navigate } from '../lib/router'
import { PageHead } from '../components/Shell'
import { UptimeCell, UptimeRing, fmtGain, fmtPct } from '../components/Perf'
import { ModeLabel, StatusBadge } from './Explore'
import { Avatar, Empty, Loading, PairIcon, ReadError, Tag } from '../ui'
import { fmtDuration, fmtNum, shortAddr } from '../format'

type SortKey = 'uptime' | 'hold' | 'apr' | 'fees' | 'value'
const SORTS: { value: SortKey; label: string }[] = [
  { value: 'uptime', label: 'Uptime' },
  { value: 'hold', label: 'Vs holding' },
  { value: 'apr', label: 'Fee APR' },
  { value: 'fees', label: 'Fees earned' },
  { value: 'value', label: 'Value managed' },
]

/** A vault with no value for the metric (no uptime record, too young for an APR) counts as -Infinity, so it ranks last. */
const metric = (v: VaultSummary, k: SortKey) => {
  const x = k === 'uptime' ? v.perf.uptime : k === 'hold' ? v.perf.vsHold : k === 'apr' ? v.perf.feeApr : k === 'fees' ? v.perf.feesValue : v.tvl
  return Number.isFinite(x) ? x : -Infinity
}
/** Higher first. */
const cmp = (a: VaultSummary, b: VaultSummary, k: SortKey) => (metric(a, k) === metric(b, k) ? 0 : metric(a, k) > metric(b, k) ? -1 : 1)

export default function League() {
  const load = useLoad('vaults', listVaults, 15_000)
  const vaults = load.data
  const [sort, setSort] = useState<SortKey>('uptime')

  const ranked = useMemo(
    () => [...(vaults ?? [])].sort((a, b) => cmp(a, b, sort) || cmp(a, b, 'apr')),
    [vaults, sort],
  )
  const seats = (vaults ?? []).filter((v) => v.seat)
  const lead = (v: VaultSummary) => v.curators.find((c) => c.active)

  return (
    <>
      <PageHead
        title="Curator league"
        lede="Rank vaults by time in range, fees earned, or value managed."
      />

      <ReadError what="the league" load={load} />

      {!vaults ? (load.error ? null :
        <div className="card"><Loading what="the league" className="sk-chart" /></div>
      ) : vaults.length === 0 ? (
        <Empty title="No vaults yet" action={<Link className="btn btn-secondary btn-sm" to="/create">Create the first one</Link>} />
      ) : (
        <>
          <div className="toolbar">
            <div className="chips" role="group" aria-label="Rank by">
              {SORTS.map((s) => (
                <button key={s.value} type="button" aria-pressed={sort === s.value} className={sort === s.value ? 'chip active' : 'chip'} onClick={() => setSort(s.value)}>
                  {s.label}
                </button>
              ))}
            </div>
            <Tag kind="onchain">Measured on-chain</Tag>
          </div>

          <section className="podium" aria-label="Top vaults">
            {ranked.slice(0, 3).map((v, i) => {
              const c = lead(v)
              return (
                <article key={v.address} className={`podium-card podium-${i + 1}`}>
                  <span className="podium-rank">#{i + 1}</span>
                  <UptimeRing value={v.perf.uptime} size={84} />
                  <span className="subtle podium-ring-label">vault uptime</span>
                  <Link to={`/vaults/${v.address}`} className="podium-name">{v.name}</Link>
                  {c && (
                    <span className="podium-curator">
                      <Avatar address={c.address} size={20} />
                      {c.name ?? shortAddr(c.address)}{v.curators.filter((x) => x.active).length > 1 ? ` +${v.curators.filter((x) => x.active).length - 1}` : ''}
                    </span>
                  )}
                  <dl className="podium-stats">
                    <div><dt>Vs holding</dt><dd>{fmtGain(v.perf.vsHold)}</dd></div>
                    <div><dt>Fee APR</dt><dd>{fmtPct(v.perf.feeApr)}</dd></div>
                    <div><dt>Fees</dt><dd>{fmtNum(v.perf.feesValue)} {v.market.quote}</dd></div>
                    <div><dt>Value</dt><dd>{fmtNum(v.tvl)} {v.market.quote}</dd></div>
                  </dl>
                  {v.seat && (
                    <span className="podium-seat">
                      Seat {v.seat.buyPrice === 0n ? <strong>free</strong> : <strong>{fmtNum(bondAmount(v, v.seat.buyPrice))} {bondSymbol(v)}</strong>}
                    </span>
                  )}
                </article>
              )
            })}
          </section>

          <div className="table-card card league-table" role="region" aria-label="Vault rankings" tabIndex={0}>
            <table className="table" aria-label="Vault rankings">
              <thead>
                <tr>
                  <th>#</th>
                  <th>Vault</th>
                  <th>Curator</th>
                  <th>Vault uptime</th>
                  <th className="num-col" title="Value per share against simply holding the tokens, since the performance-fee mark">Vs holding</th>
                  <th className="num-col">Fee APR</th>
                  <th className="num-col">Fees earned</th>
                  <th className="num-col">Value</th>
                  <th>Status</th>
                </tr>
              </thead>
              <tbody>
                {ranked.map((v, i) => {
                  const c = lead(v)
                  return (
                    <tr key={v.address} className="clickable" onClick={() => navigate(`/vaults/${v.address}`)}>
                      <td className="rank-cell">{i + 1}</td>
                      <td>
                        <Link to={`/vaults/${v.address}`} className="vault-cell" onClick={(e) => e.stopPropagation()}>
                          <PairIcon a={v.market.base} b={v.market.quote} size={26} />
                          <span>
                            <strong>{v.name}</strong>
                            <ModeLabel v={v} />
                          </span>
                        </Link>
                      </td>
                      <td>
                        {c ? (
                          <Link to={`/curators/${c.address}`} className="curator-inline" onClick={(e) => e.stopPropagation()}>
                            <Avatar address={c.address} size={22} />
                            {c.name ?? shortAddr(c.address)}
                          </Link>
                        ) : (
                          <span className="subtle">None</span>
                        )}
                      </td>
                      <td><UptimeCell v={v} /></td>
                      <td className="num-col num">{fmtGain(v.perf.vsHold)}</td>
                      <td className="num-col num">{fmtPct(v.perf.feeApr)}</td>
                      <td className="num-col num">{fmtNum(v.perf.feesValue)} <span className="subtle">{v.market.quote}</span></td>
                      <td className="num-col num">{fmtNum(v.tvl)} <span className="subtle">{v.market.quote}</span></td>
                      <td><StatusBadge v={v} /></td>
                    </tr>
                  )
                })}
              </tbody>
            </table>
          </div>

          <section className="section">
            <h2 className="section-h">Seats for sale <Tag kind="onchain">Harberger market</Tag></h2>
            <p className="card-lede">
              Think you can do better than the current curator? Buy the seat.
            </p>
            {seats.length === 0 ? (
              <p className="fine">No open-seat vaults yet. Create one by choosing “Open seat” in Autonomous mode.</p>
            ) : (
              <div className="seat-grid">
                {seats.map((v) => {
                  const s = v.seat!
                  const holder = v.curators.find((c) => c.address.toLowerCase() === s.holder?.toLowerCase())
                  return (
                    <article key={v.address} className="card seat-tile">
                      <header>
                        <PairIcon a={v.market.base} b={v.market.quote} size={24} />
                        <strong>{v.name}</strong>
                      </header>
                      <div className="seat-tile-holder">
                        {s.holder && <Avatar address={s.holder} size={22} />}
                        <span>{holder?.name ?? (s.holder ? shortAddr(s.holder) : 'No holder')}</span>
                        <span className="subtle">· vault uptime {fmtPct(v.perf.uptime)}</span>
                      </div>
                      <dl className="kv-list">
                        <div className="kv"><dt>Buy price</dt><dd>{s.buyPrice === 0n ? 'Free' : `${fmtNum(bondAmount(v, s.buyPrice))} ${bondSymbol(v)}`}</dd></div>
                        <div className="kv"><dt>Tax to LPs</dt><dd>{fmtNum(bondAmount(v, s.taxPerDay))} {bondSymbol(v)} / day</dd></div>
                        <div className="kv"><dt>Held for</dt><dd>{holder ? fmtDuration(Math.max(0, v.blockTime - holder.activatedAt)) : '—'}</dd></div>
                      </dl>
                      <Link className="btn btn-secondary btn-sm btn-block" to={`/vaults/${v.address}#curators`}>{s.buyPrice === 0n ? 'Take the seat' : 'View and buy'}</Link>
                    </article>
                  )
                })}
              </div>
            )}
          </section>
        </>
      )}
    </>
  )
}

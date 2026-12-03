import { useState } from 'react'
import type { Address } from 'viem'
import { managerAbi, vaultAbi } from '../generated/abis'
import { bondAmount, bondSymbol, readCuratorProfile, type VaultDetail, type VaultSummary } from '../lib/data'
import { useApp, useLoad } from '../lib/app'
import { sameAddr } from '../lib/chain'
import { Link } from '../lib/router'
import { Avatar, Card, Tag } from '../ui'
import { fmtDuration, fmtNum, shortAddr } from '../format'

export const fmtPct = (x: number, digits = 1) => (Number.isFinite(x) ? `${(x * 100).toFixed(digits)}%` : '—')

/** Signed percentage for gains against holding: +1.24% / −0.50%. */
export const fmtGain = (x: number, digits = 2) =>
  Number.isFinite(x) ? `${x >= 0 ? '+' : '−'}${Math.abs(x * 100).toFixed(digits)}%` : '—'

/** Seconds between two performance-fee payments (PerformanceFee.CLAIM_INTERVAL). */
const FEE_CLAIM_INTERVAL = 86400

/** Ring gauge for uptime (0..1). Green above 90%, amber above 60%, red below. NaN (no record) shows the empty track. */
export function UptimeRing({ value, size = 64, label = true }: { value: number; size?: number; label?: boolean }) {
  const r = (size - 8) / 2
  const c = 2 * Math.PI * r
  const known = Number.isFinite(value)
  const tone = value >= 0.9 ? 'positive' : value >= 0.6 ? 'warning' : 'negative'
  return (
    <span className={known ? `ring ring-${tone}` : 'ring'} style={{ width: size, height: size }} role="img" aria-label={known ? `Uptime ${fmtPct(value)}` : 'No uptime record'}>
      <svg width={size} height={size} viewBox={`0 0 ${size} ${size}`} aria-hidden="true">
        <circle cx={size / 2} cy={size / 2} r={r} className="ring-track" />
        {known && (
          <circle
            cx={size / 2}
            cy={size / 2}
            r={r}
            className="ring-value"
            strokeDasharray={`${c * Math.max(0, Math.min(1, value))} ${c}`}
            transform={`rotate(-90 ${size / 2} ${size / 2})`}
          />
        )}
      </svg>
      {label && <span className="ring-label" style={{ fontSize: Math.max(11, size * 0.22) }}>{known ? `${Math.round(value * 100)}%` : '—'}</span>}
    </span>
  )
}

/** One line summary used in tables: ring + percentage. */
export function UptimeCell({ v }: { v: VaultSummary }) {
  return (
    <span className="uptime-cell">
      <UptimeRing value={v.perf.uptime} size={26} label={false} />
      <span className="num">{Number.isFinite(v.perf.uptime) ? fmtPct(v.perf.uptime) : 'No record'}</span>
    </span>
  )
}

export function PerformanceCard({ v }: { v: VaultDetail }) {
  const { send, busy, step, account } = useApp()
  const p = v.perf
  const tax = v.seat ? bondAmount(v, v.seat.totalTaxPaid) : 0
  return (
    <Card title="Performance" action={<Tag kind="onchain">Measured on-chain</Tag>}>
      <div className="perf">
        <div className="perf-ring">
          <UptimeRing value={p.uptime} size={96} />
          <span className="subtle">Uptime</span>
        </div>
        <dl className="perf-grid">
          <div>
            <dt>Time in range</dt>
            <dd>{p.totalSeconds > 0 ? <>{fmtDuration(p.inRangeSeconds)} <span className="subtle">of {fmtDuration(p.totalSeconds)}</span></> : 'No record'}</dd>
          </div>
          <div>
            <dt>Fees earned</dt>
            <dd>{fmtNum(p.feesValue)} {v.market.quote}</dd>
          </div>
          <div>
            <dt>Fee APR</dt>
            <dd>{fmtPct(p.feeApr)}</dd>
          </div>
          <div>
            <dt>Rebalances</dt>
            <dd>{v.rebalanceCount}</dd>
          </div>
          {v.seat && (
            <div>
              <dt>Seat tax paid to LPs</dt>
              <dd>{fmtNum(tax)} {bondSymbol(v)}</dd>
            </div>
          )}
          <div>
            <dt>Vs holding</dt>
            <dd title="Value per share now against simply holding the tokens it had at the mark, both at today's price">
              {Number.isFinite(p.vsHold) ? <>{fmtGain(p.vsHold)} <span className="subtle">since {fmtDuration(Math.max(0, v.blockTime - p.markSetAt))} ago</span></> : 'Not measured yet'}
            </dd>
          </div>
          <div>
            <dt>Vault age</dt>
            <dd>{fmtDuration(p.ageSeconds)}</dd>
          </div>
        </dl>
      </div>
      {v.config.performanceFeeBps > 0 && <FeeNote v={v} />}
      <p className="fine perf-note">
        Recorded by the hook and the vault. Nobody can edit them.{' '}
        {account && (
          <button className="text-btn" disabled={busy} onClick={() => send('Update fee record', { address: v.address, abi: vaultAbi, functionName: 'collectFees' })}>
            {step === 'Update fee record' ? 'Updating…' : 'Collect pending fees'}
          </button>
        )}
      </p>
    </Card>
  )
}

/** The performance fee: what curators earn, and a button anyone can press to pay it (or to start measuring). */
function FeeNote({ v }: { v: VaultDetail }) {
  const { send, busy, step, account } = useApp()
  const p = v.perf
  const pct = v.config.performanceFeeBps / 100
  const waitFor = p.markSetAt ? Math.max(0, p.markSetAt + FEE_CLAIM_INTERVAL - v.blockTime) : 0
  const gain = Number.isFinite(p.vsHold) && p.vsHold > 0
  let label: string
  if (!p.markSetAt) label = 'Start measuring'
  else if (waitFor > 0) label = `Next payment in ${fmtDuration(waitFor)}`
  else label = gain ? 'Pay performance fee' : 'No gain to pay on'
  return (
    <div className="fee-note">
      <p className="fine">
        <strong>Performance fee: {pct}% of the gain over holding.</strong>{' '}
        Curators are paid in new vault shares, only on value above simply holding the tokens the vault had at the
        last payment (a high-water mark), so a loss must be made back first. Anyone can trigger it, at most once a day.
      </p>
      {account && (
        <button
          className="btn btn-secondary btn-sm"
          disabled={busy || (!!p.markSetAt && (waitFor > 0 || !gain))}
          onClick={() => send(p.markSetAt ? 'Pay performance fee' : 'Start measuring', { address: v.manager, abi: managerAbi, functionName: 'claimPerformanceFee' })}
        >
          {step === 'Pay performance fee' || step === 'Start measuring' ? 'Sending…' : label}
        </button>
      )}
    </div>
  )
}

export function SeatCard({ v }: { v: VaultDetail }) {
  const { account, send, approve, busy, step } = useApp()
  const seat = v.seat!
  const bondIdx: 0 | 1 = v.config.bondIsCurrency0 ? 0 : 1
  const sym = bondSymbol(v)
  const token: Address = bondIdx === 0 ? v.key.currency0 : v.key.currency1
  const fmt = (x: bigint) => fmtNum(bondAmount(v, x))
  const holderSeat = v.curators.find((c) => sameAddr(c.address, seat.holder))
  const isHolder = sameAddr(account, seat.holder)
  const free = seat.buyPrice === 0n
  const ratePct = v.config.seatTaxBpsPerDay / 100

  const { data: me } = useLoad(`profile:${account}`, async () => ({ p: account ? await readCuratorProfile(account) : undefined }), 0)
  const [newPrice, setNewPrice] = useState('')
  const [bond, setBond] = useState('')
  const [reprice, setReprice] = useState('')

  const priceUnits = v.market.parse(bondIdx, newPrice || String(bondAmount(v, seat.price)))
  const taxPerDayNew = (priceUnits * BigInt(v.config.seatTaxBpsPerDay)) / 10000n
  // Tax is paid from the bond, so a bond of exactly the minimum drops below it within a day and closes deposits.
  // Suggest the minimum plus 30 days of tax at the buyer's price.
  const suggestedBond = v.config.minBond + taxPerDayNew * 30n
  const bondUnits = bond === '' ? suggestedBond : v.market.parse(bondIdx, bond)
  const daysCovered = taxPerDayNew > 0n ? Number((bondUnits - v.config.minBond) / taxPerDayNew) : Infinity
  const total = seat.buyPrice + bondUnits
  const needsApproval = v.user ? v.user.allowManager < total : true
  const balance = v.user?.bal[bondIdx] ?? 0n

  return (
    <Card title="Curator seat" action={<Tag kind="onchain">Harberger market</Tag>} className="seat-card">
      <p className="card-lede">
        Always for sale at the holder’s price. The holder pays {ratePct}% of it per day to LPs.
      </p>

      <div className="seat-holder">
        {seat.holder ? <Avatar address={seat.holder} size={40} /> : <span className="avatar avatar-empty" style={{ width: 40, height: 40 }} />}
        <div className="seat-holder-main">
          <span className="subtle">Held by</span>
          {seat.holder ? (
            <Link to={`/curators/${seat.holder}`} className="seat-name">{holderSeat?.name ?? shortAddr(seat.holder)}{isHolder && <span className="you">You</span>}</Link>
          ) : (
            <strong>Nobody</strong>
          )}
        </div>
        <div className="seat-price">
          <span className="subtle">{free ? 'Price' : 'Buy now for'}</span>
          <strong className="num">{free ? 'Free' : `${fmt(seat.buyPrice)} ${sym}`}</strong>
        </div>
      </div>

      <dl className="seat-stats">
        <div><dt>Holder’s price</dt><dd>{fmt(seat.price)} {sym}</dd></div>
        <div><dt>Tax per day</dt><dd>{fmt(seat.taxPerDay)} {sym}</dd></div>
        <div><dt>Paid to LPs</dt><dd>{fmt(seat.totalTaxPaid + seat.taxOwed)} {sym}</dd></div>
        <div><dt>Times sold</dt><dd>{seat.sales}</dd></div>
      </dl>

      {free && seat.holder && (
        <div className="notice notice-warning">The holder was slashed, ran out of bond or posted no bond within a day of joining, so the seat is free. A bonded curator can take it over now.</div>
      )}

      {account && isHolder && (
        <div className="stack seat-actions">
          <h3 className="mini-h">Your seat</h3>
          <div className="inline-form">
            <div className="input-suffix grow">
              <input inputMode="decimal" aria-label="New seat price" placeholder={`New price (now ${fmt(seat.price)})`} value={reprice} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setReprice(e.target.value)} />
              <span>{sym}</span>
            </div>
            <button className="btn btn-secondary btn-sm" disabled={busy || !reprice} onClick={() => send('Set seat price', { address: v.manager, abi: managerAbi, functionName: 'setSeatPrice', args: [v.market.parse(bondIdx, reprice)] }).then((ok) => ok && setReprice(''))}>
              Set price
            </button>
          </div>
          <p className="fine">Tax accrued now: {fmt(seat.taxOwed)} {sym}. It is paid from your bond. A higher price protects your seat but costs more tax.</p>
        </div>
      )}

      {account && !isHolder && (
        me && !me.p ? (
          <p className="fine">To buy this seat, first <Link to="/curator">register as a curator</Link>.</p>
        ) : (
          <div className="stack seat-actions">
            <h3 className="mini-h">Buy this seat</h3>
            <div className="field-pair">
              <label className="field">
                <span>Your price for the seat</span>
                <div className="input-suffix">
                  <input inputMode="decimal" placeholder={fmt(seat.price)} value={newPrice} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setNewPrice(e.target.value)} />
                  <span>{sym}</span>
                </div>
                <small>Tax: {fmtNum(bondAmount(v, taxPerDayNew))} {sym}/day</small>
              </label>
              <label className="field">
                <span>Bond you post</span>
                <div className="input-suffix">
                  <input inputMode="decimal" placeholder={fmt(suggestedBond)} value={bond} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setBond(e.target.value)} />
                  <span>{sym}</span>
                </div>
                <small>
                  Minimum {fmt(v.config.minBond)} {sym}.{' '}
                  {bondUnits < v.config.minBond ? 'Below the minimum.' : daysCovered === Infinity ? '' : `Covers ${daysCovered} day${daysCovered === 1 ? '' : 's'} of tax above the minimum.`}
                </small>
              </label>
            </div>
            <p className="fine">You pay {fmt(seat.buyPrice)} {sym} to the current holder and post {fmt(bondUnits)} {sym} as bond: {fmt(total)} {sym} in total. Balance {fmt(balance)} {sym}.</p>
            {bondUnits >= v.config.minBond && daysCovered < 7 && (
              <div className="notice notice-warning">Tax is paid from your bond. This bond drops below the minimum within {daysCovered} day{daysCovered === 1 ? '' : 's'}, which closes deposits until you top it up.</div>
            )}
            <button
              className="btn btn-primary btn-block"
              disabled={busy || bondUnits < v.config.minBond || balance < total}
              onClick={() =>
                needsApproval
                  ? approve(token, sym, v.manager, total)
                  : send('Buy seat', { address: v.manager, abi: managerAbi, functionName: 'buySeat', args: [seat.buyPrice, priceUnits, bondUnits] })
              }
            >
              {balance < total ? `Not enough ${sym}` : needsApproval ? `Approve ${sym}` : step === 'Buy seat' ? 'Buying…' : free ? 'Take the seat' : `Buy seat for ${fmt(seat.buyPrice)} ${sym}`}
            </button>
          </div>
        )
      )}

      <button className="text-btn left" disabled={busy || !account} onClick={() => send('Settle seat tax', { address: v.manager, abi: managerAbi, functionName: 'settleSeatTax' })}>
        Pay accrued tax to LPs now
      </button>
    </Card>
  )
}

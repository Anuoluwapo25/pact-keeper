import { useEffect, useState } from 'react'
import type { Address } from 'viem'
import { registryAbi } from '../generated/abis'
import { bondAmount, bondSymbol, forgetCuratorName, listVaultRecords, readCuratorProfile, readVaultDetail, MODE_NAME, type VaultDetail } from '../lib/data'
import { useApp, useLoad } from '../lib/app'
import { DEPLOYMENT } from '../lib/config'
import { sameAddr } from '../lib/chain'
import { Link } from '../lib/router'
import { PageHead } from '../components/Shell'
import { fmtPct } from '../components/Perf'
import { Avatar, Badge, Card, Empty, Loading, PairIcon, ReadError, Stat, Tag } from '../ui'
import { fmtDuration, fmtNum, shortAddr } from '../format'
import { isPruned } from '../status'

export default function CuratorHub() {
  const { account, connect } = useApp()
  if (!account) {
    return (
      <>
        <PageHead title="Curator hub" lede="Register, bond, and act on what needs you." />
        <Empty title="Connect your wallet" action={<button className="btn btn-primary btn-sm" onClick={connect}>Connect wallet</button>}>
          Your curator profile and vaults are tied to your address.
        </Empty>
      </>
    )
  }
  return <Hub account={account} />
}

function Hub({ account }: { account: Address }) {
  const profileLoad = useLoad(`profile:${account}`, async () => ({ p: await readCuratorProfile(account) }), 20_000)
  const profile = profileLoad.data
  const seatsLoad = useLoad(
    `hub:${account}`,
    async () => {
      const records = await listVaultRecords()
      const details = await Promise.all(records.map((r) => readVaultDetail(r.vault, account).catch(() => undefined)))
      return details.filter((d): d is VaultDetail => !!d)
    },
    15_000,
  )
  const seats = seatsLoad.data

  const p = profile?.p
  const all = seats
  const mine = (all ?? []).filter((d) => d.curators.some((c) => sameAddr(c.address, account)))
  // Seats worth buying: free ones, or ones whose holder is underperforming on the hook's uptime record.
  const opportunities = (all ?? []).filter(
    (v) => v.seat && !sameAddr(v.seat.holder, account) && (v.seat.buyPrice === 0n || v.perf.uptime < 0.9),
  )
  // Only what the contracts let you do now, each linked to where you do it.
  const tasks = mine.flatMap((v) => {
    const me = v.curators.find((c) => sameAddr(c.address, account))!
    const out: { vault: VaultDetail; text: string; tone: 'warning' | 'negative'; action: string; hash: string; about: string }[] = []
    // `about` completes the link's name for screen readers, whose list of links has no surrounding text.
    const add = (tone: 'warning' | 'negative', text: string, action: string, hash: string, about = '') => out.push({ vault: v, text: `${v.name}: ${text}`, tone, action, hash, about: `${about} in ${v.name}` })
    const sym = bondSymbol(v)
    if (!me.active || me.suspended) {
      // Removed or suspended: getting the remaining bond back is all that's left. Paying out waits for the 7-day delay
      // and for the curator to be past slashing.
      if (me.bond === 0n || me.slashable) return out
      const why = !me.active ? (me.suspended ? 'You were slashed and removed.' : 'You were removed.') : 'You were slashed and are suspended.'
      if (me.pendingWithdrawal === 0n) add('warning', `${why} Request your remaining ${fmtNum(bondAmount(v, me.bond))} ${sym} bond back.`, 'Request bond', 'curator-panel')
      else if (me.bondUnlockAt <= v.blockTime) add('warning', `${why} Your bond withdrawal has unlocked.`, 'Withdraw bond', 'curator-panel')
      return out
    }
    // A pruned vault can't be rebalanced and never reopens deposits, so bonding and proposing there achieve nothing.
    if (isPruned(v)) return out
    const holder = !!v.seat && sameAddr(v.seat.holder, account)
    const short = v.config.minBond - (me.bond - (holder ? v.seat!.taxOwed : 0n))
    if (short > 0n) {
      add('warning', `Post at least ${fmtNum(bondAmount(v, short))} ${sym} more bond. Deposits are closed until you do${holder && v.seat!.buyPrice === 0n ? ', and anyone can take your seat for free' : ''}.`, 'Post bond', 'curator-panel')
    }
    // Without bond there is nothing to slash (PactManager.isSlashable), though slashableIn still counts down.
    if (me.bond > 0n && (me.slashable || me.slashableIn > 0)) {
      const fix = v.config.mode === 0 ? 'rebalance' : v.config.mode === 1 ? 'propose a new range' : 'propose a new range or approve one'
      add('negative', me.slashable ? `Out of range past the limit, so you can be slashed now. ${fix[0].toUpperCase()}${fix.slice(1)} to restart your clock before anyone reports it.` : `Out of range: ${fix} within ${fmtDuration(me.slashableIn)} or you can be slashed.`, v.config.mode === 0 ? 'Rebalance' : 'Propose', 'curator-panel')
    }
    const executable = v.lastRebalance + v.minInterval <= v.blockTime
    for (const pr of v.proposals) {
      if (pr.status !== 'pending') continue
      const priceIn = v.tick >= pr.lower && v.tick < pr.upper
      if (pr.have >= pr.need) {
        // execute re-checks the range and the cooldown. Its in-block price check is about the block it lands in, which
        // no read can see.
        if (priceIn && executable) add('warning', `Proposal #${pr.id} has its approvals. Anyone can execute it.`, 'Execute', `proposal-${pr.id}`, ` proposal #${pr.id}`)
        continue
      }
      // Curators approve only in Collaborative mode, never their own proposal, and only while the range holds the price.
      if (v.config.mode !== 2 || !priceIn) continue
      if (sameAddr(pr.proposer, account) || pr.approvers.some((a) => sameAddr(a, account))) continue
      add('warning', `Proposal #${pr.id} needs your review (${pr.have} of ${pr.need} approvals).`, 'Review', `proposal-${pr.id}`, ` proposal #${pr.id}`)
    }
    return out
  })

  return (
    <>
      <PageHead title="Curator hub" lede="Everything waiting on you." />
      {!profile ? (
        profileLoad.error ? <ReadError what="your curator profile" load={profileLoad} /> : <div className="card"><Loading what="your curator profile" className="sk-chart" /></div>
      ) : !p ? (
        <Register />
      ) : (
        <>
          <section className="figures">
            <Stat label="Active vaults" value={p.stats.activeVaults} />
            <Stat label="Rebalances" value={p.stats.rebalances} />
            <Stat label="Proposals · approvals" value={`${p.stats.proposals} · ${p.stats.approvals}`} />
            <Stat label="Times slashed" value={p.stats.slashes} />
          </section>
          <ReadError what="your vaults" load={seatsLoad} />
          <div className="layout">
            <div className="main-col">
              <Card title="Needs your attention">
                {!all ? (
                  !seatsLoad.error && <Loading what="your tasks" className="sk-line" />
                ) : tasks.length === 0 ? (
                  <p className="fine">Nothing is waiting on you right now.</p>
                ) : (
                  <ul className="task-list">
                    {tasks.map((t, i) => (
                      <li key={i}>
                        <Badge tone={t.tone}>{t.tone === 'negative' ? 'Urgent' : 'To do'}</Badge>
                        <span>{t.text}</span>
                        <Link className="btn btn-secondary btn-sm" to={`/vaults/${t.vault.address}#${t.hash}`}>{t.action}<span className="sr-only">{t.about}</span></Link>
                      </li>
                    ))}
                  </ul>
                )}
              </Card>
              <Card title="Your vaults">
                {!all ? (
                  !seatsLoad.error && <Loading what="your vaults" className="sk-line" />
                ) : mine.length === 0 ? (
                  <p className="fine">You’re not a curator of any vault yet. Vault owners choose curators when they create a vault, or add them later.</p>
                ) : (
                  <div className="workspace-table-scroll" role="region" aria-label="Your vaults" tabIndex={0}>
                    <table className="table">
                      <thead><tr><th>Vault</th><th>Mode</th><th>Your status</th><th className="num-col">Your bond</th></tr></thead>
                      <tbody>
                        {mine.map((v) => {
                          const me = v.curators.find((c) => sameAddr(c.address, account))!
                          const holder = !!v.seat && sameAddr(v.seat.holder, account)
                          return (
                            <tr key={v.address}>
                              <td><Link to={`/vaults/${v.address}`} className="vault-cell"><PairIcon a={v.market.base} b={v.market.quote} size={22} /><strong>{v.name}</strong></Link></td>
                              <td>{MODE_NAME[v.config.mode]}</td>
                              <td>
                                {!me.active ? <Badge tone="neutral">Removed</Badge> : me.suspended ? <Badge tone="negative">Suspended</Badge> : me.bond - (holder ? v.seat!.taxOwed : 0n) < v.config.minBond ? <Badge tone="warning">Needs bond</Badge> : <Badge tone="positive">Bonded</Badge>}
                                {holder && me.active && !me.suspended && (
                                  <div className="subtle" style={{ fontSize: 12.5, marginTop: 4 }}>
                                    Your seat: {fmtNum(bondAmount(v, v.seat!.price))} {bondSymbol(v)}, tax {fmtNum(bondAmount(v, v.seat!.taxPerDay))} {bondSymbol(v)}/day. Uptime {fmtPct(v.perf.uptime, 0)}.
                                  </div>
                                )}
                              </td>
                              <td className="num-col num">{fmtNum(bondAmount(v, me.bond))} / {fmtNum(bondAmount(v, v.config.minBond))} {bondSymbol(v)}</td>
                            </tr>
                          )
                        })}
                      </tbody>
                    </table>
                  </div>
                )}
              </Card>
              <Card title="Seats you could take" action={<Link className="text-btn" to="/league">League</Link>}>
                {!all ? (
                  !seatsLoad.error && <Loading what="seats" className="sk-line" />
                ) : opportunities.length === 0 ? (
                  <p className="fine">No free or underperforming seats right now. Every open-seat curator is above 90% uptime.</p>
                ) : (
                  <ul className="task-list">
                    {opportunities.map((v) => (
                      <li key={v.address}>
                        <Badge tone={v.seat!.buyPrice === 0n ? 'positive' : 'warning'}>{v.seat!.buyPrice === 0n ? 'Free' : `Uptime ${Math.round(v.perf.uptime * 100)}%`}</Badge>
                        <span>{v.name}: {v.seat!.buyPrice === 0n ? 'the holder was slashed or ran out of bond' : `seat for ${fmtNum(bondAmount(v, v.seat!.buyPrice))} ${bondSymbol(v)}`}</span>
                        <Link className="btn btn-secondary btn-sm" to={`/vaults/${v.address}#curators`}>View seat</Link>
                      </li>
                    ))}
                  </ul>
                )}
              </Card>
            </div>
            <aside className="side-col">
              <ProfileEditor name={p.name} bio={p.metadataURI} address={account} />
            </aside>
          </div>
        </>
      )}
    </>
  )
}

function Register() {
  const { send, busy, account } = useApp()
  const [name, setName] = useState('')
  const [bio, setBio] = useState('')
  return (
    <div className="layout">
      <div className="main-col">
        <Card title="Register as a curator">
          <p className="card-lede">Registering puts you in the curator directory, so vault owners can choose you. Your name and description are shown as self-reported. Your track record builds up on-chain as you work.</p>
          <div className="stack">
            <label className="field">
              <span>Name</span>
              <input value={name} maxLength={48} onChange={(e) => setName(e.target.value)} placeholder="e.g. Range Desk" />
            </label>
            <label className="field">
              <span>Strategy and pools <Tag kind="self" /></span>
              <textarea rows={4} value={bio} maxLength={400} onChange={(e) => setBio(e.target.value)} placeholder="How you manage ranges, which pairs you cover, how to reach you." />
            </label>
            <button
              className="btn btn-primary"
              disabled={busy || !name.trim()}
              onClick={() => send('Register', { address: DEPLOYMENT!.registry, abi: registryAbi, functionName: 'register', args: [name.trim(), bio.trim()] }).then(() => account && forgetCuratorName(account))}
            >
              Register
            </button>
          </div>
        </Card>
      </div>
      <aside className="side-col">
        <Card title="What curators do">
          <ul className="bullets small">
            <li>Keep each vault’s range around the price, within the owner’s rules.</li>
            <li>Post a bond in every vault you manage. It can be slashed only if a vault stays out of range past its limit and you did nothing about it.</li>
            <li>You never control LP funds. You can only move the range.</li>
          </ul>
        </Card>
      </aside>
    </div>
  )
}

function ProfileEditor({ name, bio, address }: { name: string; bio: string; address: Address }) {
  const { send, busy } = useApp()
  const [n, setN] = useState(name)
  const [b, setB] = useState(bio)
  useEffect(() => {
    setN(name)
    setB(bio)
  }, [name, bio])
  return (
    <Card title="Your profile" action={<Link className="text-btn" to={`/curators/${address}`}>Public view</Link>}>
      <div className="profile-mini">
        <Avatar address={address} size={36} />
        <span className="mono subtle">{shortAddr(address)}</span>
      </div>
      <div className="stack">
        <label className="field">
          <span>Name</span>
          <input value={n} maxLength={48} onChange={(e) => setN(e.target.value)} />
        </label>
        <label className="field">
          <span>Strategy and pools <Tag kind="self" /></span>
          <textarea rows={4} value={b} maxLength={400} onChange={(e) => setB(e.target.value)} />
        </label>
        <button
          className="btn btn-secondary"
          disabled={busy || !n.trim() || (n === name && b === bio)}
          onClick={() => send('Update profile', { address: DEPLOYMENT!.registry, abi: registryAbi, functionName: 'updateProfile', args: [n.trim(), b.trim()] }).then(() => forgetCuratorName(address))}
        >
          Save
        </button>
      </div>
    </Card>
  )
}

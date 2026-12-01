import { bondAmount, bondSymbol, type VaultSummary } from './lib/data'
import { sameAddr } from './lib/chain'
import { fmtNum, shortAddr } from './format'
import type { Tone } from './ui'

type Seat = VaultSummary['curators'][number]
const nameOf = (c: Seat) => c.name ?? shortAddr(c.address)

/** A vault's state as one badge, worst first, so every page says the same thing. When deposits are closed, `closed`
 *  says why and what reopens them. */
export function vaultStatus(v: VaultSummary): { tone: Tone; label: string; closed?: string } {
  const closed = v.depositsOpen ? undefined : closedReason(v)
  if (v.curators.some((c) => c.slashable)) return { tone: 'negative', label: 'Curator slashable', closed }
  if (v.curators.some((c) => c.active && c.suspended)) return { tone: 'negative', label: 'Curator slashed', closed }
  if (closed) return { tone: 'neutral', label: 'Deposits closed', closed }
  if (!v.inRange) return { tone: 'warning', label: 'Out of range' }
  return { tone: 'positive', label: 'Active' }
}

/** The hook keeps no record of a pruned vault. It has none either in the block that registers a vault, but the
 *  factory prunes only PRUNE_AFTER (1 day) after creation, so a younger vault is never taken for a pruned one. */
export const isPruned = (v: VaultSummary) => v.perf.totalSeconds === 0 && v.blockTime - v.createdAt >= 86_400

/** In the order PactManager.depositsOpen checks them. A slash suspends the curator, and a suspended curator keeps
 *  deposits closed, so a slash alone never reopens them. */
function closedReason(v: VaultSummary): string {
  if (isPruned(v)) return 'This vault was pruned from its pool, so it can’t be rebalanced any more. Deposits are closed for good.'
  const active = v.curators.filter((c) => c.active)
  const removed = active.length > 1 ? 'once the owner removes them' : 'once the owner replaces them with a bonded curator'
  const owed = (c: Seat) => (v.seat && sameAddr(c.address, v.seat.holder) ? v.seat.taxOwed : 0n)
  const low = active.filter((c) => c.bond - owed(c) < v.config.minBond)

  // The contract holds deposits for the last curator removed while slashable.
  const former = v.curators.filter((c) => !c.active && c.slashable).sort((a, b) => b.removedAt - a.removedAt)[0]
  if (former) {
    const only = active.length > 0 && !low.length && !active.some((c) => c.slashable || c.suspended)
    return `${nameOf(former)}, a former curator, can still be slashed for time the vault spent out of range.${only ? ' Deposits reopen once anyone reports it.' : ''}`
  }
  const slashable = active.find((c) => c.slashable)
  if (slashable) {
    const after = v.seat ? 'once a bonded curator takes the seat, which a slash makes free' : removed
    return `${nameOf(slashable)} left the vault out of range past its limit and can be slashed. Deposits reopen if they act before anyone reports it. After a slash, they reopen ${after}.`
  }
  const suspended = active.find((c) => c.suspended)
  if (suspended) {
    return v.seat
      ? `${nameOf(suspended)} was slashed and is suspended, so the seat is free. Deposits reopen once a bonded curator takes it.`
      : `${nameOf(suspended)} was slashed and is suspended. Deposits reopen ${removed}.`
  }
  if (low.length) {
    const min = `${fmtNum(bondAmount(v, v.config.minBond))} ${bondSymbol(v)}`
    const who = low.length === 1 ? `${nameOf(low[0])} has` : `${low.length} curators have`
    const free = v.seat?.buyPrice === 0n ? ', or a bonded curator takes the seat, which is free' : ''
    return `${who} less than the minimum bond of ${min}. Deposits open once ${low.length === 1 ? 'they post' : 'each posts'} it${free}.`
  }
  if (active.length === 0) {
    return v.seat
      ? 'Nobody holds the seat. Deposits open once a bonded curator takes it, which costs nothing.'
      : 'The vault has no curator. Deposits open once the owner adds one and they post the minimum bond.'
  }
  return 'Deposits are closed right now.'
}

/** What a proposal needs before anyone can execute it, in the one wording used for the threshold: approvals from
 *  the active, unsuspended curators other than the proposer, or the owner's when there are none
 *  (PactManager.approvalStatus). */
export function approvalsText(v: VaultSummary): string {
  const others = Math.max(0, v.curators.filter((c) => c.active && !c.suspended).length - 1)
  const k = Math.min(v.config.threshold, others)
  if (v.config.mode === 1 || k <= 0) return 'the vault owner’s approval'
  return k === 1 ? '1 approval from another curator' : `${k} approvals from other curators`
}

# PactLiquidity — Architecture (v2.1: open pools, uptime record, Harberger seats)

Core principle: **liquidity management is delegated, not surrendered.** The LP chooses who manages the position, what they may do, and who must agree. The contracts enforce all of it, and the LP can always leave.

Toolchain: Foundry, solc 0.8.26 (pinned to match v4-core's `PoolManager`), optimizer with 200 runs. Uses OpenZeppelin `BaseHook` from `uniswap-hooks`, OpenZeppelin `Clones`, and v4-core test `Deployers` for tests.

## Contracts

```
             createVault(params)                               register / updateProfile
LP ───────► PactFactory ──deploys──► PactVault ◄── rebalance / receiveSlash ── PactManager (EIP-1167 clone)
                 │   │                   │  ▲                                         │   ▲
                 │   └─ clone + init ────┼──┼─────────────────────────────────────────┘   │ curators: propose, approve,
                 │                       │  │ onRangeChanged                               │ rebalance, bonds
                 └─ registerVault ──► PactHook ◄── beforeAddLiquidity, before/afterSwap ── PoolManager (v4)
                                                                      CuratorRegistry ◄── record* (managers only)
```

| Contract | Responsibility | Size (runtime, solc 0.8.26) |
|---|---|---|
| `PactHook` | Pool-level enforcement: liquidity access, start-of-block price, per-vault out-of-range clocks | 9.7 KB |
| `PactVault` | Funds: LP shares, the position, idle balances, the **mandate checked at execution** | 16.9 KB |
| `PactManager` | Authority: mode, curators, bonds, proposals, approvals, curator changes, slashing, the seat market | 19.3 KB |
| `CuratorRegistry` | Curator profiles (self-reported) and records (on-chain, written by managers) | 4.9 KB |
| `PactFactory` | Deploys and wires each vault and manager, registers vaults with the hook, creates pools | 5.7 KB |
| `PactVaultDeployer` | External library that holds the vault's creation code, so the factory stays under 24 KB | 20.7 KB |

**Why the work is split this way.** The vault holds money and decides *whether* a move is allowed. The manager decides *who* may ask for a move. The vault checks the mandate itself, so no combination of approvals can get around a rule. The modes, bonds and proposals would not fit in the vault (24 KB limit), and keeping them apart means a bug in governance code can't touch share accounting.

**Why one manager per vault, as a clone.** Each vault's bonds and proposals live in their own contract, so one vault's configuration or bug can't affect another. Clones make that cheap to deploy.

## PactHook

Permissions: `beforeAddLiquidity`, `beforeSwap`, `afterSwap`, and no delta-returning flags. The address is mined with `HookMiner`. Every IHooks entry point has `onlyPoolManager`. Removing liquidity never calls the hook.

- **Registry.** `registrar` is immutable and is the factory. `registerVault(key, vault)` checks that:
  - the pool uses this hook and is initialized;
  - the vault's pool matches;
  - the vault isn't already registered;
  - the pool has fewer than `MAX_VAULTS_PER_POOL` (8) vaults.

  It then copies the vault's range and width limits into the hook, into one packed slot: `VaultState { registered, tickLower, tickUpper, minWidth, maxWidth, outOfRangeSince }`. `unregisterVault` frees a slot, but only if the vault's position holds no liquidity (the factory's prune path). A pruned vault's manager reports deposits closed from then on, so the vault is withdraw-only.
- **Open pools, bound vaults.** Anyone can add or remove liquidity in a Pact pool, so pools can be as deep as any other. Pact pools use a static LP fee (the factory rejects dynamic-fee keys). When the `sender` is a vault registered for this pool, `beforeAddLiquidity` also requires the add to match the vault's stored range and width limits. Every v4 position is keyed by its owner, so nobody but the vault can touch a vault's position (checked by an invariant test).
- **Start-of-block price.** `beforeSwap` stores `sqrtPriceX96` on the first swap of each block, packed with the block number in one slot.
- **Per-vault clocks.** `afterSwap` reads the tick once, then loops over the pool's vaults (at most 8). For each one it starts or clears `outOfRangeSince` using the stored range, with no external calls. The vault calls `onRangeChanged(lower, upper)` inside its rebalance callback, *before* it adds liquidity to the new range. That updates the stored range and restarts that vault's clock.
- **Uptime record.** `VaultStats { registeredAt, inRangeSeconds, inRangeSince }` per vault, written only when a vault enters or leaves its range (so swaps that don't change a vault's status cost no extra writes). `uptime(vault)` returns time in range and time since registration, including the current open period. This is the vault's objective performance record since it was registered; the app's Curator league ranks vaults by it.

## PactVault

- **Immutable mandate:** pool key, `manager`, `minWidthTicks`, `maxWidthTicks`, `minRebalanceInterval`, `maxPriceDeviationBps`, `maxOutOfRangeDuration`. There are no setters. The constructor rejects a mandate whose widths are not positive and ordered, whose `maxPriceDeviationBps` is above 100%, or whose `minRebalanceInterval` is not shorter than `maxOutOfRangeDuration`, so a curator always has time to act between the cooldown ending and the limit passing.
- **Deposit and withdraw.** Shares are a pro-rata claim on {position liquidity, `idle0`, `idle1`}. No oracle is needed, rounding favours the vault, and the liquidity casts are checked. `MIN_SHARES` are minted to a dead address. `deposit(amount0Max, amount1Max, minShares)` and `withdraw(shares, amount0Min, amount1Min)` carry slippage limits. `deposit` first asks the manager to settle accrued seat tax (so new shares are priced with it already paid in), then requires `manager.depositsOpen()`: the hook still tracks the vault, every active curator is bonded, none is suspended, and no curator is slashable. **`withdraw` reads nothing from the manager.**
- **`rebalance(lower, upper)`** can only be called by the manager. It checks:
  - range shape (width and alignment);
  - the range contains the current price (`checkRange`);
  - the cooldown has passed;
  - the in-block price deviation is within the limit.

  It then collects fees, removes all liquidity, switches the range, calls `hook.onRangeChanged`, re-adds as much liquidity as the idle balances allow, and increments `rebalanceCount`, which proposals use as their epoch. The vault never swaps: what the balances can't fund in the new range stays idle (see Known limitations).
- **`receiveSlash(amount, inCurrency0)`** can only be called by the manager. It pulls tokens with `transferFrom` and adds them to idle, which raises every share's value.

## PactVault: fee record

`feesEarned0` / `feesEarned1` accumulate every fee the position collects. Fees are collected (zero-delta poke) on every deposit, withdrawal and rebalance, and by `collectFees()`, which anyone can call. Rebalances now collect fees *before* removing liquidity, so fees are never mixed into principal. `createdAt` lets the app compute fee APR = fees value ÷ current value, annualised over the vault's age.

## PactManager

**Configuration** (fixed at initialization, validated against the number of curators):

| | Autonomous | Approval | Collaborative |
|---|---|---|---|
| Curators | exactly 1 | 1–5, not the owner | 2–5 |
| Who moves the range | the curator, via `rebalance` | `propose`, then the **owner** approves, then `execute` | `propose`, then `threshold` approvals from **other** curators, then `execute` |
| `threshold` | 0 | 0 | 1 … curators − 1 |
| `proposalTtl` | — | 10 min – 30 days | 10 min – 30 days |

Other settings: `changeDelay` (notice period for curator changes), `minBond`, `slashBps`, `reporterBountyBps`, and the bond token (`currency0` or `currency1`, so slashed bonds become LP assets).

**Proposal lifecycle.**
- `propose` checks the range against the mandate *now* (`vault.checkRange`) and records `epoch = vault.rebalanceCount()`. It also cancels the proposer's previous pending proposal, so each curator has at most one live proposal.
- `approve` blocks self-approval and repeat approvals, and needs an active, unsuspended curator (or the owner, in Approval mode). The proposer must still be active and unsuspended. In Collaborative mode a curator's approval also needs a range that still contains the price (`vault.checkRange`), because approving restarts that curator's slashing window.
- `execute` needs the proposal to be pending, not expired, and in the current epoch, with an active proposer and enough approvals. Anyone can call it, so an approved move never waits on the curators. The proposal is marked `Executed` *before* the vault call, and the vault re-checks the whole mandate.
- `cancel` is the owner's way to reject. A proposer can't withdraw a proposal (proposing restarted their slashing window); they replace it by proposing again.
- `approvalStatus` counts approvals at call time over the *current* curator set. Approvals from removed or suspended curators stop counting. If fewer eligible approvers remain than the threshold, the requirement drops to the eligible count. If none remain, the owner must approve.

**Replay and stale-proposal protection.** The epoch is tied to the rebalance count, so any executed rebalance invalidates every older proposal. Each proposal can execute only once and has a deadline.

**Bonds.** Bonds are per curator: `postBond`, then `requestBondWithdrawal` (7-day delay), then `executeBondWithdrawal`. A pending withdrawal stays slashable, and being removed restarts its delay, so a removed curator's bond stays within reach for 7 days after they leave. An active, unsuspended curator can't go below `minBond` while LPs are in the vault.

**Mode-aware slashing.** `slash(curator)` can be called by anyone, once per curator, and suspends them. While the vault has no LPs only the reporter's bounty is taken, since there is nobody to compensate. A bond can't be withdrawn while its owner is slashable. A curator is slashable when:

```
since  = hook.outOfRangeSince(vault)                    (≠ 0)
start  = max(since, curator.activatedAt, curator.lastActionAt)
end    = curator.active ? now : curator.removedAt
end − start > vault.maxOutOfRangeDuration
```

`lastActionAt` is updated by a valid `propose`, an `approve` of a proposal that could execute now, and an autonomous `rebalance`. So:

- A curator whose proposal was ignored isn't slashed for others' inaction.
- In collaborative mode, only the curators who did nothing are slashed.
- A curator who left before the episode started is never slashed for it.
- A curator who was removed in the middle of an episode stays liable for their own tenure, until their bond is withdrawn.
- A curator who leaves and comes back during the same episode resumes their window where it stopped (`activatedAt` is moved back by the time already spent), so selling a seat and buying it back can't restart the clock. A curator who was slashed has paid for that window and starts a new one.

Deposits are closed while any active curator is slashable, and while the last curator who left in a slashable state still is, so nobody can deposit just ahead of a slash and take a share of it.

Market losses never count. Only time out of range does, which anyone can verify on-chain.

**Revocation.** The owner calls `scheduleCuratorChange(curator, add)`. After `changeDelay` (chosen at creation; it can be zero), anyone can call `executeCuratorChange`, which refuses a change that no longer matches the state it was scheduled against (the curator joined or left since; the manager keeps each tenure's real start for this, because `activatedAt` can be moved back). A scheduled change does not expire: it stays executable until the owner calls `cancelCuratorChange`. The owner can `removeSuspendedCurator` at once. A curator must be registered before they can be added. An Autonomous vault never has more than one active curator. In a seat-market vault `scheduleCuratorChange` is not available: the seat market alone decides who curates, and the owner keeps only `removeSuspendedCurator`.

**Harberger seat market** (Autonomous vaults with `seatTaxBpsPerDay > 0`, at most 10%/day):
- The seat holder is the vault's single active curator. `seatPrice` is self-assessed, starts at 20 × `minBond`, and is capped at `MAX_SEAT_PRICE` (2^128 − 1) so the tax formula can't overflow.
- Tax accrues continuously at `seatPrice × seatTaxBpsPerDay / 10,000` per day, and only while the vault has LPs. `_settleSeatTax` moves it from the holder's bond to the vault's LPs (via `receiveSlash`). It runs before every bond change, slash, re-price, purchase and deposit, and anyone can trigger it with `settleSeatTax()`.
- `buySeat(maxPrice, newPrice, bondAmount)`: the buyer (a registered curator) pays the current price straight to the holder, posts a bond (total at least `minBond`), and takes over immediately; the old holder is removed. `maxPrice` stops the holder from raising the price under the buyer.
- The seat is **free** when the holder is suspended (slashed), when their bond can't cover the tax owed (foreclosure: the bond is exhausted and the price drops to 0), or when the curator named at creation still has no bond `SEAT_BOND_GRACE` (1 day) after joining. Until then their price stands, so they have time to post a first bond. A holder who bought the seat, or whose bond was emptied by tax, gets no grace.
- A seller stays slashable for an out-of-range episode during their tenure (their window ends at removal), so selling can't dodge a slash. Their bond stays theirs, behind the usual 7-day withdrawal delay.
- `depositsOpen` uses the holder's bond net of tax owed, so an under-bonded holder closes deposits without anyone settling first.

## CuratorRegistry

- **Self-reported:** `register(name, metadataURI)` and `updateProfile`. Nothing checks these.
- **On-chain records**, written only by managers the factory authorized: vaults joined and active, rebalances, proposals, approvals, slashes, total slashed, last action.
- There is deliberately **no reputation score and no performance number.** The app shows counts, live bond at stake, value under management, and an event-based history, labelled by source.

## PactFactory

`createVault(params)` does the following in one transaction:

1. Clones the manager.
2. Deploys the vault through `PactVaultDeployer`, with the manager address set in the vault.
3. Authorizes the manager in the registry.
4. Initializes the manager with `owner = msg.sender`.
5. Registers the vault with the hook.

`initializePool` creates Pact pools. `pruneVault` frees a pool slot when a vault never received a deposit and is older than a day. Pruning is final: the vault takes no deposits afterwards. That stops anyone from filling a pool's 8 slots with empty vaults; a vault that holds even dust keeps its slot.

## Deposit / withdraw / rebalance flow

```
User/manager ─► PactVault.deposit | withdraw | rebalance   (nonReentrant; deposit settles seat tax first)
                  └─► poolManager.unlock(abi.encode(Action, params))
                        └─► PactVault.unlockCallback   [msg.sender == poolManager]
                              1. poke: modifyLiquidity(Δ=0) → fees into idle (skipped when L == 0)
                              2. deposit:   modifyLiquidity(+ΔL)
                                 withdraw:  modifyLiquidity(−ΔL)
                                 rebalance: modifyLiquidity(−L_all) at the old range
                                            → hook.onRangeChanged(new range)
                                            → modifyLiquidity(+L_new) at the new range
                              3. settle the net delta per currency (sync/transfer/settle, or take)
```

## Security notes

| Risk | Mitigation |
|---|---|
| Curators take LP funds | Curators only reach the vault through the manager, and the manager can only call `rebalance` and `receiveSlash`. No path pays LP assets to a curator. Checked by invariant tests. |
| Approvals get around the rules | The vault checks the mandate when the rebalance executes, whoever approved it. |
| Self-approval, duplicate approval | Both are explicitly rejected. Approvals are counted over the current curator set. |
| Replay, double execution, stale proposals | Epoch tied to `rebalanceCount`, a deadline, and the `Executed` status set before the external call. |
| One vault affects another | Separate positions, a packed per-vault state in the hook, one manager clone per vault, and the isolation invariant test. |
| Seat buyer front-run by a price increase | `buySeat` takes `maxPrice` and reverts if the price is higher. |
| Selling the seat to escape a slash | The seller stays liable for the episode up to their removal time, and buying the seat back resumes their window instead of restarting it. A seat passed between different addresses still gives each a full window (known limitation). |
| Seat market frozen by an overflowing price | `seatPrice` is capped at `MAX_SEAT_PRICE`. |
| A new seat taken before its named curator bonds | An unbonded holder's price stands for `SEAT_BOND_GRACE`. |
| Depositing ahead of a slash or a tax payment to share in it | Deposits settle seat tax first and are closed while a curator is slashable. A depositor who enters before that moment still shares the credit (known limitation). |
| Share inflation through an overflowing cast | Checked casts in share pricing, and `minShares` on deposit. |
| Seat holder hiding under-bonding | Deposits close when bond − tax owed < `minBond`; a bankrupt holder's seat is free. |
| Outsider LPs interfering with vaults | Positions are keyed by owner; the invariant `outsideLPsCantTouchVaultPosition` checks it. |
| Vault slots in a pool filled by griefers | Partial: cap of 8, factory-only registration, and pruning of vaults that never received a deposit. A vault holding dust can't be pruned; the workaround is a pool with another fee tier. |
| Unfair slashing | Each curator's window restarts on any valid action. Removed curators are liable only for their own tenure. Slashing only ever covers time out of range. The mandate requires `minRebalanceInterval < maxOutOfRangeDuration`. |
| Owner abuse | The owner can't touch the mandate or funds, and can't evict a seat holder. Elsewhere curator changes wait `changeDelay`, which the creator chooses (it can be zero). Withdrawals are always open. |
| In-block price manipulation | The start-of-block price check on rebalances. Moving the pool price into a vault's range to restart its clock, and manipulation across blocks, are known limitations (`IPriceOracle` placeholder). |
| Reentrancy | `nonReentrant` on the vault and the manager. State changes happen before external calls. `deposit` settles seat tax before taking its own lock, because the settlement pays in through `receiveSlash`. Pool settlement nets to zero or `unlock` reverts. |
| Token compatibility | Standard ERC20 only. Idle balances are tracked explicitly (not `balanceOf`), so tokens sent directly to the vault can't change share prices. |

Known limitations: not audited. The vault never swaps, so a rebalance after the price has fully left the range can deploy little or nothing while still clearing the clock. The clock reads the pool's own price. Vault governance is owner-based rather than a vote weighted by LP shares. Each curator can be slashed once per vault until re-added. There is one position per vault. The registry stores counts, not returns. The README lists the rest.

# PactLiquidity — Architecture (v2.1: open pools, uptime record, Harberger seats)

Core principle: **liquidity management is delegated, not surrendered.** The LP chooses who manages the position, what they may do, and who must agree. The contracts enforce all of it, and the LP can always leave.

Toolchain: Foundry, solc 0.8.26 (pinned to match v4-core's `PoolManager`), optimizer with 200 runs. Uses OpenZeppelin `BaseHook` from `uniswap-hooks`, OpenZeppelin `Clones`, and v4-core test `Deployers` for tests.

## Contracts

Once per network, `script/DeployPact.s.sol` deploys `CuratorRegistry`, a `PactManager` implementation and `PactFactory`, and calls `setFactory` on the registry. It then deploys `PactHook` at an address mined with `HookMiner`, with the factory as its registrar, and calls `setHook` on the factory. After that, every vault comes from one `createVault` transaction:

```mermaid
sequenceDiagram
    participant F as PactFactory
    participant M as PactManager clone
    participant V as PactVault
    participant R as CuratorRegistry
    participant H as PactHook
    Note over F: createVault(params)<br/>reverts: no hook set,<br/>another hook, or<br/>a dynamic fee
    F->>M: Clones.clone<br/>creates the clone
    F->>V: PactVaultDeployer.deploy<br/>by DELEGATECALL<br/>creates the vault
    Note over V: the constructor checks<br/>the mandate and the<br/>initial range's shape
    F->>R: authorizeManager(manager)
    F->>M: initialize, with<br/>owner = the caller
    M->>R: isRegistered, recordJoined<br/>for each curator
    F->>H: registerVault(key, vault)
    H->>V: poolId, activeRange,<br/>widthLimits
    Note over H: starts the uptime<br/>record, checks<br/>the clock
```
Source: `DeployPact._pact` (script), `PactFactory.createVault`, `PactVaultDeployer.deploy`, `PactVault` constructor, `CuratorRegistry.authorizeManager`, `PactManager.initialize`, `PactManager._addCurator`, `CuratorRegistry.recordJoined`, `PactHook.registerVault`, `PactHook._updateRangeStatus`.

`PactVaultDeployer.deploy` is an external library function, so the factory runs it by DELEGATECALL and the vault is created from the factory's own address. The registry authorizes the manager before `initialize` because adding each curator calls `recordJoined`. `registerVault` comes last and starts the vault's clock at once if the initial range does not contain the price. Anyone can call `createVault`. Apart from its own three checks, the transaction reverts in these cases:

- the vault constructor rejects the mandate (`InvalidMandate`) or the initial range's shape (`InvalidRange`);
- the configuration or a curator fails `initialize` (`InvalidConfig`, `CuratorNotRegistered`, `CuratorAlreadyActive`);
- the pool is not initialized yet (`PoolNotInitialized`);
- the pool already has 8 vaults (`TooManyVaults`).

`authorizeManager`, `registerVault` and `unregisterVault` accept only the factory (`NotFactory`, `NotRegistrar`), and `initialize` runs once (`AlreadyInitialized`). The factory also creates pools (`initializePool`, which calls the PoolManager's `initialize`) and frees slots (`pruneVault`, which calls the hook's `unregisterVault`).

Once a vault runs, this is who calls whom. Each box names the funds that contract holds.

```mermaid
flowchart TB
    LP[LPs]
    U["Curators,<br/>the owner,<br/>anyone"]
    X["Swappers,<br/>outside LPs"]
    V["PactVault<br/>issues LP shares,<br/>holds idle tokens"]
    M["PactManager<br/>curator bonds"]
    R["CuratorRegistry<br/>no funds"]
    H["PactHook<br/>no funds"]
    PM["PoolManager<br/>the position's<br/>tokens"]

    LP -->|"deposit, withdraw"| V
    U -->|"rebalance, propose,<br/>approve, cancel, execute,<br/>slash, bonds, seats,<br/>curator changes"| M
    U -->|"register,<br/>updateProfile"| R
    V -->|"settleSeatTax,<br/>depositsOpen"| M
    M -->|"rebalance, receiveSlash,<br/>checkRange, rebalanceCount,<br/>hasLPs,<br/>maxOutOfRangeDuration"| V
    M -->|"isRegistered,<br/>record calls"| R
    M -->|"outOfRangeSince,<br/>poolOfVault"| H
    V -->|"onRangeChanged,<br/>getStartOfBlockPrice"| H
    V -->|"unlock, modifyLiquidity,<br/>sync, settle, take"| PM
    PM -->|"unlockCallback"| V
    X -->|"swap,<br/>modifyLiquidity"| PM
    PM -->|"beforeAddLiquidity,<br/>beforeSwap, afterSwap"| H
    H -->|"getSlot0<br/>(extsload)"| PM
```
Source: `PactVault` (`deposit`, `withdraw`, `rebalance`, `receiveSlash`, `unlockCallback`, `_deposit`, `_withdraw`, `_rebalance`, `priceDeviationBps`, `checkRange`, `rebalanceCount`, `hasLPs`, `maxOutOfRangeDuration`), `PactManager` (`rebalance`, `propose`, `approve`, `cancel`, `execute`, `slash`, `settleSeatTax`, `_settleSeatTax`, `postBond`, `requestBondWithdrawal`, `executeBondWithdrawal`, `buySeat`, `setSeatPrice`, `scheduleCuratorChange`, `executeCuratorChange`, `cancelCuratorChange`, `removeSuspendedCurator`, `depositsOpen`, `isSlashable`, `_addCurator`, `_removeCurator`), `PactHook` (`getHookPermissions`, `beforeAddLiquidity`, `beforeSwap`, `afterSwap`, `onRangeChanged`, `getStartOfBlockPrice`, `outOfRangeSince`, `poolOfVault`, `_currentTick`), `CuratorRegistry` (`register`, `updateProfile`, `isRegistered`, `recordJoined`, `recordLeft`, `recordProposal`, `recordApproval`, `recordRebalance`, `recordSlash`), v4-core `PoolManager` (`unlock`, `modifyLiquidity`, `sync`, `settle`, `take`, `swap`, `extsload`), `StateLibrary.getSlot0`.

Not drawn: the vault reads the pool through `getSlot0` and `getPositionInfo`, and the hook's `unregisterVault` reads `getPositionInfo`. Anyone can call the vault's `collectFees`. One payment never passes through a Pact contract: `buySeat` pays the seat price from the buyer straight to the outgoing holder. The manager pays the reporter's bounty in `slash` out of the bonds it holds. In a seat-market vault the owner's only curator change is `removeSuspendedCurator`.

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
- **Per-vault clocks.** `afterSwap` reads the tick once, then loops over the pool's vaults (at most 8). For each one it starts or clears `outOfRangeSince` using the stored range, with no external calls. The vault calls `onRangeChanged(lower, upper)` inside its rebalance callback, *before* it adds liquidity to the new range. That updates the stored range, clears a running clock and checks the new range against the current tick.
- **Uptime record.** `VaultStats { registeredAt, inRangeSeconds, inRangeSince }` per vault, written only when a vault enters or leaves its range (so swaps that don't change a vault's status cost no extra writes). `uptime(vault)` returns time in range and time since registration, including the current open period. This is the vault's objective performance record since it was registered; the app's Curator league ranks vaults by it.

One swap through the hook. Both callbacks read the pool through `StateLibrary.getSlot0`, a view call into the PoolManager. Neither calls a vault, and neither returns a delta.

```mermaid
sequenceDiagram
    participant S as Swapper or router
    participant PM as PoolManager
    participant H as PactHook
    S->>PM: swap(key, params, hookData)
    PM->>H: beforeSwap(sender, key,<br/>params, hookData)
    opt first swap this block
        H->>PM: getSlot0 (extsload)
        Note over H: _blockPrice =<br/>(sqrtPriceX96, block.number)<br/>StartOfBlockPriceRecorded
    end
    H-->>PM: selector, ZERO_DELTA, 0
    Note over PM: the swap may<br/>move the price
    PM->>H: afterSwap(sender, key,<br/>params, delta, hookData)
    opt vaults registered
        H->>PM: getSlot0 (extsload),<br/>tick read once
        loop each vault, ≤ 8
            alt left the range
                Note over H: outOfRangeSince = now<br/>inRangeSeconds +=<br/>now − inRangeSince<br/>OutOfRangeStarted
            else back in range
                Note over H: outOfRangeSince = 0<br/>inRangeSince = now<br/>OutOfRangeEnded
            else no change
                Note over H: no storage write
            end
        end
    end
    H-->>PM: selector, 0
```
Source: `PactHook.getHookPermissions`, `PactHook._beforeSwap`, `PactHook._afterSwap`, `PactHook._updateRangeStatus`, `PactHook._currentTick`, OpenZeppelin `BaseHook.beforeSwap` and `BaseHook.afterSwap` (`onlyPoolManager`), v4-core `PoolManager.swap`, `Hooks.beforeSwap`, `Hooks.afterSwap`, `StateLibrary.getSlot0`.

The swapper must already be inside its own `unlock` (`onlyWhenUnlocked`). `PoolManager.swap` reverts on a zero `amountSpecified` (`SwapAmountCannotBeZero`) before it calls the hook. Every hook entry point is `onlyPoolManager` (`NotPoolManager`). "In range" means `tickLower ≤ tick < tickUpper`. Liquidity changes reach the hook only through `beforeAddLiquidity`, and only for adds: v4-core's `Hooks.beforeModifyLiquidity` routes a `liquidityDelta` of zero or less to `beforeRemoveLiquidity`, which Pact does not request.

## PactVault

- **Immutable mandate:** pool key, `manager`, `minWidthTicks`, `maxWidthTicks`, `minRebalanceInterval`, `maxPriceDeviationBps`, `maxOutOfRangeDuration`. There are no setters. The constructor rejects a mandate whose widths are not positive and ordered, whose `maxPriceDeviationBps` is above 100%, or whose `minRebalanceInterval` is not shorter than `maxOutOfRangeDuration`, so a curator always has time to act between the cooldown ending and the limit passing.
- **Deposit and withdraw.** Shares are a pro-rata claim on {position liquidity, `idle0`, `idle1`}. No oracle is needed, rounding favours the vault, and the liquidity casts are checked. `MIN_SHARES` are minted to a dead address. `deposit(amount0Max, amount1Max, minShares)` and `withdraw(shares, amount0Min, amount1Min)` carry slippage limits. `deposit` first asks the manager to settle accrued seat tax (so new shares are priced with it already paid in), then requires `manager.depositsOpen()`: the hook still tracks the vault, every active curator is bonded, none is suspended, and no curator is slashable. **`withdraw` reads nothing from the manager.**
- **`rebalance(lower, upper)`** can only be called by the manager. It checks:
  - range shape (width and alignment);
  - the range contains the current price (`checkRange`);
  - the cooldown has passed;
  - the in-block price deviation is within the limit.

  It then collects fees and removes all liquidity. If `maxSwapSlippageBps` is set, it swaps toward the token mix the new range needs for `maxExposureBps` of the vault's value; the swap's price limit is `maxSwapSlippageBps` from the start-of-block price (so a price pushed earlier in the block can't widen it), clamped inside the new range, so it fills partially rather than move the price further. It then switches the range, calls `hook.onRangeChanged`, adds as much liquidity as the idle balances fund up to `maxExposureBps` of the vault's value, reverts with `DeploymentTooLow` if that is under `minDeployedBps` (vaults with no LPs are exempt), and increments `rebalanceCount`, which proposals use as their epoch. What isn't deployed stays idle and still counts toward share value.
- **`receiveSlash(amount, inCurrency0)`** can only be called by the manager. It pulls tokens with `transferFrom` and adds them to idle, which raises every share's value.

## PactVault: fee record

`feesEarned0` / `feesEarned1` accumulate every fee the position collects. Fees are collected (zero-delta poke) on every deposit, withdrawal and rebalance, and by `collectFees()`, which anyone can call. Rebalances now collect fees *before* removing liquidity, so fees are never mixed into principal. `createdAt` lets the app compute fee APR = fees value ÷ current value, annualised over the vault's age.

## Performance fee (PactManager + PerformanceFee library)

A vault may pay its curators `performanceFeeBps` (at most 20%) of its gain over simply holding. The manager keeps a
high-water mark in `feeState`: the vault's tokens per share (scaled by 1e36) when it was set. It is set by the first
`claimPerformanceFee()` or the curators' first move, and only moves again when a fee is paid. A claim (anyone, at most
once a day) collects fees, values the vault and the mark's bundle at the same start-of-block price, subtracts slash and
seat-tax credits (kept per share, at the supply they were paid to), and mints `fee × supply / (total − fee)` new shares
through `PactVault.mintFeeShares` (manager only), split equally among the active, unsuspended curators. It reverts when
there is no gain, no LPs, a price pushed within the block, or a Chainlink feed that is unusable or disagrees with the
pool: a fee vault must have the feed, and the claim fails closed. The logic is an external library, run by
DELEGATECALL in the manager's storage, so PactManager stays under the contract-size limit.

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
- `approve` blocks self-approval and repeat approvals. In Approval mode only the owner approves (`NotOwner`). In Collaborative mode an active, unsuspended curator approves, and so may an owner who is not an active curator. The proposer must still be active and unsuspended. In Collaborative mode a curator's approval also needs a range that still contains the price (`vault.checkRange`), because approving restarts that curator's slashing window.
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

`lastActionAt` is updated by a valid `propose`, a Collaborative curator's `approve` of a range that still contains the price, and an autonomous `rebalance`. So:

- A curator whose proposal was ignored isn't slashed for others' inaction.
- In collaborative mode, only the curators who did nothing are slashed.
- A curator who left before the episode started is never slashed for it.
- A curator who was removed in the middle of an episode is judged on their own tenure. If they were slashable when they left, they stay slashable until they are slashed or the clock clears, and their bond can't be withdrawn meanwhile.
- A curator who leaves and comes back during the same episode resumes their window where it stopped (`activatedAt` is moved back by the time already spent), so selling a seat and buying it back can't restart the clock. A curator who was slashed has paid for that window and starts a new one.

Deposits are closed while any active curator is slashable, and while the last curator who left in a slashable state still is, so nobody can deposit just ahead of a slash and take a share of it.

Market losses never count. Only time out of range does, which anyone can verify on-chain.

The out-of-range clock lives in the hook, one per vault:

```mermaid
stateDiagram-v2
    state "In range<br/>outOfRangeSince<br/>= 0<br/>uptime accrues" as InRange
    state "Out of range<br/>outOfRangeSince<br/>= when the<br/>clock started" as OutOfRange
    [*] --> InRange: registerVault,<br/>tick inside
    [*] --> OutOfRange: registerVault,<br/>tick outside
    InRange --> OutOfRange: afterSwap finds<br/>the tick outside
    OutOfRange --> InRange: afterSwap finds<br/>the tick inside
    OutOfRange --> InRange: onRangeChanged,<br/>the vault rebalanced
    InRange --> [*]: unregisterVault
    OutOfRange --> [*]: unregisterVault
```
Source: `PactHook.registerVault`, `PactHook._afterSwap`, `PactHook._updateRangeStatus`, `PactHook.onRangeChanged`, `PactHook.unregisterVault`, `PactHook.uptime`.

`registerVault` checks the clock straight away, so a vault whose initial range misses the price starts out of range: the vault's constructor checks the range's shape, not that it contains the price. `onRangeChanged` clears a running clock and then checks the new range against the current tick. A rebalance only accepts a range that contains that tick, so the clock ends up cleared. `onRangeChanged` accepts only a registered vault (`NotVault`). `registerVault` and `unregisterVault` accept only the factory (`NotRegistrar`), and `unregisterVault`, reached through `pruneVault`, reverts while the vault still has liquidity in the pool (`VaultNotEmpty`).

Each curator's liability follows from that clock and the formula above. "Valid action" means a `propose`, or a curator's `approve` in Collaborative mode. An Autonomous `rebalance` also sets `lastActionAt`, and it clears the clock. "Removed" means `executeCuratorChange` (a removal the owner scheduled, in a vault without a seat market) or `buySeat` (in a seat-market vault), from any state, and also `removeSuspendedCurator` for a suspended curator.

```mermaid
stateDiagram-v2
    state "Not at risk<br/>the vault<br/>is in range" as Safe
    state "Window running<br/>start = max(<br/>since,<br/>activatedAt,<br/>lastActionAt)" as Running
    state "Slashable<br/>bond > 0 and<br/>end − start ><br/>maxOutOfRangeDuration<br/>deposits closed<br/>bond withdrawal<br/>locked" as Slashable
    state "Suspended<br/>slashBps of the<br/>bond is taken,<br/>only the bounty<br/>if no LPs:<br/>bounty to caller,<br/>rest to the LPs<br/>cannot rebalance,<br/>propose or<br/>approve<br/>deposits closed" as Suspended
    state "Removed while<br/>slashable<br/>window ends<br/>at removedAt<br/>still slashable<br/>withdrawal<br/>locked" as Liable
    state "Removed<br/>not slashable<br/>for this tenure" as Removed
    [*] --> Safe: _addCurator,<br/>vault in range
    [*] --> Running: _addCurator,<br/>vault out of range
    [*] --> Slashable: _addCurator, returning<br/>with time already spent
    Safe --> Running: the hook<br/>starts the clock
    Running --> Safe: the hook<br/>clears the clock
    Running --> Running: valid action,<br/>lastActionAt = now
    Running --> Slashable: time passes,<br/>with a bond
    Slashable --> Running: valid action, or<br/>seat tax empties<br/>the bond
    Slashable --> Safe: the hook<br/>clears the clock
    Slashable --> Suspended: slash(curator),<br/>by anyone
    Safe --> Removed: removed
    Running --> Removed: removed
    Slashable --> Liable: removed
    Suspended --> Removed: removed
    Liable --> Removed: slash(curator),<br/>or the hook<br/>clears the clock
```
Source: `PactManager.isSlashable`, `PactManager.slashableIn`, `PactManager.slash`, `PactManager.propose`, `PactManager.approve`, `PactManager.rebalance`, `PactManager.depositsOpen`, `PactManager.executeBondWithdrawal`, `PactManager._addCurator`, `PactManager._removeCurator`, `PactManager.executeCuratorChange`, `PactManager.removeSuspendedCurator`, `PactManager.buySeat`, `PactManager._settleSeatTax`, `PactHook.outOfRangeSince`.

A former curator re-added during the episode they left in resumes with the time they had already spent in it (unless they were slashed), so they can come back already slashable. `isSlashable` is checked live, not recorded. Anything that clears the hook's clock ends it for every curator, removed ones included: a rebalance in any mode, or the price moving back into range. It is also false for a curator with no bond, although their window keeps running (start as above), so posting a bond can make them slashable at once. A removed curator's window ends at `removedAt` instead of now, so a curator who was not slashable when removed can't become slashable for that tenure. If they leave while slashable, `_liableFormer` keeps deposits closed until they no longer are; only the last such curator is tracked. A removed curator who is slashed is suspended but not active: they don't close deposits, and `removeSuspendedCurator` does not apply to them. `slash` settles seat tax first, and if that empties the bond the call reverts with `NotNegligent`. With no LPs in the vault, `slash` takes only the bounty. A suspended curator stays active, and stays the seat holder, until removed.

**Revocation.** The owner calls `scheduleCuratorChange(curator, add)`. After `changeDelay` (chosen at creation; it can be zero), anyone can call `executeCuratorChange`, which refuses a change that no longer matches the state it was scheduled against (the curator joined or left since; the manager keeps each tenure's real start for this, because `activatedAt` can be moved back). A scheduled change does not expire: it stays executable until the owner calls `cancelCuratorChange`. The owner can `removeSuspendedCurator` at once. A curator must be registered before they can be added. An Autonomous vault never has more than one active curator. In a seat-market vault `scheduleCuratorChange` is not available: the seat market alone decides who curates, and the owner keeps only `removeSuspendedCurator`.

**Harberger seat market** (Autonomous vaults with `seatTaxBpsPerDay > 0`, at most 10%/day):
- The seat holder is the vault's single active curator. `seatPrice` is self-assessed, starts at 20 × `minBond`, and is capped at `MAX_SEAT_PRICE` (2^128 − 1) so the tax formula can't overflow.
- Tax accrues continuously at `seatPrice × seatTaxBpsPerDay / 10,000` per day, and only while the vault has LPs. `_settleSeatTax` moves it from the holder's bond to the vault's LPs (via `receiveSlash`). It runs before every bond change, slash, re-price, purchase and deposit, and anyone can trigger it with `settleSeatTax()`.
- `buySeat(maxPrice, newPrice, bondAmount)`: the buyer (a registered curator) pays the current price straight to the holder, posts a bond (total at least `minBond`), and takes over immediately; the old holder is removed. `maxPrice` stops the holder from raising the price under the buyer.
- The seat is **free** when the holder is suspended (slashed), when their bond can't cover the tax owed (foreclosure: the bond is exhausted and the price drops to 0), or when the curator named at creation still has no bond `SEAT_BOND_GRACE` (1 day) after joining. Until then their price stands, so they have time to post a first bond. A holder who bought the seat, or whose bond was emptied by tax, gets no grace.
- A seller stays slashable for an out-of-range episode during their tenure (their window ends at removal), so selling can't dodge a slash. Their bond stays theirs, behind the usual 7-day withdrawal delay.
- `depositsOpen` uses the holder's bond net of tax owed, so an under-bonded holder closes deposits without anyone settling first.

The seat's life. "Free" means the holder is still seated but `currentSeatPrice()` returns 0 whatever `seatPrice` is, because the holder is suspended, their bond can't cover the tax owed, or they have no bond and their grace day (if any) is over. "Vacant" means there is no holder at all. A held seat's price is whatever the holder set, and that can be 0.

```mermaid
stateDiagram-v2
    state "Grace<br/>named curator,<br/>no bond yet<br/>price = seatPrice<br/>for one day<br/>(SEAT_BOND_GRACE)" as Grace
    state "Held<br/>price = seatPrice<br/>tax accrues<br/>while the vault<br/>has LPs" as Held
    state "Free<br/>price = 0,<br/>the holder is<br/>still seated" as Free
    state "Vacant<br/>no holder" as Vacant
    [*] --> Grace: initialize,<br/>seatPrice = 20 × minBond
    Grace --> Held: the holder<br/>posts a bond
    Grace --> Held: buySeat, pays<br/>seatPrice to the holder
    Grace --> Free: a day passes<br/>with no bond
    Held --> Held: setSeatPrice, or<br/>buySeat at seatPrice
    Held --> Free: slash, tax owed reaches<br/>the bond, or the bond<br/>is withdrawn to 0
    Free --> Held: buySeat at 0, the<br/>old holder is removed
    Free --> Held: unsuspended holder<br/>bonds, re-prices if zeroed
    Free --> Vacant: removeSuspendedCurator
    Vacant --> Held: buySeat at 0
```
Source: `PactManager.initialize`, `PactManager.currentSeatPrice`, `PactManager.seatTaxOwed`, `PactManager._settleSeatTax`, `PactManager.settleSeatTax`, `PactManager.setSeatPrice`, `PactManager.buySeat`, `PactManager.postBond`, `PactManager.slash`, `PactManager.executeBondWithdrawal`, `PactManager.removeSuspendedCurator`, `PactManager.seatHolder`.

Settling moves the tax from the holder's bond into the vault through `receiveSlash`; when the bond reaches 0 it also sets `seatPrice` to 0. A suspended holder owes no tax. An unsuspended holder can only withdraw the whole bond while the vault has no LPs (`BondBelowMinimum` otherwise), and that leaves `seatPrice` as it was. `buySeat` and `setSeatPrice` revert with `NoSeatMarket` in a vault without a seat tax. `setSeatPrice` is for the holder only (`NotSeatHolder`) and is capped at `MAX_SEAT_PRICE`. `removeSuspendedCurator` is owner only and needs an active, suspended curator (`NotAuthorized`). Every `buySeat` reverts with `SeatPriceAboveMax` if `newPrice` is above `MAX_SEAT_PRICE` or the price is above `maxPrice`, needs a registered buyer who is not the holder, and leaves the buyer with at least `minBond`. The outgoing holder keeps their bond. A foreclosed holder stays the active curator until someone buys the seat: they can still rebalance, and with a bond of 0 they cannot be slashed.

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

Every operation that touches the position runs inside `poolManager.unlock`, which calls back `PactVault.unlockCallback`; the callback rejects any caller but the PoolManager. In these diagrams, dashed arrows are token movements or return values.

Deposit:

```mermaid
sequenceDiagram
    actor LP
    participant M as PactManager
    participant V as PactVault
    participant PM as PoolManager
    participant H as PactHook
    LP->>V: deposit(amount0Max,<br/>amount1Max, minShares)
    V->>M: settleSeatTax()
    opt seat market, tax owed
        M->>V: receiveSlash(owed,<br/>bondIsCurrency0)
    end
    Note over V: _depositLocked<br/>takes the lock
    V->>M: depositsOpen()
    M->>H: poolOfVault, outOfRangeSince
    Note over V: false reverts<br/>DepositsClosed
    V->>PM: unlock(Deposit)
    PM->>V: unlockCallback(data)
    opt position liquidity > 0
        V->>PM: modifyLiquidity(0),<br/>fee poke
    end
    Note over V: _quoteDeposit<br/>prices the shares
    opt addLiquidity > 0
        V->>PM: modifyLiquidity<br/>(+addLiquidity)
        PM->>H: beforeAddLiquidity<br/>(sender = vault)
        Note over H: range and widths<br/>must match
    end
    Note over V: cost above a budget<br/>reverts Slippage
    LP-->>V: safeTransferFrom<br/>pay0, pay1
    V->>PM: _settle: pay or<br/>take the net
    V-->>LP: _mint shares
    Note over V: after unlock: below<br/>minShares reverts Slippage
```
Source: `PactVault.deposit`, `PactVault._depositLocked`, `PactVault.unlockCallback`, `PactVault._deposit`, `PactVault._collectFees`, `PactVault._quoteDeposit`, `PactVault._modify`, `PactVault._settle`, `PactVault.receiveSlash`, `PactManager.settleSeatTax`, `PactManager._settleSeatTax`, `PactManager.depositsOpen`, `PactHook._beforeAddLiquidity`.

`settleSeatTax` runs before the vault takes its lock because the tax arrives through `receiveSlash`, which takes the same lock. `beforeAddLiquidity` lets through anyone who is not a registered vault of this pool. For a vault, it reverts with `RangeNotActive` if the ticks are not the vault's stored range, and with `InvalidRange` if the width or the tick spacing breaks the mandate. The first deposit must buy more than `MIN_SHARES` of liquidity (`DepositTooSmall`), and `MIN_SHARES` of it are minted to the dead address.

Withdraw:

```mermaid
sequenceDiagram
    actor LP
    participant V as PactVault
    participant PM as PoolManager
    LP->>V: withdraw(shares,<br/>amount0Min, amount1Min)
    Note over V: nonReentrant, never<br/>calls PactManager
    V->>PM: unlock(Withdraw)
    PM->>V: unlockCallback(data)
    opt position liquidity > 0
        V->>PM: modifyLiquidity(0), fee poke
    end
    Note over V: pro-rata liquidity<br/>and idle, then<br/>_burn(owner, shares)
    opt removeLiquidity > 0
        V->>PM: modifyLiquidity(−removeLiquidity)
    end
    Note over PM: delta ≤ 0: the hook<br/>is never called
    V->>PM: _settle: take what is owed
    V-->>LP: safeTransfer out0, out1
    Note over V: after unlock: below<br/>a minimum reverts Slippage
```
Source: `PactVault.withdraw`, `PactVault.unlockCallback`, `PactVault._withdraw`, `PactVault._collectFees`, `PactVault._modify`, `PactVault._settle`, v4-core `Hooks.beforeModifyLiquidity`.

A rebalance starts in the manager, in a way that depends on the mode. Registry writes are left out: `recordProposal`, `recordApproval` for a Collaborative curator's approval, and `recordRebalance` for the Autonomous curator or the proposer.

```mermaid
sequenceDiagram
    actor C as Curator
    actor A as Approver
    actor X as Anyone
    participant M as PactManager
    participant V as PactVault
    alt Autonomous
        C->>M: rebalance(tickLower, tickUpper)
        Note over M: acting curator,<br/>lastActionAt = now
        M->>V: rebalance(tickLower,<br/>tickUpper)
    else Approval, the owner approves
        C->>M: propose(tickLower, tickUpper)
        M->>V: checkRange,<br/>rebalanceCount
        Note over M: cancels C's pending<br/>proposal, epoch =<br/>rebalanceCount,<br/>lastActionAt = now
        A->>M: approve(id)
        Note over M: owner only,<br/>touches no clock
        X->>M: execute(id)
        Note over M: 1 of 1 approvals,<br/>status = Executed<br/>before the call
        M->>V: rebalance(p.tickLower,<br/>p.tickUpper)
    else Collaborative, other curators approve
        C->>M: propose(tickLower, tickUpper)
        A->>M: approve(id), until<br/>enough approvals
        M->>V: checkRange(p.tickLower,<br/>p.tickUpper)
        Note over M: approver's<br/>lastActionAt = now
        X->>M: execute(id)
        Note over M: approvalStatus over<br/>the current curators
        M->>V: rebalance(p.tickLower,<br/>p.tickUpper)
    end
```
Source: `PactManager.rebalance`, `PactManager.propose`, `PactManager.approve`, `PactManager.execute`, `PactManager.approvalStatus`, `PactManager._live`, `PactManager._requireActingCurator`, `PactVault.checkRange`, `PactVault.rebalanceCount`.

`propose` makes the same `checkRange` and `rebalanceCount` calls, and sets the same fields, in both modes; the Collaborative branch leaves them out. `rebalance` and `propose` need an active, unsuspended curator (`_requireActingCurator`). `approve` and `execute` both require `_live`: the proposal is pending, not past its deadline, from the current epoch, and from a proposer who is still active and unsuspended. Nobody may approve their own proposal. In Collaborative mode an owner who is not an active curator may approve too, but that approval counts only when no eligible curator is left. `rebalance` works only in Autonomous mode and `propose` only in the other two (`WrongMode`).

Whoever triggered it, the vault runs the same path and checks the whole mandate itself:

```mermaid
sequenceDiagram
    participant M as PactManager
    participant V as PactVault
    participant PM as PoolManager
    participant H as PactHook
    M->>V: rebalance(newTickLower,<br/>newTickUpper)
    Note over V: onlyManager, nonReentrant<br/>checkRange: shape, and<br/>the range holds the tick<br/>minRebalanceInterval,<br/>skipped the first time
    V->>H: getStartOfBlockPrice(poolId)
    Note over V: priceDeviationBps above<br/>maxPriceDeviationBps:<br/>PriceDeviationTooHigh
    V->>PM: unlock(Rebalance)
    PM->>V: unlockCallback(data)
    opt position liquidity > 0
        V->>PM: modifyLiquidity(0), fee poke
        V->>PM: modifyLiquidity(−all),<br/>old range
        Note over PM: delta ≤ 0,<br/>no hook call
    end
    Note over V: tickLower, tickUpper<br/>= the new range
    V->>H: onRangeChanged(newLower, newUpper)
    Note over H: stores the range,<br/>clears a running clock,<br/>re-checks the tick
    opt newLiquidity > 0
        V->>PM: modifyLiquidity<br/>(+newLiquidity)
        PM->>H: beforeAddLiquidity<br/>(sender = vault)
    end
    V->>PM: _settle each currency
    PM-->>V: unlock returns<br/>newLiquidity
    Note over V: lastRebalance = now<br/>++rebalanceCount: older<br/>proposals are now stale
```
Source: `PactVault.rebalance`, `PactVault.checkRange`, `PactVault.priceDeviationBps`, `PactVault.unlockCallback`, `PactVault._rebalance`, `PactVault._collectFees`, `PactVault._modify`, `PactVault._settle`, `PactHook.getStartOfBlockPrice`, `PactHook.onRangeChanged`, `PactHook._beforeAddLiquidity`.

Between removing and adding liquidity the vault may swap once (`_swapForRange`, emitting `RebalanceSwap`); the hook's swap callbacks run as for any swap and still see the old range, because the range switches afterwards. `newLiquidity` is what `idle0` and `idle1` fund in the new range, capped at `maxExposureBps` of the vault's value and at least `minDeployedBps` of it. A pruned vault cannot rebalance, because `onRangeChanged` reverts with `NotVault` once the hook no longer tracks it.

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
| A rebalance's swap sandwiched | The swap's price limit is `maxSwapSlippageBps` from the start-of-block price, not the current one, so pushing the price earlier in the block (allowed up to `maxPriceDeviationBps`) eats into the swap's window instead of adding to it. The LPs' loss on the swapped amount is bounded by `maxSwapSlippageBps` plus the pool fee. Tested directly and by the invariant campaign. |
| A rebalance that looks active while the money sits idle | `minDeployedBps`: the rebalance reverts unless that share of the vault's value is in the new position. |
| In-block price manipulation | The start-of-block price check on rebalances. |
| Price manipulation across blocks | The optional Chainlink price guard in `PactManager`: `rebalance` and `execute` only move the position while the pool's start-of-block price is within `maxOracleDeviationBps` of the feed. A curator refused by the guard has a valid attempt counted as their action, so the guard never gets them slashed. An unusable feed (stale, non-positive, reverting) steps aside. Moving the pool price into a vault's range to restart its clock is still a known limitation: the clock reads the pool price. |
| Reentrancy | Every function that moves the pool's tokens or unlocks the PoolManager runs under `nonReentrant`: the vault's `deposit` (after settling tax), `withdraw`, `rebalance`, `collectFees` and `receiveSlash`, and the manager's `postBond`, `executeBondWithdrawal`, `rebalance`, `execute`, `slash`, `buySeat`, `setSeatPrice` and `settleSeatTax`. The manager's other functions transfer nothing and call only the vault, the hook and the registry. `postBond`, `buySeat` and the vault's deposit call a token before they finish updating state, under the lock. `deposit` settles seat tax before taking its own lock, because the settlement pays in through `receiveSlash`. Pool settlement nets to zero or `unlock` reverts. |
| Token compatibility | Standard ERC20 only. Idle balances are tracked explicitly (not `balanceOf`), so tokens sent directly to the vault can't change share prices. |

Known limitations: not audited. A rebalance's swap needs liquidity near the price, so in a pool held only by out-of-range vaults a vault with a deployment minimum can't recover until other liquidity arrives. The clock reads the pool's own price. Vault governance is owner-based rather than a vote weighted by LP shares. Each curator can be slashed once per vault until re-added. There is one position per vault. The registry stores counts, not returns. The README lists the rest.

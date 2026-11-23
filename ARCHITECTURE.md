# PactLiquidity — Architecture (MVP)

One pool, one vault, one curator, one immutable mandate.
Toolchain: Foundry, solc 0.8.26 (pinned to match v4-core's `PoolManager`), optimizer on with 200 runs
(without it PactVault is 27.7 KB, over the 24 KB limit; with it, 20.9 KB). Uses OpenZeppelin `BaseHook`
from `uniswap-hooks`, and v4-core test `Deployers` for tests.

**Layout:** `src/PactHook.sol`, `src/PactVault.sol`, `src/interfaces/`.
Tests are in `test/`: one file per build step, plus `PactFlow.t.sol` (happy path) and
`PactInvariants.t.sol` (stateful invariants). `script/DeployPactLocal.s.sol` deploys everything to
anvil and runs a demo.

**Additions beyond the brief:**
- `withdraw(shares, amount0Min, amount1Min)`, so LPs can protect a withdrawal from being sandwiched.
  `withdraw(shares)` still exists.
- `priceDeviationBps()` and `totalAmounts()` views.

## Contracts

| Contract | Role |
|---|---|
| `PactHook` (BaseHook) | Lets only the vault change liquidity. Records the price at the start of each block. Tracks how long the vault has been out of range. |
| `PactVault` (ERC20 shares) | Holds the mandate, the vault's one concentrated position, idle tokens, and the curator bond. Handles deposit, withdraw, rebalance, bond and slash. |
| `IPriceOracle` | Interface stub only. Not used by the MVP. |

The bond logic (CuratorBond) lives inside `PactVault`. Slashed funds have to enter the vault's own
accounting anyway, so a separate contract would only add cross-contract trust.

## PactHook

Permissions are exactly `beforeAddLiquidity`, `beforeRemoveLiquidity`, `beforeSwap` and `afterSwap`.
The address is mined with `HookMiner`, and `BaseHook`'s constructor checks the address bits.
Every IHooks entry point in `BaseHook` has `onlyPoolManager` (checked in
`lib/uniswap-hooks/src/base/BaseHook.sol`).

**Storage (per `PoolId`)**
- `vaultOf[poolId]`: the authorized vault. It can be set once, and only by `registrar`.
- `startOfBlockPrice[poolId]` and `lastObservedBlock[poolId]`
- `outOfRangeSince[poolId]`: a timestamp, or 0 when the vault is in range.
- `registrar`: immutable, set at deployment.

**Callbacks**
- **beforeAdd / beforeRemove:** `sender` is whoever called `poolManager.modifyLiquidity`. For us that
  is the vault itself, calling from inside its `unlockCallback`. Anything else reverts `NotVault`.
  For adds, the hook also reads the vault's mandate and checks the width, the tick alignment, and that
  the range equals the vault's active range.
- **beforeSwap:** on the first swap of a block, stores the `sqrtPriceX96` from `getSlot0`. That is the
  price before any swap in this block.
- **afterSwap:** reads the current tick and the vault's `[tickLower, tickUpper)`. Out of range means
  `tick < lower || tick >= upper`. If out of range and the clock is 0, it starts the clock. If in
  range, it sets the clock to 0.
- **`getStartOfBlockPrice`:** returns the recorded price if one was recorded this block. Otherwise it
  returns the current `slot0` price.
- **Vault-only hooks:** `onRangeChanged(key)` re-evaluates the clock after a rebalance, and
  `clearOutOfRange(key)` resets it after a slash.

## PactVault

**Immutable mandate**

Solidity has no immutable structs, so each mandate field is its own `immutable`. A `mandate()` view
returns them as the brief's `Mandate` struct. There are no setters.

**Storage**
- `tickLower`, `tickUpper`: the active range.
- `idle0`, `idle1`: token balances the vault tracks explicitly (not `balanceOf`), so tokens sent
  directly to the vault cannot change share prices.
- `bond`, `pendingBondWithdrawal{amount, unlockAt}`, `curatorSuspended`, `lastRebalance`.
- ERC20 share supply. On the first deposit, `MIN_SHARES` (1000) are minted to a dead address to block
  share-inflation attacks.
- The position belongs to `(owner = vault, tickLower, tickUpper, salt = 0)`. Its liquidity is read
  with `StateLibrary.getPositionInfo`.

**Share math**

Shares are a pro-rata claim on {position liquidity `L`, `idle0`, `idle1`}. The vault never values
tokens in a common unit, so share pricing needs no price oracle and has no spot-price attack surface.
- **Deposit:** compute the largest fraction `f = shares/supply` the caller's `amount0Max` and
  `amount1Max` can pay for: `f·L` of liquidity (amounts rounded up by the pool) plus `f·idle` (rounded
  up). The first deposit sizes `L` with `LiquidityAmounts.getLiquidityForAmounts`. Revert if the
  amounts actually pulled exceed the caller's max.
- **Withdraw:** remove `L·shares/supply` (rounded down), plus `idle·shares/supply` (rounded down).
  Rounding always favors the vault.
- **Fees:** first, every deposit, withdraw and rebalance collects fees with a zero-delta
  `modifyLiquidity` poke and adds them to idle balances. The poke is skipped when `L == 0`, because
  v4 reverts with `CannotUpdateEmptyPosition`.

## Unlock / callback flow

```
User/curator ─► PactVault.deposit|withdraw|rebalance  (nonReentrant)
                  └─► poolManager.unlock(abi.encode(Action, params))
                        └─► PactVault.unlockCallback(data)   [require msg.sender == poolManager]
                              1. poke: modifyLiquidity(Δ=0) ─► PactHook.beforeRemoveLiquidity*
                                 → feesDelta (+,+) → idle += fees
                              2. action:
                                 deposit:   modifyLiquidity(+ΔL) ─► PactHook.beforeAddLiquidity
                                 withdraw:  modifyLiquidity(−ΔL) ─► PactHook.beforeRemoveLiquidity
                                 rebalance: modifyLiquidity(−L_all) at old range,
                                            then modifyLiquidity(+L_new) at new range
                              3. settle the net delta per currency:
                                 delta < 0 (vault owes):  sync(c) → transfer from payer → settle()
                                 delta > 0 (vault is owed): take(c, vault, amount)
                              → all deltas net to zero, or unlock reverts (CurrencyNotSettled)
```
\* Checked in `Hooks.beforeModifyLiquidity`: Δ > 0 goes to `beforeAddLiquidity`, and Δ <= 0
(including the Δ=0 poke) goes to `beforeRemoveLiquidity`. The remove hook only checks the sender, so
pokes need no special case.

The vault only settles the **net** delta per currency after all steps in one callback. In a
rebalance, tokens from the removal pay for the add directly, and only the leftover gets `take`n into
idle. For a deposit, the payer is the depositor (`transferFrom`). For withdraw and rebalance, the
vault itself pays.

## Rebalance (onlyCurator, not suspended)

The checks, in order:
1. The width is within `[minWidth, maxWidth]`, and both ticks are multiples of `tickSpacing`.
2. `block.timestamp >= lastRebalance + minRebalanceInterval`.
3. The deviation between the current price and the start-of-block price is at most
   `maxPriceDeviationBps`. This compares *price* (sqrtP²), using FullMath.
4. Remove all liquidity, collect fees, update the stored range, and add the maximum liquidity the idle
   balances allow. No swap happens; any leftover stays idle.
5. Call `hook.onRangeChanged`. `lastRebalance = now`.

## Bond and slash

- **`postBond(amount)`** (curator only).
- **`requestBondWithdrawal(amount)`** starts a 7-day delay. After it,
  **`executeBondWithdrawal()`** pays out, but it reverts if the bond would fall below `minBond` while
  `totalSupply > MIN_SHARES`. A pending withdrawal is still part of `bond`, so it stays slashable.
- **`slashForNegligence()`** (anyone): requires `outOfRangeSince != 0`, the out-of-range time to be
  over `maxOutOfRangeDuration`, and the curator not already suspended. Effects:
  - `slash = bond·slashBps/1e4`, and `bounty = slash·reporterBountyBps/1e4` goes to `msg.sender`.
  - `slash − bounty` goes into `idle0` or `idle1`, raising the value of every share.
  - The curator is suspended and the hook clock is cleared.
- **`deposit`** reverts if `bond < minBond` or the curator is suspended.
- **`withdraw`** reads none of the curator status, suspension or bond state.

## Design decisions (confirmed)

1. **Bond token = `currency0` or `currency1`** (checked in the constructor). "Slash pays into the vault
   and raises share value" only works if the bond is a pool asset. An arbitrary bond token would be a
   third vault asset, with extra withdraw logic.
2. **Registry is set by a `registrar` fixed at hook deployment**, not by the vault itself. If the vault
   registered itself, anyone could front-run with a fake vault and permanently block every liquidity
   change in the pool. The hook also checks that `vault.poolKey()` matches.
3. **Rebalance must produce an in-range position** (`lower <= currentTick < upper`). Otherwise the
   curator can rebalance into an out-of-range position every `minRebalanceInterval` to reset the
   negligence clock and never be slashed.
4. **One slash per curator** (`slash` requires `!curatorSuspended`). After a slash, the suspended
   curator can't rebalance. The next swap would restart the clock, so without this rule the same
   out-of-range episode could be slashed again and again. Resetting `outOfRangeSince` alone doesn't
   prevent that.
5. **The initial range is a constructor argument** and is validated against the mandate.
6. **ERC20 pools only**: no native ETH, no fee-on-transfer or rebasing tokens.

## Known limitations and security notes

- The start-of-block price check only catches manipulation **within one block**. A manipulation that
  lasts across a block boundary (for example a validator controlling consecutive blocks) is not
  caught. `IPriceOracle` is the hook for fixing this later.
- A depositor adding liquidity at a manipulated price can be sandwiched. `amount0Max` and `amount1Max`
  protect them. Existing holders are not affected, because shares are pro-rata.
- The curator can report itself and collect the bounty. The net result is still a loss for them, and
  they are suspended.
- The out-of-range clock only updates on swaps. That is fine, because only swaps move the price.
- A slash is possible even when the vault holds no LP funds besides the dead shares. Acceptable for
  the MVP.

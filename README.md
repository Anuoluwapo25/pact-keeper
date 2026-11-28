# PactLiquidity

**Curated liquidity, without blind trust.** Built for the Uniswap Hook Incubator (UHI11), theme: Curated Liquidity.

Curated liquidity runs on trust today: LPs can't verify their curator, can't easily replace them, and absorb every failure. Pact fixes that with three mechanisms:

1. **Proof of performance.** The hook records each vault's **uptime** (time in range) on every swap, and each vault records every **fee** it earns. A curator's track record is written by the chain, not by the curator. The app ranks vaults by these numbers in the **Curator league**.
2. **Seats for sale (Harberger market).** In open-seat vaults the right to curate is always for sale at the holder's own price, and the holder pays a daily tax on that price to the LPs. A better curator can buy the job at any moment; a slashed or bankrupt holder's seat is free.
3. **Neglect is slashed.** Curators post bonds. If the position stays out of range past the vault's limit, anyone can slash the curators who did nothing about it, earning a bounty; the rest goes to LPs.

On top of that, an LP can:

- **Choose who manages it.** Curators register in an on-chain directory. Their record (rebalances, proposals, approvals, slashes, vaults) is written by the protocol as a side effect of real actions. Names and descriptions are labelled as self-reported. There is no score.
- **Decide what they can do.** Every vault has an immutable **mandate**: range width limits, minimum time between rebalances, maximum price move within a block, and an out-of-range time limit. The vault checks it on every rebalance, at execution time.
- **Decide who must agree.** Three management modes:
  - **Autonomous:** one curator rebalances directly.
  - **Approval:** a curator proposes and the vault owner approves.
  - **Collaborative:** a curator proposes and *N* other curators must approve. Nobody can approve their own proposal.
- **Hold curators accountable.** Each curator posts a bond. If the position stays out of range longer than the limit, anyone can slash the curators who did nothing about it in that window. The reporter gets a bounty and the rest goes to LPs. Proposing or approving a valid fix restarts a curator's own clock, so curators who acted aren't punished for others' inaction.
- **Leave at any time.** Withdrawals never depend on curators, bonds, approvals or the owner.

## Contracts

| Contract | Role |
|---|---|
| [`PactHook`](src/PactHook.sol) | Uniswap v4 hook (`beforeAddLiquidity`, `beforeRemoveLiquidity`, `beforeSwap`, `afterSwap`). Pact pools are **open** to every LP; the hook keeps each registered vault in its mandate range. Up to 8 vaults per pool, each with its own position. Records the start-of-block price. Keeps an out-of-range clock and an **uptime record per vault**, updated on swaps with no external calls (storage writes only when a vault enters or leaves its range). |
| [`PactVault`](src/PactVault.sol) | ERC20 share vault holding one position. Handles deposit and withdraw, and `rebalance`, which only its manager can call and which checks every mandate rule. Records every fee earned (`feesEarned0/1`, `collectFees()` callable by anyone). Receives slashed bonds and seat tax as LP assets. |
| [`PactManager`](src/PactManager.sol) | One clone per vault. Holds the management mode, the curator set, per-curator bonds (7-day withdrawal delay), proposals (expiry, replay protection, one live proposal per curator), approvals, time-locked curator changes, mode-aware slashing, and the **Harberger seat market** (`buySeat`, `setSeatPrice`, `settleSeatTax`). |
| [`CuratorRegistry`](src/CuratorRegistry.sol) | Self-reported profiles, plus on-chain counts that only factory-created managers can write. |
| [`PactFactory`](src/PactFactory.sol) | Anyone can create a vault (they become its owner) with their own mandate, mode and curators in one transaction. Creates Pact pools, and prunes vaults that never received a deposit. |

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design, the call flows, the trust model and the security notes.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/). Uses solc 0.8.26 with the optimizer on.

```bash
git submodule update --init --recursive
forge build
forge test        # 114 tests, including fuzz and stateful invariant tests
```

| Suite | Covers |
|---|---|
| `PactHook.t.sol` | permission bits, registry, multiple vaults per pool up to the cap, per-vault clocks, uptime accounting, open pool (any LP can add and remove), unregistering, callbacks restricted to the PoolManager |
| `PactSeats.t.sol` | Harberger seats: buyout pays the holder, max-price protection, daily tax to LPs, foreclosure when the bond runs out, free seat after a slash, sellers stay liable for their tenure; fee record and `collectFees` |
| `PactVault.DepositWithdraw.t.sol` | share math, fees, slippage, fuzzed rounding, deposits closed while curators are unbonded |
| `PactVault.Rebalance.t.sol` | every mandate breach reverts, the vault only obeys its manager |
| `PactVault.OutOfRange.t.sol` | clock start and reset, exclusive upper bound, slash timing |
| `PactVault.BondSlash.t.sol` | bond delay, minimum-bond floor, slash effects, no double slash, withdrawals with a zero bond, curator can't move LP funds |
| `PactManager.Modes.t.sol` | autonomous, approval and 2-of-3 flows, self-approval blocked, expiry, staleness after another execution, mandate re-checked at execution, config validation, no re-initialization |
| `PactManager.SlashRevoke.t.sol` | only inactive curators are slashed, slashes are isolated per vault, time-locked add and remove, removed curators' liability, registry records, factory pruning |
| `PactDecimals.t.sol` | USDC (6 decimals) / WETH (18 decimals) at a realistic price: faucet-sized deposits, WETH bond, rebalance, slash, withdraw |
| `PactFlow.t.sol` | happy path |
| `PactInvariants.t.sol` | outside LPs can never change a vault's position, withdraw always succeeds, no rebalance while suspended, curator can't extract LP funds, solvency, **vaults in the same pool stay isolated** |

## Deploy

[`script/DeployPact.s.sol`](script/DeployPact.s.sol) deploys the registry, the manager implementation, the factory and the mined hook (with the factory as registrar). It then creates a **WETH/USDC** pool (0.30%) at 1 WETH ≈ 3,000 USDC and seeds **Seat A**, an open-seat vault (1% of the seat price per day to LPs). Curator bonds are in WETH. If `DEMO_CURATOR_KEYS` (throwaway testnet keys) is set, it also registers demo curators and creates **Seat B** (a second open-seat vault, for the league), an Approval vault and a 2-of-3 Collaborative vault.

| Network | Tokens |
|---|---|
| Sepolia | Circle's USDC `0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238` (6 decimals) and WETH9 `0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14` (18 decimals) |
| Anvil | Mock `USDC` (6 decimals) and `WETH` (18 decimals), minted freely |

**Before deploying to Sepolia**, the deployer wallet needs:
- Sepolia USDC from [faucet.circle.com](https://faucet.circle.com): 2 USDC for one vault, or 8 with the demo curators.
- About 0.05 Sepolia ETH (0.15 with the demo curators). The script wraps what it needs into WETH (seat holders bond the minimum plus 30 days of tax) and sends the demo curators gas.

```bash
# Local
anvil
forge script script/DeployPact.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil key 0>

# Sepolia (always pass the gas multiplier)
source .env   # SEPOLIA_RPC_URL=...
forge script script/DeployPact.s.sol --rpc-url $SEPOLIA_RPC_URL --account pact-deployer --broadcast --slow \
  --gas-estimate-multiplier 1000
```

Optional settings: `PACT_ETH_PRICE` (starting price, default 3000), `DEMO_USDC_PER_VAULT` (default 2), `DEMO_CURATOR_KEYS`, and `PACT_USDC`, `PACT_WETH`, `PACT_ROUTER` to use other addresses.

`--gas-estimate-multiplier 1000` is needed on Sepolia, because Foundry 1.4.1 underestimates contract-creation gas there by about 8×.

**Local demo story.** [`script/local-demo.sh`](script/local-demo.sh) replays the whole pitch on anvil in a minute: traders generate fees, the price leaves every range, curators react at different speeds (direct rebalance, owner approval, 2-of-3), Range Desk neglects Seat B for a day and is slashed, Delta Works takes the free seat and fixes it, fees are collected and seat tax is paid. Run it after the local deploy and `npm run sync`, then open the app with `VITE_CHAIN_ID=31337`. [`script/DemoActivity.s.sol`](script/DemoActivity.s.sol) generates trading activity on any network.

[`script/SlashDemo.s.sol`](script/SlashDemo.s.sol) creates a WETH/USDC 0.05% vault whose limit is only **2 minutes** out of range. It deposits 2 USDC, pushes the price out of range, then slashes and withdraws. That shows the whole accountability story live:

```bash
S="forge script script/SlashDemo.s.sol --rpc-url $SEPOLIA_RPC_URL"
TX="--account pact-deployer --broadcast --slow --gas-estimate-multiplier 1000"
$S --sig "setup(address,address,address,address)" <FACTORY> 0x2c872981cD2970BFb946baA2094A70A647e45Bf6 \
   0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238 0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14 $TX
$S --sig "status(address)" <VAULT>
$S --sig "slash(address)" <VAULT> $TX       # after 2 minutes
$S --sig "withdraw(address)" <VAULT> $TX
```

**Who creates what.** The deployer only deploys the protocol, once per network, and has no special powers afterwards. Anyone can create a pool (once per token pair and fee tier), any LP can create a vault in it and becomes that vault's owner, curators register themselves, and other LPs deposit into the vaults they like. The demo vaults exist only so the testnet app isn't empty.

### v1 (still live on Sepolia)

The original single-vault MVP is still deployed: hook `0x0A1C5cf673303A051798e0A5d38709d3e6688ac0`, vault `0x58581F0f8D45b62A367e66744947c56C2b500163`. Its source is in git history (commit `826d90f`). v2 needs a new hook, because hook permissions and the registrar are fixed when the hook is deployed, and pools are bound to their hook when they're created.

## Web app

[`web/`](web/) is a React + viem app. It contains:

- **`/`** Landing page, with live protocol numbers.
- **`/app`** Vaults, filterable by management mode, with uptime and fee APR.
- **`/league`** Curator league: vaults ranked by uptime, fee APR, fees earned or value, plus the seats-for-sale market.
- **`/vaults/:address`** Vault page: position, hook-measured performance, the curator seat (buy, re-price, settle tax), curators with each one's slash countdown and a report button, proposals with approval progress, the mandate, owner controls, the curator panel (propose or rebalance, bonds), deposit and withdraw, a get-started checklist, and testnet tools.
- **`/curators`** Curator directory, and **`/curators/:address`** profiles with on-chain and self-reported data shown separately.
- **`/create`** Five-step vault creation: pool, rules, management, bonds, review.
- **`/curator`** Curator hub: register, edit your profile, and see what needs your attention.

The app never hand-types addresses or ABIs. `npm run sync` copies the ABIs from `out/` and the deployed addresses from `broadcast/DeployPact.s.sol/<chainId>/run-latest.json`.

```bash
forge build && cd web && npm install && npm run sync
npm run dev                          # uses Sepolia if deployed there, else the local anvil chain
VITE_CHAIN_ID=31337 npm run dev      # force local
```

## Known limitations

- **Not audited.** Built for a hackathon. Don't use real funds.
- The start-of-block price check only catches manipulation **within a block**. [`IPriceOracle`](src/interfaces/IPriceOracle.sol) is the placeholder for an external price reference.
- Vault governance belongs to the vault creator (the owner), not to a vote weighted by LP shares. LPs are protected by the immutable mandate, by curator changes being time-locked, and by always being able to withdraw.
- Each pool takes at most 8 vaults, which bounds the gas `afterSwap` adds to every swap. Vaults that never received a deposit can be pruned after a day.
- Fee APR is fees recorded so far divided by current value, annualised over the vault's age: a simple, verifiable measure, not a forecast. Fees are recorded when collected (every deposit, withdrawal, rebalance, or anyone calling `collectFees`).
- The seat market is for single-curator (Autonomous) vaults. Seat tax is paid from the holder's bond, so holders should bond above the minimum.
- The curator registry records counts, not performance. Returns have to be computed from vault data, and they depend on the market.
- Only standard ERC20 tokens are supported: native ETH must be wrapped as WETH, and fee-on-transfer tokens aren't supported. The app reads each token's decimals and quotes prices in the stablecoin when the pair has one.

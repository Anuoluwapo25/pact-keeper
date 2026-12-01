# PactLiquidity

[![Test Suite](https://github.com/Anuoluwapo25/pact-keeper/actions/workflows/test.yml/badge.svg)](https://github.com/Anuoluwapo25/pact-keeper/actions/workflows/test.yml)

**Curated liquidity, without blind trust.** A Uniswap v4 hook built for the Uniswap Hook Incubator, cohort UHI11 (theme: Active Management and Curation).

Tags: Curated LP Network · Performance & Strategy · Vault hooks

<!-- Live app: <url> · Demo video: <url> · Slides: <url> -->

## The problem

Curated liquidity runs on trust. An LP who hands a position to a manager can't verify the manager's record, can't easily replace them, and absorbs every failure. The manager's track record is whatever their dashboard says, the job is theirs until the vault's deployer decides otherwise, and a position that sits out of range for a week costs the manager nothing.

## What Pact does

1. **Proof of performance.** The hook records each vault's **uptime** (time in range) on every swap, and each vault records every **fee** it earns. The record is written by the chain, not by the curator. The app ranks vaults by these numbers in the **Curator league**.
2. **Seats for sale (Harberger market).** In open-seat vaults the right to curate is always for sale at the holder's own price, and the holder pays a daily tax on that price to the LPs. A better curator can buy the job at any moment. A holder who is slashed, runs out of bond, or never bonded within a day of joining loses the seat for free.
3. **Neglect is slashed.** Curators post bonds. If the position stays out of range past the vault's limit, anyone can slash the curators who did nothing about it and earn a bounty. The rest goes to the LPs.

On top of that, an LP can:

- **Choose who manages it.** Curators register in an on-chain directory. Their record (rebalances, proposals, approvals, slashes, vaults) is written by the protocol as a side effect of real actions. Names and descriptions are labelled as self-reported. There is no score.
- **Decide what they can do.** Every vault has an immutable **mandate**: range width limits, a minimum time between rebalances, a maximum price move within a block, and an out-of-range time limit (which must be longer than the rebalance wait, so a curator always has time to act). The vault checks it on every rebalance, at execution time.
- **Decide who must agree.** Three management modes:
  - **Autonomous:** one curator rebalances directly.
  - **Approval:** a curator proposes and the vault owner approves.
  - **Collaborative:** a curator proposes and *N* other curators must approve. Nobody can approve their own proposal.
- **Hold curators accountable.** Each curator's clock restarts when they propose or approve a move that could execute, so curators who acted aren't punished for others' inaction. Deposits close while a curator is unbonded, suspended or slashable.
- **Leave at any time.** Withdrawals never depend on curators, bonds, approvals or the owner.

## What is new

| | A typical managed LP vault | Pact |
|---|---|---|
| Who manages | Whoever the vault's deployer picked | In open-seat vaults, whoever values the job most: the seat is always for sale at the holder's own price |
| Cost of holding the job | None | A daily tax on the self-assessed seat price, paid to the LPs out of a slashable bond |
| Track record | A dashboard, or self-reported | Uptime measured by the hook on every swap, fees recorded by the vault |
| Accountability | Reputation | A bond anyone can slash once the position has been out of range past the mandate's limit. The trigger is the hook's own clock: no oracle, no committee, no vote |
| Who is punished | The vault, or nobody | Only the curators who did nothing in that window, in every management mode |
| Limits on the manager | Trust, or an upgradeable strategy | An immutable mandate, checked by the vault when the move executes, whoever approved it |

The three pieces reinforce each other. The seat price a curator declares sets both what a competitor must pay and what the curator pays the LPs each day, so overpricing the seat to keep it is expensive and underpricing it invites a buyout. The bond that pays the tax is the same bond that neglect slashes.

## Contracts

| Contract | Role |
|---|---|
| [`PactHook`](src/PactHook.sol) | The v4 hook. Pact pools are **open** to every LP; the hook keeps each registered vault's liquidity inside its mandate. Up to 8 vaults per pool, each with its own position. Keeps an out-of-range clock and an **uptime record per vault**, updated on swaps with no external calls. |
| [`PactVault`](src/PactVault.sol) | ERC20 share vault holding one position. `deposit(amount0Max, amount1Max, minShares)` and `withdraw(shares, amount0Min, amount1Min)` are slippage-protected. `rebalance` can only be called by the vault's manager and checks every mandate rule. Records every fee earned (`collectFees()` is callable by anyone). Receives slashed bonds and seat tax as LP assets. |
| [`PactManager`](src/PactManager.sol) | One clone per vault. Holds the management mode, the curators, per-curator bonds (7-day withdrawal delay), proposals (expiry, replay protection, one live proposal per curator), approvals, curator changes after an owner-chosen notice period, mode-aware slashing, and the **Harberger seat market** (`buySeat`, `setSeatPrice`, `settleSeatTax`). |
| [`CuratorRegistry`](src/CuratorRegistry.sol) | Self-reported profiles, plus on-chain counts that only factory-created managers can write. |
| [`PactFactory`](src/PactFactory.sol) | Anyone can create a vault (they become its owner) with their own mandate, mode and curators in one transaction. Creates Pact pools (static LP fee only) and prunes vaults that never received a deposit. |

### Hook permissions

The hook asks for three permissions and returns no deltas, so it can never change what a swap or a liquidity change pays.

| Permission | Why | Gas added |
|---|---|---|
| `beforeAddLiquidity` | When the caller is a registered vault, the add must match the vault's stored range and width limits. Everyone else passes through. | One storage read for outside LPs |
| `beforeSwap` | Records the price on the first swap of each block. Rebalances are checked against it, so a curator can't move the price and rebalance at it in the same block. | About 7k on the first swap of a block, 4k after |
| `afterSwap` | Runs each vault's out-of-range clock and uptime record. Reads the tick once, loops over at most 8 vaults, writes storage only for a vault that entered or left its range. | About 10k with one vault, 46k with eight; about 130k in the rare swap that moves all eight in or out of range |

Removing liquidity is never touched by the hook, so no hook code can stand between an LP and their funds.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design, the call flows, the trust model and the security notes.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/). The default profile uses solc 0.8.26 with the optimizer on. That is the compiler for deployment, and every size and gas figure in this repo comes from it.

```bash
git submodule update --init --recursive
forge build
forge test
FOUNDRY_PROFILE=ci forge test   # the same suite compiled with Solar (needs Foundry 1.10)
```

| Suite | Covers |
|---|---|
| `PactHook.t.sol`, `PactHook.Permissions.t.sol` | exact permission set and address bits, registry, multiple vaults per pool up to the cap, per-vault clocks, uptime accounting, open pool (any LP can add and remove), no hook call on removals, callbacks restricted to the PoolManager, dynamic-fee pools rejected |
| `PactVault.DepositWithdraw.t.sol`, `PactVault.Hardening.t.sol` | share math, fees, slippage on deposit and withdraw, fuzzed rounding, no overflow in share pricing, mandate validation |
| `PactVault.Rebalance.t.sol` | every mandate breach reverts, the vault only obeys its manager |
| `PactVault.OutOfRange.t.sol` | clock start and reset, exclusive upper bound, slash timing |
| `PactVault.BondSlash.t.sol` | bond delay, minimum-bond floor, slash effects, no double slash, withdrawals with a zero bond, curator can't move LP funds |
| `PactVault.Credits.t.sol` | nobody can deposit ahead of a slash or a seat-tax payment and take a share of it in the same transaction |
| `PactSeats.t.sol`, `PactSeats.Bounds.t.sol` | Harberger seats: buyout pays the holder, max-price protection, daily tax to LPs, foreclosure, free seat after a slash, sellers stay liable, seat price cap, grace period for a new holder's first bond |
| `PactManager.Modes.t.sol`, `PactManager.ProposalWindow.t.sol` | autonomous, approval and collaborative flows, self-approval blocked, expiry, staleness, mandate re-checked at execution, who may cancel and execute, a proposal only protects its proposer while it can still execute |
| `PactManager.SlashRevoke.t.sol`, `PactManager.Liability.t.sol`, `PactManager.Changes.t.sol` | only inactive curators are slashed, slashes isolated per vault, leaving and coming back doesn't restart a curator's clock, scheduled curator changes that no longer apply are refused, removal restarts a pending bond withdrawal's delay |
| `PactFactory.Prune.t.sol` | pruning unfunded vaults, a pruned vault takes no deposits and still pays out |
| `PactDecimals.t.sol` | USDC (6 decimals) / WETH (18 decimals) at a realistic price: faucet-sized deposits, WETH bond, rebalance, slash, withdraw |
| `PactFlow.t.sol` | happy path |
| `PactInvariants.t.sol` | stateful fuzzing: outside LPs can never change a vault's position, withdraw always succeeds, no rebalance while suspended, curators can't extract LP funds, solvency, vaults in the same pool stay isolated |

CI builds and tests the contracts twice on every push: with [Solar](https://github.com/paradigmxyz/solar), through the `ci` profile in `foundry.toml`, and with solc 0.8.26. It also lints and builds the web app. Solar compiles this project in about 0.3 s against 4.5 s for solc (measured locally), and two independent compilers agreeing on the whole suite is a stronger check than one. Its code generation is still experimental, so it is used for testing only.

Tests read the clock with `vm.getBlockTimestamp()` and `vm.getBlockNumber()`, never `block.timestamp` or `block.number`: an optimizing compiler may reuse a block read across `vm.warp` or `vm.roll`.

## Deploy

[`script/DeployPact.s.sol`](script/DeployPact.s.sol) deploys the registry, the manager implementation, the factory and the mined hook (with the factory as registrar). It then creates a **WETH/USDC** pool (0.30%) at 1 WETH ≈ 3,000 USDC and seeds **Seat A**, an open-seat vault (1% of the seat price per day to LPs). Curator bonds are in WETH. If `DEMO_CURATOR_KEYS` (two throwaway testnet keys) is set, it also registers demo curators and creates **Seat B** (a second open-seat vault, for the league), an Approval vault and a 2-of-3 Collaborative vault.

| Network | Tokens |
|---|---|
| Sepolia | Circle's USDC `0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238` (6 decimals) and WETH9 `0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14` (18 decimals) |
| Anvil | Mock `USDC` (6 decimals) and `WETH` (18 decimals), minted freely |

**Before deploying to Sepolia**, the deployer wallet needs:
- Sepolia USDC from [faucet.circle.com](https://faucet.circle.com): 2 USDC for one vault, or 8 with the demo curators.
- About 0.05 Sepolia ETH, or 0.25 with the demo curators. The script wraps what it needs into WETH (seat holders bond the minimum plus 30 days of tax) and tops each demo curator up to 0.05 ETH for gas.

```bash
# Sepolia (always pass the gas multiplier: Foundry underestimates contract-creation gas there)
source .env   # SEPOLIA_RPC_URL=...
forge script script/DeployPact.s.sol --rpc-url $SEPOLIA_RPC_URL --account pact-deployer --broadcast --slow \
  --gas-estimate-multiplier 1000
```

Optional settings: `PACT_ETH_PRICE` (starting price, default 3000), `DEMO_USDC_PER_VAULT` (default 2 on Sepolia, 10000 locally), `DEMO_CURATOR_KEYS`, and `PACT_USDC`, `PACT_WETH`, `PACT_ROUTER` to use other addresses.

### Local demo

[`script/local-demo.sh`](script/local-demo.sh) replays the whole story on anvil in about a minute: traders generate fees, the price leaves every range, curators react at different speeds (direct rebalance, owner approval, 2-of-3), Range Desk neglects Seat B for a day and is slashed, Delta Works takes the free seat and fixes it, fees are collected and seat tax is paid. The keys below are anvil's public test keys.

```bash
anvil
DEMO_CURATOR_KEYS=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d,0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a \
  forge script script/DeployPact.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
(cd web && npm install && npm run sync)
./script/local-demo.sh
(cd web && VITE_CHAIN_ID=31337 npm run dev)
```

[`script/DemoActivity.s.sol`](script/DemoActivity.s.sol) generates trading activity on any network.

### Two-minute slash demo

[`script/SlashDemo.s.sol`](script/SlashDemo.s.sol) creates a WETH/USDC 0.05% vault whose limit is only **2 minutes** out of range. It deposits 2 USDC, pushes the price out of range, then slashes and withdraws, which shows the accountability story live:

```bash
S="forge script script/SlashDemo.s.sol --rpc-url $SEPOLIA_RPC_URL"
TX="--account pact-deployer --broadcast --slow --gas-estimate-multiplier 1000"
$S --sig "setup(address,address,address,address)" <FACTORY> 0x9B6b46e2c869aa39918Db7f52f5557FE577B6eEe \
   0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238 0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14 $TX
$S --sig "status(address)" <VAULT>
$S --sig "slash(address)" <VAULT> $TX       # after 2 minutes
$S --sig "withdraw(address)" <VAULT> $TX
```

**Who creates what.** The deployer only deploys the protocol, once per network, and has no special powers afterwards. Anyone can create a pool (once per token pair and fee tier), any LP can create a vault in it and becomes that vault's owner, curators register themselves, and other LPs deposit into the vaults they like. The demo vaults exist only so the testnet app isn't empty.

### Deployments

<!-- Sepolia (v2.1): PactFactory <address> · PactHook <address> · CuratorRegistry <address> -->

The app reads its addresses from [`web/src/generated/deployments.json`](web/src/generated/deployments.json), which `npm run sync` writes from the last broadcast.

The original single-vault MVP (v1) is still live on Sepolia: hook `0x0A1C5cf673303A051798e0A5d38709d3e6688ac0`, vault `0x58581F0f8D45b62A367e66744947c56C2b500163`. Its source is in git history (commit `826d90f`). Later versions need a new hook, because hook permissions and the registrar are fixed when the hook is deployed, and pools are bound to their hook when they're created.

## Web app

[`web/`](web/) is a React + viem app. It contains:

- **`/`** Landing page, with live protocol numbers.
- **`/app`** Vaults, filterable by management mode, with uptime and fee APR.
- **`/league`** Curator league: vaults ranked by uptime, fee APR, fees earned or value, plus the seats-for-sale market.
- **`/vaults/:address`** Vault page: position, hook-measured performance, the curator seat (buy, re-price, settle tax), curators with each one's slash countdown and a report button, proposals with approval progress, the mandate, owner controls, the curator panel (propose or rebalance, bonds), deposit and withdraw, a get-started checklist, and testnet tools.
- **`/curators`** Curator directory, and **`/curators/:address`** profiles with on-chain and self-reported data shown separately.
- **`/create`** Five-step vault creation: pool, rules, management, bonds, review.
- **`/curator`** Curator hub: register, edit your profile, and see what needs your attention.

ABIs and Pact addresses are generated, not typed: `npm run sync` copies the ABIs from `out/` and the deployed addresses from `broadcast/DeployPact.s.sol/<chainId>/run-latest.json`.

```bash
forge build && cd web && npm install && npm run sync
npm run dev                          # uses Sepolia if deployed there, else the local anvil chain
VITE_CHAIN_ID=31337 npm run dev      # force local
```

## Design challenges

- **Fitting it under 24 KB.** Funds, rules and governance don't fit in one contract. The vault holds the money and checks the mandate; the manager decides who may ask for a move; a library holds the vault's creation code so the factory stays deployable.
- **A clock that costs swappers almost nothing.** Every swap in a Pact pool pays for the accountability record, so each vault's range, limits and clock are packed into one storage slot, `afterSwap` makes no external calls, and storage is written only when a vault actually enters or leaves its range. The cap of 8 vaults per pool bounds the worst case.
- **Open pools, bound vaults.** Pact pools take liquidity from anyone, so they can be as deep as any other pool, yet a vault's own liquidity must stay inside its mandate. v4 positions are keyed by owner, so the hook only has to check the adds a registered vault makes.
- **Slashing the right people.** With several curators, slashing "the vault" would punish the curator who proposed a fix that nobody approved. Each curator has their own window, restarted by their own valid actions, and a curator who leaves stays liable for their tenure.
- **Making neglect unprofitable to dodge.** Selling the seat, withdrawing a proposal, coming back under the same address, pulling the bond out early, or depositing in the same transaction as a slash to share in it are all closed and tested. The ones that remain open are listed below.

## Known limitations

- **Not audited.** Built for a hackathon. Don't use real funds.
- **The vault never swaps.** A rebalance redeploys only what the vault's balances can fund in the new range. Once the price has fully left the range the vault holds a single token, so a two-sided range around the new price deploys little or nothing, yet it still counts as back in range for the clock and the uptime record. A minimum deployed share, or a bounded swap inside the rebalance, is the next step.
- **The clock reads the pool's own price.** There is no external price reference ([`IPriceOracle`](src/interfaces/IPriceOracle.sol) is the placeholder). Whoever is willing to move the pool price into a vault's range, even briefly, restarts its clock. In a pool with little liquidity outside the vaults that is cheap. The start-of-block price check only stops a curator from moving the price and rebalancing at it within one block.
- **Each new seat holder starts a fresh window.** A curator can't restart their own clock by selling the seat and buying it back, but a seat passed between different addresses gives each of them a full window.
- **Slash credits go to the shares that exist when the slash lands.** Deposits close while a curator is slashable, which stops same-transaction sniping, but a depositor who enters just before that moment shares the credit with the LPs who sat through the neglect.
- **A curator's window starts when they join, not when they bond.** A curator named on a vault that is already out of range should rebalance or propose before posting a bond.
- **Collaborative mode needs curators who cooperate.** Curators who each keep proposing and never approve one another stay unslashable.
- **Vault governance belongs to the vault creator** (the owner), not to a vote weighted by LP shares. Curator changes wait a notice period the creator chooses (it can be zero, and the vault page shows it), and a scheduled change stays executable until the owner cancels it. In open-seat vaults the owner can't replace the holder at all: only the seat market can. LPs are protected by the immutable mandate and by always being able to withdraw.
- **Each pool takes at most 8 vaults**, which bounds the gas `afterSwap` adds to every swap. Vaults that never received a deposit can be pruned after a day and take no deposits afterwards; a vault holding even dust keeps its slot.
- **Uptime belongs to the vault**, since creation, not to the curator who holds it today. Fee APR is fees recorded so far divided by current value, annualised over the vault's age: a simple, verifiable measure, not a forecast. A curator who controls most of a pool's in-range liquidity can inflate it by trading against their own vault.
- **The seat market is for single-curator (Autonomous) vaults.** Seat tax is paid from the holder's bond, so holders should bond above the minimum. Tax accrues only while the vault has LPs, and it is paid out when someone settles it (every deposit does; an LP who withdraws should settle first to collect their share).
- The curator registry records counts, not performance. Returns have to be computed from vault data, and they depend on the market.
- Only standard ERC20 tokens and static-fee pools are supported: native ETH must be wrapped as WETH, and fee-on-transfer tokens aren't supported.

## Credits

Started from the [Uniswap v4 template](https://github.com/uniswapfoundation/v4-template). Uses OpenZeppelin's `uniswap-hooks` `BaseHook` and Uniswap's `v4-core` and `v4-periphery`. MIT licensed.

![Pact — Liquidity, on record.](.github/pact-banner.webp)

# PactLiquidity

Pact is accountable liquidity for Uniswap v4: a hook and vaults for LPs who hand their position to a curator, where the hook measures how long the position stays in range and anyone can slash a curator who leaves it out of range past the vault's limit.

[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
[![Solidity 0.8.26](https://img.shields.io/badge/Solidity-0.8.26-lightgrey)](foundry.toml)
[![Uniswap v4 hook](https://img.shields.io/badge/Uniswap-v4%20hook-lightgrey)](src/PactHook.sol)
[![Built with Foundry](https://img.shields.io/badge/built%20with-Foundry-lightgrey)](foundry.toml)
[![Security: unaudited](https://img.shields.io/badge/security-unaudited-red)](SECURITY.md)

**[Live app](https://web-gamma-ruddy-74.vercel.app)** (Sepolia) · **[Slides](https://claude.ai/artifact/AJNPTHohimAmvadtGDebph)**
<!-- OWNER-TODO: add " · **[Demo video](URL)**" after the slides link, then delete this comment. -->

[Architecture](ARCHITECTURE.md) · [Partner integrations](#partner-integrations) · [Known limitations](#known-limitations) · [Security policy](SECURITY.md) · [Contributing](CONTRIBUTING.md) · [Hook source](src/PactHook.sol)

## Judges start here

Built for the Uniswap Hook Incubator, cohort UHI11 (theme: Active Management and Curation). Tags: Curated LP Network · Performance & Strategy · Vault hooks.

### About 2 minutes: read

1. The [diagram below](#the-mechanism-in-30-seconds).
2. The [What is new](#what-is-new) table and the paragraph under it.

### About 10 minutes: run the local demo

Needs [Foundry](https://book.getfoundry.sh/) and Node.js. [`script/local-demo.sh`](script/local-demo.sh) replays the whole story on anvil in about a minute: traders generate fees, the price leaves every range, curators react at different speeds (direct rebalance, owner approval, 2-of-3), Range Desk neglects Seat B for a day and is slashed, Delta Works takes the free seat and fixes it, fees are collected and seat tax is paid. The keys below are anvil's public test keys.

Start `anvil` in its own terminal and leave it running. Then, from the repository root in a second terminal:

```bash
git submodule update --init --recursive
DEMO_CURATOR_KEYS=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d,0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a \
  forge script script/DeployPact.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
(cd web && npm install && npm run sync)
./script/local-demo.sh
(cd web && VITE_CHAIN_ID=31337 npm run dev)
```

Then open the address Vite prints, go to `/league` and open Seat B.

### About 30 minutes: read the hook and the tests

1. [`src/PactHook.sol`](src/PactHook.sol) (311 lines): `getHookPermissions`, `_beforeAddLiquidity` (the mandate check on a vault's adds), `_beforeSwap` (the start-of-block price), `_afterSwap` and `_updateRangeStatus` (the out-of-range clock and the uptime record).
2. Its tests: [`test/PactHook.t.sol`](test/PactHook.t.sol) and [`test/PactHook.Permissions.t.sol`](test/PactHook.Permissions.t.sol).
3. The slash and the seat market in [`src/PactManager.sol`](src/PactManager.sol): `isSlashable`, `slash`, `buySeat` and `_settleSeatTax`, with their tests in [`test/PactManager.Liability.t.sol`](test/PactManager.Liability.t.sol) and [`test/PactSeats.t.sol`](test/PactSeats.t.sol).
4. A skim of [`test/PactInvariants.t.sol`](test/PactInvariants.t.sol), the stateful fuzzing campaign.
5. `forge test`, which runs 294 tests in 23 suites, then [Known limitations](#known-limitations).

## Partner integrations

| Partner | How Pact uses it | Where |
|---|---|---|
| **Chainlink** | The ETH / USD feed is a price guard. A rebalance is refused while the pool price is further from Chainlink's than the vault allows (10% on the demo vaults), so a price pushed over several blocks can't steer a vault. The performance fee requires the feed and pays nothing while the feed is unusable or disagrees with the pool. Pools also start at the Chainlink price. | `oracleDeviationBps` in [`PactManager`](src/PactManager.sol), [`PerformanceFee`](src/libraries/PerformanceFee.sol), [`test/PactManager.Oracle.t.sol`](test/PactManager.Oracle.t.sol) |
| **Unichain** | A full deployment on Unichain Sepolia: hook, factory, registry, a WETH/USDC pool and four demo vaults, all verified on Uniscan. It runs the version before the performance fee. | [Deployments](#deployments) |
| **Circle** | Every pool and vault uses Circle's USDC, on Sepolia and Unichain Sepolia. The app sends LPs to Circle's faucet for test USDC. | [`script/DeployPact.s.sol`](script/DeployPact.s.sol) |
| **Brevis** | Not integrated yet. Proven curator track records with Brevis ZK proofs are the first item on the [roadmap](#roadmap). | [Roadmap](#roadmap) |

## The mechanism in 30 seconds

```mermaid
flowchart TD
    CUR["Curator posts a bond and moves the range, directly or by an approved proposal"]
    HOOK["After every swap, PactHook checks the vault's range"]
    UP["In range: uptime is recorded"]
    CLOCK["Out of range: the clock runs"]
    SLASH["Past the mandate's limit with no action from the curator, anyone can call slash"]
    REP["Caller"]
    LPS["Vault LPs"]
    SEAT["Open-seat vaults: the seat is always for sale at the holder's price"]
    BUY["A buyer pays that price and becomes the curator"]

    CUR --> HOOK
    HOOK --> UP
    HOOK --> CLOCK
    CLOCK --> SLASH
    SLASH -->|"bounty"| REP
    SLASH -->|"rest of the slash"| LPS
    SLASH -->|"the seat is free"| SEAT
    SEAT -->|"daily tax from the bond"| LPS
    SEAT --> BUY
    BUY --> CUR
```

## The problem

Curated liquidity runs on trust. An LP who hands a position to a manager can't verify the manager's record, can't easily replace them, and absorbs every failure. The manager's track record is whatever their dashboard says, the job is theirs until the vault's deployer decides otherwise, and a position that sits out of range for a week costs the manager nothing.

## What Pact does

1. **Proof of performance.** The hook records each vault's **uptime** (time in range) on every swap, and each vault records every **fee** it earns. The record is written by the chain, not by the curator. The app ranks vaults by these numbers in the **Curator league**.
2. **Seats for sale (Harberger market).** In open-seat vaults the right to curate is always for sale at the holder's own price, and the holder pays a daily tax on that price to the LPs. A better curator can buy the job at any moment. A holder who is slashed, runs out of bond, or never bonded within a day of joining loses the seat for free.
3. **Neglect is slashed.** Curators post bonds. If the position stays out of range past the vault's limit, anyone can slash the curators who did nothing about it and earn a bounty. The rest goes to the LPs.
4. **Curators earn when LPs win (performance fee).** A vault can pay its curators a share (at most 20%) of its **gain over simply holding**: the value per share now against the tokens it held per share at a high-water mark, both valued at the same price, so a market move is not a gain and only fees and the curators' range choices are. The fee is paid in new vault shares, at most once a day, and the mark only moves when a fee is paid, so a loss must be made back first. Slash and seat-tax credits don't count. It needs the Chainlink guard and fails closed: no fee while the feed is unusable, while the pool price is too far from Chainlink's, or while the price has been pushed within the block. The app shows every vault's **vs holding** figure in the league.

On top of that, an LP can:

- **Choose who manages it.** Curators register in an on-chain directory. Their record (rebalances, proposals, approvals, slashes, vaults) is written by the protocol as a side effect of real actions. Names and descriptions are labelled as self-reported. There is no score.
- **Decide what they can do.** Every vault has an immutable **mandate**: range width limits, a minimum time between rebalances, a maximum price move within a block, an out-of-range time limit (which must be longer than the rebalance wait, so a curator always has time to act), and how a rebalance funds its range: how far its own swap may move the price, the minimum share of the vault it must put to work, and the maximum share it may expose. The vault checks it on every rebalance, at execution time, so a manager (human, bot or AI agent) that proposes something outside it simply reverts. Optionally, a **Chainlink price guard** refuses any rebalance while the pool price is too far from a Chainlink feed, so a pool price pushed over several blocks can't steer the vault.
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
| [`PactHook`](src/PactHook.sol) | The v4 hook. Pact pools are **open** to every LP; the hook keeps each registered vault's liquidity inside its mandate. Up to 8 vaults per pool, each with its own position. Keeps an out-of-range clock and an **uptime record per vault**, updated on swaps without calling any vault. |
| [`PactVault`](src/PactVault.sol) | ERC20 share vault holding one position. `deposit(amount0Max, amount1Max, minShares)` and `withdraw(shares, amount0Min, amount1Min)` are slippage-protected. `rebalance` can only be called by the vault's manager and checks every mandate rule. Records every fee earned (`collectFees()` is callable by anyone). Receives slashed bonds and seat tax as LP assets. |
| [`PactManager`](src/PactManager.sol) | One clone per vault. Holds the management mode, the curators, per-curator bonds (7-day withdrawal delay), proposals (expiry, replay protection, one live proposal per curator), approvals, curator changes after an owner-chosen notice period, mode-aware slashing, the **Harberger seat market** (`buySeat`, `setSeatPrice`, `settleSeatTax`), and the optional **Chainlink price guard** (`oracleDeviationBps`): a rebalance only executes while the pool price is within the vault's limit of a Chainlink feed. |
| [`PerformanceFee`](src/libraries/PerformanceFee.sol) | External library the manager runs for the performance fee: the high-water mark, the gain over holding, credits per share, and minting fee shares through the vault's `mintFeeShares` (manager only). A library so PactManager stays under the 24 KB contract-size limit. |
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

## Deployments

Pact is live on two testnets. Each has a WETH/USDC 0.30% pool that started at the Chainlink ETH / USD price, and four demo vaults, each with a 2% swap limit, 80% minimum deployed, 100% maximum exposure and the Chainlink price guard at 10%. On Sepolia, every demo vault also pays its curators a 10% performance fee. The Unichain Sepolia deployment runs the previous version, without the performance fee, until it is redeployed. Every contract is verified.

| Contract | Sepolia | Unichain Sepolia |
|---|---|---|
| PactFactory | [0x8A559434…2ABD](https://sepolia.etherscan.io/address/0x8A559434ebadF72045604c8e02bA4024639e2ABD) | [0x65c96b40…AFf3](https://sepolia.uniscan.xyz/address/0x65c96b406b229834E755bb9b2448d0CAdFC7AFf3) |
| PactHook | [0xe7665568…48c0](https://sepolia.etherscan.io/address/0xe7665568b4130408E78596721075eA0683db48c0) | [0xB0ad2CD9…C8c0](https://sepolia.uniscan.xyz/address/0xB0ad2CD9a126836903490Dc4655B69f75579C8c0) |
| CuratorRegistry | [0xb7949738…B973](https://sepolia.etherscan.io/address/0xb79497387077EfE7fF0eEE3Ad51111EF6FE2B973) | [0xf1591933…8041](https://sepolia.uniscan.xyz/address/0xf1591933888b76b84688938F4Fe434F937BE8041) |
| PerformanceFee (library) | [0x295173f9…B514](https://sepolia.etherscan.io/address/0x295173f9f8cC4e7a56c998038c9E55Ca6f2eB514) | not yet (see below) |
| PoolManager (Uniswap v4) | [0xE03A1074…3543](https://sepolia.etherscan.io/address/0xE03A1074c86CFeDd5C142C4F04F1a1536e203543) | [0x00B036B5…62AC](https://sepolia.uniscan.xyz/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |
| Chainlink ETH / USD | [0x694AA176…5306](https://sepolia.etherscan.io/address/0x694AA1769357215DE4FAC081bf1f309aDC325306) | [0xd9c93081…6a9a](https://sepolia.uniscan.xyz/address/0xd9c93081210dFc33326B2af4C2c11848095E6a9a) |
| Vault: Seat A | [0x02131180…4E7B](https://sepolia.etherscan.io/address/0x02131180F2E4424563744E115D87825F21EC4E7B) | [0x2337A985…6E2a](https://sepolia.uniscan.xyz/address/0x2337A98592F6200a548260ec2e3B7000e95d6E2a) |
| Vault: Seat B | [0x12D02c10…A024](https://sepolia.etherscan.io/address/0x12D02c10Bf94C86dc0CAE41A10F824336D82A024) | [0x2A840486…b181](https://sepolia.uniscan.xyz/address/0x2A84048671BA0b97cF8442729014aeC67Dd3b181) |
| Vault: Approval | [0xFbF7B6d6…1cF9](https://sepolia.etherscan.io/address/0xFbF7B6d6bE6e1243aA23dDFaad2aC8Db5b881cF9) | [0xF61b2e7c…2032](https://sepolia.uniscan.xyz/address/0xF61b2e7c10FDd3647FdDf28EA12AAab5339b2032) |
| Vault: 2-of-3 Collaborative | [0x0bC3A1Be…319d](https://sepolia.etherscan.io/address/0x0bC3A1Be488dc2455A78DBd495AC57556dc7319d) | [0x0c42617e…2bAd](https://sepolia.uniscan.xyz/address/0x0c42617eAF3b2Bbc1e380a35423a20C76D4D2bAd) |

The app reads its addresses from [`web/src/generated/deployments.json`](web/src/generated/deployments.json), which `npm run sync` writes from the last broadcast.

The original single-vault MVP (v1) is still live on Sepolia. Its source is in git history (commit `826d90f`). Later versions need a new hook, because hook permissions and the registrar are fixed when the hook is deployed, and pools are bound to their hook when they're created.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/). The default profile uses solc 0.8.26 with the optimizer on. That is the compiler for deployment, and every size and gas figure in this repo comes from it.

```bash
git submodule update --init --recursive
forge build
forge test
FOUNDRY_PROFILE=ci forge test   # the same suite compiled with Solar (needs Foundry 1.10)
```

`forge test` and the Solar run each execute the same 294 tests in 23 suites, and all of them pass locally.

<details>
<summary>What the 23 suites cover</summary>

| Suite | Covers |
|---|---|
| `PactHook.t.sol`, `PactHook.Permissions.t.sol` | exact permission set and address bits, registry, multiple vaults per pool up to the cap, per-vault clocks, uptime accounting, open pool (any LP can add and remove), no hook call on removals, callbacks restricted to the PoolManager, dynamic-fee pools rejected |
| `PactVault.DepositWithdraw.t.sol`, `PactVault.Hardening.t.sol` | share math, fees, slippage on deposit and withdraw, fuzzed rounding, no overflow in share pricing, mandate validation |
| `PactVault.Rebalance.t.sol` | every mandate breach reverts, the vault only obeys its manager |
| `PactManager.Oracle.t.sol` | the Chainlink price guard: a price pushed and held across blocks is refused, a refused curator attempt still counts as their action, approved proposals can't execute against it, the feed's direction and USDC/WETH decimals in both token orders, a stale, broken or non-positive feed steps aside |
| `PactVault.ReviewFindings.t.sol` | regressions from the independent review: a dust deposit can't get an honest curator slashed, the deployment minimum must leave room under the cap, an in-block front-run can't turn into a slash |
| `PactVault.RebalanceSwap.t.sol` | recovery after a full exit swaps and deploys at least the minimum, a hollow recovery reverts, the swap stops at its price limit (measured from the start of the block, so a sandwich can't widen it) and never leaves the new range, the exposure cap keeps a reserve, LP value kept within fee + slippage, fuzzed bounds |
| `PactVault.OutOfRange.t.sol` | clock start and reset, exclusive upper bound, slash timing |
| `PactVault.BondSlash.t.sol` | bond delay, minimum-bond floor, slash effects, no double slash, withdrawals with a zero bond, curator can't move LP funds |
| `PactVault.Credits.t.sol` | nobody can deposit ahead of a slash or a seat-tax payment and take a share of it in the same transaction |
| `PactSeats.t.sol`, `PactSeats.Bounds.t.sol` | Harberger seats: buyout pays the holder, max-price protection, daily tax to LPs, foreclosure, free seat after a slash, sellers stay liable, seat price cap, grace period for a new holder's first bond |
| `PactManager.Modes.t.sol`, `PactManager.ProposalWindow.t.sol` | autonomous, approval and collaborative flows, self-approval blocked, expiry, staleness, mandate re-checked at execution, who may cancel and execute, a proposal only protects its proposer while it can still execute |
| `PactManager.SlashRevoke.t.sol`, `PactManager.Liability.t.sol`, `PactManager.Changes.t.sol` | only inactive curators are slashed, slashes isolated per vault, leaving and coming back doesn't restart a curator's clock, scheduled curator changes that no longer apply are refused, removal restarts a pending bond withdrawal's delay |
| `PactFactory.Prune.t.sol` | pruning unfunded vaults, a pruned vault takes no deposits and still pays out |
| `PactDecimals.t.sol` | USDC (6 decimals) / WETH (18 decimals) at a realistic price: faucet-sized deposits, WETH bond, rebalance, slash, withdraw |
| `PactManager.PerformanceFee.t.sol` | the performance fee: the mark is set by the first claim or the curators' first move, trading fees pay the curators their share in withdrawable shares, a price move alone or seat tax is not a gain, a loss must be made back, a credit followed by a large deposit stays out of the gain, no fee with no LPs left or within a day, a pushed price or an objecting Chainlink guard blocks it, suspended curators aren't paid, a fee needs a feed, fuzzed bound on the fee |
| `PactFlow.t.sol` | happy path |
| `PactInvariants.t.sol` | stateful fuzzing: outside LPs can never change a vault's position, withdraw always succeeds, no rebalance while suspended, curators can't extract LP funds, solvency, vaults in the same pool stay isolated, every rebalance (with and without swaps) deploys between the mandate's minimum and cap and its swap stays within its price limit, no vault rebalances while its Chainlink guard objects, a performance fee is only paid on a gain over holding, never above its share of it, never takes the LPs below the mark and never while the guard objects |

</details>

The workflow in [`.github/workflows/test.yml`](.github/workflows/test.yml) is set to build and test the contracts twice on every push: with [Solar](https://github.com/paradigmxyz/solar), through the `ci` profile in `foundry.toml`, and with solc 0.8.26. It also lints and builds the web app. Solar compiles this project in about 0.3 s against 4.5 s for solc (measured locally), and two independent compilers agreeing on the whole suite is a stronger check than one. Its code generation is still experimental, so it is used for testing only.

Tests read the clock with `vm.getBlockTimestamp()` and `vm.getBlockNumber()`, never `block.timestamp` or `block.number`: an optimizing compiler may reuse a block read across `vm.warp` or `vm.roll`.

## Deploy

[`script/DeployPact.s.sol`](script/DeployPact.s.sol) deploys the registry, the manager implementation, the factory and the mined hook (with the factory as registrar). It then creates a **WETH/USDC** pool (0.30%) at 1 WETH ≈ 3,000 USDC and seeds **Seat A**, an open-seat vault (1% of the seat price per day to LPs). Curator bonds are in WETH. If `DEMO_CURATOR_KEYS` (two throwaway testnet keys) is set, it also registers demo curators and creates **Seat B** (a second open-seat vault, for the league), an Approval vault and a 2-of-3 Collaborative vault.

**Who creates what.** The deployer only deploys the protocol, once per network, and has no special powers afterwards. Anyone can create a pool (once per token pair and fee tier), any LP can create a vault in it and becomes that vault's owner, curators register themselves, and other LPs deposit into the vaults they like. The demo vaults exist only so the testnet app isn't empty.

The local deploy and the demo story are under [About 10 minutes: run the local demo](#about-10-minutes-run-the-local-demo).

<details>
<summary>Deploy to Sepolia or Unichain Sepolia</summary>

| Network | Tokens | Chainlink ETH / USD |
|---|---|---|
| Sepolia | Circle's USDC (6 decimals) and WETH9 (18 decimals): `SEPOLIA_USDC` and `SEPOLIA_WETH` in [`script/DeployPact.s.sol`](script/DeployPact.s.sol) | `0x694AA1769357215DE4FAC081bf1f309aDC325306` |
| Unichain Sepolia | Circle's USDC and the WETH predeploy: `UNICHAIN_SEPOLIA_USDC` and `UNICHAIN_SEPOLIA_WETH`. The script deploys its own swap router there | `0xd9c93081210dFc33326B2af4C2c11848095E6a9a` |
| Anvil | Mock `USDC` (6 decimals) and `WETH` (18 decimals), minted freely | A mock feed at the starting price |

**Before deploying to Sepolia**, the deployer wallet needs:
- Sepolia USDC from [faucet.circle.com](https://faucet.circle.com): 2 USDC for one vault, or 8 with the demo curators.
- About 0.05 Sepolia ETH, or 0.25 with the demo curators. The script wraps what it needs into WETH (seat holders bond the minimum plus 30 days of tax) and tops each demo curator up to 0.05 ETH for gas.

```bash
# Sepolia (always pass the gas multiplier: Foundry underestimates contract-creation gas there)
source .env   # SEPOLIA_RPC_URL=...
forge script script/DeployPact.s.sol --rpc-url $SEPOLIA_RPC_URL --account pact-deployer --broadcast --slow \
  --gas-estimate-multiplier 1000
```

The pool starts at the Chainlink ETH / USD price, and every demo vault is guarded by that feed (rebalances refused 10% or more away from it). For Unichain Sepolia, use the same command with a Unichain Sepolia RPC (`https://sepolia.unichain.org`); the deployer needs ETH there (bridge it from Sepolia) and Unichain Sepolia USDC from Circle's faucet. The web app follows `VITE_CHAIN_ID` (`1301` for Unichain Sepolia).

Optional settings: `PACT_ETH_PRICE` (starting price, default: the Chainlink price, 3000 locally), `PACT_PRICE_FEED`, `DEMO_CURATOR_GAS`, `DEMO_USDC_PER_VAULT` (default 2 on Sepolia, 10000 locally), `DEMO_CURATOR_KEYS`, and `PACT_USDC`, `PACT_WETH`, `PACT_ROUTER` to use other addresses.

[`script/DemoActivity.s.sol`](script/DemoActivity.s.sol) generates trading activity on any network.

</details>

### Two-minute slash demo on Sepolia

[`script/SlashDemo.s.sol`](script/SlashDemo.s.sol) creates a WETH/USDC 0.05% vault whose limit is only **2 minutes** out of range. It deposits 2 USDC, pushes the price out of range, then slashes and withdraws, which shows the accountability story live. It needs a Sepolia deployment of this code: the commands read the factory and router from `web/src/generated/deployments.json`, which `npm run sync` writes from the last Sepolia broadcast, and the token addresses from `script/DeployPact.s.sol`:

```bash
source .env   # SEPOLIA_RPC_URL=...
D=web/src/generated/deployments.json
FACTORY=$(node -p "require('./$D')[11155111].factory")
ROUTER=$(node -p "require('./$D')[11155111].router")
USDC=$(grep -oE 'SEPOLIA_USDC = 0x[0-9a-fA-F]+' script/DeployPact.s.sol | cut -d' ' -f3)
WETH=$(grep -oE 'SEPOLIA_WETH = 0x[0-9a-fA-F]+' script/DeployPact.s.sol | cut -d' ' -f3)
demo() { forge script script/SlashDemo.s.sol --rpc-url "$SEPOLIA_RPC_URL" "$@"; }
send() { demo "$@" --account pact-deployer --broadcast --slow --gas-estimate-multiplier 1000; }
send --sig "setup(address,address,address,address)" "$FACTORY" "$ROUTER" "$USDC" "$WETH"
```

`setup` prints the new vault's address as `Demo vault`. In the same shell, set `VAULT` to that address, then:

```bash
demo --sig "status(address)" "$VAULT"
send --sig "slash(address)" "$VAULT"      # after 2 minutes
send --sig "withdraw(address)" "$VAULT"
```

## Web app

[![Pact’s landing page with the cobalt and titanium range sculpture beside “Liquidity, on record.”](web/preview.webp)](#about-10-minutes-run-the-local-demo)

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
- **A clock that costs swappers almost nothing.** Every swap in a Pact pool pays for the accountability record, so each vault's range, limits and clock are packed into one storage slot, `afterSwap` reads the pool's tick once and never calls a vault, and storage is written only when a vault actually enters or leaves its range. The cap of 8 vaults per pool bounds the worst case.
- **Open pools, bound vaults.** Pact pools take liquidity from anyone, so they can be as deep as any other pool, yet a vault's own liquidity must stay inside its mandate. v4 positions are keyed by owner, so the hook only has to check the adds a registered vault makes.
- **Slashing the right people.** With several curators, slashing "the vault" would punish the curator who proposed a fix that nobody approved. Each curator has their own window, restarted by their own valid actions, and a curator who leaves stays liable for their tenure.
- **Making neglect unprofitable to dodge.** Selling the seat, withdrawing a proposal, coming back under the same address, pulling the bond out early, or depositing in the same transaction as a slash to share in it are all closed and tested. The ones that remain open are listed below.

## Known limitations

- **Not audited.** Built for a hackathon. Don't use real funds.
- **A rebalance's swap needs liquidity near the price.** The vault swaps against the pool. In a pool where only out-of-range vaults hold liquidity, or for a dust-sized vault, the swap can't fund the deployment minimum. The curator's valid attempt then counts as their action (it emits `RebalanceUnfunded`), so they aren't slashed for what the pool can't fund, but the position doesn't move and the clock and uptime record keep showing it out of range. The swap size ignores price impact, so a little of the bought token can stay idle. The minimum must leave at least 5% of the exposure cap free.
- **The deployment minimum is checked when a rebalance executes, not when it is proposed.** A proposal whose range the vault can't fund still restarts its proposer's window until it expires.
- **The clock reads the pool's own price.** The out-of-range clock has no external price reference: the Chainlink feed guards rebalances, not the clock. Whoever is willing to move the pool price into a vault's range, even briefly, restarts its clock. In a pool with little liquidity outside the vaults that is cheap. Rebalances are protected (the start-of-block check within a block, the Chainlink guard across blocks); the clock is not.
- **The Chainlink guard treats USDC as USD**, and it steps aside when the feed is unusable (older than 2 days, a non-positive answer, or a reverting call) rather than freezing the vault. A curator refused by the guard has their attempt counted, like a proposal nobody could execute. On a testnet nobody arbitrages the pool toward the real price, so a demo vault's guard can start refusing rebalances once ETH moves more than its limit (10%); a swap through the pool brings it back. Because a refused attempt counts, a curator who can move the pool price away from the feed across a block boundary can keep earning that credit while the vault stays out of range: the same class as the clock limitation above, and closed by the same roadmap item.
- **The exposure cap applies to rebalances.** A vault's first deposit goes entirely into its starting range; the cap takes effect from the first rebalance.
- **Each new seat holder starts a fresh window.** A curator can't restart their own clock by selling the seat and buying it back, but a seat passed between different addresses gives each of them a full window.
- **Slash credits go to the shares that exist when the slash lands.** Deposits close while a curator is slashable, which stops same-transaction sniping, but a depositor who enters just before that moment shares the credit with the LPs who sat through the neglect.
- **A curator's window starts when they join, not when they bond.** A curator named on a vault that is already out of range should rebalance or propose before posting a bond.
- **Collaborative mode needs curators who cooperate.** Curators who each keep proposing and never approve one another stay unslashable.
- **Vault governance belongs to the vault creator** (the owner), not to a vote weighted by LP shares. Curator changes wait a notice period the creator chooses (it can be zero, and the vault page shows it), and a scheduled change stays executable until the owner cancels it. In open-seat vaults the owner can't replace the holder at all: only the seat market can. LPs are protected by the immutable mandate and by always being able to withdraw.
- **Each pool takes at most 8 vaults**, which bounds the gas `afterSwap` adds to every swap. Vaults that never received a deposit can be pruned after a day and take no deposits afterwards; a vault holding even dust keeps its slot.
- **Uptime belongs to the vault**, since creation, not to the curator who holds it today. Fee APR is fees recorded so far divided by current value, annualised over the vault's age: a simple, verifiable measure, not a forecast. A curator who controls most of a pool's in-range liquidity can inflate it by trading against their own vault.
- **The seat market is for single-curator (Autonomous) vaults.** Seat tax is paid from the holder's bond, so holders should bond above the minimum. Tax accrues only while the vault has LPs, and it is paid out when someone settles it (every deposit does; an LP who withdraws should settle first to collect their share).
- The curator registry records counts, not performance. Returns have to be computed from vault data, and they depend on the market.
- **The performance fee is measured at the price when it is claimed.** Both bundles are valued at the same price, so a market move alone isn't a gain, but once the curators' choices changed the vault's token mix, the gain depends on that price: a fee claimed when the price favours the mix is kept if the price reverts. The Chainlink guard (required for a fee) and the in-block check bound how far the claim price can be from the market's, and a fee is at most daily. The amounts are read at the current pool price and valued at the start-of-block price, which overstates the value slightly within the in-block limit.
- **The fee's mark is per share, not per LP.** New depositors share the fee on gains made before they joined, and an LP who leaves before a claim pays none. Fee shares make curators LPs: they share later slash and seat-tax credits, and a seat buyer collects the fee for gains made under the previous holder.
- Only standard ERC20 tokens and static-fee pools are supported: native ETH must be wrapped as WETH, and fee-on-transfer tokens aren't supported.

## Roadmap

Next steps, each aimed at one of the [limitations above](#known-limitations). None of them is merged, so the limitations above still describe this code.

0. **Proven track records with Brevis.** A curator's record across every vault and chain, proven with Brevis ZK proofs, so a reputation can travel and the fee can be measured over longer windows than the chain can cheaply read.

1. **The clock reads the pool's own price.** Judge neglect on the out-of-range seconds that add up over each curator's window, so moving the price into range for a moment no longer clears it. The cost: a curator can become slashable while the vault is back in range. Then judge the clock against the Chainlink price that already guards rebalances, so moving only the pool price can't clear it.
2. **Each new seat holder starts a fresh window.** Give a buyer who takes the seat while the vault is out of range a short deadline to rebalance instead of a full window.
3. **Slash credits go to the shares that exist when the slash lands.** Release a slash credit to the vault's LPs over a period instead of all at once.
4. **The seat market is for single-curator (Autonomous) vaults.** That entry also asks an LP who withdraws to settle seat tax first. Make `withdraw` settle it, so a leaving LP gets their share without doing so.
5. **Each pool takes at most 8 vaults.** A refundable deposit per vault slot, so holding a slot with dust costs a locked deposit.

## Credits

Started from the [Uniswap v4 template](https://github.com/uniswapfoundation/v4-template). Uses OpenZeppelin's `uniswap-hooks` `BaseHook` and Uniswap's `v4-core` and `v4-periphery`. MIT licensed.

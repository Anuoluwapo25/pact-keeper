# PactLiquidity

**Curated Uniswap v4 liquidity with an on-chain mandate and a slashable curator bond.**

LPs pool their liquidity in a vault, and a professional curator manages the position. Today LPs have to trust that curator completely. PactLiquidity replaces that trust with code:

- **An immutable mandate.** The curator can only move the position within rules fixed when the vault is deployed: range width, how often they can rebalance, and how far the price may have moved within the block.
- **A bond that gets slashed for negligence.** The curator posts a bond. If the position stays out of range longer than the mandate allows, **anyone** can slash it. Part goes to the reporter as a bounty, the rest goes to the LPs, and the curator is suspended.
- **LPs can always leave.** Withdrawals never depend on the curator's status or bond, so they keep working even after the curator is suspended.

## How it works

| Contract | Role |
|---|---|
| [`PactHook`](src/PactHook.sol) | Uniswap v4 hook (`beforeAddLiquidity`, `beforeRemoveLiquidity`, `beforeSwap`, `afterSwap`). Only the registered vault can change liquidity in the pool. Records the price before the first swap of each block, so in-block price manipulation is caught. Starts and clears an "out of range since" clock after every swap. |
| [`PactVault`](src/PactVault.sol) | ERC20 share vault holding one concentrated position. Handles `deposit`, `withdraw`, curator-only `rebalance` (checked against the mandate), the curator bond (7-day withdrawal delay, minimum-bond floor), and `slashForNegligence` (callable by anyone). |

Shares are a pro-rata claim on the position plus the vault's idle tokens, so pricing shares needs no oracle. Rounding always favours the vault.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the call flow (`unlock` → `unlockCallback` → net delta settlement), storage, design decisions and security notes.

### Mandate checks on `rebalance`

- The range width must be within `[minWidthTicks, maxWidthTicks]`, and both ticks must be multiples of the pool's tick spacing.
- At least `minRebalanceInterval` must have passed since the last rebalance.
- The current price must be within `maxPriceDeviationBps` of the start-of-block price.
- The new range must contain the current price. Otherwise the curator could rebalance into a position that is already out of range, just to reset the negligence clock.

There is no swap inside a rebalance. Leftover tokens stay in the vault and still count toward share value.

## Deployed on Ethereum Sepolia

| Contract | Address |
|---|---|
| PactHook | [`0x0A1C5cf673303A051798e0A5d38709d3e6688ac0`](https://sepolia.etherscan.io/address/0x0A1C5cf673303A051798e0A5d38709d3e6688ac0) |
| PactVault (main pool, 1-day out-of-range limit) | [`0x58581F0f8D45b62A367e66744947c56C2b500163`](https://sepolia.etherscan.io/address/0x58581F0f8D45b62A367e66744947c56C2b500163) |
| Uniswap v4 PoolManager (official) | `0xE03A1074c86CFeDd5C142C4F04F1a1536e203543` |
| Swap router (PoolSwapTest) | `0x2c872981cD2970BFb946baA2094A70A647e45Bf6` |
| Demo tokens | `0xBcA49D46406182249074dD51fC51c44c8D6acAB9`, `0xf1591933888b76b84688938F4Fe434F937BE8041` |

## Demo web app

[`web/`](web/) is a small React + viem app for the Sepolia deployment. It shows the vault's range against the live price, the out-of-range clock counting toward the slash limit, the bond and the mandate. With MetaMask connected you can:

- **as an LP:** get test tokens, then deposit or withdraw
- **as a trader:** swap the price to a target tick, for example out of the vault's range
- **as the curator:** rebalance (every mandate breach comes back as a named error) and post bond
- **as anyone:** slash the curator once the clock has run out

```bash
cd web
npm install
npm run dev        # http://localhost:5173 (use ?vault=0x... to open the slash-demo vault)
```

Reads go through MetaMask when it's installed. Otherwise they use a public Sepolia RPC, which you can override with `VITE_RPC_URL` in `web/.env.local`.

## Live slash demo (2 minutes)

[`script/SlashDemo.s.sol`](script/SlashDemo.s.sol) creates a second pool and vault on the same hook. Its mandate allows only **2 minutes** out of range, so the whole story fits in a demo:

```bash
source .env   # SEPOLIA_RPC_URL=...
S="forge script script/SlashDemo.s.sol --rpc-url $SEPOLIA_RPC_URL"
TX="--account <keystore> --broadcast --slow --gas-estimate-multiplier 1000"

$S --sig "setup()" $TX                       # vault + bond + deposit; a trader pushes the price out of range
$S --sig "status(address)" <VAULT>           # watch the out-of-range clock
$S --sig "slash(address)" <VAULT> $TX        # after 2 min: bounty to reporter, rest to LPs, curator suspended
$S --sig "withdraw(address)" <VAULT> $TX     # the LP exits with their share of the slashed bond
```

`--gas-estimate-multiplier 1000` is needed on Sepolia, because Foundry 1.4.1 underestimates contract-creation gas there by about 8×.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/). Uses solc 0.8.26 with the optimizer on.

```bash
git submodule update --init --recursive
forge build
forge test
```

The suite has 54 tests, including fuzz and stateful invariant tests:

| Suite | Covers |
|---|---|
| `PactHook.t.sol` | permission bits from address mining, registry, non-vault liquidity changes rejected, callbacks restricted to the PoolManager |
| `PactVault.DepositWithdraw.t.sol` | share math, fees, slippage, fuzzed rounding |
| `PactVault.Rebalance.t.sol` | too narrow, too wide, misaligned ticks, too soon, price moved too far in the same block, range must contain the price |
| `PactVault.OutOfRange.t.sol` | out-of-range clock start and reset, exclusive upper bound, slash timing |
| `PactVault.BondSlash.t.sol` | withdrawal delay, minimum-bond floor, slash effects, no double slash, withdraw with zero bond, curator can't move LP funds |
| `PactFlow.t.sol` | happy path: bond → deposit → swaps → rebalance → withdraw |
| `PactInvariants.t.sol` | only the vault changes liquidity; withdraw always succeeds; no rebalance while suspended; curator can't extract LP funds; vault is solvent |

To run it locally on anvil: start `anvil`, then run `forge script script/DeployPactLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil key>`.

## Hook compatibility

The hook does not use dynamic fees, return deltas, upgradeable proxies or custom curves, so swaps route like a normal v4 pool. Liquidity provision is intentionally limited to the vault.

## Known limitations (MVP)

- The start-of-block price check only catches manipulation **within a block**. Manipulation that spans blocks would need an external price reference; [`IPriceOracle`](src/interfaces/IPriceOracle.sol) is the placeholder for that.
- The scope is one pool, one vault and one curator. There are no performance fees, and only standard ERC20 tokens are supported (no native ETH, no fee-on-transfer tokens).
- A curator can be slashed only once, and suspension is permanent.
- Not audited. This was built for a hackathon.

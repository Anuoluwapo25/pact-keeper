# PactLiquidity — progress and handoff

Last updated: 2026-11-27. Read this first if you are picking up the project (human or AI).

## Current state at a glance

- **Working now:**
  - Smart contracts v2 (`src/`): `PactHook`, `PactVault`, `PactManager`, `CuratorRegistry`, `PactFactory`, `PactVaultDeployer`.
  - Tests (`test/`): `forge test` passes **103 / 103** tests across 11 suites (verified 2026-11-27).
  - Deploy & demo scripts (`script/DeployPact.s.sol`, `script/SlashDemo.s.sol`): tested on local Anvil (`31337`).
  - Web app (`web/`): Landing page, vault list, vault page, curators, create-vault flow, curator hub. Tested locally against Anvil.
  - Foundry keystore: `pact-deployer` (`0xb99CBf13D64fea55E9F6bfD9a1Bb6FDE7FCAf96b`) is already set up locally.
- **Not done yet:**
  - **Deploy v2 to Sepolia** (`broadcast/DeployPact.s.sol/` only has `31337`, no `11155111` yet).
  - Clean `.env` (currently has pasted v1 output lines that break `source .env`).
  - Sync & run the web app against Sepolia, then do a full MetaMask browser click-through.
  - Host `web/` (e.g. Vercel) and record a demo video.

## What the project is

A Uniswap v4 hook project for a hackathon. LPs delegate a concentrated-liquidity position to curators without giving up control:

- An LP creates a **vault** with fixed rules (the **mandate**), picks **curators**, and picks a **management mode**:
  - **Autonomous:** one curator rebalances alone.
  - **Approval:** a curator proposes, the vault owner approves.
  - **Collaborative:** a curator proposes, N other curators approve.
- Curators post a **bond** (WETH). If the position stays out of range past the limit, anyone can **slash** the curators who did nothing about it.
- LPs can **withdraw at any time**.

Full details: [README.md](README.md) (usage) and [ARCHITECTURE.md](ARCHITECTURE.md) (design and security).

## Status

| Part | Status |
|---|---|
| Smart contracts v2 (`src/`) | **Done.** PactHook, PactVault, PactManager, CuratorRegistry, PactFactory, PactVaultDeployer |
| Tests (`test/`) | **Done.** `forge test` → 103 passing, including fuzz and invariant tests |
| Deploy scripts (`script/DeployPact.s.sol`, `script/SlashDemo.s.sol`) | **Done.** Tested on local anvil |
| Web app (`web/`) | **Done.** Landing page, vault list, vault page, curators, create-vault flow, curator hub. Tested on local anvil, read-only. |
| **Sepolia deployment of v2** | **NOT DONE.** It needs the owner's wallet (see below) |
| Wallet click-through in a real browser | **Not verified yet.** Contract paths are covered by Foundry tests |
| Hosting the web app (e.g. Vercel) | **Not done** |
| Demo video | **Not done** |
| Audit | None. Testnet only |

The old **v1** (single vault, TKA/TKB test tokens) is still live on Sepolia: hook `0x0A1C5cf673303A051798e0A5d38709d3e6688ac0`. v2 doesn't use it.

## Tokens

The pool is **WETH / USDC** at 0.30%, starting at 1 WETH ≈ 3,000 USDC.
- Sepolia USDC (Circle): `0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238`, 6 decimals
- Sepolia WETH: `0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14`, 18 decimals
- Locally (anvil) the script deploys mock USDC/WETH with the same decimals.

Users get USDC from https://faucet.circle.com and WETH by wrapping Sepolia ETH (the app has a "Wrap" button).

## Who does what

- **Deployer (the project owner):** deploys the protocol once per network. No admin powers afterwards.
- **Anyone:** can create a pool (once per pair and fee tier) and vaults inside it. The vault creator is the vault **owner**.
- **Curators:** register themselves in the app (Curator hub).
- **LPs:** deposit into vaults.

## Next steps (in order)

1. **Fund the deployer wallet** `pact-deployer` (address `0xb99CBf13D64fea55E9F6bfD9a1Bb6FDE7FCAf96b`):
   - ~6 Sepolia USDC from https://faucet.circle.com (choose Ethereum Sepolia)
   - ~0.05 Sepolia ETH
2. **Clean `.env`** so it contains only `SEPOLIA_RPC_URL=...`. It currently also holds some pasted deploy output lines.
3. **Deploy v2 to Sepolia** from the repo root:
   ```bash
   source .env
   forge script script/DeployPact.s.sol --rpc-url $SEPOLIA_RPC_URL --account pact-deployer --broadcast --slow --gas-estimate-multiplier 1000
   ```
   - Always keep `--gas-estimate-multiplier 1000`: Foundry underestimates gas on Sepolia.
   - Optional: to also create the Approval and 2-of-3 demo vaults, prefix the command with `DEMO_CURATOR_KEYS=0x<key1>,0x<key2>`, using two **throwaway** testnet private keys (never real ones). In that case the deployer needs ~6 USDC.
4. **Point the app at Sepolia:**
   ```bash
   cd web && npm install && npm run sync && npm run dev
   ```
   `npm run sync` reads the new addresses from `broadcast/DeployPact.s.sol/11155111/run-latest.json`. Nothing is typed by hand.
5. **Click through in a browser** with MetaMask on Sepolia:
   - get USDC and WETH;
   - deposit;
   - as a curator: register, post a bond, propose or rebalance;
   - as the owner: approve;
   - push the price out of range with "Testnet tools", then report negligence.
6. **Host the web app**: deploy `web/` to Vercel. `vercel.json` already routes every path to the app. Set `VITE_RPC_URL` to an RPC URL that is safe to make public.
7. **Optional:** a 2-minute slash demo (`script/SlashDemo.s.sol`, commands in the README) and a short demo video for the hackathon submission.

## Commands

```bash
forge build && forge test                 # contracts
cd web && npm run sync && npm run build   # app (sync after every contract change or deploy)
VITE_CHAIN_ID=31337 npm run dev           # app against local anvil
```

## Gotchas

- `forge fmt` also reformats template files (`script/01_*`, `script/02_*`, `test/utils/libraries/EasyPosm.sol`). Don't commit those changes.
- The hook address must be mined (HookMiner). The deploy script does this, with the factory as the hook's registrar.
- At most 8 vaults per pool. An empty vault can be pruned after 1 day.
- Never commit private keys or `.env`.

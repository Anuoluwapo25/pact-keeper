# Pact web app

React + viem front end for PactLiquidity v2. Routes: `/` landing, `/app` vaults, `/vaults/:address`, `/curators`, `/curators/:address`, `/create`, `/curator`.

Contract ABIs and addresses are generated, never typed by hand:

```bash
cd .. && forge build && cd web
npm install
npm run sync      # ABIs from ../out, addresses from ../broadcast/DeployPact.s.sol/<chainId>/run-latest.json
npm run dev       # Sepolia if deployed there, otherwise the local anvil chain (VITE_CHAIN_ID overrides)
npm run build
```

Set `VITE_RPC_URL` in `.env.local` to use your own RPC. Never commit a URL that contains a key. `vercel.json` and `public/_redirects` send every path to `index.html` for client-side routing.

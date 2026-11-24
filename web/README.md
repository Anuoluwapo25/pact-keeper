# PactLiquidity demo app

React + viem front end for the PactLiquidity contracts on Ethereum Sepolia. Contract addresses live in [`src/config.ts`](src/config.ts).

```bash
npm install
npm run dev     # http://localhost:5173
npm run build   # static build in dist/
```

Open a different vault (such as the one created by `script/SlashDemo.s.sol`) with the address field, or with `?vault=0x...` in the URL.

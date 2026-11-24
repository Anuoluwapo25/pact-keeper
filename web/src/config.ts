import type { Address } from 'viem'

/** Contracts deployed on Ethereum Sepolia by script/DeployPactTestnet.s.sol. */
export const ADDR = {
  poolManager: '0xE03A1074c86CFeDd5C142C4F04F1a1536e203543',
  router: '0x2c872981cD2970BFb946baA2094A70A647e45Bf6',
  hook: '0x0A1C5cf673303A051798e0A5d38709d3e6688ac0',
  mainVault: '0x58581F0f8D45b62A367e66744947c56C2b500163',
} as const satisfies Record<string, Address>

/** Read-only RPC used before a wallet is connected. Override with VITE_RPC_URL (never commit a private key URL). */
export const PUBLIC_RPC = import.meta.env.VITE_RPC_URL || 'https://ethereum-sepolia-rpc.publicnode.com'

export const EXPLORER = 'https://sepolia.etherscan.io'

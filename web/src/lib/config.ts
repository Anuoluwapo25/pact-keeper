import type { Address, Chain } from 'viem'
import { foundry, sepolia } from 'viem/chains'
import deployments from '../generated/deployments.json'

export type Deployment = {
  registry: Address
  factory: Address
  hook: Address
  poolManager: Address
  router: Address | null
  startBlock: number
}

const ALL = deployments as Record<string, Deployment>
const CHAINS: Record<number, Chain> = { [sepolia.id]: sepolia, [foundry.id]: foundry }

/** Which chain the app talks to: VITE_CHAIN_ID, else Sepolia if deployed there, else the local anvil chain. */
function pickChainId(): number {
  const fromEnv = Number(import.meta.env.VITE_CHAIN_ID)
  if (fromEnv) return fromEnv
  if (ALL[sepolia.id]) return sepolia.id
  return foundry.id
}

export const CHAIN_ID = pickChainId()
export const CHAIN: Chain = CHAINS[CHAIN_ID] ?? sepolia
/** Addresses from the deploy script's broadcast log (see scripts/sync-contracts.mjs). Undefined if not deployed. */
export const DEPLOYMENT: Deployment | undefined = ALL[CHAIN_ID]
export const IS_LOCAL = CHAIN_ID === foundry.id

/** Read-only RPC. Override with VITE_RPC_URL. It is built into the public bundle, so it must not contain a secret key. */
export const RPC_URL =
  import.meta.env.VITE_RPC_URL || (IS_LOCAL ? 'http://127.0.0.1:8545' : 'https://ethereum-sepolia-rpc.publicnode.com')

export const EXPLORER = IS_LOCAL ? '' : 'https://sepolia.etherscan.io'
export const NETWORK_NAME = IS_LOCAL ? 'Local (anvil)' : 'Sepolia'

export const GITHUB = 'https://github.com/Anuoluwapo25/pact-keeper'
export const FAUCET = 'https://cloud.google.com/application/web3/faucet/ethereum/sepolia'
export const USDC_FAUCET = 'https://faucet.circle.com/'

export const explorerAddress = (a: string) => (EXPLORER ? `${EXPLORER}/address/${a}` : undefined)
export const explorerTx = (h: string) => (EXPLORER ? `${EXPLORER}/tx/${h}` : undefined)

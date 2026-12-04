import type { Address, Chain } from 'viem'
import { foundry, sepolia, unichainSepolia } from 'viem/chains'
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
const CHAINS: Record<number, Chain> = { [sepolia.id]: sepolia, [unichainSepolia.id]: unichainSepolia, [foundry.id]: foundry }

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
export const IS_UNICHAIN = CHAIN_ID === unichainSepolia.id

/** Read-only RPC. Override with VITE_RPC_URL. It is built into the public bundle, so it must not contain a secret key. */
export const RPC_URL =
  import.meta.env.VITE_RPC_URL ||
  (IS_LOCAL ? 'http://127.0.0.1:8545' : IS_UNICHAIN ? 'https://sepolia.unichain.org' : 'https://ethereum-sepolia-rpc.publicnode.com')

export const EXPLORER = IS_LOCAL ? '' : IS_UNICHAIN ? 'https://sepolia.uniscan.xyz' : 'https://sepolia.etherscan.io'
export const NETWORK_NAME = IS_LOCAL ? 'Local (anvil)' : IS_UNICHAIN ? 'Unichain Sepolia' : 'Sepolia'
/** The network's name as Circle's USDC faucet lists it. */
export const CIRCLE_NETWORK = IS_UNICHAIN ? 'Unichain Sepolia' : 'Ethereum Sepolia'

export const GITHUB = 'https://github.com/Anuoluwapo25/pact-liquidity'
export const FAUCET = IS_UNICHAIN
  ? 'https://superbridge.app/unichain-sepolia' // bridge Sepolia ETH over
  : 'https://cloud.google.com/application/web3/faucet/ethereum/sepolia'

/** Chainlink ETH / USD feeds used by the price guard (the deploy script's mock on the local chain is read from it). */
export const ETH_USD_FEED: Record<number, Address> = {
  [sepolia.id]: '0x694AA1769357215DE4FAC081bf1f309aDC325306',
  [unichainSepolia.id]: '0xd9c93081210dFc33326B2af4C2c11848095E6a9a',
}
export const USDC_FAUCET = 'https://faucet.circle.com/'

export const explorerAddress = (a: string) => (EXPLORER ? `${EXPLORER}/address/${a}` : undefined)
export const explorerTx = (h: string) => (EXPLORER ? `${EXPLORER}/tx/${h}` : undefined)

import { createContext, useCallback, useContext, useEffect, useMemo, useState, type ReactNode } from 'react'
import { maxUint256, UserRejectedRequestError, type Address, type Hash } from 'viem'
import { CHAIN, CHAIN_ID, RPC_URL } from './config'
import { errorAbi, explainError, publicClient, tokenAbi, walletClient } from './chain'

export type TxEntry = { id: number; label: string; status: 'pending' | 'ok' | 'error'; hash?: Hash; detail?: string }
export type Call = {
  address: Address
  abi: readonly unknown[]
  functionName: string
  args?: readonly unknown[]
  value?: bigint
  /** Builds the arguments actually sent from the result of simulating with `args`, e.g. a minimum from a quote. */
  finalArgs?: (result: unknown) => readonly unknown[]
}

type AppState = {
  account?: Address
  chainOk: boolean
  connect: () => Promise<void>
  ensureChain: () => Promise<void>
  /** Simulates (so reverts come back with the contract's error name), sends, waits. Returns success. */
  send: (label: string, call: Call) => Promise<boolean>
  approve: (token: Address, symbol: string, spender: Address) => Promise<boolean>
  step?: string
  busy: boolean
  txs: TxEntry[]
  /** Bumped after every confirmed transaction so pages can reload. */
  version: number
}

const Ctx = createContext<AppState | null>(null)

export function useApp(): AppState {
  const v = useContext(Ctx)
  if (!v) throw new Error('useApp outside AppProvider')
  return v
}

export function AppProvider({ children }: { children: ReactNode }) {
  const [account, setAccount] = useState<Address>()
  const [chainOk, setChainOk] = useState(true)
  const [step, setStep] = useState<string>()
  const [txs, setTxs] = useState<TxEntry[]>([])
  const [version, setVersion] = useState(0)

  useEffect(() => {
    const eth = window.ethereum
    if (!eth) return
    const onAccounts = (a: string[]) => setAccount(a[0] as Address | undefined)
    const onChain = (id: string) => setChainOk(Number(id) === CHAIN_ID)
    eth.request({ method: 'eth_accounts' }).then((a) => onAccounts(a as string[])).catch(() => {})
    eth.request({ method: 'eth_chainId' }).then((id) => onChain(id as string)).catch(() => {})
    eth.on?.('accountsChanged', onAccounts)
    eth.on?.('chainChanged', onChain)
    return () => {
      eth.removeListener?.('accountsChanged', onAccounts)
      eth.removeListener?.('chainChanged', onChain)
    }
  }, [])

  const addTx = useCallback((e: Omit<TxEntry, 'id'>) => {
    const id = Date.now() + Math.random()
    setTxs((l) => [{ ...e, id }, ...l].slice(0, 8))
    return id
  }, [])
  const patchTx = (id: number, p: Partial<TxEntry>) => setTxs((l) => l.map((x) => (x.id === id ? { ...x, ...p } : x)))

  const ensureChain = useCallback(async () => {
    const wc = walletClient()
    if ((await wc.getChainId()) === CHAIN_ID) return setChainOk(true)
    try {
      await wc.switchChain({ id: CHAIN_ID })
    } catch (e) {
      // A refusal ends here. Any other failure usually means the wallet doesn't know the chain yet, so offer to add it.
      if (e instanceof UserRejectedRequestError) throw e
      await wc.addChain({ chain: { ...CHAIN, rpcUrls: { default: { http: [RPC_URL] } } } })
    }
    setChainOk((await wc.getChainId()) === CHAIN_ID)
  }, [])

  const connect = useCallback(async () => {
    try {
      const [a] = await walletClient().requestAddresses()
      setAccount(a)
      await ensureChain()
    } catch (e) {
      addTx({ label: 'Connect wallet', status: 'error', detail: explainError(e) })
    }
  }, [addTx, ensureChain])

  const send = useCallback(
    async (label: string, call: Call) => {
      if (!account) return false
      setStep(label)
      const id = addTx({ label, status: 'pending' })
      try {
        await ensureChain()
        const { finalArgs, ...c } = call
        const sim = { ...c, abi: [...c.abi, ...errorAbi], account }
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const first = await publicClient.simulateContract(sim as any)
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const { request } = finalArgs ? await publicClient.simulateContract({ ...sim, args: finalArgs(first.result) } as any) : first
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const hash = await walletClient().writeContract({ ...(request as any), account })
        patchTx(id, { hash })
        const receipt = await publicClient.waitForTransactionReceipt({ hash })
        if (receipt.status !== 'success') throw new Error('Transaction reverted')
        patchTx(id, { status: 'ok' })
        return true
      } catch (e) {
        patchTx(id, { status: 'error', detail: explainError(e) })
        return false
      } finally {
        setStep(undefined)
        setVersion((v) => v + 1)
      }
    },
    [account, addTx, ensureChain],
  )

  const approve = useCallback(
    (token: Address, symbol: string, spender: Address) =>
      send(`Approve ${symbol}`, { address: token, abi: tokenAbi, functionName: 'approve', args: [spender, maxUint256] }),
    [send],
  )

  const value = useMemo<AppState>(
    () => ({ account, chainOk, connect, ensureChain, send, approve, step, busy: step !== undefined, txs, version }),
    [account, chainOk, connect, ensureChain, send, approve, step, txs, version],
  )
  return <Ctx.Provider value={value}>{children}</Ctx.Provider>
}

/** Loads data with `load`, reloading on `deps`, after every confirmed transaction, and every `pollMs` while the tab is
 *  visible. A tab coming back into view reloads at once. */
export function useLoad<T>(load: () => Promise<T>, deps: unknown[], pollMs = 10_000) {
  const { version } = useApp()
  const [data, setData] = useState<T>()
  const [error, setError] = useState<string>()
  const [tick, setTick] = useState(0)
  useEffect(() => {
    let alive = true
    load()
      .then((d) => alive && (setData(d), setError(undefined)))
      .catch((e) => alive && setError(explainError(e)))
    return () => {
      alive = false
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [...deps, version, tick])
  useEffect(() => {
    if (!pollMs) return
    const poll = () => {
      if (!document.hidden) setTick((t) => t + 1)
    }
    const id = setInterval(poll, pollMs)
    document.addEventListener('visibilitychange', poll)
    return () => {
      clearInterval(id)
      document.removeEventListener('visibilitychange', poll)
    }
  }, [pollMs])
  return { data, error, reload: () => setTick((t) => t + 1) }
}

/** Seconds since epoch, ticking every second. */
export function useNow() {
  const [now, setNow] = useState(() => Math.floor(Date.now() / 1000))
  useEffect(() => {
    const id = setInterval(() => setNow(Math.floor(Date.now() / 1000)), 1000)
    return () => clearInterval(id)
  }, [])
  return now
}

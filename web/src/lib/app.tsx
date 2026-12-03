import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from 'react'
import { UserRejectedRequestError, type Address, type Hash } from 'viem'
import { CHAIN, CHAIN_ID, RPC_URL } from './config'
import { errorAbi, explainError, publicClient, tokenAbi, walletClient } from './chain'

/** `signing`: the checks passed and the wallet has been asked to sign. */
export type TxEntry = { id: number; label: string; status: 'pending' | 'ok' | 'error'; hash?: Hash; detail?: string; dismissed?: boolean; signing?: boolean }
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
  /** Asks the wallet to switch to the app's chain. A refusal or failure shows as an error toast. */
  switchNetwork: () => Promise<void>
  /** Simulates (so reverts come back with the contract's error name), sends, waits. Returns success. */
  send: (label: string, call: Call) => Promise<boolean>
  approve: (token: Address, symbol: string, spender: Address, amount: bigint) => Promise<boolean>
  step?: string
  busy: boolean
  txs: TxEntry[]
  dismiss: (id: number) => void
  /** Bumped after every finished transaction so pages can reload. */
  version: number
}

const Ctx = createContext<AppState | null>(null)

/** Finished transactions so far. `version` follows it; reads tag themselves with it (see useLoad). */
let txCount = 0
let saidCount = 0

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
  // What screen readers are told about transactions. Each message is a new node in a region that is always mounted,
  // so every one is announced, repeats included.
  const [said, setSaid] = useState<{ id: number; text: string; alert: boolean }[]>([])
  const say = useCallback((text: string, alert = false) => setSaid((l) => [...l.slice(-4), { id: ++saidCount, text, alert }]), [])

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
    if (e.status === 'error') say(`${e.label} failed. ${e.detail}`, true)
    return id
  }, [say])
  const patchTx = (id: number, p: Partial<TxEntry>) => setTxs((l) => l.map((x) => (x.id === id ? { ...x, ...p } : x)))
  const dismiss = useCallback((id: number) => setTxs((l) => l.map((x) => (x.id === id ? { ...x, dismissed: true } : x))), [])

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

  const switchNetwork = useCallback(
    () => ensureChain().catch((e) => void addTx({ label: 'Switch network', status: 'error', detail: explainError(e) })),
    [addTx, ensureChain],
  )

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
        patchTx(id, { signing: true })
        say(`${label}. Confirm in your wallet.`)
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const hash = await walletClient().writeContract({ ...(request as any), account })
        patchTx(id, { hash })
        const receipt = await publicClient.waitForTransactionReceipt({ hash })
        if (receipt.status !== 'success') throw new Error('Transaction reverted')
        patchTx(id, { status: 'ok' })
        say(`${label} confirmed.`)
        // Not while the pointer or keyboard focus is on the toasts, so nothing is removed from under either.
        const close = (): void => {
          if (document.querySelector('#toasts:hover, #toasts:focus-within')) setTimeout(close, 1000)
          else dismiss(id)
        }
        setTimeout(close, 6000)
        return true
      } catch (e) {
        const detail = explainError(e)
        // An error shows even if its pending toast was dismissed.
        patchTx(id, { status: 'error', detail, dismissed: false })
        say(`${label} failed. ${detail}`, true)
        return false
      } finally {
        setStep(undefined)
        setVersion(++txCount)
      }
    },
    [account, addTx, dismiss, ensureChain, say],
  )

  // Approves exactly what the next action spends, never an unlimited allowance.
  const approve = useCallback(
    (token: Address, symbol: string, spender: Address, amount: bigint) =>
      send(`Approve ${symbol}`, { address: token, abi: tokenAbi, functionName: 'approve', args: [spender, amount] }),
    [send],
  )

  const value = useMemo<AppState>(
    () => ({ account, chainOk, connect, switchNetwork, send, approve, step, busy: step !== undefined, txs, dismiss, version }),
    [account, chainOk, connect, switchNetwork, send, approve, step, txs, dismiss, version],
  )
  return (
    <Ctx.Provider value={value}>
      {children}
      <div role="status" aria-atomic="false" className="sr-only">
        {said.filter((s) => !s.alert).map((s) => <p key={s.id}>{s.text}</p>)}
      </div>
      <div role="alert" aria-atomic="false" className="sr-only">
        {said.filter((s) => s.alert).map((s) => <p key={s.id}>{s.text}</p>)}
      </div>
    </Ctx.Provider>
  )
}

/** A read: its result with the time it arrived (ms), its start order, and the transaction count when it started. */
type Read = { p: Promise<{ data: unknown; at: number }>; seq: number; tx: number }
/** The newest good read per key, kept for the session. */
const cache = new Map<string, { data: unknown; at: number; seq: number; tx: number }>()
/** The read running per key, if any. */
const running = new Map<string, Read>()
let readCount = 0

/** Joins the read of `key` that is running, unless a transaction finished since it started; otherwise starts one. */
function read(key: string, load: () => Promise<unknown>): Read {
  const r = running.get(key)
  if (r && r.tx === txCount) return r
  const n: Read = { p: Promise.resolve().then(() => load()).then((data) => ({ data, at: Date.now() })), seq: ++readCount, tx: txCount }
  running.set(key, n)
  n.p
    .then(
      ({ data, at }) => {
        if ((cache.get(key)?.seq ?? 0) < n.seq) cache.set(key, { data, at, seq: n.seq, tx: n.tx })
      },
      () => {},
    )
    .finally(() => {
      if (running.get(key) === n) running.delete(key)
    })
  return n
}

/** The cached read of `key`, unless a transaction finished after it started. */
function cached<T>(key: string): { data?: T; at?: number } {
  const c = cache.get(key)
  return c && c.tx === txCount ? { data: c.data as T, at: c.at } : {}
}

/** Loads data with `load`: when `key` changes, after every transaction, and every `pollMs` while the tab is visible
 *  (a tab coming back into view reloads at once).
 *
 *  `key` names the data and every input `load` depends on, e.g. `vault:${address}:${account}`. Loads that share a key
 *  must return the same thing, because they share one read and one cache entry.
 *
 *  A read still running is joined, never dropped or run twice, until a transaction finishes; after that a new read
 *  starts, and a read never replaces one that started after it. A page mounting again shows the last good read of its
 *  key at once and refreshes it, unless a transaction finished since that read began.
 *
 *  `readAt` (ms) is when `data` arrived; a cached read can be older than the page. A failed refresh keeps `data` and
 *  sets `error`. Until the first read of a new key arrives, `data` is the previous key's. */
export function useLoad<T>(key: string, load: () => Promise<T>, pollMs = 10_000) {
  const { version } = useApp()
  const [state, setState] = useState<{ key: string; data?: T; at?: number; error?: string }>(() => ({ key, ...cached<T>(key) }))
  const [tick, setTick] = useState(0)
  const live = useRef({ mounted: true, key, applied: 0, joined: 0 })
  useEffect(() => {
    const l = live.current
    l.mounted = true
    return () => {
      l.mounted = false
    }
  }, [])
  useEffect(() => {
    const l = live.current
    if (l.key !== key) Object.assign(l, { key, applied: 0, joined: 0 })
    const r = read(key, load)
    if (r.seq === l.joined) return
    l.joined = r.seq
    const apply = (next: (s: typeof state) => typeof state) => {
      if (!l.mounted || l.key !== key || r.seq <= l.applied) return
      l.applied = r.seq
      setState(next)
    }
    r.p.then(
      ({ data, at }) => apply(() => ({ key, data: data as T, at })),
      (e) => apply((s) => ({ ...(s.key === key ? s : { key, ...cached<T>(key) }), error: explainError(e) })),
    )
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, version, tick])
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
  const hit = state.key === key ? undefined : cached<T>(key)
  const shown = hit && hit.data !== undefined ? hit : state
  return {
    data: shown.data,
    readAt: shown.at,
    error: state.key === key ? state.error : undefined,
    reload: () => {
      setState((s) => ({ ...s, error: undefined }))
      setTick((t) => t + 1)
    },
  }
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

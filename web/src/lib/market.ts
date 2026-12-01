import { formatUnits, parseUnits } from 'viem'

/** Symbols treated as the natural quote currency when one side of a pair is a stablecoin. */
const STABLES = new Set(['USDC', 'USDT', 'DAI', 'USDS', 'FRAX', 'PYUSD'])

/**
 * Everything the UI needs to show one pool's amounts and prices correctly: token decimals, and which way round
 * to quote the price. Uniswap prices are token1 per token0 in raw units; people expect "USDC per WETH".
 */
export type Market = {
  sym: [string, string]
  dec: [number, number]
  /** True when the price is shown as token0 per token1 (e.g. USDC per WETH when USDC is token0). */
  invert: boolean
  base: string
  quote: string
  /** Price of one `base` in `quote` at a tick. */
  price: (tick: number) => number
  /** The inverse of `price`: the multiple of `spacing` nearest the tick where one `base` costs `price`. NaN if the
   *  price isn't positive. */
  tickAt: (price: number, spacing: number) => number
  /** [low, high] price bounds of a tick range, in quote per base. */
  range: (lower: number, upper: number) => [number, number]
  amount: (i: 0 | 1, x: bigint) => number
  parse: (i: 0 | 1, s: string) => bigint
  /** Value of [amount0, amount1] in quote units at a tick. */
  value: (a: readonly [bigint, bigint], tick: number) => number
}

export function makeMarket(sym: [string, string], dec: [number, number]): Market {
  const invert = STABLES.has(sym[0].toUpperCase()) && !STABLES.has(sym[1].toUpperCase())
  const raw = (tick: number) => 1.0001 ** tick * 10 ** (dec[0] - dec[1]) // token1 per token0, human units
  const price = (tick: number) => (invert ? 1 / raw(tick) : raw(tick))
  const amount = (i: 0 | 1, x: bigint) => Number(formatUnits(x, dec[i]))
  return {
    sym,
    dec,
    invert,
    base: invert ? sym[1] : sym[0],
    quote: invert ? sym[0] : sym[1],
    price,
    tickAt: (p, spacing) => {
      if (!(p > 0)) return NaN
      const t = Math.log((invert ? 1 / p : p) / 10 ** (dec[0] - dec[1])) / Math.log(1.0001)
      return Math.round(t / spacing) * spacing
    },
    range: (lower, upper) => {
      const a = price(lower), b = price(upper)
      return a < b ? [a, b] : [b, a]
    },
    amount,
    parse: (i, s) => {
      try {
        return parseUnits(s === '' || s === '.' ? '0' : s, dec[i])
      } catch {
        return 0n
      }
    },
    value: (a, tick) => {
      const p = raw(tick)
      const v1 = amount(0, a[0]) * p + amount(1, a[1]) // in token1
      return invert ? v1 / p : v1
    },
  }
}

/** A tick's price as editable text: six significant digits, enough for `tickAt` to map it back to the same tick. */
export const priceText = (m: Market, t: number) => (Number.isFinite(t) ? String(Number(m.price(t).toPrecision(6))) : '')

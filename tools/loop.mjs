#!/usr/bin/env node
// Ripcord live demo + latency harness (Node >= 20, no npm dependencies; uses Foundry's `cast` to sign).
//
// Runs one scenario end to end on the public testnets and records every hop of the loop:
//   Base Sepolia  vault.createRule        -> RuleArmed event
//   Reactive Lasna RipcordReactive.react   -> RuleMirrored            (control plane, destination -> Reactive)
//   Unichain Sepolia v4 swap moves price   -> Swap event              (origin event)
//   Reactive Lasna RipcordReactive.react   -> RuleTriggered + callback request
//   Base Sepolia  vault.executeRule        -> RuleExecuted / ExecutionFailed (destination callback)
//
// Usage:  PK=<testnet key> DEPLOYER=<its address> SAFE=<recipient> node tools/loop.mjs <stop-loss|take-profit|limit-guard|spoof-guard>
//         node tools/loop.mjs status | summary
// Output: appends a record per loop to deployments/loops.json and prints explorer links.
import { execFileSync } from 'node:child_process'
import { readFileSync, writeFileSync, existsSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { dirname, join } from 'node:path'

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..')
const D = join(ROOT, 'deployments')
const load = (f) => JSON.parse(readFileSync(join(D, f), 'utf8'))
const origin = load('unichain-sepolia.market.json')
const dest = load('base-sepolia.market.json')
const { reactive } = load('lasna.reactive.json')
const { vault } = load('base-sepolia.vault.json')

const RPC = {
  uni: process.env.UNICHAIN_SEPOLIA_RPC ?? 'https://sepolia.unichain.org',
  base: process.env.BASE_SEPOLIA_RPC ?? 'https://sepolia.base.org',
  lasna: process.env.LASNA_RPC ?? 'https://lasna-rpc.rnk.dev/',
}
const NAME = { uni: 'Unichain Sepolia', base: 'Base Sepolia', lasna: 'Reactive Lasna' }
const EXPLORER = {
  uni: 'https://sepolia.uniscan.xyz/tx/',
  base: 'https://sepolia.basescan.org/tx/',
  lasna: 'https://lasna.reactscan.net/tx/',
}
// Uniswap's PoolSwapTest router on each testnet (used only to move prices for the demo).
const SWAP_ROUTER = {
  uni: '0x9140a78C1A137c7fF1c151EC8231272aF78a99A4',
  base: '0x8B5bcC363ddE2614281aD875bad385E0A785D3B9',
}
const PK = process.env.PK
const SAFE = process.env.SAFE
const ME = process.env.DEPLOYER

const E18 = 10n ** 18n
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
const cast = (args) => execFileSync('cast', args, { encoding: 'utf8' }).trim()
const topic = (sig) => cast(['keccak', sig])
const pad32 = (n) => '0x' + BigInt(n).toString(16).padStart(64, '0')
const hex = (n) => '0x' + BigInt(n).toString(16)
const fmt = (wei, dp = 2) => (Number(BigInt(wei) / 10n ** 14n) / 1e4).toFixed(dp)

const T = {
  ruleArmed: topic('RuleArmed(uint256,address,uint32,uint8,uint128,uint128,uint128,address)'),
  ruleMirrored: topic('RuleMirrored(uint256,uint32,uint8,uint128)'),
  ruleTriggered: topic('RuleTriggered(uint256,uint32,uint8,uint128,uint256,uint256,uint256)'),
  ruleExecuted: topic('RuleExecuted(uint256,uint32,uint256,uint256,uint256,uint256,uint256,uint256)'),
  executionFailed: topic('ExecutionFailed(uint256,uint32,bytes)'),
  callbackIgnored: topic('CallbackIgnored(uint256,uint32,uint8)'),
  priceObserved: topic('PriceObserved(uint256,uint256)'),
}

async function rpc(chain, method, params) {
  for (let attempt = 0; ; attempt++) {
    try {
      const res = await fetch(RPC[chain], {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
      })
      const j = await res.json()
      if (j.error) throw new Error(`${method}: ${JSON.stringify(j.error)}`)
      return j.result
    } catch (e) {
      if (attempt >= 4) throw e
      await sleep(300 * (attempt + 1))
    }
  }
}

const blockNumber = async (chain) => Number(BigInt(await rpc(chain, 'eth_blockNumber', [])))

async function blockTime(chain, blockHex) {
  // Receipts can arrive from a pre-confirmation (flashblock) before the block itself is served: retry.
  for (let i = 0; i < 100; i++) {
    const b = await rpc(chain, 'eth_getBlockByNumber', [blockHex, false])
    if (b) return b.timestampMs ? Number(BigInt(b.timestampMs)) : Number(BigInt(b.timestamp)) * 1000
    await sleep(100)
  }
  throw new Error(`block ${blockHex} not found on ${NAME[chain]}`)
}

async function sendTx(chain, to, sig, args) {
  const sentAt = Date.now()
  const hash = cast(['send', '--async', '--rpc-url', RPC[chain], '--private-key', PK, to, sig, ...args])
  for (;;) {
    const r = await rpc(chain, 'eth_getTransactionReceipt', [hash])
    if (r) {
      if (r.status !== '0x1') throw new Error(`${NAME[chain]} tx reverted: ${hash}`)
      return { chain, hash, sentAt, seenAt: Date.now(), receipt: r, blockTime: await blockTime(chain, r.blockNumber) }
    }
    await sleep(100)
  }
}

/** Polls `eth_getLogs` until a log with topic0 (and optional topic1) appears from `address`. */
async function waitLog(chain, address, topics, fromBlock, timeoutMs = 180_000) {
  const start = Date.now()
  while (Date.now() - start < timeoutMs) {
    const logs = await rpc(chain, 'eth_getLogs', [{ address, topics, fromBlock: hex(fromBlock), toBlock: 'latest' }])
    if (logs.length) {
      const log = logs[0]
      return { chain, log, hash: log.transactionHash, seenAt: Date.now(), blockTime: await blockTime(chain, log.blockNumber) }
    }
    await sleep(150)
  }
  throw new Error(`timeout waiting for ${topics[0]} on ${NAME[chain]}`)
}

async function waitAny(chain, address, variants, fromBlock, timeoutMs = 180_000) {
  const start = Date.now()
  while (Date.now() - start < timeoutMs) {
    for (const [label, topics] of variants) {
      const logs = await rpc(chain, 'eth_getLogs', [{ address, topics, fromBlock: hex(fromBlock), toBlock: 'latest' }])
      if (logs.length) {
        const log = logs[0]
        return { label, chain, log, hash: log.transactionHash, seenAt: Date.now(), blockTime: await blockTime(chain, log.blockNumber) }
      }
    }
    await sleep(150)
  }
  throw new Error(`timeout waiting for callback on ${NAME[chain]}`)
}

// ------------------------------------------------------------------ prices

function isqrt(n) {
  // Integer Newton iteration; returns floor(sqrt(n)).
  if (n < 2n) return n
  let x = 1n << BigInt(Math.ceil(n.toString(2).length / 2))
  for (;;) {
    const y = (x + n / x) >> 1n
    if (y >= x) return x
    x = y
  }
}
const sqrtFromBasePrice = (price, baseIsToken0) =>
  isqrt(((baseIsToken0 ? price : E18 * E18 / price) << 192n) / E18)
const basePriceFromSqrt = (s, baseIsToken0) => {
  const p = (s * s * E18) >> 192n
  return baseIsToken0 ? p : E18 * E18 / p
}

async function readSqrtPrice(chain, market) {
  const slot = cast(['keccak', market.poolId + pad32(6).slice(2)]) // keccak256(poolId . POOLS_SLOT)
  const word = cast(['call', market.poolManager, 'extsload(bytes32)(bytes32)', slot, '--rpc-url', RPC[chain]])
  return BigInt(word) & ((1n << 160n) - 1n)
}
const readPrice = async (chain, market) => basePriceFromSqrt(await readSqrtPrice(chain, market), market.baseIsToken0)

const keyTuple = (m) => `(${m.currency0},${m.currency1},${m.fee},${m.tickSpacing},0x0000000000000000000000000000000000000000)`

/** Moves the pool's base price to `target` (1e18) with an exact-input swap bounded by the target price. */
async function movePrice(chain, market, target) {
  const current = await readSqrtPrice(chain, market)
  const want = sqrtFromBasePrice(target, market.baseIsToken0)
  if (current === want) return null
  const zeroForOne = want < current
  return sendTx(chain, SWAP_ROUTER[chain], 'swap((address,address,uint24,int24,address),(bool,int256,uint160),(bool,bool),bytes)', [
    keyTuple(market),
    `(${zeroForOne},-1000000000000000000000000,${want})`,
    '(false,false)',
    '0x',
  ])
}

// ------------------------------------------------------------------ setup

async function ensureAllowance(chain, token, spender) {
  const a = BigInt(cast(['call', token, 'allowance(address,address)(uint256)', ME, spender, '--rpc-url', RPC[chain]]).split(' ')[0])
  if (a < 10n ** 30n) await sendTx(chain, token, 'approve(address,uint256)', [spender, (2n ** 256n - 1n).toString()])
}

async function setup() {
  await ensureAllowance('uni', origin.base, SWAP_ROUTER.uni)
  await ensureAllowance('uni', origin.quote, SWAP_ROUTER.uni)
  await ensureAllowance('base', dest.base, SWAP_ROUTER.base)
  await ensureAllowance('base', dest.quote, SWAP_ROUTER.base)
  await ensureAllowance('base', dest.base, vault)
}

// ------------------------------------------------------------------ loop pieces

const KIND = { StopLoss: 0, TakeProfit: 1 }

async function createRule(kind, amount, trigger, limit) {
  const lasnaFrom = await blockNumber('lasna')
  const tx = await sendTx('base', vault, 'createRule(uint8,uint128,uint128,uint128,address)', [
    String(KIND[kind]), amount.toString(), trigger.toString(), limit.toString(), SAFE,
  ])
  const armed = tx.receipt.logs.find((l) => l.topics[0] === T.ruleArmed && l.address.toLowerCase() === vault.toLowerCase())
  const ruleId = BigInt(armed.topics[1])
  const mirrored = await waitLog('lasna', reactive, [T.ruleMirrored, pad32(ruleId)], lasnaFrom)
  return { ruleId, tx, mirrored }
}

async function rearm(ruleId, trigger, limit) {
  const lasnaFrom = await blockNumber('lasna')
  const tx = await sendTx('base', vault, 'updateRule(uint256,uint128,uint128)', [ruleId.toString(), trigger.toString(), limit.toString()])
  const mirrored = await waitLog('lasna', reactive, [T.ruleMirrored, pad32(ruleId)], lasnaFrom)
  return { tx, mirrored }
}

/** The measured loop: origin swap -> reactive trigger -> destination callback. */
async function fireLoop(label, ruleId, originTarget) {
  const lasnaFrom = await blockNumber('lasna')
  const baseFrom = await blockNumber('base')
  // Watch Lasna and Base in parallel from before the origin swap, so each hop is timestamped when it first
  // becomes visible rather than after the previous wait returned.
  const triggeredP = waitLog('lasna', reactive, [T.ruleTriggered, pad32(ruleId)], lasnaFrom)
  const callbackP = waitAny('base', vault, [
    ['executed', [T.ruleExecuted, pad32(ruleId)]],
    ['failed', [T.executionFailed, pad32(ruleId)]],
    ['re-armed', [T.callbackIgnored, pad32(ruleId)]],
  ], baseFrom)
  const originTx = await movePrice('uni', origin, originTarget)
  const [triggered, callback] = await Promise.all([triggeredP, callbackP])
  return { label, ruleId, originTx, triggered, callback }
}

function decodeExecuted(log) {
  const w = log.data.slice(2).match(/.{64}/g).map((x) => BigInt('0x' + x))
  return { epoch: w[0], sold: w[1], received: w[2], refunded: w[3], observedPrice: w[4], originBlock: w[5], originTxHash: pad32(w[6]) }
}

function record(loop, extra = {}) {
  const o = loop.originTx
  const out = {
    scenario: loop.label,
    ruleId: loop.ruleId.toString(),
    origin: { chain: NAME.uni, tx: o.hash, block: Number(BigInt(o.receipt.blockNumber)), blockTimeMs: o.blockTime, link: EXPLORER.uni + o.hash },
    reactive: { chain: NAME.lasna, tx: loop.triggered.hash, block: Number(BigInt(loop.triggered.log.blockNumber)), blockTimeMs: loop.triggered.blockTime, link: EXPLORER.lasna + loop.triggered.hash },
    callback: { chain: NAME.base, tx: loop.callback.hash, outcome: loop.callback.label, block: Number(BigInt(loop.callback.log.blockNumber)), blockTimeMs: loop.callback.blockTime, link: EXPLORER.base + loop.callback.hash },
    latencyMs: {
      // block-timestamp based (Unichain and Lasna stamp whole seconds, Base Sepolia stamps milliseconds)
      originToReactive: loop.triggered.blockTime - o.blockTime,
      reactiveToCallback: loop.callback.blockTime - loop.triggered.blockTime,
      originToCallback: loop.callback.blockTime - o.blockTime,
    },
    // One observer clock (this script), polling every chain every ~150 ms plus RPC round trip.
    observedMs: {
      sendToOriginReceipt: o.seenAt - o.sentAt,
      originReceiptToReactiveTx: loop.triggered.seenAt - o.seenAt,
      reactiveTxToCallbackTx: loop.callback.seenAt - loop.triggered.seenAt,
      originReceiptToCallbackTx: loop.callback.seenAt - o.seenAt,
      sendToCallbackTx: loop.callback.seenAt - o.sentAt,
    },
    ...extra,
    recordedAt: new Date().toISOString(),
  }
  if (loop.callback.label === 're-armed') {
    const w = loop.callback.log.data.slice(2).match(/.{64}/g).map((x) => BigInt('0x' + x))
    out.ignored = { epoch: Number(w[0]), reason: ['NotArmedOrStale', 'OriginNotCrossed', 'DestinationNotCrossed'][Number(w[1])] }
  }
  if (loop.callback.label === 'executed') {
    const e = decodeExecuted(loop.callback.log)
    out.execution = { sold: e.sold.toString(), received: e.received.toString(), refunded: e.refunded.toString(), observedPrice: e.observedPrice.toString(), originTxHashInEvent: e.originTxHash, averagePrice: e.sold > 0n ? (e.received * E18 / e.sold).toString() : '0' }
    if (e.originTxHash.toLowerCase() !== o.hash.toLowerCase()) throw new Error('callback does not reference the origin tx')
  }
  const file = join(D, 'loops.json')
  const all = existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : []
  all.push(out)
  writeFileSync(file, JSON.stringify(all, null, 2) + '\n')

  console.log(`\n== ${out.scenario} (rule ${out.ruleId}) -> ${out.callback.outcome}`)
  console.log(`  origin   ${out.origin.link}`)
  console.log(`  reactive ${out.reactive.link}`)
  console.log(`  callback ${out.callback.link}`)
  console.log(`  block timestamps: origin->callback ${out.latencyMs.originToCallback} ms`)
  console.log(`  observed: origin receipt -> reactive tx ${out.observedMs.originReceiptToReactiveTx} ms -> callback tx ${out.observedMs.reactiveTxToCallbackTx} ms (total ${out.observedMs.originReceiptToCallbackTx} ms; from send ${out.observedMs.sendToCallbackTx} ms)`)
  if (out.ignored) console.log(`  vault: ${out.ignored.reason}, nothing sold, rule re-armed`)
  if (out.execution) console.log(`  sold ${fmt(out.execution.sold)} rcETH for ${fmt(out.execution.received)} rcUSD (avg ${fmt(out.execution.averagePrice)}), refunded ${fmt(out.execution.refunded)}`)
  return out
}

async function resetMarkets() {
  await movePrice('uni', origin, 3_000n * E18)
  await movePrice('base', dest, 3_000n * E18)
}

async function status() {
  const p = async (c, m) => fmt(await readPrice(c, m))
  console.log(`origin pool (Unichain Sepolia) rcETH price: ${await p('uni', origin)} rcUSD`)
  console.log(`destination pool (Base Sepolia) rcETH price: ${await p('base', dest)} rcUSD`)
  const r = (sig) => cast(['call', reactive, sig, '--rpc-url', RPC.lasna]).split(' ')[0]
  console.log(`reactive: activeCount ${r('activeCount()(uint256)')}, lastPrice ${fmt(r('lastPrice()(uint256)'))}, highestStop ${fmt(r('highestStop()(uint256)'))}`)
  console.log(`reactive lREACT balance ${cast(['balance', reactive, '--rpc-url', RPC.lasna, '--ether'])}, debt ${cast(['call', '0x8888888888888888888888888888888888888888', 'debt(address)(uint256)', reactive, '--rpc-url', RPC.lasna])}`)
  console.log(`vault ETH balance ${cast(['balance', vault, '--rpc-url', RPC.base, '--ether'])}, armed rules ${cast(['call', vault, 'armedCount()(uint256)', '--rpc-url', RPC.base])}`)
}

// ------------------------------------------------------------------ scenarios

const scenarios = {
  // Stop-loss: the market drops on both chains; the origin pool crossing 2 800 sells 1 rcETH on Base.
  async 'stop-loss'() {
    await resetMarkets()
    const rule = await createRule('StopLoss', E18, 2_800n * E18, 2_650n * E18)
    console.log(`rule ${rule.ruleId} armed on Base (${EXPLORER.base + rule.tx.hash}), mirrored on Lasna (${EXPLORER.lasna + rule.mirrored.hash})`)
    await movePrice('base', dest, 2_770n * E18) // destination market follows the move (no trigger: not watched)
    const loop = await fireLoop('stop-loss', rule.ruleId, 2_750n * E18)
    record(loop, { armTx: EXPLORER.base + rule.tx.hash, mirrorTx: EXPLORER.lasna + rule.mirrored.hash })
    await resetMarkets()
  },
  // Take-profit: the market rallies; crossing 3 200 sells 1 rcETH on Base at >= 3 150.
  async 'take-profit'() {
    await resetMarkets()
    const rule = await createRule('TakeProfit', E18, 3_200n * E18, 3_150n * E18)
    console.log(`rule ${rule.ruleId} armed on Base (${EXPLORER.base + rule.tx.hash}), mirrored on Lasna (${EXPLORER.lasna + rule.mirrored.hash})`)
    await movePrice('base', dest, 3_260n * E18)
    const loop = await fireLoop('take-profit', rule.ruleId, 3_250n * E18)
    record(loop, { armTx: EXPLORER.base + rule.tx.hash, mirrorTx: EXPLORER.lasna + rule.mirrored.hash })
    await resetMarkets()
  },
  // Limit guard: the destination pool already trades below the limit, so the vault refuses to dump.
  // The owner lowers the limit (new epoch), Reactive re-mirrors it, and the next origin tick sells.
  async 'limit-guard'() {
    await resetMarkets()
    const rule = await createRule('StopLoss', E18, 2_800n * E18, 2_700n * E18)
    console.log(`rule ${rule.ruleId} armed on Base (${EXPLORER.base + rule.tx.hash}), mirrored on Lasna (${EXPLORER.lasna + rule.mirrored.hash})`)
    await movePrice('base', dest, 2_600n * E18)
    const refused = await fireLoop('limit-guard: refused below limit', rule.ruleId, 2_750n * E18)
    record(refused, { armTx: EXPLORER.base + rule.tx.hash, mirrorTx: EXPLORER.lasna + rule.mirrored.hash })
    const re = await rearm(rule.ruleId, 2_800n * E18, 2_500n * E18)
    console.log(`rule ${rule.ruleId} re-armed with limit 2 500 (${EXPLORER.base + re.tx.hash}), mirrored (${EXPLORER.lasna + re.mirrored.hash})`)
    const sold = await fireLoop('limit-guard: re-armed and sold', rule.ruleId, 2_740n * E18)
    record(sold, { rearmTx: EXPLORER.base + re.tx.hash, mirrorTx: EXPLORER.lasna + re.mirrored.hash })
    await resetMarkets()
  },
  // Spoof guard: only the origin pool moves (what a swap-and-swap-back manipulation looks like). The vault sees
  // that its own pool never crossed 2 800, sells nothing and re-arms the rule; Reactive re-mirrors it.
  async 'spoof-guard'() {
    await resetMarkets()
    const rule = await createRule('StopLoss', E18, 2_800n * E18, 2_650n * E18)
    console.log(`rule ${rule.ruleId} armed on Base (${EXPLORER.base + rule.tx.hash}), mirrored on Lasna (${EXPLORER.lasna + rule.mirrored.hash})`)
    const loop = await fireLoop('spoof-guard: destination did not move', rule.ruleId, 2_750n * E18)
    // the re-announced epoch is mirrored after the trigger transaction, so search strictly after it
    const after = Number(BigInt(loop.triggered.log.blockNumber)) + 1
    const remirrored = await waitLog('lasna', reactive, [T.ruleMirrored, pad32(rule.ruleId)], after)
    record(loop, { armTx: EXPLORER.base + rule.tx.hash, remirrorTx: EXPLORER.lasna + remirrored.hash })
    console.log(`  re-mirrored on Lasna ${EXPLORER.lasna + remirrored.hash}`)
    await resetMarkets()
    const c = await sendTx('base', vault, 'cancelRule(uint256)', [rule.ruleId.toString()])
    console.log(`  owner withdrew the escrow ${EXPLORER.base + c.hash}`)
  },
  async status() {
    await status()
  },
  // Markdown table of every recorded loop (for the README).
  async summary() {
    const file = join(D, 'loops.json')
    const all = existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : []
    const short = (h) => `${h.slice(0, 10)}…`
    console.log('| # | Scenario | Origin swap (Unichain Sepolia) | Reactive tx (Lasna) | Callback (Base Sepolia) | Outcome | Origin → callback |')
    console.log('|---|---|---|---|---|---|---|')
    all.forEach((r, i) => {
      const o = r.observedMs?.originReceiptToCallbackTx
      console.log(`| ${i + 1} | ${r.scenario} | [${short(r.origin.tx)}](${r.origin.link}) | [${short(r.reactive.tx)}](${r.reactive.link}) | [${short(r.callback.tx)}](${r.callback.link}) | ${r.callback.outcome}${r.execution ? ` (${fmt(r.execution.sold)} rcETH → ${fmt(r.execution.received)} rcUSD)` : ''}${r.ignored ? ` (${r.ignored.reason})` : ''} | ${(r.latencyMs.originToCallback / 1000).toFixed(1)} s by block time${o ? `, ${(o / 1000).toFixed(1)} s observed` : ''} |`)
    })
  },
}

const name = process.argv[2]
if (!scenarios[name]) {
  console.error(`usage: node tools/loop.mjs <${Object.keys(scenarios).join('|')}>`)
  process.exit(2)
}
if (name !== 'status' && name !== 'summary') {
  if (!PK || !SAFE || !ME) {
    console.error('set PK (testnet key), DEPLOYER (its address) and SAFE (recipient address)')
    process.exit(2)
  }
  await setup()
}
await scenarios[name]()

# Ripcord

**Cross-chain stop-loss and take-profit orders for Uniswap v4, executed by Reactive Network Omni.**

You set the rule once on the chain where your tokens live ("if rcETH falls to 2 800, sell my 1 rcETH,
never below 2 700, and send the dollars to my cold wallet"). A reactive contract on Reactive Network watches the
Uniswap v4 pool on another chain, and when a swap pushes the price through your trigger it sends a callback that
sells your escrow on Uniswap v4, bounded by your limit price. No bot, no server, no keys handed to anyone.

Measured on the public testnets: **1.0 to 1.4 seconds** from the origin swap's block (Unichain Sepolia) to the
executed sale's block (Base Sepolia), across six full loops recorded on-chain.

Track: **Every Second Counts** (low-latency DeFi on Unichain Sepolia + Base Sepolia). It is equally a
"Set It and Forget It" tool: the user's only action is one transaction on the chain that holds the funds.

- [The problem](#the-problem)
- [How it works](#how-it-works)
- [Live deployment](#live-deployment)
- [The full loop on-chain](#the-full-loop-on-chain)
- [Latency](#latency)
- [Security model](#security-model)
- [Reproduce it](#reproduce-it)
- [Tests](#tests)
- [Limitations and next steps](#limitations-and-next-steps)
- [What existed before the hackathon](#what-existed-before-the-hackathon)

## The problem

A stop-loss on a DEX does not exist on its own. Today you either run a bot that watches the price 24/7 and holds a
key that can trade your funds, or you hand the position to a keeper network and trust its operators. If the bot is
down when the market drops, the position is not protected; if its key leaks, the funds are gone. And the price you
care about is often on a different chain than the position (the deepest market is on one L2, your tokens on another).

Ripcord is for anyone holding a volatile token on an L2 who wants a hard floor (stop-loss) or a planned exit
(take-profit) without running infrastructure: individual holders, DAO treasuries, LP managers.

## How it works

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant V as RipcordVault<br/>(Base Sepolia)
    participant R as RipcordReactive<br/>(Reactive Lasna)
    participant P as Uniswap v4 pool<br/>(Unichain Sepolia)
    participant D as Uniswap v4 pool<br/>(Base Sepolia)

    U->>V: createRule(StopLoss, 1 rcETH, trigger 2800, limit 2700, safe wallet)
    V-->>R: RuleArmed event (Reactive subscription)
    Note over R: mirrors the rule, updates the<br/>highest-stop cache
    P-->>R: Swap event (sqrtPriceX96 → price 2750)
    Note over R: 2750 ≤ 2800: rule fires,<br/>pending until the vault answers
    R->>V: executeRule(rvm, ruleId, epoch, 2750, originBlock, originTx)<br/>via the Base Sepolia callback proxy
    V->>D: read slot0: destination also ≤ 2800?
    V->>D: unlock → swap(exact input 1 rcETH, limit 2700 after fee) → settle → take
    D-->>U: rcUSD to the safe wallet
    V-->>R: RuleDisarmed(Executed): removed from the mirror
```

Three contracts, two kinds of events:

| Contract | Chain | Role |
|---|---|---|
| [`RipcordVault`](src/RipcordVault.sol) | Base Sepolia (destination) | Holds each rule's escrow and its parameters. Emits `RuleArmed` / `RuleDisarmed`. Receives `executeRule` callbacks and sells on Uniswap v4 with the rule's limit as the v4 `sqrtPriceLimitX96`. |
| [`RipcordReactive`](src/RipcordReactive.sol) | Reactive Lasna | Subscribes to the v4 PoolManager's `Swap` event on Unichain Sepolia, filtered to one pool id (topic 1), and to the vault's two rule events on Base Sepolia. Keeps a mirror of the armed rules and requests the callbacks. |
| Uniswap v4 PoolManager | Unichain Sepolia and Base Sepolia | Uniswap's official deployments. Origin pool = price source; destination pool = where the exit is sold. |

What the reactive contract does on every event (it is the brain, not a relay):

- **Control plane, destination → Reactive.** Users never touch Reactive Network. `RuleArmed(ruleId, epoch, kind,
  trigger, …)` from the vault adds or updates the rule in the mirror; `RuleDisarmed` removes it. Every rule carries an
  **epoch** that the vault increments on every change, so late or duplicate notifications are ignored.
- **Data plane, origin → Reactive.** Each `Swap` carries the pool's new `sqrtPriceX96`; the contract converts it to a
  1e18 price (either pool orientation) and compares it with two cached bounds: the highest stop-loss trigger and the
  lowest take-profit trigger. A swap between them costs the same whatever the number of rules (the **hot path is
  O(1)**, about 47k gas, measured in `RipcordReactiveGasTest`). Only a crossing walks the rule lists.
- **Firing.** A crossed rule requests a callback with the observed price, the origin block and the origin
  transaction hash, so every sale on Base points back to the swap that caused it. The rule then stays in the mirror
  as *pending* until the vault answers (`RuleDisarmed` after a sale, a failure or a cancel; `RuleArmed` with a new
  epoch if the vault could not confirm the trigger). If no answer arrives within 60 seconds of Reactive Network time
  (a lost callback), the next crossing fires it again; the vault ignores duplicates.
- **Gas.** At most 6 callbacks per reactive transaction keep `react()` well inside the 900k gas cap even with a full
  mirror of 64 rules (worst case 493k gas measured locally, plus about 42k of Lasna overhead); crossed rules beyond
  the cap fire on the next swap that still crosses their trigger.

What the vault does with a callback:

1. Accepts it only from the Base Sepolia callback proxy **and** only if the injected sender is the bound
   `RipcordReactive` (`onlyServiceProvider` + `onlyCallbackSender`).
2. Ignores it (event `CallbackIgnored`, no revert) if the rule is no longer armed or the epoch is stale.
3. **Confirms the trigger twice:** the reported origin price must satisfy the stored rule, and so must the price of
   the destination pool itself, read from the PoolManager's `slot0` (`extsload`). A swap-and-swap-back on the origin
   pool, done in one transaction with no capital at risk, can fake the first check but not the second. If either
   check fails, nothing is sold and the rule is re-announced with a new epoch, so Reactive keeps watching it.
4. Sells the escrow as an exact-input Uniswap v4 swap. The v4 price limit is the rule's limit raised by the pool fee
   (`limit / (1 − fee)`), so the price the seller actually receives never falls below the limit. If the pool is
   already below that, v4 refuses and the rule becomes `Failed` with the escrow untouched; if the limit is reached
   during the sale, the unsold part is refunded to the owner. The owner can re-arm (`updateRule`, new epoch) or
   withdraw (`cancelRule`) at any time.

## Live deployment

Third deployment (v3), after an independent review; all contracts below are verified on Sourcify (exact match).
Earlier deployments and their loops are kept in [`deployments/archive/`](deployments/archive).

| Contract | Chain | Address |
|---|---|---|
| `RipcordReactive` | Reactive Lasna (5318007) | [`0xfe274cc5166caDF5A1cef1a6462645dB34290Fc5`](https://lasna.reactscan.net/address/0xfe274cc5166caDF5A1cef1a6462645dB34290Fc5) · [source](https://repo.sourcify.dev/5318007/0xfe274cc5166caDF5A1cef1a6462645dB34290Fc5) |
| `RipcordVault` | Base Sepolia (84532) | [`0x78CD2E747845661881E7396C35dac1753E9C64DE`](https://sepolia.basescan.org/address/0x78CD2E747845661881E7396C35dac1753E9C64DE) · [source](https://repo.sourcify.dev/84532/0x78CD2E747845661881E7396C35dac1753E9C64DE) |
| rcETH (base, `MockToken`) | Unichain Sepolia and Base Sepolia | [`0xF2c95A4FDB426F3451DC23c95647336BBBE141E0`](https://sepolia.uniscan.xyz/address/0xF2c95A4FDB426F3451DC23c95647336BBBE141E0) |
| rcUSD (quote, `MockToken`) | Unichain Sepolia and Base Sepolia | [`0x6F7e7ca0EC07d6660df5eDEa678e456b2d08Ba8F`](https://sepolia.basescan.org/address/0x6F7e7ca0EC07d6660df5eDEa678e456b2d08Ba8F) |
| v4 pool id (rcETH/rcUSD, 0.3 %, tick spacing 60, no hooks) | both | `0xf9cb6bb2945e62dcf075457f71a7d43cf28ee63a0331e8582498bdaadb669282` |
| Uniswap v4 PoolManager (official) | Unichain Sepolia | `0x00B036B58a818B1BC34d502D3fE730Db729e62AC` |
| Uniswap v4 PoolManager (official) | Base Sepolia | `0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408` |
| Reactive callback proxy | Base Sepolia | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` |
| Reactive system contract | Lasna | `0x8888888888888888888888888888888888888888` |

The two tokens have the same address on both chains because they were the first two deployments of the same fresh
testnet deployer (`0x471297eA9aD0c932fdcCbBf372E79b65195cf74B`) on each chain; they are separate contracts. Addresses
in machine-readable form: [`deployments/`](deployments).

## The full loop on-chain

Every row is one full loop: a Uniswap v4 swap on Unichain Sepolia → a reactive transaction on Lasna → a callback
transaction on Base Sepolia. Recorded by `tools/loop.mjs` in [`deployments/loops.json`](deployments/loops.json),
which also holds the arm / mirror / re-arm transactions of each scenario.

| # | Scenario | Origin swap (Unichain Sepolia) | Reactive tx (Lasna) | Callback (Base Sepolia) | Outcome | Origin → callback |
|---|---|---|---|---|---|---|
| 1 | stop-loss | [0xf9872819…](https://sepolia.uniscan.xyz/tx/0xf98728199a370c33c1f0a4c00689bd5d18f6a72bd9aaca2d7e63aa71d89bd19a) | [0x8c37799e…](https://lasna.reactscan.net/tx/0x8c37799e36815f4d36dc4edce6ae9f44399729c863438a44bcf5bb173eecd2c6) | [0x2da574ef…](https://sepolia.basescan.org/tx/0x2da574eff229198843263cce05f261bd6aec7b86b048a279444a94c08c743487) | executed (1.00 rcETH → 2735.48 rcUSD) | 1.0 s by block time, 1.8 s observed |
| 2 | take-profit | [0x7ff04ac7…](https://sepolia.uniscan.xyz/tx/0x7ff04ac79f2208aeea806960a83104133b10dc09096799f1b8e02f76f0d1c813) | [0xd0fe92eb…](https://lasna.reactscan.net/tx/0xd0fe92eb36e4333f25b0da5be5ff49519fa20244bf0ae53aae7903690c49d36d) | [0xa4e7d845…](https://sepolia.basescan.org/tx/0xa4e7d8456d23c7d34b42498edee8aed05369eb52963462447953802e973bd35e) | executed (1.00 rcETH → 3216.79 rcUSD) | 1.2 s by block time, 1.4 s observed |
| 3 | limit-guard: refused below limit | [0x6b3d3acb…](https://sepolia.uniscan.xyz/tx/0x6b3d3acbd57626d455b6ce436082b50ac77af9cb1e06813077eee7f8cb777918) | [0xf8126c80…](https://lasna.reactscan.net/tx/0xf8126c80b555c9a398d4bde4d35029ee07358e0e68e8c4458f6fdd11cf732f8a) | [0xd6e710d6…](https://sepolia.basescan.org/tx/0xd6e710d62df49f373568f916907c5a25afd8aa9dc468e075e39859a3119bcc5d) | failed | 1.4 s by block time, 1.9 s observed |
| 4 | limit-guard: re-armed and sold | [0x7d0ff1f5…](https://sepolia.uniscan.xyz/tx/0x7d0ff1f53eb29cadba3918b58b50b084445f3fa0d5a370b71615539d82c081c4) | [0xa5ecf44d…](https://lasna.reactscan.net/tx/0xa5ecf44d68f6d887e7b1136013251a9f5a9afd8e2d5f08cc4ec48700f97f1e8f) | [0xa7580ba3…](https://sepolia.basescan.org/tx/0xa7580ba33f266589b590c93a65ee81f41b4a1fbf61dda4e7d9cefeb92f76ed22) | executed (1.00 rcETH → 2568.36 rcUSD) | 1.2 s by block time, 1.8 s observed |
| 5 | spoof-guard: destination did not move | [0x49e70c0a…](https://sepolia.uniscan.xyz/tx/0x49e70c0a2313ad8ae974a140b7d63fe3e33baed6a6f5ea47f5d611ba7f260088) | [0xdc2cec2d…](https://lasna.reactscan.net/tx/0xdc2cec2dcbeaa6f1d98f4ae375438f01a3ef49e61cccf3f8bf544733289209eb) | [0xa4a274c8…](https://sepolia.basescan.org/tx/0xa4a274c861b37e8fb91986e51f9aba7dfb914e8e689d33c96d46f6e489847643) | re-armed (DestinationNotCrossed) | 1.2 s by block time, 1.6 s observed |
| 6 | stop-loss | [0x88abb892…](https://sepolia.uniscan.xyz/tx/0x88abb89292401763fb6101e3b10deb1347670288bb7511cecf1190be8a920785) | [0xd94a30fe…](https://lasna.reactscan.net/tx/0xd94a30fe3433b310832f4c74b2ce3f8b14fba5908d4ae5f5acc78d254963b2c0) | [0xe65a1e35…](https://sepolia.basescan.org/tx/0xe65a1e3528eb7c13f766313d37a324bc958b06580802609b9c62fd308a08398e) | executed (1.00 rcETH → 2735.48 rcUSD) | 1.2 s by block time, 1.8 s observed |

What each scenario shows:

- **stop-loss** (rows 1 and 6): both markets fall; the origin pool crossing 2 800 sells 1 rcETH on Base at 2 735.
  The `RuleExecuted` event on Base carries the origin transaction hash, so the sale points back to the swap that
  caused it.
- **take-profit** (row 2): both markets rally; crossing 3 200 sells 1 rcETH at 3 217.
- **limit guard** (rows 3 and 4): the Base pool already trades at 2 600, below the 2 700 limit, so Uniswap v4 refuses
  the sale and the rule becomes `Failed` with the escrow untouched. The owner lowers the limit to 2 500
  (`updateRule`, new epoch), Reactive mirrors it, and the next crossing sells at 2 568.
- **spoof guard** (row 5): only the origin pool moves, which is what a swap-and-swap-back manipulation looks like. The
  vault sees that its own pool never crossed the trigger, sells nothing, and re-announces the rule
  ([re-mirror on Lasna](https://lasna.reactscan.net/tx/0x82fc3102333ce9d865c172987629af783938be3fe6d5a854ce0ad349a95da4c8)). The owner then
  withdrew the escrow.

## Latency

| Measure | Result over the 6 loops |
|---|---|
| Origin swap block → callback block (block timestamps) | **1.0 – 1.4 s** |
| Origin receipt visible → executed callback visible (one observer clock) | **1.4 – 1.9 s** |
| Sending the origin transaction → executed callback visible | 3.3 – 3.6 s (includes ~1.7 s to get the origin swap included) |

How it is measured: `tools/loop.mjs` watches Lasna and Base Sepolia in parallel from before the origin swap is sent,
polling every chain about every 150 ms, and records both the chains' block timestamps and the time it first saw each
transaction. Base Sepolia stamps blocks in milliseconds, Unichain Sepolia and Lasna in whole seconds (Lasna's stamps
run about one second behind Unichain's for the same moment), so the block-timestamp figure is exact only to about
one second; the observer figure includes the polling and RPC delays.

Why it needs Reactive Omni: the loop crosses three chains and still finishes inside two seconds, because Lasna
produces ~1 s blocks with instant finality and Base Sepolia includes the callback within a 200 ms block. On the
previous Reactive version (~7 s blocks) the same stop-loss would have reacted several seconds later, which on a
falling market is the difference between the trigger price and a much worse one.

## Security model

- **Who can move an escrow.** Only two paths move tokens out of the vault: `cancelRule` (the rule's owner, back to
  the owner) and `executeRule` (the callback proxy with the bound reactive contract as injected sender). The callback
  cannot choose the amount, the pool, the price limit or the recipient: all of them come from the rule the owner
  stored. The worst a misbehaving reactive side could do is trigger an owner's own rule early, and even then the sale
  never executes below the owner's limit and the proceeds go to the owner's chosen recipient.
- **Stale triggers.** Every rule change bumps the epoch; a callback computed for an older epoch is ignored.
- **Price manipulation.** The trigger reads the spot price from `Swap` events. A swap-and-swap-back on the origin
  pool can show any price for one event at the cost of two pool fees. The vault therefore also requires its own pool
  to be past the trigger when the callback lands (about one second later, in another transaction on another chain),
  and it never sells below the limit after fees. To force a sale an attacker has to hold the destination pool's price
  past the trigger against arbitrage, and even then the owner gets at least the limit price.
- **Lost callbacks.** A fired rule stays pending in the mirror until the vault answers; without an answer within
  60 seconds, the next crossing swap fires it again, so a dropped callback cannot leave a rule armed in the vault but
  unwatched.
- **Shared capacity.** At most 64 rules are armed at once (the reactive mirror has the same bound), at most 8 per
  owner, and every rule needs a minimum escrow (`minAmount`, 0.01 rcETH in the demo), so filling the slots is not
  free. With open-mint test tokens it is still cheap; a mainnet deployment would add a small creation fee.
- **Running costs.** Every watched event is one reactive transaction paid in lREACT (0.015 lREACT on average over
  the v3 demo: 0.38 lREACT for about 26 events). Anyone can spend that budget by spamming tiny swaps, as with
  any event-driven contract; the contract exposes `coverDebt()` and accepts top-ups from anyone, and a production
  deployment would watch its balance.
- **Funding.** `RipcordReactive` pays for reactive transactions in lREACT; `RipcordVault` pays for callbacks in Base
  Sepolia ETH. Both expose a public `coverDebt()`, so anyone can top them up and restart them.
- **Mock tokens.** `rcETH` / `rcUSD` have an open `mint` so anyone can reproduce the demo. They are testnet-only.

## Reproduce it

Requirements: [Foundry](https://getfoundry.sh) (forge, cast), Node.js 20+, a fresh testnet key.

```bash
git clone --recurse-submodules <this repo> && cd ripcord
forge test                                  # 85 offline tests (unit, fuzz, invariant, gas, full loop)
BASE_SEPOLIA_RPC_URL=https://sepolia.base.org forge test   # + 12 fork tests on the real Uniswap v4
```

Funding the key (all free):

1. Sepolia ETH from a faucet (the demo used the Google Cloud Web3 faucet, 0.05 ETH).
2. lREACT: send Sepolia ETH to the Reactive faucet contract, 1 ETH = 100 lREACT:
   `cast send 0x9b9BB25f1A81078C544C829c5EB7822d747Cf434 "request(address)" $ADDR --value 0.025ether`.
3. Base Sepolia and Unichain Sepolia ETH through the official bridges (about 2 minutes):
   `cast send 0xfd0Bf71F60660E2f608ed56e1659C450eB113120 "bridgeETH(uint32,bytes)" 200000 0x --value 0.01ether` (Base),
   `cast send 0xea58fcA6849d79EAd1f26608855c2D6407d54Ce2 "bridgeETH(uint32,bytes)" 200000 0x --value 0.008ether` (Unichain).

Deploy and run the loops:

```bash
export PK=<testnet key> DEPLOYER=<its address> SAFE=<any recipient address>
./script/deploy-testnet.sh          # markets on both chains, reactive on Lasna, bindVault, vault on Base
node tools/loop.mjs stop-loss       # arm → mirror → origin crash → trigger → sale on Base
node tools/loop.mjs take-profit
node tools/loop.mjs limit-guard     # refused below the limit → owner lowers the limit → sold
node tools/loop.mjs spoof-guard     # only the origin pool moves → vault sells nothing, re-arms
node tools/loop.mjs status          # pool prices, mirror state, balances
node tools/loop.mjs summary         # markdown table of deployments/loops.json
```

The demo moves prices with Uniswap's own `PoolSwapTest` router; it first moves the destination pool (the way
arbitrage keeps venues aligned; the reactive contract does not watch it), then the origin pool, which is the one that
fires the rule.

## Tests

`forge test` runs 85 tests offline in about 10 seconds; with `BASE_SEPOLIA_RPC_URL` set (CI sets it) another 12
fork tests run against the real Uniswap v4 deployment. Vault suites run twice, once with the base token as
`currency0` of the pool and once as `currency1`, because the price math differs.

| Suite | Kind | What it proves |
|---|---|---|
| [`RipcordReactive.t.sol`](test/RipcordReactive.t.sol) | 26 unit | Subscriptions (pool id filter, vault events), only the system contract may call `react()`, mirroring with epochs (stale and duplicate events ignored), stop-loss and take-profit fire once and stay pending until the vault answers, a lost callback is retried after 60 s, a vault re-arm fires again at once, foreign pools / chains / contracts ignored, inverted pool orientation, per-event trigger cap (leftovers fire on the next crossing), mirror bound, funding and withdrawal. |
| `RipcordReactiveGasTest` (same file) | 2 gas | Worst case (64 rules, full walk, 6 callbacks) stays far under 900k gas; the hot path costs the same with 1 or 64 rules (47.4k vs 47.6k). |
| [`RipcordReactive.invariant.t.sol`](test/RipcordReactive.invariant.t.sol) | 4 invariants | Random streams of arm / stale arm / disarm / vault re-arm / time / price events against a plain model: every callback was deserved (listed, right epoch, condition true, not pending), no eligible crossed rule is left behind, the caches and list slots always match the model. |
| [`RipcordVault.t.sol`](test/RipcordVault.t.sol) | 2 × 21 unit | Escrow and validation, minimum escrow, per-owner and global caps, owner-only management, proxy + reactive authorization, stale callbacks ignored, origin-not-crossed and destination-not-crossed re-arm without selling, fee-adjusted price limit, full and partial fills, refusal below the limit then re-arm, cancel after failure, debt settlement. |
| [`RipcordVault.invariant.t.sol`](test/RipcordVault.invariant.t.sol) | 2 invariants | With random owners, prices, fill ratios and failing swaps: the vault's balance always equals the open escrow, the armed counters add up, and deposits = still escrowed + paid out. |
| [`PriceMath.t.sol`](test/PriceMath.t.sol) | 4 unit + 3 fuzz | `sqrtPriceX96` ↔ price round trip, monotonicity, inversion, clamping to the v4 range. |
| [`FullLoop.t.sol`](test/FullLoop.t.sol) | 2 integration | Real vault events are relayed into the reactive contract, its callback is delivered the way the proxy does it (sender address injected into the first argument), and the vault sells; a trigger that arrives after the owner changed the rule cannot sell. |
| [`fork/RipcordVault.fork.t.sol`](test/fork/RipcordVault.fork.t.sol) | 2 × 6 fork | On a Base Sepolia fork with the real PoolManager: `slot0` is read correctly, full fill, destination not crossed → re-armed, partial fill with an average price at or above the limit, a pool just above the limit (where the fee would push the sale below it) sells nothing, a pool below the limit fails and keeps the escrow. |

## Limitations and next steps

- One deployment guards one market (one origin pool, one destination pool). A factory that deploys a pair per
  market, or a reactive contract that subscribes to several pools, is the natural next step.
- The trigger is the spot price of each swap, confirmed by the destination pool's spot price. A time-based filter
  (price past the trigger for N seconds, or a CRON-based TWAP check) would make stop hunting harder still, at the
  cost of latency.
- If the two pools disagree for a while (origin crossed, destination not yet), every origin swap fires the rule
  and the vault re-arms it; that is correct but costs one reactive transaction and one callback per swap.
- Prices are 1e18 fixed point in raw token units, which is coarse for pairs whose decimals differ a lot (the demo
  tokens both have 18 decimals).
- Callbacks sell at the destination pool's price with the limit as the floor; routing the exit through an
  aggregator or splitting large escrows over several swaps would improve execution for big positions.
- Uniswap's `PoolSwapTest` / `PoolModifyLiquidityTest` routers are only used by the demo scripts to seed liquidity and
  move prices. The vault talks to the PoolManager directly (`unlock` / `swap` / `settle` / `take`).

## What existed before the hackathon

Nothing. Every line in `src/`, `test/`, `script/` and `tools/` was written during the buildathon (first commit on
29 November 2026). Dependencies, used unmodified as git submodules: Reactive Network's
[`reactive-lib-omni`](https://github.com/Reactive-Network/reactive-lib-omni) (base contracts), OpenZeppelin Contracts
v5.6.1 (ERC-20, SafeERC20, Math) and forge-std. Uniswap v4 is used through its official testnet deployments.
Built with Claude Code as the coding assistant.

## License

[MIT](LICENSE) © 2026 Vladimir Radev

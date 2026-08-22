# DividendAllTokenV4 — design notes

## Your question #7, answered directly

> does this recursive swap again? does the 2-min timer prevent it?

**No timer alone can prevent it, because the naive version doesn't recurse — it reverts.**

Your hook and your reward-conversion swap trade against the *same* pool
(token/USDG), so the hook fires on *every* swap against that pool, including
one your own contract might initiate. If you tried to call
`poolManager.unlock()` again **synchronously inside** `beforeSwap`/`afterSwap`
(i.e., while still inside the call stack of the user's original swap),
PoolManager's lock is a single transient-storage slot that doesn't support
being unlocked twice in the same call stack — the nested call reverts, and
that revert bubbles up and kills the user's original trade.

So the fix isn't "add a longer timer," it's architectural: **the
reward-conversion swap must be its own separate top-level transaction**, not
something called from inside the hook's callback. That's what
`processRewardSwap()` is — a standalone function, meant to be triggered by a
keeper (your existing viem bot is the natural fit, same pattern as your
buyback-and-burn timer). Your 2-minute cooldown and 0.25% threshold/cap are
enforced *there*, at the top level, which is exactly where they're able to
matter.

The one thing that *is* still true: when `processRewardSwap()` does run, it's
a real swap against the same taxed pool, so without a bypass the hook would
tax its own conversion swap. That's what the `swapping` flag +
`inSwap()` view function solve — the hook checks it and skips taxation for
that one swap.

**Simpler alternative worth considering later:** since rewards are paid in
USDG anyway, you could have the hook skim tax directly from the USDG leg of
every swap (USDG-in on a buy, USDG-out on a sell) instead of the project-token
leg. That would eliminate the conversion step — and this whole swap
machinery — entirely, at the cost of the hook needing to reason about both
legs instead of just the token leg. I kept the token-denominated version
because it matches what you described in #4/#5, but it's worth a look if you
want to simplify further.

## Item #2 — blacklisting from rewards

Two separate concepts, both handled:
- `blacklist[account]` on the token — blocks an address from **transferring**
  at all (existing logic, untouched).
- `dividendTracker.excludeFromDividends(account)` — blocks an address from
  **accruing rewards** without blocking transfers. Use this for the pool,
  the hook, routers, etc.

By default the constructor excludes: the token contract itself, the tracker
itself, `address(0)`, the dead address, and `poolManager` (V4 pools have no
per-pair contract like V2 — all pooled liquidity lives inside the singleton
PoolManager, so excluding `poolManager` covers "the pool" entirely). After
`setHook()`, call `excludeFromDividends(hookAddress)` too — the constructor
can't do this since the hook doesn't exist yet at token-deploy time (hook
addresses are CREATE2-mined against the token address). Use
`batchExcludeFromDividends()` to do this plus any router/position-manager
addresses in one call.

## Item #4 — swap thresholds

Implemented exactly as specified, all editable via `setSwapParams()`:
- `swapThresholdBps` (default 25 = 0.25%): combined pending marketing+reward
  tokens must reach this share of total supply before a swap will fire.
- `minSwapInterval` (default 2 minutes): minimum time between swaps.
- `maxSwapBps` (default 25 = 0.25%): max swapped per call; remainder stays
  pending for the next call.

`processRewardSwap()` reverts (rather than silently no-op'ing) if conditions
aren't met, so a keeper gets a clean signal to back off and retry later —
call `canSwap()` first to avoid wasting gas on a call that will revert.

## Payout gas: keeper vs. organic traffic

Two different things need gas, and they don't need to come from the same
place:

- **Converting fees to USDG** (`processRewardSwap()`) — must stay
  keeper-triggered. It calls `poolManager.unlock()`, so it can only run as
  its own top-level transaction (see the earlier notes on nested unlocks).
- **Paying out already-credited USDG to holders** (`dividendTracker.process()`)
  — does NOT touch PoolManager, only plain `transfer()` calls. This now runs
  automatically inside `onSwapFeeCollected()`, i.e. on every taxed buy/sell,
  using `swapProcessGasLimit` as a fixed, bounded gas budget. This spreads
  payout cost across organic trading volume instead of the keeper (or you)
  paying for it directly every cycle — the standard pattern used by
  auto-reflection tokens.

Tune `swapProcessGasLimit` (via `setSwapProcessGasLimit`) conservatively —
it's added to every trader's transaction cost. `autoProcessGasLimit` is a
separate, typically larger budget used only inside `processRewardSwap()`
itself, so there's still a payout pass even during quiet trading periods.

## Deployment order

1. Deploy `DividendAllTokenV4` with `poolManager` = Robinhood Chain's V4
   PoolManager address and `dividendToken` = USDG address.
2. Mine a hook address via `HookMiner` (forge script) that encodes the
   permission flags from `getHookPermissions()`, then deploy
   `DividendAllHook` via CREATE2 at that address, passing the token address
   and your buy/sell bps.
3. `token.setHook(hookAddress)`.
4. `token.excludeFromDividends(hookAddress)` (or via `batchExcludeFromDividends`).
5. Create/initialize the V4 pool for token/USDG with the hook attached.
6. `token.setMainPoolKey(currency0, currency1, fee, tickSpacing, hookAddress)`
   — `currency0`/`currency1` must be in the exact order the pool was
   initialized with (lower address = currency0).
7. Approve/seed liquidity, then `token.enableTrading()`.
8. Point your keeper bot at `token.canSwap()` / `token.processRewardSwap()`
   on whatever polling interval you like — the contract's own cooldown is
   the real enforcement, the bot just needs to try periodically.

## What's still not done

- Not compiled or tested. Pin exact `v4-core` / `v4-periphery` versions
  matching what's deployed on Robinhood Chain, `forge install`, and run this
  through Foundry tests (and a testnet pool) before touching mainnet
  liquidity.
- Exact-output swaps are still rejected on the sell side (`ExactOutputNotAllowed`),
  same as the original draft — fine if all your flows are exact-input, which
  is the common case for regular swap UIs.
- Get this audited. It moves pooled dividend funds and gives the hook
  contract elevated rights (it can pull tokens via `onSwapFeeCollected`) —
  don't put real liquidity behind it without a third-party review.

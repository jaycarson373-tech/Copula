# Copula

**Copy-trade the top Hyperliquid traders — and the protocol's fees do it for you.**

Copula is a copy-trading protocol for Elysium / Hyperliquid built around one loop: fees fund a
treasury, the treasury copies a **ranked, transparent set** of the best Hyperliquid traders and
vaults, and the **realized profit buys back and burns `$COPULA`.** Anyone can deposit to ride the
same strategy; the protocol's own fee wallet rides it too, and every gain shrinks the token supply.

(The name nods to *copula* — the math for how things move *together* — which is exactly what
copy-trading is.)

## The loop

```
  protocol fees ─┐                         ┌── profit ──▶ perf fee ─┐
                 ▼                         │                        ▼
 user deposits ─▶ CopyVault ──deploy──▶ Hyperliquid       buyback pot ──swap──▶ $COPULA ──burn──▶ 🔥
                   (NAV shares)   mirror the      ▲             ▲
                        ▲         committed       │             └── fundBuyback() (the "fee wallet")
                        │         allocation      │
                 TraderRegistry ────────────────┘
                 (ranked traders/vaults, on-chain weights)
```

## Contracts

| Path | Role |
| --- | --- |
| `src/CopulaToken.sol` | `$COPULA` — burnable ERC-20; the buyback destroys it |
| `src/TraderRegistry.sol` | The ranked set of Hyperliquid traders/vaults to copy, with on-chain scores and a committed, auditable **allocation** (which ids, what weight) |
| `src/CopyVault.sol` | The fee-funded copy-trading treasury: deposit/redeem at NAV, keeper mirrors + settles realized PnL, performance fee + protocol fees → **buy-back-and-burn** |
| `src/interfaces/IDEXRouter.sol` | Swap interface used to turn profit into `$COPULA` before burning |

## How it works

1. **Rank.** The scorer (a keeper) scores candidate Hyperliquid wallets/vaults on-chain
   (`TraderRegistry.setScores`) from off-chain performance, then commits an **allocation** —
   the exact ids and weights (summing to 100%) the treasury will copy. It's public, so anyone can
   see what's being copied and why.
2. **Fund.** Users `deposit` collateral for NAV shares; protocol fees are routed in via
   `fundBuyback` (the fee wallet).
3. **Copy.** The keeper `deployCapital` to the Hyperliquid bridge and mirrors the committed
   allocation off-chain.
4. **Settle.** Returned batches are booked with `settle(principal, pnl)` — realized-only accounting,
   no mark-to-market to game. Profit raises NAV for depositors; a **performance fee** on profit is
   earmarked for buyback.
5. **Burn.** `buybackAndBurn` swaps the buyback pot (perf fees + routed protocol fees) into `$COPULA`
   and burns it. Supply falls as the strategy and the protocol earn.

## Trust boundary (stated plainly)

The keeper mirrors books on Hyperliquid and moves capital to/from the bridge; the scorer sets scores
and the copied allocation. Those roles are access-controlled and every capital flow, settlement and
burn is an on-chain event, with the copied allocation committed publicly. A production deployment
hardens the keeper with NAV/loss bounds, a timelock, and (ideally) proofs of the mirrored positions.

## Build & test

```bash
forge install foundry-rs/forge-std
forge build --sizes
forge test -vvv
```

CI runs the full build + test suite on every push.

## Deploy to Elysium (chainId 99901)

```bash
export PRIVATE_KEY=0x... COLLATERAL=0x... ROUTER=0x...
forge script script/Deploy.s.sol --rpc-url elysium --broadcast --private-key $PRIVATE_KEY
```

## Off-chain companion

A keeper service reads the Hyperliquid leaderboard + vault stats, scores candidates, commits the
allocation, mirrors it on Hyperliquid, settles realized PnL, and triggers buybacks. The frontend
shows the leaderboard, the live allocation ("what we copy"), vault NAV/APY, and the cumulative
`$COPULA` burned. This repo is the on-chain spec that service writes against.

## License

MIT

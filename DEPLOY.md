# Live deploy plan — PharosQuotaGuard on Atlantic (chain 688689)

Status 2026-12-10 ~04:58 WIB: **DEPLOYED LIVE.** Contract
[`0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2`](https://atlantic.pharosscan.xyz/address/0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2),
tx [`0x38d98adb6276b44fe066bb5af89365e8d95c17504a076797372f157801adad48`](https://atlantic.pharosscan.xyz/tx/0x38d98adb6276b44fe066bb5af89365e8d95c17504a076797372f157801adad48),
block 34278137, gas 3,236,906 @ ~1 gwei (~0.00324 PHRS). Owner = voucher signer =
warmup wallet `0xC925554d4f63495aBc6C9F09d61A64549aC2735E`; period 86400s,
cooldown 60s, maxReservePerTx 0.01 PHRS, maxValuePerTx 0. Verified live:
`supportsInterface(0x1e0cf379)` = true, `0xffffffff` = false. Warmup balance after
deploy: 0.006728151996763094 PHRS. Vault funding NOT done — needs ~400 PROS
(Track 1 funding request to Pharos, deadline 16 Dec 2026).

## The blocker (known, bypassed)

`forge script --rpc-url https://atlantic.dplabs-internal.com --broadcast`
fails in the dry-run/simulation phase:

> `PARAM_VERIFY_ERROR: failed to parse block hash or number`

The failure is in forge's simulation (it queries a pending block / block tag
the public RPC rejects), not in the script. The deploy script itself ran
clean on local anvil.

## Bypass to try first (main chat, where RPC works)

Skip forge's simulation entirely — send the creation tx directly with cast:

```bash
export PATH="$HOME/.foundry/bin:$PATH"
cd ~/workspace/pharos-gasless
BYTECODE=$(python3 -c "import json;print(json.load(open('out/PharosQuotaGuard.sol/PharosQuotaGuard.json'))['bytecode']['object'])")
cast send --rpc-url https://atlantic.dplabs-internal.com \
  --private-key "$DEPLOYER_PK" --create "$BYTECODE" \
  $(cast abi-encode "constructor(address,address,uint256,uint256,uint256,uint256)" \
    "$GUARD_OWNER" "$VOUCHER_SIGNER" 86400 60 10000000000000000 0)
```

Notes:
- `cast send --create` still calls `eth_estimateGas` first unless
  `--gas-limit` is given. If estimation also hits PARAM_VERIFY_ERROR,
  pass `--gas-limit 3500000` explicitly (see cost math below) and retry.
- Constructor args: owner, voucher signer, period 86400s, cooldown 60s,
  maxReservePerTx 0.01 PHRS, maxValuePerTx 0. Defaults in
  `script/Deploy.s.sol` match these; set `GUARD_OWNER` / `VOUCHER_SIGNER`
  to the user's addresses before sending.
- If the public RPC still refuses, the documented fallback is a free
  ZAN or Alchemy Atlantic RPC URL (starter-kit README recommends this
  for heavy use; public RPC is capped 500 req / 5 min, 64 pending txs /
  address). That needs a free API key from the user — no key exists yet.

## Cost math (estimate, not a quote)

- Creation bytecode 15,571 bytes; deployed code 14,023 bytes.
- Warmup txs paid ~1 gwei effective gas price on Atlantic.
- Deploy ≈ 21,000 + 32,000 + 14,023×200 + init execution ≈ ~3.0M gas
  → ≈ **0.003 PHRS** at 1 gwei.
- Warmup wallet `0xC925…735E` holds **0.009965058 PHRS** (after warmup):
  enough for the deploy, with ~0.007 left. Vault funding (`lock()`) needs
  PHRS on top of that — decide the vault amount before deploying.
- A/B/C wallets hold ~0.02 PHRS each but are **reserved for Step 2**
  (sponsorship-ready email not yet arrived). Do not spend them on the
  deploy without the user saying so.
- Faucet allowance left on the warmup wallet: 0.00840668 PHRS/day
  (resets daily) — a top-up is possible tomorrow if the vault needs more.

## After deploy (owner = GUARD_OWNER)

1. `cast send <guard> "setAllowed(address,bytes4,bool,uint256)" <target> <selector> true <gasCap>`
   for each permitted (target, selector) — e.g. the reference app
   `ReferenceCounter.execute(uint)` once its address arrives with the
   sponsorship email. **DONE 2026-12-10 ~05:08 WIB:** ReferenceApp
   `0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983`, `run(uint256)` selector
   `0xa444f5e9`, gas cap 200,000 — tx
   `0x4124849105b03b32fe017fc14475a36fe766a8206af64f1af2f3ea0b90b25ca0`,
   verified `allowed` = true.
2. `setSenderQuota(sender, quotaWei)` per funded sender.
3. Fund the SponsorRegistry vault via `lock()` / `lockFor()` — the
   Registry probes `supportsInterface(0x1e0cf379)` on deposit.
4. Verify on explorer + record the address and tx hash in README.md.

## Still open (not deploy blockers)

- Sponsorship-ready email + reference app address (Step 2).
- Submission video (< 5 min, narrated) + boundary table with tx hashes
  (README.md line 234). Warmup boundary txs already on-chain:
  valid `0x9df1a476…f2cc8b`, rejected `0x65678f98…638afb`.
- Deadline: 17 Dec 2026.

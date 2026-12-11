# Live deploy plan — PharosQuotaGuard on Atlantic (chain 688689)

Status 2026-12-11 ~14:34 WIB: **v2 DEPLOYED LIVE.** Contract
[`0xa438cebe0dE7ECF6b35766CeddB6235d28578e37`](https://atlantic.pharosscan.xyz/address/0xa438cebe0dE7ECF6b35766CeddB6235d28578e37),
tx [`0x22825363c4d8cfa2a40e475bb2ee29e1df63f4508fa4f37cc9ce887af28e9155`](https://atlantic.pharosscan.xyz/tx/0x22825363c4d8cfa2a40e475bb2ee29e1df63f4508fa4f37cc9ce887af28e9155),
block 34392484, gas 3,911,929 @ ~1 gwei (~0.00391 PROS). Owner = voucher signer =
warmup wallet; registry `0x6971878d08a820dcd2ac83a879752788ade4f6c5`;
maxCallsPerEpoch 100, maxReservePerTx 0.01 PROS, maxValuePerTx 0.
Configured 2026-12-11 ~14:35 WIB: `setVaultMaxGasPrice(10 gwei)` (tx
`0xd2d59eb5…75643`, verified `maxGasPriceOf` = 10 gwei, water level ~205 PROS);
ReferenceApp `run(uint256)` allowlisted, gas cap 200,000 (tx `0x65013972…7e484`,
verified `allowed` = true). Warmup balance after: 0.00261 PROS.
Note: the first deploy attempts failed — default maxFeePerGas made the upfront
`gasLimit × maxFeePerGas` reservation exceed the warmup balance
(INSUFFICIENT_BALANCE); pinning `--gas-price 1100000000` fixed it.

The v1 deployment
[`0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2`](https://atlantic.pharosscan.xyz/address/0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2)
(tx `0x38d98adb…adad48`, block 34278137, 2026-12-10) is **superseded and was never
funded**: the Pharos team's funding review (2026-12-11) required three fixes —
(1) SponsorRegistry wiring, (2) remove `nonReentrant` from `willPay`,
(3) remove block-time reads from `willPay` (epoch model). All three are in the
current source; `forge test` is 47/47 green.

Reply to the Pharos team with the v2 address **before Wed 16 Dec 2026 23:59 UTC+8**.
Registry cap decision: **10 gwei → ~205 PROS** water level (alternative was
2 gwei → ~45 PROS).

## The blocker (known, bypassed)

`forge script --rpc-url https://atlantic.dplabs-internal.com --broadcast`
fails in the dry-run/simulation phase:

> `PARAM_VERIFY_ERROR: failed to parse block hash or number`

The failure is in forge's simulation (it queries a pending block / block tag
the public RPC rejects), not in the script. The deploy script itself is
env-configured and keyless; only its simulation phase is unusable on the
public RPC.

## Bypass (proven on the v1 deploy)

Skip forge's simulation entirely — send the creation tx directly with cast:

```bash
export PATH="$HOME/.foundry/bin:$PATH"
cd ~/workspace/pharos-gasless
forge build
BYTECODE=$(python3 -c "import json;print(json.load(open('out/PharosQuotaGuard.sol/PharosQuotaGuard.json'))['bytecode']['object'])")
REGISTRY=0x6971878d08a820dcd2ac83a879752788ade4f6c5
cast send --rpc-url https://atlantic.dplabs-internal.com \
  --private-key "$DEPLOYER_PK" --create "$BYTECODE" \
  $(cast abi-encode "constructor(address,address,address,uint256,uint256,uint256)" \
    "$GUARD_OWNER" "$VOUCHER_SIGNER" "$REGISTRY" 100 10000000000000000 0)
```

Constructor: `(address owner, address voucherSigner, address registry,
uint256 maxCallsPerEpoch, uint256 maxReservePerTxWei, uint256 maxValuePerTxWei)`.
Defaults above: maxCallsPerEpoch 100, maxReservePerTx 0.01 PROS, maxValuePerTx 0.
`script/Deploy.s.sol` takes the same values from env (`GUARD_OWNER`,
`VOUCHER_SIGNER`, `REGISTRY`, `MAX_CALLS_PER_EPOCH`, `MAX_RESERVE_PER_TX_WEI`,
`MAX_VALUE_PER_TX_WEI`).

Notes:
- `cast send --create` still calls `eth_estimateGas` first unless
  `--gas-limit` is given. If estimation also hits PARAM_VERIFY_ERROR,
  pass `--gas-limit 4000000` explicitly (see cost math below) and retry.
- The public RPC is capped at 500 req / 5 min, 64 pending txs / address.
  The documented fallback is a free ZAN or Alchemy Atlantic RPC URL
  (starter-kit README) — that needs a free API key; none exists yet.
- No private keys in this repo: `$DEPLOYER_PK` comes from the shell only.

## Cost math (estimate, not a quote)

- Creation bytecode 19,110 bytes; deployed code 17,364 bytes (v2, `forge build`
  2026-12-11).
- Warmup txs paid ~1 gwei effective gas price on Atlantic.
- Deploy ≈ 21,000 + 32,000 + 17,364×200 + init execution ≈ ~3.53M gas
  → ≈ **0.0035 PROS** at 1 gwei. The v1 deploy (14,023 deployed bytes) cost
  3,236,906 gas / ~0.00324 PHRS, consistent with this math.
- Warmup wallet `0xC925…735E` held 0.006728151996763094 PHRS after the v1
  deploy, minus the v1 allowlist tx: enough for the v2 deploy with ~0.003
  left. Vault funding is separate (~205 PROS at the 10 gwei cap) and comes
  from the Pharos team if approved — do not fund it from the warmup wallet.
- A/B/C wallets hold ~0.02 PROS each and are **reserved for Step 2 boundary
  evidence**. Do not spend them on the deploy.

## After deploy (owner = GUARD_OWNER), in this order

1. **Set the vault gas-price cap FIRST** (before any locking; raising it later
   raises the water level):
   `cast send <guard> "setVaultMaxGasPrice(uint256)" 10000000000`  (10 gwei)
   Then check `cast call <guard> "vaultStatus()(uint256,uint256,uint256,uint256)"`
   — cap should read 10000000000, locked 0.
2. Allowlist the reference app:
   `cast send <guard> "setAllowed(address,bytes4,bool,uint256)" 0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983 0xa444f5e9 true 200000`
   (ReferenceApp `run(uint256)`, gas cap 200,000 — same config as v1.)
   Verify: `cast call <guard> "allowed(address,bytes4)(bool)" <ref> 0xa444f5e9` → true.
3. `setSenderQuota(sender, quotaWei)` per funded sender.
4. Fund the vault once approved: owner calls `fundAndLock{value: …}()`, or the
   funder calls `SponsorRegistry.lockFor(<guard>)` directly (~205 PROS at the
   10 gwei cap). Registry probes `supportsInterface(0x1e0cf379)` on deposit.
5. Verify source on atlantic.pharosscan.xyz (explorer UI — it has no public API).
6. Record the v2 address/tx in README.md (replace the TBD) and this file, push,
   and **reply to code@pharos.xyz with the new address before 16 Dec 23:59 UTC+8**.

## Still open

- Funding approval + vault lock (~205 PROS at 10 gwei).
- Submission video (< 5 min, narrated) + boundary table + `SUBMISSION_PROOF.md`;
  submissions close **19 Dec 2026 23:59 UTC+8**. Step 2 boundary evidence is
  already on-chain against ChallengeSponsor (B control `0x9888a126…b6de`).

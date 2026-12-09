# Pharos Sponsored Transactions — Technical Research Brief (Track 1: Custom willPay Policy Contract)

**Challenge:** Build Gasless on Pharos: Developer Challenge
**Date researched:** 2026-12-07 (WIB)
**Status:** Network + sponsor system mapped on-chain. **INTERFACE RESOLVED 2026-12-09 — see §13.** The `PaymentContext` struct fields, the `willPay` selector, the 0x53 tx format, and signing digests are now taken from the official Pharos spec (PharosNetwork/pharos-proposal) and verified locally with `cast sig` (selector 0x1e0cf379). The docs-site Quickstart page itself is still 404/deleted — the spec came from GitHub, not docs.pharos.xyz.

Every claim below cites its source. Anything marked **UNKNOWN** was tested and not found — it is not a guess.

---

## 1. Network (verified live via RPC)

| Item | Value | Source |
|---|---|---|
| Network | Pharos Atlantic Testnet | Challenge page |
| Chain ID | **688689** (`0xa8231`, verified via `eth_chainId`) | RPC `https://atlantic.dplabs-internal.com` |
| Testnet gas token | PHRS | Challenge page |
| Campaign technical baseline | v18.0 | Challenge page |
| Campaign dates | 07/12/26 – 17/12/26 | Challenge page |
| RPC | `https://atlantic.dplabs-internal.com` — live, block ~34,078,461 at check time | Direct RPC call |
| Explorer | `https://atlantic.pharosscan.xyz` | Challenge page |
| RPC limits (per challenge page) | 500 requests / 5 min; 64 pending txs / address | Challenge page |
| Reward pool | 1,500 PROS, top 5: 500 / 400 / 300 / 200 / 100 | Challenge page |
| Registration form | https://forms.gle/7hU3vY5B9r3NMEKi7 | Challenge page |
| Submission form | https://forms.gle/MZh3wVj4VYKg8qb36 | Challenge page |
| Discord | https://discord.com/invite/pharos | Challenge page |
| Docs | https://docs.pharos.xyz/ | Challenge page |

## 2. Challenge summary (from the Notion page)

- Build reusable sponsorship modules, tools, or apps. Solo or team.
- **Track 1 (ours):** Custom `willPay` policy contract — Solidity sponsor implementing the 8-field `willPay(PaymentContext)` interface. Features suggested: allowlists for target contracts + function selectors, per-call gas caps, rate limits/cooldowns, off-chain authorization vouchers via `payerData`.
- **Track 2:** Preflight guard / diagnostics / pool monitor (SDK/CLI).
- **Track 3:** Minimal gasless app or agent loop.
- **Required for every track:** boundary-verification script, confirmed on-chain receipts for ≥2 boundary cases, a successful Account B control transaction, independently reproducible.
- **Boundary tests:** (A) Identity and call isolation — Account C claiming A's identity via `payerData`; A changing permitted target/selector; unauthorized nonzero value or gas limit outside cap; invalid requests blocked without consuming A/B quotas. (B) Fee attribution and quota accounting — app revert still consumes quota and charges payer; interleave sponsored calls, self-paid direct `willPay` calls, rejected requests; reconcile who paid each fee; B's quota intact; evidence = sender balances + receipts + settlement records (vault-balance changes alone insufficient). (C, optional bonus) Concurrent requests — micro-pool, two authorized accounts share one slot, at most one approved.
- **Fee rules:** approved sponsored tx gas covered by sponsor; **application-level revert still consumes sponsor quota and charges gas to the payer**; a rejected tx included on-chain may charge gas to the sender.
- **Review criteria:** practical engineering value, boundary verification, reproducibility. No credit for tx farming, extra wallets, or unchanged starter example. Using your own legitimate quota or confirming documented revert deductions is NOT a vulnerability.
- **Submission:** Git repo/PR with source, README, verification scripts + exact commands, initial account/quota snapshots, confirmed tx hashes on Atlantic explorer (incl. Account B control tx), fee-attribution write-up. No private keys/seed phrases/credentials.
- **Timeline:** Days 1–2 launch/warmup (register → pre-activated A/B/C accounts); Days 3–7 build/test; Days 8–9 submission cutoff + independent review (reviewers reproduce with fresh accounts); Day 10 results.
- **Accounts after registration:** A — authorized, fixed quota; B — authorized, own fixed quota (control); C — zero quota (unauthorized tests). Pre-activated, small diagnostic gas balance. Base-round participants share the TargetedSponsor, a reference app, and a funding pool. **Quotas fixed for the round, no dynamic top-ups or resets.**
- **Reference app:** accepts positive integers successfully; passing a negative value triggers an application-level revert. (Address/interface: UNKNOWN, §8.)

Source: https://daffy-helicona-72b.notion.site/Build-Gasless-on-Pharos-Developer-Challenge-42be6346f1e880538bc4d1da4389ca72

## 3. Sponsor system architecture (reverse-engineered on-chain — verified)

All three named contracts are **EIP-1967 proxies** (268-byte runtime, `DELEGATECALL` to the address in slot `0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc`). The proxies themselves contain no business logic.

```
FaucetSponsor (proxy)  0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356
  └─ impl              0x26851c8d750ba93156cde8c84c5aabe46e45f585  (13,952 bytes)
TargetedSponsor (proxy) 0x78e4F60a08118F57b63f063bAC296cC38a4adA66
  └─ impl              0x1c3eefb9ee179c385995600a75c0c33ed50ffdc7  (10,850 bytes)
Registry (proxy)       0x6971878d08a820dcd2ac83a879752788ade4f6c5  (holds 2,000 PHRS)
  └─ impl              0x9a68e7edab08168e5f9cdd943d4290b1ad4af21a  (13,689 bytes)
```

Shared state (verified via `eth_call` on both proxies):
- `registry()` → `0x6971878d08a820dcd2ac83a879752788ade4f6c5` (both sponsors)
- `owner()` → `0x014de0228fbc3373add6c0d1c195a0e22495f4d5` (both sponsors)
- `UPGRADE_INTERFACE_VERSION()` → `"5.2.0"` (OpenZeppelin UUPS v5.2.0)
- Native PHRS balance of all four contracts (both proxies + both impls): **0**. The sponsors hold no native gas token; `lockedBalance` is internal accounting (see §4).

**FaucetSponsor (permissionless warmup sponsor):**
- `currentPeriod()` → `20793`
- `lockedBalance()` → `0x3635c94264f3d82000` = 10²⁴ wei = **1,000,000 PHRS** (at 18 decimals)

**TargetedSponsor (base-round sponsor):**
- `currentPeriod()` → **REVERTS** (empty revert data) — differs from FaucetSponsor; do not assume identical behaviour.
- `lockedBalance()` → `0x3635c98cfc532e4c00` (≈1,000,000 PHRS, slightly different from FaucetSponsor)

**Registry:**
- `paused()` → `false`
- `getImplAddress()` → `0x9a68e7edab08168e5f9cdd943d4290b1ad4af21a` (confirms the EIP-1967 slot read)
- `DEFAULT_ADMIN_ROLE()` → `0x0` (standard OZ AccessControl)
- Holds **2,000 PHRS** native balance.
- Roles: AccessControl (`grantRole`/`revokeRole`/`hasRole`/`getRoleAdmin`/`renounceRole`); pausable (`pause`/`unpause`/`paused`); funding-vault functions (`lock`/`lockFor`/`lockedBalanceOf`/`claim`/`withdrawalOf`); `setMaxGasPrice(uint256)` (a gas-price cap for sponsorship); `cfg()` (returns a packed 32-byte value starting `0x31…`, meaning not yet decoded).

**ConcurrentSponsor (optional-bonus pool):** address not fully readable on the challenge page — UNKNOWN.

## 4. Verified function inventories (from bytecode dispatcher analysis)

Selectors were extracted from the runtime bytecode dispatcher and names verified by computing `keccak256(signature)` with `cast keccak` (all "verified" rows below matched exactly). "Unidentified" = not in the 4byte directory and not matched by any tested signature.

### 4.1 FaucetSponsor implementation `0x26851c8d…` (27 selectors)

| Selector | Function | Status |
|---|---|---|
| `0x06040618` | `currentPeriod()` | verified |
| `0x08e46a69` | `setPeriodSeconds(uint32)` | verified |
| `0x1e0cf379` | ? | unidentified |
| `0x3a4c651f` | ? (no-arg call returns `1`) | unidentified |
| `0x485cc955` | ? | unidentified |
| `0x4f1ef286` | `upgradeToAndCall(address,bytes)` | verified (OZ UUPS) |
| `0x516c49d9` | ? | unidentified |
| `0x52d1902d` | `proxiableUUID()` | verified (EIP-1822) |
| `0x5d583631` | ? (no-arg call returns `86400` = 24h) | unidentified, likely period-length getter |
| `0x6ea056a9` | `sweep(address,uint256)` | verified |
| `0x715018a6` | `renounceOwnership()` | verified (OZ Ownable) |
| `0x7b103999` | `registry()` | verified |
| `0x7b80889b` | `lockedBalance()` | verified |
| `0x84425102` | ? (no-arg call returns `10^22` = 10,000 PHRS) | unidentified, likely per-period limit getter |
| `0x89a005be` | ? | unidentified |
| `0x8da5cb5b` | `owner()` | verified (OZ Ownable) |
| `0xa467db7a` | ? | unidentified |
| `0xad3cb1cc` | `UPGRADE_INTERFACE_VERSION()` | verified (OZ UUPS) |
| `0xb3423eec` | `requestWithdraw()` | verified |
| `0xbfc28e79` | ? | unidentified |
| `0xbfd2385e` | `allowanceOf(address)` | verified |
| `0xcc17faa0` | ? | unidentified |
| `0xdf1ad131` | `setLimit(uint96)` | verified |
| `0xe2d3274b` | ? (no-arg call reverts with custom error `0x118cdaa7`) | unidentified |
| `0xe80a1b3f` | ? | unidentified |
| `0xf2fde38b` | `transferOwnership(address)` | verified (OZ Ownable) |
| `0xf4514fa3` | ? (no-arg call returns `86400`, same as `0x5d583631`) | unidentified |

### 4.2 TargetedSponsor implementation `0x1c3eefb9…` (19 selectors)

Shares 17 selectors with the FaucetSponsor impl (including all OZ UUPS/Ownable functions, `registry()`, `lockedBalance()`, `allowanceOf(address)`, `requestWithdraw()`, `sweep(address,uint256)`). TargetedSponsor-only selectors: `0x2819f26b`, `0xccaeb30b` (both unidentified). FaucetSponsor-only selectors: `0x06040618` (`currentPeriod()`), `0x08e46a69` (`setPeriodSeconds(uint32)`), `0x5d583631`, `0x84425102`, `0xa467db7a`, `0xbfc28e79`, `0xbfd2385e` (`allowanceOf(address)`), `0xdf1ad131` (`setLimit(uint96)`), `0xf2fde38b` (`transferOwnership(address)`), `0xf4514fa3`.

Note: `currentPeriod()` exists only in the FaucetSponsor impl and reverts when called on the TargetedSponsor proxy — the two sponsors are **not** the same logic.

### 4.3 Registry implementation `0x9a68e7ed…` (26 selectors)

| Selector | Function | Status |
|---|---|---|
| `0x01ffc9a7` | `supportsInterface(bytes4)` | verified (ERC-165) |
| `0x0457dad2` | `cfg()` | verified (returns packed `0x31…`) |
| `0x14bf9d2b` | `withdrawalOf(address)` | verified |
| `0x248a9ca3` | `getRoleAdmin(bytes32)` | verified (OZ AccessControl) |
| `0x2e1a7d4d` | ? | unidentified |
| `0x2f2ff15d` | `grantRole(bytes32,address)` | verified |
| `0x36568abe` | `renounceRole(bytes32,address)` | verified |
| `0x3f4ba83a` | `unpause()` | verified |
| `0x485cc955` | ? (also in both sponsor impls) | unidentified |
| `0x4e71d92d` | `claim()` | verified |
| `0x4f1ef286` | `upgradeToAndCall(address,bytes)` | verified |
| `0x52d1902d` | `proxiableUUID()` | verified |
| `0x59355736` | `lockedBalanceOf(address)` | verified |
| `0x5c975abb` | `paused()` | verified |
| `0x7311ad81` | `getImplAddress()` | verified |
| `0x7ba04992` | ? | unidentified |
| `0x8456cb59` | `pause()` | verified |
| `0x91d14854` | `hasRole(bytes32,address)` | verified |
| `0xa217fddf` | `DEFAULT_ADMIN_ROLE()` | verified |
| `0xa292acb5` | ? | unidentified |
| `0xad3cb1cc` | `UPGRADE_INTERFACE_VERSION()` | verified |
| `0xd2fa635e` | `setMaxGasPrice(uint256)` | verified |
| `0xd547741f` | `revokeRole(bytes32,address)` | verified |
| `0xe6b512d4` | `lockFor(address)` | verified |
| `0xefce3ca7` | ? | unidentified |
| `0xf83d08ba` | `lock()` | verified |

**Interpretation (inference, not verified):** the system is a quota vault + registry. Sponsors hold locked funds and per-period limits (`setLimit`, `currentPeriod`/`setPeriodSeconds`, `allowanceOf`); the registry tracks sponsors/locks, caps gas price (`setMaxGasPrice`), and can pause. The `willPay` policy check is presumably one of the unidentified selectors, but its exact signature was not determined (see §6).

## 5. What the public docs do NOT contain (negative results — verified)

- **GitBook ask endpoint** (`GET https://docs.pharos.xyz/index.md?ask=…`): asked directly for the `PaymentContext` struct and `willPay` for type 0x53 — answer: *"The Pharos docs I found do **not** define a `PaymentContext` struct or a `willPay` function for sponsored transactions of type `0x53`."* Asked about address activation / Quickstart — answer: the docs do **not** explain activation and provide **no** step-by-step guide for this challenge. The closest guide is the x402 Atlantic Testnet guide (different flow, ERC-4337-based, not sponsored txs).
- **`llms.txt`** (https://docs.pharos.xyz/llms.txt): full doc index — no sponsored-transaction page exists.
- **Gas model page** (`getting-started/gas-model.md`): zero mentions of sponsor / 0x53 / willPay / PaymentContext / activation.
- **Canonical contracts page** (`getting-started/canonical-contracts.md`): lists Create2Deployer, MultiCall3, Gnosis Safe, Permit2, ERC-4337 EntryPoint, etc. — **no sponsor contracts**.
- **JSON-RPC methods page** (`api-and-sdk/json-rpc-methods.md`): `eth_sendRawTransaction` documents legacy, EIP-2930, EIP-1559 only — **no type 0x53**.
- **PharosNetwork/examples repo** (https://github.com/PharosNetwork/examples, main @ `f08e921`): root dirs are `block-bls-verification`, `dapp`, `interoperability/call-evm-from-wasm`, `nft`, `skills/x402-pharos`, `spv-verification`, `token`, `transaction`, `uniswap`. `transaction/` contains only `ethersjs`, `web3js`, `web3py` (basic tx examples). GitHub code search for `sponsor` in the repo = **0 results**; `PaymentContext` in the repo = **0 results**.
- **GitHub code search** for `willPay` globally: 18,240 results, all noise (expired-domain lists, MQTT will-payloads, etc.) — nothing Pharos-related. `PaymentContext` globally: 55,488 results, all design-pattern examples — nothing Pharos-related.
- **GitHub repo search** for `pharos gasless`: 0 results. No public Pharos node-client repo found (repo search for `pharos` returns mostly Pharo-language and testnet-bot repos; the only relevant PharosNetwork repo is `examples`).
- **Web search** (2026-12-07): the sponsored-tx feature was announced 30 Sep 2026 at Korea Blockchain Week as part of the "Agent Native" Testnet upgrade (Q4 2026: PoS staking + Testnet gas sponsorship; Agent Accounts in 2027). News coverage describes the concept only — no technical spec.

## 6. PaymentContext struct + willPay — UNKNOWN (tested, not found)

**The exact 8 fields (Solidity types + order) of `PaymentContext` are UNKNOWN.** Evidence of the search:

- Challenge page states only: *"the 8-field `PaymentContext` interface"* and *"The contract's `willPay(PaymentContext)` call returns a boolean: true means the sponsor will pay the transaction's gas; false means the sponsor will not pay and the sender is responsible."* No field list is given on the page.
- **5,040 candidate `willPay` signatures brute-forced** (all distinct orderings of 3×`address` + 3×`uint256` + 2×`bytes`, plus variants with one `uint64`, one `uint96`, one `bytes32`): **0 matched** any selector in either sponsor implementation. Also tested: `willPay(bytes)`, `willPay(bytes32)`, 8 separate parameters instead of a tuple, and alternative names (`isSponsored`, `shouldSponsor`, `shouldPay`, `canSponsor`, `sponsor`, `validate`, `checkSponsorship`) — **0 matched**.
- The `willPay` selector is therefore **not identified** in the deployed FaucetSponsor/TargetedSponsor implementations. Possibilities (unverified): the struct uses types not yet tried (e.g. `bool`, `uint8`/`uint32`, `bytes4`, a nested struct, `string`); the deployed reference sponsors predate the challenge interface name; or `willPay` lives in a contract not yet located.
- **Do NOT invent the struct.** A wrong `PaymentContext` layout produces a wrong selector, and the protocol will not recognise the policy contract.

What the challenge text implies about the fields (inference only — the boundary tests name these concepts): sender identity, sponsor, target contract, function selector (inside `data`), `value`, `gasLimit`, `payerData` (off-chain authorization voucher). That accounts for ~7 concepts; the 8th is plausibly `maxFeePerGas`, `nonce`, or `chainId`. **This is an inference, not a verified field list.**

### Sponsor-interface sketch (UNVERIFIED — do not use as the build interface)

```solidity
// !!! UNVERIFIED — the real PaymentContext layout is UNKNOWN (see above).
// This sketch exists only to show the shape described by the challenge page.
// Get the authoritative interface from the challenge Quickstart (after registration)
// before writing the policy contract.
struct PaymentContext {
    // 8 fields, exact types + order UNKNOWN
    // Likely concepts (inference): sender, sponsor, target, value,
    // gasLimit, maxFeePerGas, data (calldata w/ selector), payerData (voucher)
}

interface ISponsor {
    function willPay(PaymentContext calldata ctx) external returns (bool);
}
```

Whether `willPay` is `view` or state-changing is also UNKNOWN. Note the challenge says an app-level revert "still consumes sponsor quota", which suggests quota accounting happens somewhere in the sponsorship flow — possibly inside `willPay`, in a settlement step, or in the registry (`lock`/`lockedBalanceOf`/`allowanceOf`). Do not assume.

## 7. Native sponsored transaction type 0x53 — UNKNOWN (format not publicly documented)

**Verified:**
- Type byte is `0x53` (83 decimal), per the challenge page.
- The public JSON-RPC docs do not document type 0x53.
- **On-chain scan: 0 type-`0x53` transactions found in the last 120 blocks** scanned at block ~34,078,461 (2026-12-07). Sponsored txs are currently rare/absent in recent blocks, or the scan window was too small. (Method: `eth_getBlockByNumber` with full txs, filter `tx.type == "0x53"`.)
- No library support confirmed: **UNKNOWN** whether ethers/viem/cast/Foundry support constructing/signing type 0x53. Standard `eth_sendRawTransaction` documents only legacy / EIP-2930 / EIP-1559. viem/ethers do not list a Pharos 0x53 type in their public docs (not checked in depth — verify before assuming).
- The signing scheme (EIP-2718 envelope, signing hash preimage, chain-ID binding) for 0x53 is UNKNOWN.

**What a 0x53 tx must presumably carry (inference):** standard EIP-1559 fields (chainId, nonce, maxFeePerGas, maxPriorityFeePerGas, gasLimit, to, value, data) plus a sponsor field (the sponsor contract address) and the `payerData` bytes. The exact RLP field order is UNKNOWN.

## 8. Address activation + Quickstart — UNKNOWN (not in public docs)

- Challenge page: *"your address must be activated once on-chain before sending sponsored transactions."* No activation transaction, contract, or function is named on the page or in the public docs.
- GitBook ask confirms the docs do not explain when/how activation happens or whether activation itself is sponsored.
- The warmup steps per the challenge page: (1) check whether the Atlantic address is activated; (2) send one valid sponsored tx through the permissionless FaucetSponsor; (3) send one intentionally rejected request and compare outcome/receipts/balances.
- The Quickstart guides referenced by the challenge ("Access the Quickstart, sponsor contracts and challenge rules") are **not linked from any public page found** — they are presumably handed to participants after registration. **Registration is therefore the unblocking step for the interface, the Quickstart, and the A/B/C accounts.**

## 9. Reference application — UNKNOWN

- Challenge page: *"The reference application accepts positive integers successfully; passing a negative value triggers an application-level revert."* No address, name, ABI, or function signature is given on the page or found in the docs/examples repo.
- Not found via: docs search, examples-repo search, explorer (no API), on-chain scan (no 0x53 txs observed to reveal the target).
- The reference app's address is presumably in the Quickstart/base-round guide given after registration.

## 10. Explorer notes

- `https://atlantic.pharosscan.xyz` is a SvelteKit SPA (SocialScan/Hemera-based; status page at `status.socialscan.io/pharos-atlantic-testnet`).
- **No public API:** `/api?module=contract&action=getsourcecode|getabi` and `/api/v2/addresses/…` / `/api/v2/smart-contracts/…` all return the SPA HTML shell. The sponsor/registry contracts' source and ABI are **not** retrievable from the explorer this way.
- Consequence: contract ABIs must be reconstructed from bytecode (done here for selectors) or obtained from the challenge materials. The explorer web UI (contract tab) may still show verified source in a browser — not verified here.

## 11. What the sponsor system tells us for the Track 1 design (informed, not verified)

- **Policy contract shape:** implement `willPay(PaymentContext)` returning `bool`. The policy will be called by the protocol (not by users directly) for each sponsored tx, so it must be cheap and deterministic.
- **Defence layers the reference system already has** (so a winning policy should go beyond them): per-period limits (`setLimit`, `currentPeriod`/`setPeriodSeconds`), per-address allowances (`allowanceOf`), locked-fund accounting (`lockedBalance`/`lock`/`lockFor`/`lockedBalanceOf`), a gas-price cap (`setMaxGasPrice`), pausing (`pause`/`unpause`), and role-based admin (AccessControl). A strong Track 1 entry should add: target+selector allowlists, per-call gas caps, per-sender rate limits/cooldowns, and EIP-712 voucher verification via `payerData` — exactly the features the challenge lists.
- **Quota-drain attack surface to demonstrate in boundary tests:** identity spoofing via `payerData` (C claiming A's identity), target/selector substitution, nonzero `value` smuggling, gas-limit inflation (locks sponsor budget), replay of vouchers, and concurrent double-spend of one slot (bonus test C).
- **Fee-attribution evidence:** the registry/sponsors expose `allowanceOf`, `lockedBalance`, `lockedBalanceOf`, `currentPeriod` — use these (plus receipts and sender balances) as the attribution evidence the challenge requires. Vault-balance changes alone are explicitly insufficient.

## 12. Recommended next steps (in order)

1. **Register now** (https://forms.gle/7hU3vY5B9r3NMEKi7) — this unblocks the A/B/C accounts, the Quickstart, and (presumably) the authoritative `PaymentContext`/`willPay` interface + reference-app address. Do not write the policy contract until the interface is confirmed.
2. Once registered, obtain from the Quickstart: the `ISponsor` interface (exact struct), the 0x53 tx construction (fields, signing, library support), the activation transaction, and the reference-app address/ABI. Verify each against the on-chain contracts in §3 (e.g. confirm the `willPay` selector appears in the sponsor impls).
3. Warmup: activation check → one valid sponsored tx via FaucetSponsor → one intentionally rejected request; record receipts/balances.
4. Build the Track 1 policy contract in `~/workspace/pharos-gasless/` (Foundry scaffold already present): allowlist, per-call gas caps, rate limits/cooldowns, EIP-712 `payerData` vouchers, per-sender quota accounting; Foundry tests reproducing boundary cases A + B (+ C bonus) against a local fork of Atlantic.
5. Boundary verification on Atlantic with the assigned A/B/C accounts + Account B control tx; collect receipts and the fee-attribution write-up; submit via https://forms.gle/MZh3wVj4VYKg8qb36 before 17 Dec 2026.

## 13. How to reproduce the on-chain checks

```bash
RPC=https://atlantic.dplabs-internal.com
# chain id (expect 0xa8231 = 688689)
curl -s -X POST $RPC -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}'
# runtime code of a contract
curl -s -X POST $RPC -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_getCode","params":["0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356","latest"],"id":1}'
# EIP-1967 implementation slot
curl -s -X POST $RPC -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_getStorageAt","params":["0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356","0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc","latest"],"id":1}'
# read-only calls (Foundry)
cast call 0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356 "registry()" --rpc-url $RPC
cast call 0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356 "lockedBalance()" --rpc-url $RPC
cast call 0x6971878d08a820dcd2ac83a879752788ade4f6c5 "paused()" --rpc-url $RPC
# selector for a candidate signature
cast keccak "willPay((address,address,address,uint256,uint256,uint256,bytes,bytes))"
```

Local evidence from this research: `/tmp/pharos-research/` (bytecode hex files `faucet_code.hex`, `impl_26851c8d.hex`, `impl_1c3eefb9.hex`, `reg_code.hex`, `regimpl_code.hex`; doc pages `gas-model.md`, `canonical-contracts.md`, `atlantic-testnet.md`, `json-rpc-methods.md`; ask results `ask1.md`, `ask2.md`; candidate list `willpay_candidates.txt` — 5,040 signatures, 0 hits).

## 14. Sources

- Challenge page: https://daffy-helicona-72b.notion.site/Build-Gasless-on-Pharos-Developer-Challenge-42be6346f1e880538bc4d1da4389ca72
- Docs index: https://docs.pharos.xyz/llms.txt
- Docs (GitBook .md): https://docs.pharos.xyz/getting-started/gas-model.md, https://docs.pharos.xyz/getting-started/canonical-contracts.md, https://docs.pharos.xyz/getting-started/network/atlantic-testnet.md, https://docs.pharos.xyz/api-and-sdk/json-rpc-methods.md
- GitBook ask: https://docs.pharos.xyz/index.md?ask=… (two queries, 2026-12-07; answers saved in `/tmp/pharos-research/ask1.md`, `ask2.md`)
- Examples repo: https://github.com/PharosNetwork/examples (main @ f08e921)
- RPC: https://atlantic.dplabs-internal.com (eth_chainId, eth_getCode, eth_getStorageAt, eth_call, eth_getBlockByNumber — all executed 2026-12-07)
- Explorer: https://atlantic.pharosscan.xyz (address pages + API probes, 2026-12-07)
- 4byte directory: https://www.4byte.directory/api/v1/signatures/ (selector lookups; collisions noted where the first result was implausible — all "verified" names above were re-checked with `cast keccak`)
- Announcement coverage: https://www.cryptopolitan.com/pharos-unveils-native-ai-agent-integration-turning-plain-english-prompts-to-autonomous-payments/, https://coinlaw.io/pharos-network-agent-native-testnet-upgrade/, https://finbold.com/pharos-network-introduces-agent-native-upgrade-to-power-onchain-ai-agent-economy/

---

## 13. Interface RESOLVED 2026-12-09 (official spec, verified)

**Source:** `PharosNetwork/pharos-proposal`, `proposals/sponsored_transaction.md`
(EIP: Sponsored Transactions, TX_TYPE `0x53`). Fetched via GitHub connector 2026-12-09 ~18:25 WIB.
Cross-checked against `hallzyx/phares-tryshoot` `src/interfaces/ISponsor.sol` (identical struct)
and verified locally: `cast sig "willPay((uint256,address,uint64,uint64,uint256,uint256,(address,uint256,bytes)[],bytes))"` == `0x1e0cf379`.

### 13.1 PaymentContext — 8 fields, exact order

```solidity
struct Call {
    address to;
    uint256 value;
    bytes data;
}

struct PaymentContext {
    uint256 chainId;
    address sender;
    uint64 nonce;
    uint64 gasLimit;
    uint256 maxFeePerGas;
    uint256 maxPriorityFeePerGas;
    Call[] calls;
    bytes payerData;
}

interface ISponsor {
    function willPay(PaymentContext calldata ctx) external returns (bool willing);
}
```

- `willPay` selector = ERC-165 id = `0x1e0cf379`. Interface must contain ONLY `willPay`.
- Call is non-static, `msg.sender` = sender, zero value, depth 1, gas cap `min(G, 20_000_000)`
  where G = block max gas/tx. Success requires: call succeeds, returns canonical ABI `true`
  (exactly 32 bytes), no SELFDESTRUCT in the auth frame or descendants.
- Accepted auth writes/logs persist even if the body later reverts; rejected auth rolls back.
- `calls` must contain exactly one element (tx destination/value/data; zero address = creation).
- Registry deposit/top-up probes (STATICCALL, 30k gas, in order): `supportsInterface(0x01ffc9a7)`
  == true, `supportsInterface(0xffffffff)` == false, `supportsInterface(0x1e0cf379)` == true.
  Empty-code payers skip detection. Withdrawals/claims do not depend on interface support.

### 13.2 Tx type 0x53 — 14-field RLP payload

```
0x53 ‖ rlp([chain_id, nonce, max_priority_fee_per_gas, max_fee_per_gas, gas_limit,
            to, value, data, access_list, payer, payer_data, y_parity, r, s])
```

- `chain_id, nonce, max_priority_fee_per_gas, max_fee_per_gas, gas_limit` are uint64.
- `payer` = 20-byte non-zero address; MAY equal sender. No `payer_auth_kind` field.
- Sender digest: `keccak256(0x53 ‖ rlp([chain_id, nonce, max_priority_fee_per_gas, max_fee_per_gas, gas_limit, to, value, data, access_list, payer, payer_data]))`
- EOA payer digest: `keccak256(0x53 ‖ 0x00 ‖ rlp([chain_id, sender, nonce, max_priority_fee_per_gas, max_fee_per_gas, gas_limit]))`; `payer_data` = 65-byte `r ‖ s ‖ y_parity`.
- Contract payer: `payer_data` passed through as `PaymentContext.payerData` unchanged (may be empty).
- Receipt = EIP-1559 receipt under 0x53 envelope; no sponsorship fields; payer not in receipt.
- Funding: vault `lock_balance >= W = min(M*G*P, 2^256-1)`, `withdraw_pending_amount = 0`,
  `max_fee_per_gas <= P` (admission) / `effective_gas_price <= P` (block validation).
  Settlement at block end: `charged = min(owed, L_prev, L_final)` from vault locked balance.
- Body revert after accepted auth: payer still owes `gas_used * effective_gas_price`, sender nonce
  persists, body value transfer reverts. Funding/auth failure = invalid tx, no state change.

### 13.3 What is still unknown / corrected 2026-12-09

- Docs Quickstart (`docs.pharos.xyz/atlantic/get-started/quickstart`) is **404/deleted**; the
  docs `llms.txt` / `llms-full.txt` contain no willPay/PaymentContext/0x53/Gasless/Sponsor text.
  The spec above makes the Quickstart non-blocking for the build.
- Reference app: `ReferenceCounter.execute(uint)` — positive succeeds, **0 reverts**
  (live Notion + mevlanayalcin/pharos-gasless-guard README). Earlier note said "negative reverts" — wrong.
- Rewards per live Notion §9: "top five submissions will receive up to 300 PROS each"
  (total 1,500). Earlier 500/400/300/200/100 split came from the pre-launch page — superseded.
- Live track names: Track 2 = Gasless Wallet & Relay SDK; Track 3 = Gasless Developer Tooling.
- Boundary cases per live Notion §5 (verbatim): sender-pays (rejected tx included on-chain),
  sponsor-pays (willPay true), unlimited-quota case — note case 1 and 3 read identically on the page.
- Submission must include: README, full source, <5 min narrated video, short written review
  quoting the PaymentContext definition + willPay signature, boundary table with tx hashes,
  Account B control tx.
- Faucet portal `testnet.pharosnetwork.com` fails SSL from the cloud browser (ERR_SSL_UNRECOGNIZED_NAME_ALERT).
- Community implementations found (reference only — build our own, do not copy):
  `code-tsao/pharos-sponsored-tx-challenge-starter-kit` (Track 1 template + 0x53 encoder
  `lib/sponsored_tx.js` + lab/forensics scripts), `hallzyx/phares-tryshoot` (PolicySponsor),
  `mevlanayalcin/pharos-gasless-guard` (GasGuardSponsor + boundary tests), `TS-mfon/sponsoros`.

### 13.4 Warmup executed live 2026-12-09 ~18:28 WIB (wallet 0xC925...735E)

Kit: `code-tsao/pharos-sponsored-tx-challenge-starter-kit` (cloned to `~/workspace/pharos-starter-kit/`,
reference/vendor only — NOT our submission). Selfcheck passed (256 roundtrips, selector 0x1e0cf379).
Preflight: FaucetSponsor locked ~999.997 PHRS, allowance 0.01 PHRS/day, window 86400s, epoch 20796.

- Valid sponsored tx: `0x9df1a4766f603451aa95970aff82bca1884aae94dcb731307be878bb78f2cc8b`
  type 0x53, SUCCESS, gasUsed 60,527, fee 0.000060527 PHRS paid by FaucetSponsor, sender delta 0.
- Over-quota attempt 1 (gasLimit 1.5M): APPROVED, not rejected — sponsor reserved only
  0.0015 PHRS. Lesson: sponsor reserves `gasLimit x effectiveGasPrice` (~1 gwei), NOT
  `gasLimit x maxFeePerGas` (kit's displayed upfront budget 0.015). Tx:
  `0xcd0a9706942e781686ef4e077479645e39b3b3604a73b14f3eb086a41e0fad7f`
- Rejected tx (gasLimit 10M): `0x65678f9895d4818f604eefea74f41141ea3541a74af52450b55bca1c87638afb`
  type 0x53, block 34248587, REVERTED (0x0), gasUsed 34,942, sender paid 0.000034942 PHRS,
  sponsor quota untouched (allowance stayed 0.00840668), no sponsor logs. This is the
  sender-pays boundary case: rejected request included on-chain, sender pays.
- Wallet after warmup: nonce 3, balance 0.009965058 PHRS. Faucet allowance remaining 0.00840668.
- A 15M-gas attempt timed out at the RPC layer (no tx landed, nonce unchanged) — public RPC flakiness.

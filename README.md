# PharosQuotaGuard — Track 1: Custom `willPay` Policy Contract

A sponsor policy contract for the **Build Gasless on Pharos: Developer Challenge**
(Pharos Atlantic Testnet, chain id 688689, campaign baseline v18.0, deadline 17 Dec 2026).
It implements the 8-field `ISponsor.willPay(PaymentContext)` interface and protects a
sponsor's quota against unauthorized use and quota-drain attacks.

> No private keys, seeds, or `.env` files are stored in this repo. See
> [Security](#security--keys) below.

## What it does

`src/PharosQuotaGuard.sol` is the payer contract the Pharos node calls during
authorization of a type `0x53` sponsored transaction. For every request it enforces,
in order:

1. **Not paused** (owner circuit breaker).
2. **Chain match** — `ctx.chainId == block.chainid`.
3. **Caller match** — `msg.sender == ctx.sender` (the node calls `willPay` with the
   sender as caller at depth 1; a contract cannot authorize for someone else).
4. **Exactly one call, no contract creation** — `calls.length == 1`, `to != address(0)`.
5. **Allowlist** — `(target, selector)` must be explicitly enabled, calldata ≥ 4 bytes.
6. **Value cap** — `call.value <= maxValuePerTx` (default 0: no value transfer).
7. **Per-selector gas cap** — `gasLimit <= selectorGasCap[target][selector]`.
8. **Per-tx reserve cap** — worst-case reserve `gasLimit * maxFeePerGas <= maxReservePerTx`.
9. **EIP-712 voucher** (when enabled) — `payerData` must be `abi.encode(Voucher)` binding
   sender + target + selector + expiry + per-sender nonce, signed by `voucherSigner`.
10. **Cooldown** — `block.timestamp >= lastSponsoredAt[sender] + cooldownSeconds`.
11. **Quota** — per-sender budget for the current time window (epoch-based).

On approval it debits the worst-case reserve from the sender's quota for the current
period, sets the cooldown timestamp, consumes the voucher nonce, and emits
`SponsoredApproved(sender, target, selector, reserveWei, remainingQuotaWei, voucherNonce, period)`.

All policy rejections **return `false`, never revert** — so a rejected sponsored
transaction can still be included on-chain with status `0` and charged to the sender
(the sender-pays boundary case). The authorization frame is rolled back on rejection,
so no state is written on the reject path: quota, cooldown, and voucher nonces are
only touched on approve.

The contract also implements `IERC165` exactly as `SponsorRegistry` probes it on
deposit / top-up: `supportsInterface(0x01ffc9a7) == true`,
`supportsInterface(0xffffffff) == false`, `supportsInterface(0x1e0cf379) == true`.

## The `willPay` flow

```
0x53 tx ──► node validates funding (vault water level, max gas price)
        ──► node calls willPay(ctx) with msg.sender = sender, depth 1
              ├─ any check fails ──► return false ──► frame rolled back,
              │                       tx may be included (status 0), sender pays gas
              └─ all checks pass ──► debit reserve, set cooldown, burn voucher nonce
                                      ──► return true ──► body executes, payer settles
                                      gasUsed * effectiveGasPrice from the vault
```

Key protocol facts (from the official spec,
`PharosNetwork/pharos-proposal`, `proposals/sponsored_transaction.md` — see
`RESEARCH.md` §13):

- `PaymentContext` is 8 fields, in order: `chainId, sender, nonce, gasLimit,
  maxFeePerGas, maxPriorityFeePerGas, calls, payerData`; `Call` is
  `(to, value, data)`; `willPay` selector = ERC-165 id = `0x1e0cf379`
  (verified locally with `cast sig`).
- `willPay` is **non-static and stateful**: writes made on approval persist even if
  the tx body later reverts; writes on rejection are rolled back.
- The authorization call gets `min(G, 20_000_000)` gas, where `G` is the block's
  max gas per tx; it must return the canonical ABI encoding of `true`.
- A `0x53` tx is a 14-field RLP list: `chain_id, nonce, max_priority_fee_per_gas,
  max_fee_per_gas, gas_limit, to, value, data, access_list, payer, payer_data,
  y_parity, r, s`.

### Quota accounting: worst-case reserve vs. live settlement

The contract debits `gasLimit * maxFeePerGas` (the conservative upper bound).
Live warmup measurements on Atlantic (2026-12-09, see `RESEARCH.md` §13.4) show the
protocol actually settles `gasUsed * effectiveGasPrice` and the sponsor reserves
`gasLimit * effectiveGasPrice` (~1 gwei) — a 1.5M-gas "over-quota" attempt was
**approved** because the live reserve (0.0015 PHRS) was far below the
`gasLimit * maxFeePerGas` budget (0.015 PHRS). Debiting the upper bound means the
guard can never be drained by fee-parameter inflation, at the cost of over-charging
quota relative to real settlement. If tighter accounting is ever wanted, the reserve
formula is the single place to change (and the per-selector gas cap is the lever
that bounds it).

## Vouchers (EIP-712)

When `vouchersRequired` is true (default), `payerData` must be exactly
`abi.encode(Voucher)` — 256 bytes, all static fields:

```solidity
struct Voucher {
    address sender;
    address target;
    bytes4 selector;
    uint256 expiry;
    uint256 nonce;      // must equal voucherNonce[sender], consumed on approve
    bytes32 r;
    bytes32 s;
    uint8 v;
}
```

Domain: name `PharosQuotaGuard`, version `1`, chain id, this contract.
Type: `Voucher(address sender,address target,bytes4 selector,uint256 expiry,uint256 nonce)`.
The signer is `voucherSigner` (owner-rotatable via `setVoucherSigner`).
Signatures are checked with a low-`s` malleability guard.

To run allowlist-only (no vouchers), the owner calls `setVouchersRequired(false)`.

## Build & test

```bash
export PATH="$HOME/.foundry/bin:$PATH"   # forge 1.10.1
forge build
forge test                               # 33 tests, all passing
```

Tests (`test/PharosQuotaGuard.t.sol`, Foundry + forge-std, local accounts only) cover:

- approve path: quota debit math, `SponsoredApproved` event, `evaluate()` preflight
- every reject path, each with a named test: paused, wrong chain, caller mismatch,
  0/2 calls, contract creation, short calldata, not allowlisted, value too high,
  per-selector gas cap, per-tx reserve cap, missing/malformed voucher, voucher
  sender/target mismatch, expired voucher, bad signature, voucher replay,
  cooldown, quota exceeded
- quota window rollover (warp past the period → budget resets), cooldown expiry
- voucher signer rotation, allowlist-only mode, value allowed when the cap is raised
- ERC-165 probes (`0x01ffc9a7` true, `0x1e0cf379` true, `0xffffffff` false)
- identity isolation: a zero-quota account cannot spend another sender's quota
- admin: `onlyOwner` enforcement, ownership transfer, allowlist removal

The mock target (`MockTarget.execute`) mirrors the documented reference app:
positive input succeeds, `0` reverts. The live reference app is
`0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983` (Step 2 guide, 2026-12-10) —
`run(n)` succeeds for `n > 0`, `run(0)` reverts. Tests deliberately use the mock,
never a hardcoded live address.

## Deploy & configure

```bash
export GUARD_OWNER=<admin address>
export VOUCHER_SIGNER=<EIP-712 voucher signer address>
# optional: PERIOD_SECONDS=86400 COOLDOWN_SECONDS=60
#           MAX_RESERVE_PER_TX_WEI=10000000000000000  (0.01 PHRS)
#           MAX_VALUE_PER_TX_WEI=0
forge script script/Deploy.s.sol:Deploy \
  --rpc-url https://atlantic.dplabs-internal.com \
  --broadcast --private-key $DEPLOYER_PK
```

Then, as `GUARD_OWNER`:

```solidity
guard.setAllowed(target, selector, true, gasCap);   // per permitted call
guard.setSenderQuota(sender, quotaWei);              // per funded sender
```

And fund this contract's `SponsorRegistry` vault via `lock()` / `lockFor()` — the
Registry probes `supportsInterface(0x1e0cf379)` on deposit, which this contract
satisfies. (Vault funding is a separate step from deployment; the guard itself holds
no funds.)

Deploy script verified end-to-end against a local anvil chain (forge 1.10.1):
deployed at `0x5FbDB2315678afecb367f032d93F642f64180aa3` on chain 31337, and the three
Registry probes returned `true` / `false` / `true` via `cast call`.

## Live deployment (Atlantic, chain 688689)

- **Contract:** [`0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2`](https://atlantic.pharosscan.xyz/address/0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2)
- **Deploy tx:** [`0x38d98adb6276b44fe066bb5af89365e8d95c17504a076797372f157801adad48`](https://atlantic.pharosscan.xyz/tx/0x38d98adb6276b44fe066bb5af89365e8d95c17504a076797372f157801adad48) — block 34278137, 2026-12-10 ~04:58 WIB, gas 3,236,906 @ ~1 gwei (~0.00324 PHRS)
- **Constructor:** owner = voucher signer = `0xC925554d4f63495aBc6C9F09d61A64549aC2735E`, period 86400s, cooldown 60s, maxReservePerTx 0.01 PHRS, maxValuePerTx 0
- **Verified live:** code present; `owner()` / `voucherSigner()` as above; `supportsInterface(0x1e0cf379)` = true, `supportsInterface(0xffffffff)` = false
- **Status:** deployed, **not yet funded** — the SponsorRegistry vault needs ~400 PROS locked above the water level (20 gwei cap) before it can sponsor. Track 1 funding requested from Pharos (email sent 2026-12-10 ~05:08 WIB, team `forbidden`); until funded, configure allowlist/quota locally and prove boundaries against ChallengeSponsor.
- **Configured 2026-12-10 ~05:08 WIB:** ReferenceApp `run(uint256)` allowlisted — [`0x4124849105b03b32fe017fc14475a36fe766a8206af64f1af2f3ea0b90b25ca0`](https://atlantic.pharosscan.xyz/tx/0x4124849105b03b32fe017fc14475a36fe766a8206af64f1af2f3ea0b90b25ca0), selector `0xa444f5e9`, gas cap 200,000 (verified live: `allowed` = true). Sender quotas not set yet — no funded senders until the vault is funded.

> Note: `forge script --rpc-url https://atlantic.dplabs-internal.com` (dry run)
> fails against the public RPC with `PARAM_VERIFY_ERROR: failed to parse block hash
> or number` — a public-RPC quirk, not a script bug. The live deploy above used the
> bypass: `cast send --create` with the creation bytecode + ABI-encoded constructor
> args, which skips forge's simulation entirely (see `DEPLOY.md`).

## Threat model — quota-drain paths and how the contract closes them

| Attack | How it would drain quota | Mitigation |
| --- | --- | --- |
| **Identity spoofing via `payerData`** | Attacker puts victim's address in `payerData` / `PaymentContext.sender` to spend the victim's quota. | The node derives `ctx.sender` from the tx signature and calls `willPay` with `msg.sender == sender`; the guard requires `msg.sender == ctx.sender`, and the voucher must name the same sender. A spoofed identity cannot pass both. Tested: `test_RejectCallerMismatch`, `test_RejectVoucherWrongSender`. |
| **Selector confusion** | Attacker calls an expensive or dangerous function (e.g. a token transfer) on an allowlisted target by swapping the selector. | Allowlist is `(target, selector)` pairs, not targets; the voucher also binds the exact selector. Unknown selectors reject. Tested: `test_RejectNotAllowlisted`, `test_RejectVoucherWrongTarget`. |
| **Gas-limit inflation** | Attacker sets a huge `gasLimit` so the upfront reserve locks the whole budget (or the whole vault) for one tx. | Per-selector gas caps + a global per-tx reserve cap (`gasLimit * maxFeePerGas`). The reserve is debited up front, so an inflated request fails closed instead of locking the pool. Tested: `test_RejectGasCapExceeded`, `test_RejectReserveCapExceeded`. |
| **Voucher replay** | Attacker re-submits a captured `payerData` voucher to sponsor unlimited txs. | Per-sender voucher nonce, consumed on approve; the voucher also binds target/selector/expiry, and signatures are low-`s` checked. Tested: `test_RejectVoucherReplay`, `test_RejectVoucherExpired`, `test_RejectVoucherBadSignature`. |
| **Cross-epoch carry-over** | Attacker spends the full quota at the end of one period and again at the start of the next, or exploits a stale `spentInPeriod` to double-spend. | Spending is keyed by `spentPeriod[sender]`; a new period resets the counter before any debit, and the reset is applied atomically with the debit. No carry-over of unused quota, no double-counting. Tested: `test_QuotaWindowRollover_ResetsBudget`. |
| **Concurrent requests racing one slot** | Two txs from the same sender in flight both read the same remaining quota and both approve, overspending the budget. | The debit happens inside `willPay` during block validation, i.e. sequentially per tx in block order — the second tx sees the first tx's debit. The cooldown also serializes a sender's approvals (`lastSponsoredAt` + `cooldownSeconds`). Note: this is a protocol-ordering property, not a lock — the guard relies on the node calling `willPay` once per tx in order. |
| **Reentrancy into `willPay`** | A malicious sender contract re-enters `willPay` mid-authorization to double-debit or bypass checks. | `nonReentrant` guard on `willPay`. The node calls it at depth 1 with the sender as caller, so there is no legitimate reentrant path. |
| **Value extraction** | Attacker sponsors a tx that moves PHRS out of the sender (or payer) to themselves. | `maxValuePerTx` defaults to 0 — value-bearing calls reject unless the owner explicitly raises the cap. The payer never funds `value`, only gas. Tested: `test_RejectValueTooHigh`, `test_ValueAllowed_WhenMaxValueRaised`. |
| **Contract-creation smuggling** | Attacker sponsors deployment of an arbitrary contract on the sponsor's budget. | `to == address(0)` rejects. Tested: `test_RejectCreation`. |
| **Chain replay** | A voucher / sponsored tx crafted for another chain is replayed on Atlantic. | `ctx.chainId` must equal `block.chainid`, and the EIP-712 domain binds chain id + this contract address. Tested: `test_RejectWrongChain`. |
| **Admin / signer compromise** | Owner or voucher signer key leaks → attacker allowlists anything or mints vouchers. | Single-owner admin (transferable); signer is rotatable without redeploying (`setVoucherSigner`). Pause is a one-call circuit breaker. Key hygiene is out of scope for the contract — see Security. |

### Residual risks (not closed by this contract)

- **Body revert after approval still burns quota.** Per the protocol, an approved
  `willPay` commits its writes even if the tx body reverts, and the payer still owes
  `gasUsed * effectiveGasPrice`. The guard debits the worst-case reserve on approval
  and does not refund — that is the intended behavior, but a target that always
  reverts is a quota sink. Mitigate by allowlisting only audited targets.
- **Vault funding is separate.** The guard enforces *policy*; the `SponsorRegistry`
  vault must actually hold funds (`lock_balance >= water level`). An empty vault
  makes every sponsored tx invalid at the node, regardless of this contract.
- **Cooldown granularity is per-sender, not global.** A sybil with many funded
  senders (each with its own quota) can still spend the aggregate budget — that is
  by design (quotas are per-sender); the global backstop is the vault balance plus
  `maxReservePerTx`.

## Security & keys

- No private key, seed, or `.env` file exists in this repo (`.gitignore` covers
  `.secrets/` and `*.env`). Tests and scripts use fresh local accounts
  (`makeAddr` / `vm.addr` / anvil defaults).
- The warmup wallet key and the A/B/C challenge keys live outside this repo
  (0600 files under `~/workspace/user/files/`); they are never read by this code.
- The deploy script takes keys only from the shell (`--private-key` / keystore).

## Project layout

```
src/
  PharosQuotaGuard.sol      # the sponsor policy contract
  interfaces/ISponsor.sol   # official 8-field PaymentContext / willPay (do not modify)
test/
  PharosQuotaGuard.t.sol    # 33 Foundry tests + MockTarget
script/
  Deploy.s.sol              # deployment (env-var configured, no keys in repo)
RESEARCH.md                 # protocol research incl. §13 (official spec, warmup evidence)
```

## Status / TODO

- [x] Contract + full test suite green (`forge test`: 33 passed, 0 failed)
- [x] Deploy script validated end-to-end on local anvil (chain 31337)
- [x] ERC-165 Registry probes verified against the live local deployment
- [ ] Live deployment on Atlantic + vault funding (needs a working RPC + deployer key)
- [ ] Step 2 boundary evidence with the A/B/C accounts (needs the organizer's
      "sponsorship ready" email + the reference app address — both still pending)
- [ ] Submission video (< 5 min, narrated) and boundary table with tx hashes

# PharosQuotaGuard — Track 1: Custom `willPay` Policy Contract

A sponsor policy contract for the **Build Gasless on Pharos: Developer Challenge**
(Pharos Atlantic Testnet, chain id 688689, Atlantic v0.19.0; submissions close
19 Dec 2026 23:59 UTC+8). It implements the 8-field
`ISponsor.willPay(PaymentContext)` interface, is wired to `SponsorRegistry` so its
vault can be capped, funded, and exited, and protects a sponsor's quota against
unauthorized use and quota-drain attacks.

> **v2 (2026-12-11):** rewritten after the Pharos team's funding review of the v1
> deployment (`0xcb0E…F6d2`, superseded — see [Live deployment](#live-deployment-atlantic-chain-688689)).
> Three fixes: (1) SponsorRegistry wiring (`setVaultMaxGasPrice`, `fundAndLock`,
> `requestVaultExit`, `claimVaultExit`, `sweep`, `receive()`) so locked PROS can
> never be trapped; (2) `nonReentrant` removed from `willPay` — its shared status
> slot would serialize every sponsored transaction through this payer;
> (3) all block-time reads removed from `willPay` — quota windows are owner-bumped
> **epochs**, so the decision is deterministic between mempool check and block
> execution.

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
   sender + target + selector + epoch + per-sender nonce, signed by `voucherSigner`.
10. **Per-epoch call cap** — the sender's approved-call count this epoch is below
    `maxCallsPerEpoch` (0 disables the cap).
11. **Quota** — per-sender budget for the current epoch not exceeded.

On approval it debits the worst-case reserve from the sender's quota for the current
epoch, increments the sender's call count, consumes the voucher nonce, and emits
`SponsoredApproved(sender, target, selector, reserveWei, remainingQuotaWei, voucherNonce, epoch)`.

All policy rejections **return `false`, never revert** — so a rejected sponsored
transaction can still be included on-chain with status `0` and charged to the sender
(the sender-pays boundary case). The authorization frame is rolled back on rejection,
so no state is written on the reject path: quota, call count, and voucher nonces are
only touched on approve.

The contract also implements `IERC165` exactly as `SponsorRegistry` probes it on
deposit / top-up: `supportsInterface(0x01ffc9a7) == true`,
`supportsInterface(0xffffffff) == false`, `supportsInterface(0x1e0cf379) == true`.

### Deterministic, parallel-friendly `willPay`

Per the starter kit's `docs/SPONSOR_POLICY_NOTES.md`:

- **No block-time reads, no external calls** in `willPay` / `evaluate()` / the
  internal check path (grep-verifiable: zero `block.timestamp` / `block.number` /
  `blockhash` in `src/`). Nodes reach the same decision at mempool check and at
  block execution.
- **Epochs, not time windows.** `epoch` starts at 0 and is only *read* inside
  `willPay`. The owner calls `bumpEpoch()` to reset every sender's quota and call
  count at once (lazily, on each sender's next approval) and to revoke every
  outstanding voucher.
- **Per-sender write slots only.** Approval writes `senderState[sender]` and
  `voucherNonce[sender]` — nothing shared. There is no reentrancy status word and
  no global counter, so Atlantic's parallel scheduler never has to serialize
  sponsored transactions through this payer. (A sender's own transactions are
  already ordered by nonce.) `willPay` needs no reentrancy guard: it makes no
  external calls, so there is nothing to re-enter from.

### SponsorRegistry wiring (vault)

The registry address is an immutable constructor argument (Atlantic:
`0x6971878d08a820dcd2ac83a879752788ade4f6c5`). Owner-only vault functions:

| Function | What it does |
| --- | --- |
| `setVaultMaxGasPrice(priceWei)` | `registry.setMaxGasPrice` — call **before** locking. Raising the cap raises the water level (~205 PROS at 10 gwei, ~45 PROS at 2 gwei). A tx whose `maxFeePerGas` exceeds the cap is rejected by the node before inclusion. |
| `fundAndLock()` payable | `registry.lockFor{value}(address(this))` — locks funds for this payer. |
| `requestVaultExit()` | `registry.withdraw(lockedBalance)` — full exit only; sponsorship stops while pending. |
| `claimVaultExit()` | `registry.claim()` after the registry delay (256 blocks, ~6 min), then sweeps the proceeds to the owner. |
| `sweep(to)` | Sends any native balance held by the contract to `to`. |
| `receive()` | Accepts registry claim proceeds. |
| `lockedBalance()` / `vaultStatus()` | Views: locked balance; `(lockedWei, maxGasPriceWei, pendingExitWei, exitReadyBlock)`. |

## The `willPay` flow

```
0x53 tx ──► node validates funding (vault water level, max gas price)
        ──► node calls willPay(ctx) with msg.sender = sender, depth 1
              ├─ any check fails ──► return false ──► frame rolled back,
              │                       tx may be included (status 0), sender pays gas
              └─ all checks pass ──► debit reserve, count the call, burn voucher nonce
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
    uint256 epoch;      // must equal the current epoch
    uint256 nonce;      // must equal voucherNonce[sender], consumed on approve
    bytes32 r;
    bytes32 s;
    uint8 v;
}
```

Domain: name `PharosQuotaGuard`, version `1`, chain id, this contract.
Type: `Voucher(address sender,address target,bytes4 selector,uint256 epoch,uint256 nonce)`.
The signer is `voucherSigner` (owner-rotatable via `setVoucherSigner`).
Signatures are checked with a low-`s` malleability guard. A voucher is valid only
in the epoch it names — `bumpEpoch()` revokes all outstanding vouchers at once,
with no dependence on block time.

To run allowlist-only (no vouchers), the owner calls `setVouchersRequired(false)`.

## Quickstart — deploy your own guard (5 minutes)

```bash
export PATH="$HOME/.foundry/bin:$PATH"
forge build && forge test        # 47 tests, all passing
DEPLOYER_PK=0x... SENDER=0x... ./script/reproduce.sh --dry-run   # preview
DEPLOYER_PK=0x... SENDER=0x... ./script/reproduce.sh             # deploy + configure
```

`script/reproduce.sh` deploys the guard (owner = voucher signer = deployer),
sets the registry cap (10 gwei), allowlists ReferenceApp `run(uint256)` with a
200,000 gas cap, and grants `SENDER` a 0.02 PROS/epoch quota — the exact
sequence used for the live instance. Then fund the vault via
`SponsorRegistry.lockFor(guard)` and issue EIP-712 vouchers (see
[SUBMISSION_PROOF.md](SUBMISSION_PROOF.md) §7 for the voucher format and a
complete sponsored-send example). All parameters are env-overridable; run
with `--dry-run` to see every command first (keys are masked in the output).

## Build & test

```bash
export PATH="$HOME/.foundry/bin:$PATH"   # forge 1.10.1
forge build
forge test                               # 47 tests, all passing
```

Tests (`test/PharosQuotaGuard.t.sol`, Foundry + forge-std, local accounts only) cover:

- approve path: quota debit math, `SponsoredApproved` event, `evaluate()` preflight,
  immediate second approval (no cooldown)
- every reject path, each with a named test: paused, wrong chain, caller mismatch,
  0/2 calls, contract creation, short calldata, not allowlisted, value too high,
  per-selector gas cap, per-tx reserve cap, missing/malformed voucher, voucher
  sender/target/selector mismatch, voucher from a past/future epoch, bad signature,
  voucher replay, per-epoch call cap, quota exceeded
- epoch rollover (`bumpEpoch()` resets quota and call cap; stale-epoch state reads
  as fresh), call cap disabled at 0
- determinism: the approve/reject decision is unchanged across `vm.warp` (+365 days)
  and `vm.roll` (+100k blocks)
- SponsorRegistry wiring against a mock registry: `setVaultMaxGasPrice` forwarding,
  `fundAndLock` locking for this contract, `requestVaultExit` withdrawing the full
  balance, `claimVaultExit` claiming after the delay and sweeping to the owner,
  `vaultStatus`, `receive()` + `sweep`, every vault function reverting for non-owner,
  zero-registry constructor revert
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
# optional: REGISTRY=0x6971878d08a820dcd2ac83a879752788ade4f6c5 (Atlantic SponsorRegistry)
#           MAX_CALLS_PER_EPOCH=100
#           MAX_RESERVE_PER_TX_WEI=10000000000000000  (0.01 PROS)
#           MAX_VALUE_PER_TX_WEI=0
forge script script/Deploy.s.sol:Deploy \
  --rpc-url https://atlantic.dplabs-internal.com \
  --broadcast --private-key $DEPLOYER_PK
```

Constructor: `(address owner, address voucherSigner, address registry,
uint256 maxCallsPerEpoch, uint256 maxReservePerTxWei, uint256 maxValuePerTxWei)`.

> Note: `forge script --rpc-url https://atlantic.dplabs-internal.com` (dry run)
> fails against the public RPC with `PARAM_VERIFY_ERROR: failed to parse block hash
> or number` — a public-RPC quirk, not a script bug. The proven bypass is
> `cast send --create` with the creation bytecode + ABI-encoded constructor args,
> which skips forge's simulation entirely (see `DEPLOY.md`).

Then, as `GUARD_OWNER`, in this order:

```solidity
guard.setVaultMaxGasPrice(10 gwei);                 // FIRST: sets the water level (~205 PROS)
guard.setAllowed(target, selector, true, gasCap);   // per permitted call
guard.setSenderQuota(sender, quotaWei);              // per funded sender
guard.fundAndLock{value: 205 ether}();               // once funding is in hand
```

(The funder can also lock directly via `SponsorRegistry.lockFor(guard)`; the
Registry probes `supportsInterface(0x1e0cf379)` on deposit, which this contract
satisfies.)

## Live deployment (Atlantic, chain 688689)

### v2 — current

- **Contract:** [`0xa438cebe0dE7ECF6b35766CeddB6235d28578e37`](https://atlantic.pharosscan.xyz/address/0xa438cebe0dE7ECF6b35766CeddB6235d28578e37)
- **Deploy tx:** [`0x22825363c4d8cfa2a40e475bb2ee29e1df63f4508fa4f37cc9ce887af28e9155`](https://atlantic.pharosscan.xyz/tx/0x22825363c4d8cfa2a40e475bb2ee29e1df63f4508fa4f37cc9ce887af28e9155) — block 34392484, 2026-12-11 ~14:34 WIB, gas 3,911,929 @ ~1 gwei (~0.00391 PROS)
- **Constructor:** owner = voucher signer = `0xC925554d4f63495aBc6C9F09d61A64549aC2735E`,
  registry `0x6971878d08a820dcd2ac83a879752788ade4f6c5`, maxCallsPerEpoch 100,
  maxReservePerTx 0.01 PROS, maxValuePerTx 0
- **Configured 2026-12-11 ~14:35 WIB (verified live):**
  `setVaultMaxGasPrice(10 gwei)` — tx [`0xd2d59eb50747faf38492d6bec7bff8eed9c5b5e16020fd81a29fec60be375643`](https://atlantic.pharosscan.xyz/tx/0xd2d59eb50747faf38492d6bec7bff8eed9c5b5e16020fd81a29fec60be375643),
  `maxGasPriceOf(guard)` = 10 gwei on the Registry (water level ~205 PROS);
  ReferenceApp `run(uint256)` allowlisted (selector `0xa444f5e9`, gas cap 200,000) —
  tx [`0x65013972e722a21feba73522ff435a31fcf226d7306a7f53a522e5a110c7e484`](https://atlantic.pharosscan.xyz/tx/0x65013972e722a21feba73522ff435a31fcf226d7306a7f53a522e5a110c7e484),
  `allowed` = true. `supportsInterface(0x1e0cf379)` = true, `0xffffffff` = false.
- **Status:** **FUNDED + LIVE.** The Pharos team verified the three fixes and
  locked **205 PROS** via `SponsorRegistry.lockFor` on 2026-12-12 — tx
  [`0xe5ae8b840777865dbda83304a607fe3fe73b948c1f1c64dc550309a1e170f028`](https://atlantic.pharosscan.xyz/tx/0xe5ae8b840777865dbda83304a607fe3fe73b948c1f1c64dc550309a1e170f028),
  block 34503307 (200 PROS floor at the 10 gwei cap + 5 PROS buffer).
  First live 0x53 sponsored tx through this sponsor, 2026-12-12: sender
  `0xcaa90ec554712a18f5c7169e490f909bed4b77a5` (quota 0.02 PROS/epoch, EIP-712
  voucher) → ReferenceApp `run(1)` — tx
  [`0x603873094b0b2136705ba2405820d950049360582fa5a1dff6a5a789df112f0a`](https://atlantic.pharosscan.xyz/tx/0x603873094b0b2136705ba2405820d950049360582fa5a1dff6a5a789df112f0a),
  block 34504189, gasUsed 134,714 @ 1 gwei; **sender paid 0**, vault settled
  0.000134714 PROS (locked balance 205 → 204.999865286), quota debited the
  worst-case reserve 0.002 PROS, voucher nonce consumed. Boundary evidence:
  the same call without a voucher was rejected (sender paid) — tx
  [`0xb76f4efc3c3dcea46d6d2aa28f972a59cd46435e96a53a00c263b2f9131b2863`](https://atlantic.pharosscan.xyz/tx/0xb76f4efc3c3dcea46d6d2aa28f972a59cd46435e96a53a00c263b2f9131b2863).
  Source verified on atlantic.pharosscan.xyz 2026-12-11 (Exact Match, solc
  v0.8.30, optimization off):
  [contract page](https://atlantic.pharosscan.xyz/address/0xa438cebe0dE7ECF6b35766CeddB6235d28578e37#code).

### v1 — superseded

- **Contract:** [`0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2`](https://atlantic.pharosscan.xyz/address/0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2)
- **Deploy tx:** [`0x38d98adb6276b44fe066bb5af89365e8d95c17504a076797372f157801adad48`](https://atlantic.pharosscan.xyz/tx/0x38d98adb6276b44fe066bb5af89365e8d95c17504a076797372f157801adad48) — block 34278137, 2026-12-10 ~04:58 WIB, gas 3,236,906 @ ~1 gwei (~0.00324 PHRS)
- **Constructor:** owner = voucher signer = `0xC925554d4f63495aBc6C9F09d61A64549aC2735E`, period 86400s, cooldown 60s, maxReservePerTx 0.01 PHRS, maxValuePerTx 0
- **Status:** **superseded, never funded.** The Pharos team's funding review
  (2026-12-11) declined to fund this deployment: it was not wired to
  SponsorRegistry (no `setMaxGasPrice` / `withdraw` / `claim` / `receive()`, so
  locked PROS would have been trapped), `willPay` carried a `nonReentrant` shared
  slot, and it read block time. All three are fixed in v2 (above). The v1
  ReferenceApp allowlist tx
  ([`0x41248491…ca0`](https://atlantic.pharosscan.xyz/tx/0x4124849105b03b32fe017fc14475a36fe766a8206af64f1af2f3ea0b90b25ca0))
  is kept as history only.

## Threat model — quota-drain paths and how the contract closes them

| Attack | How it would drain quota | Mitigation |
| --- | --- | --- |
| **Identity spoofing via `payerData`** | Attacker puts victim's address in `payerData` / `PaymentContext.sender` to spend the victim's quota. | The node derives `ctx.sender` from the tx signature and calls `willPay` with `msg.sender == sender`; the guard requires `msg.sender == ctx.sender`, and the voucher must name the same sender. A spoofed identity cannot pass both. Tested: `test_RejectCallerMismatch`, `test_RejectVoucherWrongSender`. |
| **Selector confusion** | Attacker calls an expensive or dangerous function (e.g. a token transfer) on an allowlisted target by swapping the selector. | Allowlist is `(target, selector)` pairs, not targets; the voucher also binds the exact selector. Unknown selectors reject. Tested: `test_RejectNotAllowlisted`, `test_RejectVoucherWrongTarget`, `test_RejectVoucherWrongSelector`. |
| **Gas-limit inflation** | Attacker sets a huge `gasLimit` so the upfront reserve locks the whole budget (or the whole vault) for one tx. | Per-selector gas caps + a global per-tx reserve cap (`gasLimit * maxFeePerGas`). The reserve is debited up front, so an inflated request fails closed instead of locking the pool. Tested: `test_RejectGasCapExceeded`, `test_RejectReserveCapExceeded`. |
| **Voucher replay** | Attacker re-submits a captured `payerData` voucher to sponsor unlimited txs. | Per-sender voucher nonce, consumed on approve; the voucher also binds target/selector/epoch, and signatures are low-`s` checked. `bumpEpoch()` revokes all outstanding vouchers at once. Tested: `test_RejectVoucherReplay`, `test_RejectVoucherPastEpoch`, `test_RejectVoucherFutureEpoch`, `test_RejectVoucherBadSignature`. |
| **Cross-epoch carry-over** | Attacker spends the full quota at the end of one epoch and again at the start of the next, or exploits stale state to double-spend. | Spending is keyed by the epoch stored in `senderState[sender]`; a stale epoch counts as zero consumed and resets atomically with the next debit. No carry-over of unused quota, no double-counting. Tested: `test_EpochBump_ResetsQuota`, `test_StaleEpochState_ReadsAsFresh`. |
| **Concurrent requests racing one slot** | Two txs from the same sender in flight both read the same remaining quota and both approve, overspending the budget. | The debit happens inside `willPay` during block validation, sequentially per tx in block order — the second tx sees the first tx's debit. A sender's own txs are nonce-ordered, and all writes are per-sender slots, so different senders never contend. Note: this is a protocol-ordering property, not a lock — the guard relies on the node calling `willPay` once per tx in order. |
| **Reentrancy into `willPay`** | A malicious sender contract re-enters `willPay` mid-authorization to double-debit or bypass checks. | `willPay` makes **no external calls**, so there is nothing to re-enter from; the node calls it at depth 1 with the sender as caller. (v1 carried a `nonReentrant` guard; it was removed in v2 because its shared status slot would serialize all sponsored txs through this payer under Atlantic's parallel scheduler — see `SPONSOR_POLICY_NOTES.md`.) Vault functions do call the registry, but they are owner-only and outside the authorization path. |
| **Value extraction** | Attacker sponsors a tx that moves PROS out of the sender (or payer) to themselves. | `maxValuePerTx` defaults to 0 — value-bearing calls reject unless the owner explicitly raises the cap. The payer never funds `value`, only gas. Tested: `test_RejectValueTooHigh`, `test_ValueAllowed_WhenMaxValueRaised`. |
| **Contract-creation smuggling** | Attacker sponsors deployment of an arbitrary contract on the sponsor's budget. | `to == address(0)` rejects. Tested: `test_RejectCreation`. |
| **Chain replay** | A voucher / sponsored tx crafted for another chain is replayed on Atlantic. | `ctx.chainId` must equal `block.chainid`, and the EIP-712 domain binds chain id + this contract address. Tested: `test_RejectWrongChain`. |
| **Trapped vault funds** | PROS locked for a payer that cannot set its gas-price cap or exit is unusable forever (the v1 defect). | Full SponsorRegistry wiring: `setVaultMaxGasPrice`, `fundAndLock`, `requestVaultExit`, `claimVaultExit`, `sweep`, `receive()`. Tested against a mock registry: `test_Registry_*`, `test_Receive_AcceptsPlainTransfer_AndSweep`. |
| **Admin / signer compromise** | Owner or voucher signer key leaks → attacker allowlists anything or mints vouchers. | Single-owner admin (transferable); signer is rotatable without redeploying (`setVoucherSigner`). Pause is a one-call circuit breaker. Key hygiene is out of scope for the contract — see Security. |

### Residual risks (not closed by this contract)

- **Body revert after approval still burns quota.** Per the protocol, an approved
  `willPay` commits its writes even if the tx body reverts, and the payer still owes
  `gasUsed * effectiveGasPrice`. The guard debits the worst-case reserve on approval
  and does not refund — that is the intended behavior, but a target that always
  reverts is a quota sink. Mitigate by allowlisting only audited targets.
- **Vault funding is separate.** The guard enforces *policy*; the `SponsorRegistry`
  vault must actually hold funds above the water level for the chosen gas-price cap
  (~205 PROS at 10 gwei). An empty or under-water vault makes every sponsored tx
  invalid at the node, regardless of this contract.
- **Epochs are owner-bumped.** Quotas and call counts reset only when the owner calls
  `bumpEpoch()`; if the owner never bumps, exhausted senders stay exhausted. That is
  the price of a deterministic `willPay` (no block-time reads) — bump on whatever
  cadence the sponsorship program wants (e.g. daily, via a keeper).
- **Call-cap granularity is per-sender, not global.** A sybil with many funded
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
  PharosQuotaGuard.sol      # the sponsor policy contract (v2: registry-wired, epoch quotas)
  interfaces/ISponsor.sol   # official 8-field PaymentContext / willPay + ISponsorRegistry
test/
  PharosQuotaGuard.t.sol    # 47 Foundry tests + MockTarget + MockSponsorRegistry
script/
  Deploy.s.sol              # deployment (env-var configured, no keys in repo)
RESEARCH.md                 # protocol research incl. §13 (official spec, warmup evidence)
```

## Status / TODO

- [x] Contract + full test suite green (`forge test`: 47 passed, 0 failed)
- [x] Step 2 boundary exercises against ChallengeSponsor (both katas `allPassed`;
      B control `0x9888a126…b6de`)
- [x] v1 deployed on Atlantic (superseded — see above; never funded)
- [x] v2 redeploy on Atlantic + `setVaultMaxGasPrice(10 gwei)` + allowlist/quotas
- [x] Source verification on atlantic.pharosscan.xyz (Exact Match, 2026-12-11)
- [x] Reply to the Pharos team with the v2 address (sent 2026-12-11)
- [x] Vault funding: 205 PROS locked by the Pharos team (2026-12-12)
- [x] Live sponsored tx through the guard + rejection boundary (2026-12-12)
- [x] Boundary table with tx hashes — see [SUBMISSION_PROOF.md](SUBMISSION_PROOF.md)
- [ ] Submission video (< 5 min, narrated) and form
      (submissions close 19 Dec 2026 23:59 UTC+8)

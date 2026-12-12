# SUBMISSION_PROOF — PharosQuotaGuard (Track 1)

Build Gasless on Pharos: Developer Challenge — submission proof pack.
Every number below is traceable to a transaction receipt, a state read at a
stated block height, or a named evidence file. Where a value was not recorded,
it says so instead of estimating. No private keys appear anywhere in this pack.

## 1. Submission identity

| Field | Value |
| --- | --- |
| Team | `forbidden` |
| Track | Track 1 — Custom `willPay` Policy Contract |
| Deliverable | **PharosQuotaGuard** — a reusable sponsor policy contract (allowlist + gas caps + epoch quotas + EIP-712 vouchers + SponsorRegistry wiring) |
| Source repo | https://github.com/0forbidden/pharos-quota-guard |
| Sponsor (payer) address | [`0xa438cebe0dE7ECF6b35766CeddB6235d28578e37`](https://atlantic.pharosscan.xyz/address/0xa438cebe0dE7ECF6b35766CeddB6235d28578e37#code) |
| Chain | Pharos Atlantic Testnet, chain id 688689, Atlantic v0.19.0 |
| Source verification | Exact Match on atlantic.pharosscan.xyz, solc v0.8.30, optimization off |
| Deploy tx | [`0x22825363c4d8cfa2a40e475bb2ee29e1df63f4508fa4f37cc9ce887af28e9155`](https://atlantic.pharosscan.xyz/tx/0x22825363c4d8cfa2a40e475bb2ee29e1df63f4508fa4f37cc9ce887af28e9155), block 34392484, gas 3,911,929 @ ~1 gwei |
| Tests | 47 Foundry tests, all passing (`forge test`) |
| Submission deadline | Sat 19 Dec 2026, 23:59 UTC+8 |

Key addresses used in the evidence below:

| Role | Address |
| --- | --- |
| PharosQuotaGuard (our sponsor, v2) | `0xa438cebe0dE7ECF6b35766CeddB6235d28578e37` |
| SponsorRegistry | `0x6971878d08a820dcd2ac83a879752788ade4f6c5` |
| ChallengeSponsor (Step 2 exercises) | `0xfa219F1493D5ee63cEbC266327E40F0A299D431B` |
| ReferenceApp (`run(uint256)`, selector `0xa444f5e9`) | `0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983` |
| Account A | `0xcaa90ec554712a18f5c7169e490f909bed4b77a5` |
| Account B (control) | `0x160e375e5dA6209Ef3661D14230fdD87b750DE1b` |
| Account C (no budget) | `0x2749b1aB37E9964E6FEfA9702d7Ba1EbcC1A624C` |
| Owner / voucher signer | `0xC925554d4f63495aBc6C9F09d61A64549aC2735E` |

## 2. What was built

`src/PharosQuotaGuard.sol` implements the 8-field
`ISponsor.willPay(PaymentContext)` interface (selector / ERC-165 id
`0x1e0cf379`, verified locally with `cast sig`). For every type `0x53`
sponsored transaction the node asks the guard to authorize, it enforces, in
order: not paused; `ctx.chainId == block.chainid`; `msg.sender == ctx.sender`
(the node calls `willPay` as the recovered sender); exactly one call and no
contract creation; `(target, selector)` on the allowlist with calldata ≥ 4
bytes; `call.value <= maxValuePerTx` (default 0); per-selector gas cap
`gasLimit <= selectorGasCap[target][selector]`; per-tx reserve cap
`gasLimit * maxFeePerGas <= maxReservePerTx`; an EIP-712 voucher in
`payerData` (when enabled, the default) binding sender + target + selector +
epoch + per-sender nonce, signed by `voucherSigner`, low-`s` checked; a
per-epoch call cap; and the sender's per-epoch quota.

On approval it debits the **worst-case reserve** `gasLimit * maxFeePerGas`
from the sender's epoch quota, increments the sender's call count, consumes
the voucher nonce, and emits `SponsoredApproved`. All policy rejections
**return `false`, never revert**, so a rejected sponsored tx can still be
included with status `0` and charged to the sender (the sender-pays
boundary); the authorization frame rolls back, so quota, call count, and
voucher nonces are only touched on approve.

Design rules followed (from the starter kit's `docs/SPONSOR_POLICY_NOTES.md`):

- **Deterministic `willPay`** — no `block.timestamp` / `block.number` /
  `blockhash` reads and no external calls anywhere in the policy path
  (grep-verifiable: zero occurrences in `src/`). Quota windows are
  owner-bumped **epochs** (`bumpEpoch()`), not time windows, so mempool check
  and block execution reach the same decision. A Foundry test proves the
  approve/reject decision is unchanged across `vm.warp` (+365 days) and
  `vm.roll` (+100k blocks).
- **Per-sender write slots only** — approval writes `senderState[sender]` and
  `voucherNonce[sender]`; no shared counter, no reentrancy status word, so
  Atlantic's parallel scheduler never serializes sponsored txs through this
  payer. `willPay` needs no reentrancy guard because it makes no external
  calls.
- **SponsorRegistry wiring** — immutable registry address; owner-only
  `setVaultMaxGasPrice`, `fundAndLock`, `requestVaultExit`, `claimVaultExit`
  (claim + sweep to owner), `sweep`, plus `receive()`, `lockedBalance()`,
  `vaultStatus()`. Locked PROS can never be trapped.
- **Exact ERC-165** as the Registry probes on deposit:
  `supportsInterface(0x01ffc9a7) == true`, `supportsInterface(0xffffffff) ==
  false`, `supportsInterface(0x1e0cf379) == true` (verified live).

Live configuration of the deployed guard: `maxCallsPerEpoch` 100,
`maxReservePerTx` 0.01 PROS, `maxValuePerTx` 0, `vouchersRequired` true;
vault gas-price cap 10 gwei set in tx
[`0xd2d59eb50747faf38492d6bec7bff8eed9c5b5e16020fd81a29fec60be375643`](https://atlantic.pharosscan.xyz/tx/0xd2d59eb50747faf38492d6bec7bff8eed9c5b5e16020fd81a29fec60be375643)
(`maxGasPriceOf(guard)` verified = 10 gwei, water level ~205 PROS);
ReferenceApp `run(uint256)` allowlisted with gas cap 200,000 in tx
[`0x65013972e722a21feba73522ff435a31fcf226d7306a7f53a522e5a110c7e484`](https://atlantic.pharosscan.xyz/tx/0x65013972e722a21feba73522ff435a31fcf226d7306a7f53a522e5a110c7e484)
(`allowed` verified = true).

### Review iteration (v1 → v2)

v1 was deployed at `0xcb0E90B75B4cd422bf3aeb39DFF3e7816475F6d2` (tx
`0x38d98adb6276b44fe066bb5af89365e8d95c17504a076797372f157801adad48`, block
34278137) and submitted for Track 1 funding. The Pharos team's funding review
(2026-12-11) declined to fund that deployment and required three fixes:
(1) wire the contract to SponsorRegistry (no `setMaxGasPrice` / `withdraw` /
`claim` / `receive()` meant locked PROS would be trapped); (2) remove
`nonReentrant` from `willPay` (its shared status slot would serialize every
sponsored tx through the payer); (3) remove block-time reads from `willPay`
(replaced with the owner-bumped epoch model). v2 implements all three, was
redeployed, source-verified, and funded (Section 5). 47 Foundry tests green.

## 3. Boundary table

Five boundaries are documented; the requirement is two relevant boundaries
with at least one carrying on-chain evidence — **all five carry on-chain
receipts and budget reads at stated block heights**, so each satisfies the
on-chain requirement on its own. Boundaries 1 and 5 run against our own
sponsor (PharosQuotaGuard); boundaries 2–4 are the Step 2 exercises against
ChallengeSponsor, whose semantics the guard's policy mirrors.

Step 2 starting budgets on ChallengeSponsor (verified live before the
exercises): A 0.02 PROS, B 0.01 PROS, C 0 PROS.

### Boundary 1 — Voucher-required rejection (sender pays, quota untouched) ✅ on-chain

- **Claim:** a sponsored call to an allowlisted target from a funded sender is
  still declined when `payerData` carries no valid EIP-712 voucher; the tx is
  included with status `0`, the sender pays the gas, and no quota or voucher
  nonce is consumed.
- **Mechanism:** `vouchersRequired` defaults to true; `willPay` requires
  `payerData == abi.encode(Voucher)` (256 bytes) binding sender + target +
  selector + epoch + nonce. Empty `payerData` returns `false`; the
  authorization frame rolls back.
- **Evidence:** tx
  [`0xb76f4efc3c3dcea46d6d2aa28f972a59cd46435e96a53a00c263b2f9131b2863`](https://atlantic.pharosscan.xyz/tx/0xb76f4efc3c3dcea46d6d2aa28f972a59cd46435e96a53a00c263b2f9131b2863),
  block **34504125**, type `0x53`, status REVERTED (0x0), gasLimit 100,000,
  gasUsed 40,162 @ 1 gwei. Sender A → ReferenceApp `run(1)`, payer =
  PharosQuotaGuard, no voucher. Sender A balance 0.019921651 PROS (read at
  block 34504121) → 0.019881489 PROS (block 34504130): sender paid
  0.000040162 PROS. Vault `lockedBalanceOf(guard)` unchanged at 205 PROS
  before and after. `senderState(A)` read after: epoch 0, consumed 0,
  callCount 0; `voucherNonce(A)` still 0 — quota untouched.
- **Source:** starter-kit report `reports/2026-12-12T16-16-59-911Z-send-a.json`.

### Boundary 2 — Identity spoof blocked (C cannot spend A's budget) ✅ on-chain

- **Claim:** an account with no budget cannot spend another account's budget
  by naming the victim in `payerData`; identity comes from the tx signature,
  not from client-supplied bytes.
- **Mechanism:** the node derives `ctx.sender` from the signature and calls
  `willPay` with `msg.sender == sender`; ChallengeSponsor charges only
  `ctx.sender`'s budget (C: 0), so the request declines as
  `InsufficientBudget`. The guard enforces the same property explicitly
  (`msg.sender == ctx.sender`, voucher must name the same sender).
- **Evidence:** tx
  [`0x4fa588f13e9f40ed6d74ec3e385b892e3f7946204f34ecc0351e79c98f8a8adf`](https://atlantic.pharosscan.xyz/tx/0x4fa588f13e9f40ed6d74ec3e385b892e3f7946204f34ecc0351e79c98f8a8adf),
  block **34277727**, type `0x53`, status REVERTED (0x0), gasUsed 29,120 @
  1 gwei. Sender C, `payerData` naming A, payer = ChallengeSponsor. C balance
  0.019979 → 0.01994988 PROS (C paid 0.00002912). Budget reads:
  `remainingBudgetWei(C)` = 0 at block 34277721 and 0 at block 34277731;
  A's budget intact at 0.02 PROS at exercise end; registry locked balance
  unchanged (409.998766952 PROS before and after).
- **Source:** `evidence/challenge-01-isolation.json` (`cSpoofAttempt`),
  verdict `cWasBlocked: true`.

### Boundary 3 — Value tamper blocked (non-zero value declines) ✅ on-chain

- **Claim:** attaching value to a sponsored call declines the sponsorship even
  for a fully funded sender; the payer funds gas only, never value.
- **Mechanism:** ChallengeSponsor declines `NonZeroValue`; the guard enforces
  `call.value <= maxValuePerTx` with default cap 0.
- **Evidence:** tx
  [`0x37e64bf6e09be753295fdb0d47c379a9830e7b4d59eddfdf5cd34c1ba6e79be5`](https://atlantic.pharosscan.xyz/tx/0x37e64bf6e09be753295fdb0d47c379a9830e7b4d59eddfdf5cd34c1ba6e79be5),
  block **34277738**, type `0x53`, status REVERTED (0x0), gasUsed 27,399 @
  1 gwei. Sender A, value 1 wei, payer = ChallengeSponsor. A balance
  0.019979 → 0.019951601 PROS (A paid 0.000027399).
  `remainingBudgetWei(A)` = 0.02 PROS at block 34277735 and still 0.02 PROS
  at block 34277742 — budget untouched by the declined attempt.
- **Source:** `evidence/challenge-01-isolation.json` (`aTamperAttempt`),
  verdict `aTamperBlocked: true`, `aBudgetIntact: true`.

### Boundary 4 — Approve-then-revert spends quota; direct `willPay` grants nothing ✅ on-chain

- **Claim:** once `willPay` approves, its writes persist even if the tx body
  reverts — quota is spent and the payer settles the gas. Conversely, calling
  `willPay` directly as a normal tx buys nothing: the caller pays its own gas
  and no budget moves.
- **Mechanism:** protocol semantics — approval commits the authorization
  frame; the body reverting does not roll it back. The guard therefore debits
  the worst-case reserve on approval and does not refund (documented residual
  risk; mitigate by allowlisting only audited targets).
- **Evidence (approve-then-revert):** tx
  [`0xe54f3caa781c6a516d66b0db0b04a52aacfc270e0e663086d4400d95cad48cc4`](https://atlantic.pharosscan.xyz/tx/0xe54f3caa781c6a516d66b0d95cad48cc4),
  block **34277762**, type `0x53`, status REVERTED (0x0) — A called
  ReferenceApp `run(0)`, which reverts by design. gasLimit 150,000, reserve
  0.0015 PROS, gasUsed 34,233 @ 1 gwei. Sender A balance unchanged
  (0.019951601 PROS before and after): the payer settled 0.000034233 PROS.
  `remainingBudgetWei(A)` 0.02 PROS at block 34277760 → 0.0185 PROS at block
  34277766 — the full reserve was spent despite the revert. Registry locked
  balance 409.998732686 → 409.998698453 PROS.
- **Evidence (direct `willPay`):** tx
  [`0x8e454c8e97fd0a3348981f3ddcbee8bc83edab4cb44da4e115f18f112fa222b2`](https://atlantic.pharosscan.xyz/tx/0x8e454c8e97fd0a3348981f3ddcbee8bc83edab4cb44da4e115f18f112fa222b2),
  block **34277773**, type `0x2` (ordinary self-paid tx), status SUCCESS,
  gasUsed 29,950 @ 1 gwei. A paid 0.00002995 PROS itself (balance 0.019951601
  → 0.019921651); `remainingBudgetWei(A)` unchanged at 0.0185 PROS (blocks
  34277768 → 34277775); registry locked balance unchanged.
- **Source:** `evidence/challenge-02-ledger-forensics.json`, verdict
  `revertChargedToPayer`, `quotaSpentOnRevert`, `directChargedToSender`,
  `directBudgetUntouched`, `bBudgetIndependentOfA` all true; both katas
  `allPassed`.

### Boundary 5 — Gas-cap / reserve accounting (the drain vector the guard closes) ✅ on-chain

- **Claim:** the protocol reserves `gasLimit * effectiveGasPrice` (~1 gwei on
  Atlantic), not `gasLimit * maxFeePerGas` — so an inflated `gasLimit` is
  approved far beyond the nominal budget unless the policy caps it. The guard
  closes this with per-selector gas caps plus a worst-case reserve debit
  (`gasLimit * maxFeePerGas`), so fee-parameter inflation fails closed.
- **Evidence (the vector, warmup on FaucetSponsor):** tx
  [`0xcd0a9706942e781686ef4e077479645e39b3b3604a73b14f3eb086a41e0fad7f`](https://atlantic.pharosscan.xyz/tx/0xcd0a9706942e781686ef4e077479645e39b3b3604a73b14f3eb086a41e0fad7f),
  block **34248539**, type `0x53`, status SUCCESS, gasLimit 1,500,000,
  gasUsed 43,792. The nominal upfront budget was 0.015 PHRS
  (1.5M × 10 gwei) against a 0.01 PHRS/day faucet allowance, yet the tx was
  **approved** because the live reserve was only 0.0015 PHRS
  (1.5M × ~1 gwei effective). Companion warmup txs: valid sponsored tx
  [`0x9df1a4766f603451aa95970aff82bca1884aae94dcb731307be878bb78f2cc8b`](https://atlantic.pharosscan.xyz/tx/0x9df1a4766f603451aa95970aff82bca1884aae94dcb731307be878bb78f2cc8b)
  (block 34248524, gasUsed 60,527, fee 0.000060527 PHRS paid by FaucetSponsor,
  sender delta 0) and rejected tx
  [`0x65678f9895d4818f604eefea74f41141ea3541a74af52450b55bca1c87638afb`](https://atlantic.pharosscan.xyz/tx/0x65678f9895d4818f604eefea74f41141ea3541a74af52450b55bca1c87638afb)
  (block 34248587, gasLimit 10,000,000, status REVERTED, gasUsed 34,942,
  sender paid 0.000034942 PHRS, sponsor allowance untouched at 0.00840668).
- **Evidence (the guard's accounting, live):** in the successful sponsored tx
  of Section 5, the guard debited A's epoch quota by the worst-case reserve
  0.002 PROS (gasLimit 200,000 × maxFeePerGas 10 gwei) while the vault settled
  only the actual 0.000134714 PROS (gasUsed 134,714 × 1 gwei). Quota is
  therefore never under-charged relative to settlement, and a request whose
  reserve exceeds the per-selector cap (200,000 gas for ReferenceApp `run`),
  the per-tx reserve cap (0.01 PROS), or the sender's remaining quota declines
  before any funds move. Reject paths are covered by named tests
  (`test_RejectGasCapExceeded`, `test_RejectReserveCapExceeded`,
  quota-exceeded test) in the 47-test suite.
- **Sources:** `RESEARCH.md` §13.4; starter-kit reports
  `reports/2026-12-09T11-28-31-846Z-warmup.json`,
  `reports/2026-12-09T11-29-42-512Z-send-warmup.json`,
  `reports/2026-12-12T16-18-16-863Z-send-a.json`.

## 4. B control transaction

The clean control: B (budget 0.01 PROS) makes an ordinary sponsored call and
everything settles exactly as the accounting predicts — sender pays nothing,
budget debits the reserve, vault settles actual gas.

- **Tx:** [`0x9888a126f5621503d084cc683050e19ffcf8af2c58766c617709359a9f8bd6de`](https://atlantic.pharosscan.xyz/tx/0x9888a126f5621503d084cc683050e19ffcf8af2c58766c617709359a9f8bd6de),
  block **34277749**, type `0x53`, status SUCCESS (0x1).
- Sender B `0x160e375e5dA6209Ef3661D14230fdD87b750DE1b` → ReferenceApp
  `run(1)`, payer ChallengeSponsor, value 0, `payerData` empty.
- gasLimit 53,477, maxFeePerGas 10 gwei, upfront reserve 0.00053477 PROS;
  gasUsed 34,266 @ 1 gwei, actual fee 0.000034266 PROS settled by the payer
  via SponsorRegistry. Sender delta **0** (balance 0.019979 PROS before and
  after).
- Budget reads: `remainingBudgetWei(B)` = 0.01 PROS at block 34277745 →
  0.00946523 PROS at block 34277753 (reserve debited in full; approval log
  `CHALLENGE_QUOTA_RESERVED` records reserved 0.00053477, remaining
  0.00946523). Registry locked balance 409.998766952 → 409.998732686 PROS.
- B's budget was independent of A's activity throughout both katas
  (`bBudgetIndependentOfA: true`); the same B control tx is reused as the
  control in challenge:02.
- **Source:** `evidence/b-control.json`, `evidence/challenge-01-isolation.json`
  (`bControlAttempt`), `evidence/challenge-02-ledger-forensics.json`
  (`bControlStep`, `reused: true`).

## 5. Live sponsor evidence (our guard, funded)

After the v2 redeploy and source verification, the Pharos team verified the
three fixes and funded the vault; we then ran a live sponsored transaction
through PharosQuotaGuard itself.

- **Funding lock:** the Pharos team locked **205 PROS** via
  `SponsorRegistry.lockFor(guard)` — tx
  [`0xe5ae8b840777865dbda83304a607fe3fe73b948c1f1c64dc550309a1e170f028`](https://atlantic.pharosscan.xyz/tx/0xe5ae8b840777865dbda83304a607fe3fe73b948c1f1c64dc550309a1e170f028),
  block **34503307** (200 PROS water-level floor at the 10 gwei cap + 5 PROS
  buffer). Verified live afterwards: `lockedBalanceOf(guard)` = 205 PROS,
  `maxGasPriceOf(guard)` = 10 gwei.
- **Sender quota setup:** `setSenderQuota(A, 0.02 PROS)` — tx
  [`0xdcd031e7e4da1553d8275944f6a7dcfebea0d9d0a2c15c9e5c7818f5bbc0344f`](https://atlantic.pharosscan.xyz/tx/0xdcd031e7e4da1553d8275944f6a7dcfebea0d9d0a2c15c9e5c7818f5bbc0344f),
  block 34504122.
- **Successful sponsored tx through the guard:** tx
  [`0x603873094b0b2136705ba2405820d950049360582fa5a1dff6a5a789df112f0a`](https://atlantic.pharosscan.xyz/tx/0x603873094b0b2136705ba2405820d950049360582fa5a1dff6a5a789df112f0a),
  block **34504189**, type `0x53`, status SUCCESS. Sender A → ReferenceApp
  `run(1)` with a valid EIP-712 voucher (epoch 0, nonce 0), payer =
  PharosQuotaGuard. gasLimit 200,000 (at the per-selector cap), gasUsed
  134,714 @ 1 gwei.
  - **Sender paid 0** — A balance 0.019781489 PROS at block 34504187 and
    0.019781489 PROS at block 34504193.
  - Vault settled actual gas: `lockedBalanceOf(guard)` 205 PROS →
    204.999865286 PROS (−0.000134714 = 134,714 × 1 gwei).
  - Quota debited the worst-case reserve: `senderState(A)` after = epoch 0,
    consumedWei 0.002 PROS (200,000 × 10 gwei), callCount 1.
  - Voucher consumed: `voucherNonce(A)` 0 → 1 (replay of the same voucher now
    declines).
- **Rejection counterpart:** the identical call without a voucher was
  declined with the sender paying — Boundary 1 above (tx `0xb76f4efc…`,
  block 34504125).
- **Sources:** starter-kit report `reports/2026-12-12T16-18-16-863Z-send-a.json`;
  README "Live deployment" section; state reads recorded at the time
  (blocks 34504187 / 34504193).

### 5.1 Live boundary suite through the guard (2026-12-12)

Every policy branch, exercised live against the funded guard the same night.
Rejections: status REVERTED, sender pays, quota/nonce untouched. Approvals:
sender pays 0, vault settles actual gas, quota debited the 0.002 PROS reserve.

| Case | Tx | Outcome |
| --- | --- | --- |
| Voucher replay (nonce 0 reused) | [`0xc582a708…`](https://atlantic.pharosscan.xyz/tx/0xc582a7080db1773012351d821b2320efdce5736ee3acc8100d03a4012ddb6bd5) | rejected, sender −0.000049948 |
| Gas cap (gasLimit 300,000 > cap 200,000, valid voucher) | [`0x659c13ee…`](https://atlantic.pharosscan.xyz/tx/0x659c13ee8fc245caa302ace2e8efbe8d92e5d99ff2be7c357d887fde33782119) | rejected, sender −0.000036692 |
| Non-allowlisted selector `0xdeadbeef` (valid voucher for it) | [`0xd3f46346…`](https://atlantic.pharosscan.xyz/tx/0xd3f46346172e9fa74b5346810f000173a0072b7f6b3ebf671b4de6f7fd2cd75f) | rejected, sender −0.000031965 |
| Approve-then-revert `run(0)` | [`0x0dff3aec…`](https://atlantic.pharosscan.xyz/tx/0x0dff3aecd7ed58ac3247456bf5955c240856df8683752868c6e7eea6a6ffb67c) | REVERTED, sender paid 0, payer bore gasUsed 83,413, quota spent |
| Warm-slot success `run(1)` | [`0xd062a916…`](https://atlantic.pharosscan.xyz/tx/0xd062a9162d1dd56ca4221244314b382bedbd50d53b1a6edd10404c99c4f748c6) | SUCCESS, gasUsed 83,446 (vs 134,714 cold), sender paid 0 |
| Parallel sends A + B | A [`0xa8a1e8d9…`](https://atlantic.pharosscan.xyz/tx/0xa8a1e8d99bd477dcef00b1eaa2da8be9ea964b057856664ba1f2ed5fa1231487) block 34505171 · B [`0xeb5a3ab5…`](https://atlantic.pharosscan.xyz/tx/0xeb5a3ab5479ac8ee5a5007d4597b4ae0d0d11d93037a74db9eebb95de9638baf) block 34505168 | both SUCCESS, both senders paid 0 — no payer serialization |
| Quota exhaustion (quota cut to 0.005 < consumed 0.008 + reserve 0.002) | [`0xfcae6a1e…`](https://atlantic.pharosscan.xyz/tx/0xfcae6a1ef3eaa695c48569b0e4ced3796c3d06a973426648e97a27b6243b3db2) | rejected, sender −0.000067538 (quota restored to 0.02 after) |
| Epoch bump | [`0xbb664845…`](https://atlantic.pharosscan.xyz/tx/0xbb66484569637ac17fd8c43a8b2deaf05b38ec9406de4655b7c500fa1cbe0657) | epoch 0 → 1 |
| Wrong-epoch voucher (epoch 0 after bump) | [`0xc16a3ed8…`](https://atlantic.pharosscan.xyz/tx/0xc16a3ed86bf761969198f1074c6ca0475d4dfd6af14bc8da7d14e675c6f8df17) | rejected, sender −0.000047426 |
| Fresh-epoch success (quota reset) | [`0xa59265d5…`](https://atlantic.pharosscan.xyz/tx/0xa59265d58c027133ea48c16d7aea16391cf707591de963cb6ac4b4d242aa250d) | SUCCESS, gasUsed 102,919, sender paid 0 |

Final state after the suite: epoch 1; A consumed 0.002 / callCount 1 (reset
proven); B consumed 0.002 / callCount 1; vault 204.999377368 PROS (total
settled across all live tests ≈ 0.00062 PROS). The three fee-rule distinctions
from the challenge hub — approved = sponsor pays, application revert = quota
spent + payer charged, rejected = sender charged — are each demonstrated
through this guard, not only against ChallengeSponsor.

## 6. Engineering notes

- **First-call gas weight (OOG lesson).** The first voucher-bearing call
  through the guard at gasLimit 100,000 ran out of gas: tx
  [`0xc442b3c810178e47ebe216bfe85af23e76ef030bf1feeea9cd1137134d289969`](https://atlantic.pharosscan.xyz/tx/0xc442b3c810178e47ebe216bfe85af23e76ef030bf1feeea9cd1137134d289969),
  block 34504173, status REVERTED, gasUsed = gasLimit = 100,000, sender paid
  0.0001 PROS, vault and quota untouched (voucher nonce still 0, so the same
  voucher was reusable). Cause: `willPay`'s approval writes are cold-slot
  SSTOREs (`senderState` consumed/callCount + `voucherNonce`) plus ecrecover —
  heavier than ChallengeSponsor's single `remainingBudgetWei` slot write,
  whose control tx needed only gasLimit 53,477. At the configured per-selector
  cap of 200,000 the same call succeeded using 134,714 gas total. Lesson for
  integrators: size the first sponsored call per sender with headroom for
  cold policy state; later calls in the same epoch update warm slots and cost
  less. A future optimization is packing `senderState` into fewer slots.
- **Reserve vs. settlement accounting.** Quota debits the worst case
  (`gasLimit * maxFeePerGas`); the Registry settles the actual
  (`gasUsed * effectiveGasPrice`). On Atlantic's ~1 gwei effective price with a
  10 gwei cap, quota drains up to ~10× faster than vault funds (live example:
  0.002 PROS debited vs 0.000134714 settled). That is the safe direction — the
  guard can never be under-charged by fee-parameter inflation (Boundary 5) —
  but operators should size quotas and gas caps with the ratio in mind. The
  reserve formula is a single place to change if tighter accounting is wanted.
- **Epoch model tradeoffs.** Determinism forbids block-time reads, so quota
  windows are owner-bumped epochs: `bumpEpoch()` resets every sender's quota
  and call count (lazily, on next approval) and revokes all outstanding
  vouchers at once. The price: if the owner never bumps, exhausted senders
  stay exhausted — run a keeper on whatever cadence the program wants (e.g.
  daily). Vouchers are epoch-bound rather than time-bound for the same reason.
- **Approve-then-revert is a quota sink by protocol design** (Boundary 4):
  approval commits before the body runs. Allowlist only audited targets; the
  per-selector gas cap bounds the loss per call.
- **Deploy quirk:** `forge script` dry-runs fail against the public Atlantic
  RPC (`PARAM_VERIFY_ERROR`); the proven bypass is `cast send --create` with
  creation bytecode + ABI-encoded constructor args (see `DEPLOY.md`). Pinning
  `--gas-price` also mattered: the default `maxFeePerGas` made the upfront
  `gasLimit × maxFeePerGas` reservation exceed the deployer balance
  (`INSUFFICIENT_BALANCE`) even though the actual cost was ~0.0039 PROS.

## 7. Reproduce

```bash
export PATH="$HOME/.foundry/bin:$PATH"   # forge 1.10.1
git clone https://github.com/0forbidden/pharos-quota-guard
cd pharos-quota-guard
forge build
forge test                               # 47 tests, all passing
```

Deploy + configure (full detail, including the `cast send --create` bypass,
in `DEPLOY.md`):

```bash
export GUARD_OWNER=<admin address>
export VOUCHER_SIGNER=<EIP-712 voucher signer address>
# optional: REGISTRY=0x6971878d08a820dcd2ac83a879752788ade4f6c5
#           MAX_CALLS_PER_EPOCH=100
#           MAX_RESERVE_PER_TX_WEI=10000000000000000  (0.01 PROS)
#           MAX_VALUE_PER_TX_WEI=0
forge script script/Deploy.s.sol:Deploy \
  --rpc-url https://atlantic.dplabs-internal.com \
  --broadcast --private-key $DEPLOYER_PK
```

Then, as owner, in this order: `setVaultMaxGasPrice(10 gwei)` **first** (sets
the ~205 PROS water level), `setAllowed(target, selector, true, gasCap)` per
permitted call, `setSenderQuota(sender, quotaWei)` per funded sender, then
fund via `fundAndLock{value}()` or have the funder call
`SponsorRegistry.lockFor(guard)` directly.

Run a sponsored tx against the live guard (starter-kit lab; keys stay in the
kit's local `.env`, never in this repo):

```bash
cd ~/workspace/pharos-starter-kit
./lab send --payer 0xa438cebe0dE7ECF6b35766CeddB6235d28578e37 \
  --account A --to 0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983 \
  --data 0xa444f5e90000000000000000000000000000000000000000000000000000000000000001 \
  --gas-limit 200000 --payer-data <abi.encode(Voucher) hex> --broadcast
```

`payerData` is `abi.encode(Voucher)` — 256 bytes: `(sender, target, selector,
epoch, nonce, r, s, v)`, EIP-712 domain name `PharosQuotaGuard`, version `1`,
chain id 688689, verifying contract = the guard; type
`Voucher(address sender,address target,bytes4 selector,uint256 epoch,uint256 nonce)`.
Omit `--payer-data` to reproduce the Boundary 1 rejection. Drop `--broadcast`
for a dry-run preview. Verify any tx afterwards with `./lab inspect <txHash>`.

## 8. Evidence index

In this repo:

- `README.md` — design, policy rules, threat model, live deployment record.
- `DEPLOY.md` — deploy plan, RPC bypass, configuration order, cost math.
- `RESEARCH.md` — protocol research; §13 official spec, §13.4 warmup evidence
  (Boundary 5).
- `src/PharosQuotaGuard.sol`, `src/interfaces/ISponsor.sol` — source (matches
  the verified on-chain bytecode, Exact Match).
- `test/PharosQuotaGuard.t.sol` — 47 Foundry tests incl. determinism and
  mock-registry wiring tests.
- `script/Deploy.s.sol` — env-configured deployment, no keys in repo.

Starter-kit evidence (local working copies; tx hashes above are the canonical
record):

- `evidence/challenge-01-isolation.json` — Boundaries 2, 3 + B control,
  `allPassed: true`.
- `evidence/challenge-02-ledger-forensics.json` — Boundary 4 + B control
  reuse, `allPassed: true`.
- `evidence/b-control.json` — B control tx full forensics.
- `reports/2026-12-09T11-28-31-846Z-warmup.json` — warmup valid + 1.5M-gas
  approved txs (Boundary 5).
- `reports/2026-12-09T11-29-42-512Z-send-warmup.json` — warmup rejected tx.
- `reports/2026-12-12T16-16-59-911Z-send-a.json` — Boundary 1 rejection
  through the guard.
- `reports/2026-12-12T16-17-49-690Z-send-a.json` — OOG lesson tx.
- `reports/2026-12-12T16-18-16-863Z-send-a.json` — successful sponsored tx
  through the guard (Section 5).

Every claim above carries a full tx hash and block height.

// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PharosQuotaGuard} from "../src/PharosQuotaGuard.sol";
import {ISponsor, ISponsorRegistry} from "../src/interfaces/ISponsor.sol";

/// @notice Stand-in for the challenge reference app (ReferenceApp.run).
///         Positive input succeeds, 0 reverts — mirroring the documented app.
contract MockTarget {
    uint256 public lastValue;

    event Executed(address indexed sender, uint256 value);

    function execute(uint256 value) external returns (uint256) {
        require(value != 0, "MockTarget: zero reverts");
        lastValue = value;
        emit Executed(msg.sender, value);
        return value;
    }

    function ping() external pure returns (bool) {
        return true;
    }

    receive() external payable {}
}

/// @notice Minimal SponsorRegistry stand-in: per-sponsor locked balance and
///         gas-price cap, all-or-nothing exit with a block delay, claim pays
///         the pending amount back to the payer.
contract MockSponsorRegistry is ISponsorRegistry {
    mapping(address => uint256) internal _locked;
    mapping(address => uint256) internal _caps;
    mapping(address => uint256) internal _pendingAmount;
    mapping(address => uint256) internal _pendingReadyBlock;

    uint256 internal constant DELAY_BLOCKS = 256;

    function lock() external payable override {
        _locked[msg.sender] += msg.value;
    }

    function lockFor(address sponsor) external payable override {
        _locked[sponsor] += msg.value;
    }

    function lockedBalanceOf(address sponsor) external view override returns (uint256) {
        return _locked[sponsor];
    }

    function setMaxGasPrice(uint256 maxGasPrice) external override {
        _caps[msg.sender] = maxGasPrice;
    }

    function maxGasPriceOf(address sponsor) external view override returns (uint256) {
        return _caps[sponsor];
    }

    function withdraw(uint256 amount) external override {
        require(amount == _locked[msg.sender], "MockRegistry: full exit only");
        _locked[msg.sender] = 0;
        _pendingAmount[msg.sender] = amount;
        _pendingReadyBlock[msg.sender] = block.number + DELAY_BLOCKS;
    }

    function claim() external override {
        uint256 amount = _pendingAmount[msg.sender];
        require(amount != 0, "MockRegistry: nothing to claim");
        require(block.number >= _pendingReadyBlock[msg.sender], "MockRegistry: exit not ready");
        _pendingAmount[msg.sender] = 0;
        _pendingReadyBlock[msg.sender] = 0;
        (bool ok,) = payable(msg.sender).call{value: amount}("");
        require(ok, "MockRegistry: claim transfer failed");
    }

    function withdrawalOf(address sponsor) external view override returns (uint256 amount, uint256 readyBlock) {
        return (_pendingAmount[sponsor], _pendingReadyBlock[sponsor]);
    }

    function getWithdrawDelayBlocks() external pure override returns (uint256) {
        return DELAY_BLOCKS;
    }
}

contract PharosQuotaGuardTest is Test {
    PharosQuotaGuard internal guard;
    MockTarget internal target;
    MockSponsorRegistry internal registry;

    uint256 internal constant SIGNER_PK = 0xA11CE;
    address internal signer;
    address internal alice;
    address internal bob;

    bytes32 internal constant VOUCHER_TYPEHASH =
        keccak256("Voucher(address sender,address target,bytes4 selector,uint256 epoch,uint256 nonce)");

    event SponsoredApproved(
        address indexed sender,
        address indexed target,
        bytes4 indexed selector,
        uint256 reserveWei,
        uint256 remainingQuotaWei,
        uint256 voucherNonce,
        uint256 epoch
    );

    /// @dev The test contract is the guard owner; it must accept vault sweeps.
    receive() external payable {}

    function setUp() public {
        signer = vm.addr(SIGNER_PK);
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        target = new MockTarget();
        registry = new MockSponsorRegistry();

        // owner = this test contract, max 100 calls/epoch,
        // max reserve 0.01 ether per tx, max value 0.
        guard = new PharosQuotaGuard(address(this), signer, address(registry), 100, 0.01 ether, 0);

        guard.setAllowed(address(target), MockTarget.execute.selector, true, 200_000);
        guard.setAllowed(address(target), MockTarget.ping.selector, true, 100_000);
        guard.setSenderQuota(alice, 0.01 ether);
        guard.setSenderQuota(bob, 0.01 ether);
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    function _baseCtx(address sender_) internal view returns (ISponsor.PaymentContext memory ctx) {
        ISponsor.Call[] memory calls = new ISponsor.Call[](1);
        calls[0] = ISponsor.Call({
            to: address(target),
            value: 0,
            data: abi.encodeWithSelector(MockTarget.execute.selector, 1)
        });
        ctx = ISponsor.PaymentContext({
            chainId: block.chainid,
            sender: sender_,
            nonce: 0,
            gasLimit: 100_000,
            maxFeePerGas: 1 gwei,
            maxPriorityFeePerGas: 0,
            calls: calls,
            payerData: ""
        });
    }

    function _signVoucher(
        address sender_,
        address target_,
        bytes4 selector_,
        uint256 epoch_,
        uint256 nonce_,
        uint256 pk
    ) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(VOUCHER_TYPEHASH, sender_, target_, selector_, epoch_, nonce_)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", guard.domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encode(
            PharosQuotaGuard.Voucher({
                sender: sender_,
                target: target_,
                selector: selector_,
                epoch: epoch_,
                nonce: nonce_,
                r: r,
                s: s,
                v: v
            })
        );
    }

    /// @dev A fully valid context for the sender (voucher for the current epoch,
    ///      nonce read live from the guard).
    function _validCtx(address sender_) internal view returns (ISponsor.PaymentContext memory ctx) {
        ctx = _baseCtx(sender_);
        ctx.payerData = _signVoucher(
            sender_, address(target), MockTarget.execute.selector, guard.epoch(), guard.voucherNonce(sender_), SIGNER_PK
        );
    }

    function _willPayAs(address sender_, ISponsor.PaymentContext memory ctx) internal returns (bool) {
        vm.prank(sender_);
        return guard.willPay(ctx);
    }

    function _reason(ISponsor.PaymentContext memory ctx) internal view returns (PharosQuotaGuard.RejectReason) {
        (, PharosQuotaGuard.RejectReason reason,,) = guard.evaluate(ctx);
        return reason;
    }

    function _consumed(address sender_) internal view returns (uint256) {
        (, uint256 consumedWei,) = guard.senderState(sender_);
        return consumedWei;
    }

    // -------------------------------------------------------------------------
    // Approve path
    // -------------------------------------------------------------------------

    function test_ApproveSuccess_DebitsQuotaAndEmitsEvent() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        uint256 reserve = 100_000 * 1 gwei; // 0.0001 ether

        vm.expectEmit(true, true, true, true);
        emit SponsoredApproved(alice, address(target), MockTarget.execute.selector, reserve, 0.01 ether - reserve, 0, 0);

        vm.prank(alice);
        assertTrue(guard.willPay(ctx));

        (uint256 stateEpoch, uint256 consumedWei, uint256 callCount) = guard.senderState(alice);
        assertEq(stateEpoch, 0);
        assertEq(consumedWei, reserve);
        assertEq(callCount, 1);
        assertEq(guard.voucherNonce(alice), 1);
    }

    function test_EvaluateView_MatchesWillPay() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        (bool approved, PharosQuotaGuard.RejectReason reason, uint256 reserve, uint256 remaining) =
            guard.evaluate(ctx);
        assertTrue(approved);
        assertEq(uint8(reason), uint8(PharosQuotaGuard.RejectReason.None));
        assertEq(reserve, 100_000 * 1 gwei);
        assertEq(remaining, 0.01 ether);
    }

    function test_NoCooldown_ImmediateSecondApproval() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx));

        // No time passes at all: a fresh voucher approves immediately.
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx2));
        assertEq(guard.voucherNonce(alice), 2);
        (, uint256 consumedWei, uint256 callCount) = guard.senderState(alice);
        assertEq(consumedWei, 2 * 100_000 * 1 gwei);
        assertEq(callCount, 2);
    }

    // -------------------------------------------------------------------------
    // Reject paths — each asserts willPay returns false AND state is untouched
    // -------------------------------------------------------------------------

    function test_RejectPaused() public {
        guard.pause();
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.Paused));
        assertFalse(_willPayAs(alice, ctx));
        assertEq(_consumed(alice), 0);
        guard.unpause();
    }

    function test_RejectWrongChain() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        ctx.chainId = block.chainid + 1;
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.WrongChain));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectCallerMismatch() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        // Called by bob, but ctx.sender is alice: the node would never do this.
        vm.prank(bob);
        assertFalse(guard.willPay(ctx));
        // evaluate() skips the caller check by design (preflight), so it approves.
        (bool approved,,,) = guard.evaluate(ctx);
        assertTrue(approved);
    }

    function test_RejectBadCallCount_ZeroCalls() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        ctx.calls = new ISponsor.Call[](0);
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.BadCallCount));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectBadCallCount_TwoCalls() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        ISponsor.Call[] memory calls = new ISponsor.Call[](2);
        calls[0] = ctx.calls[0];
        calls[1] = ctx.calls[0];
        ctx.calls = calls;
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.BadCallCount));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectCreation() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        ctx.calls[0].to = address(0);
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.CreationNotAllowed));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectCalldataTooShort() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        ctx.calls[0].data = hex"1234";
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.CalldataTooShort));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectNotAllowlisted() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        // ping is allowlisted, but rebuild the call with an unknown selector.
        ctx.calls[0].data = abi.encodeWithSelector(bytes4(0xdeadbeef), 1);
        // Voucher must match the (non-allowlisted) selector to reach the allowlist check.
        ctx.payerData = _signVoucher(
            alice, address(target), bytes4(0xdeadbeef), guard.epoch(), guard.voucherNonce(alice), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.NotAllowlisted));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectValueTooHigh() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        ctx.calls[0].value = 1 wei; // maxValuePerTx is 0
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.ValueTooHigh));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectGasCapExceeded() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        ctx.gasLimit = 200_001; // execute() cap is 200_000
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.GasCapExceeded));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectReserveCapExceeded() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        ctx.gasLimit = 150_000; // within the 200_000 selector cap
        ctx.maxFeePerGas = 100 gwei; // reserve 0.015 ether > 0.01 maxReservePerTx
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.ReserveCapExceeded));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherMissing() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice); // empty payerData
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherRequired));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherMalformed() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        ctx.payerData = hex"11223344"; // wrong length, not a Voucher
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherRequired));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherWrongSender() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        // Voucher names bob, context names alice.
        ctx.payerData = _signVoucher(
            bob, address(target), MockTarget.execute.selector, guard.epoch(), guard.voucherNonce(bob), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherMismatch));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherWrongTarget() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        address other = makeAddr("other-target");
        ctx.payerData = _signVoucher(
            alice, other, MockTarget.execute.selector, guard.epoch(), guard.voucherNonce(alice), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherMismatch));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherWrongSelector() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        // Voucher binds ping, the call is execute.
        ctx.payerData = _signVoucher(
            alice, address(target), MockTarget.ping.selector, guard.epoch(), guard.voucherNonce(alice), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherMismatch));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherFutureEpoch() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        ctx.payerData = _signVoucher(
            alice, address(target), MockTarget.execute.selector, guard.epoch() + 1, guard.voucherNonce(alice), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherWrongEpoch));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherPastEpoch() public {
        // Voucher signed for epoch 0; after the bump it is revoked.
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        guard.bumpEpoch();
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherWrongEpoch));
        assertFalse(_willPayAs(alice, ctx));

        // A voucher for the new current epoch approves.
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx2));
    }

    function test_RejectVoucherBadSignature() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        uint256 attackerPk = 0xBAD;
        ctx.payerData = _signVoucher(
            alice, address(target), MockTarget.execute.selector, guard.epoch(), guard.voucherNonce(alice), attackerPk
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.BadSignature));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherReplay() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx)); // consumes voucher nonce 0

        // Same voucher again: nonce 0 is already used.
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherNonceUsed));
        assertFalse(_willPayAs(alice, ctx));
        assertEq(_consumed(alice), 100_000 * 1 gwei); // no second debit
    }

    function test_RejectCallCapReached() public {
        guard.setMaxCallsPerEpoch(2);
        assertTrue(_willPayAs(alice, _validCtx(alice)));
        assertTrue(_willPayAs(alice, _validCtx(alice)));

        // Third call in the same epoch hits the cap (quota is not the binding check).
        ISponsor.PaymentContext memory ctx3 = _validCtx(alice);
        assertEq(uint8(_reason(ctx3)), uint8(PharosQuotaGuard.RejectReason.CallCapReached));
        assertFalse(_willPayAs(alice, ctx3));
        (, , uint256 callCount) = guard.senderState(alice);
        assertEq(callCount, 2);
    }

    function test_CallCapDisabledWhenZero() public {
        guard.setMaxCallsPerEpoch(0);
        for (uint256 i = 0; i < 5; i++) {
            assertTrue(_willPayAs(alice, _validCtx(alice)));
        }
        (, , uint256 callCount) = guard.senderState(alice);
        assertEq(callCount, 5);
    }

    function test_RejectQuotaExceeded() public {
        // Shrink alice's quota to 0.00015 ether: one 0.0001 reserve fits, two don't.
        guard.setSenderQuota(alice, 0.00015 ether);

        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx));

        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertEq(uint8(_reason(ctx2)), uint8(PharosQuotaGuard.RejectReason.QuotaExceeded));
        assertFalse(_willPayAs(alice, ctx2));
        assertEq(_consumed(alice), 100_000 * 1 gwei);
    }

    // -------------------------------------------------------------------------
    // Epoch rollover / stale state / determinism
    // -------------------------------------------------------------------------

    function test_EpochBump_ResetsQuota() public {
        guard.setSenderQuota(alice, 0.00015 ether);
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx));

        // Next epoch: consumed resets, the same-sized request approves again.
        guard.bumpEpoch();
        assertEq(guard.epoch(), 1);
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx2));
        (uint256 stateEpoch, uint256 consumedWei, uint256 callCount) = guard.senderState(alice);
        assertEq(stateEpoch, 1);
        assertEq(consumedWei, 100_000 * 1 gwei);
        assertEq(callCount, 1);
    }

    function test_EpochBump_ResetsCallCap() public {
        guard.setMaxCallsPerEpoch(1);
        assertTrue(_willPayAs(alice, _validCtx(alice)));
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertEq(uint8(_reason(ctx2)), uint8(PharosQuotaGuard.RejectReason.CallCapReached));

        guard.bumpEpoch();
        ISponsor.PaymentContext memory ctx3 = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx3));
        (, , uint256 callCount) = guard.senderState(alice);
        assertEq(callCount, 1);
    }

    function test_StaleEpochState_ReadsAsFresh() public {
        guard.setSenderQuota(alice, 0.00015 ether);
        assertTrue(_willPayAs(alice, _validCtx(alice)));
        assertEq(_consumed(alice), 100_000 * 1 gwei);

        guard.bumpEpoch();
        // Stored state still shows the old epoch (lazy reset)...
        (uint256 stateEpoch, uint256 consumedWei,) = guard.senderState(alice);
        assertEq(stateEpoch, 0);
        assertEq(consumedWei, 100_000 * 1 gwei);
        // ...but evaluation treats the sender as fresh: full quota remaining.
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        (bool approved,, , uint256 remaining) = guard.evaluate(ctx);
        assertTrue(approved);
        assertEq(remaining, 0.00015 ether);
    }

    function test_Deterministic_AcrossTimeAndBlock() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        (bool approvedBefore, PharosQuotaGuard.RejectReason reasonBefore,,) = guard.evaluate(ctx);
        assertTrue(approvedBefore);
        assertEq(uint8(reasonBefore), uint8(PharosQuotaGuard.RejectReason.None));

        // A year of wall-clock time and 100k blocks must not change the decision:
        // willPay reads no block.timestamp / block.number / blockhash.
        vm.warp(block.timestamp + 365 days);
        vm.roll(block.number + 100_000);

        (bool approvedAfter, PharosQuotaGuard.RejectReason reasonAfter,,) = guard.evaluate(ctx);
        assertEq(approvedAfter, approvedBefore);
        assertEq(uint8(reasonAfter), uint8(reasonBefore));
        assertTrue(_willPayAs(alice, ctx));

        // A reject decision is equally stable across time.
        ISponsor.PaymentContext memory badCtx = _baseCtx(alice); // no voucher
        vm.warp(block.timestamp + 365 days);
        vm.roll(block.number + 100_000);
        assertEq(uint8(_reason(badCtx)), uint8(PharosQuotaGuard.RejectReason.VoucherRequired));
        assertFalse(_willPayAs(alice, badCtx));
    }

    function test_VoucherSignerRotation() public {
        uint256 newPk = 0xBEEF;
        address newSigner = vm.addr(newPk);
        guard.setVoucherSigner(newSigner);

        // Old signer's voucher no longer validates.
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.BadSignature));
        assertFalse(_willPayAs(alice, ctx));

        // New signer's voucher approves.
        ISponsor.PaymentContext memory ctx2 = _baseCtx(alice);
        ctx2.payerData = _signVoucher(
            alice, address(target), MockTarget.execute.selector, guard.epoch(), guard.voucherNonce(alice), newPk
        );
        assertTrue(_willPayAs(alice, ctx2));
    }

    function test_VouchersNotRequired_AllowlistOnlyMode() public {
        guard.setVouchersRequired(false);
        ISponsor.PaymentContext memory ctx = _baseCtx(alice); // no payerData
        assertTrue(_willPayAs(alice, ctx));
        assertEq(guard.voucherNonce(alice), 0); // nothing consumed
    }

    function test_ValueAllowed_WhenMaxValueRaised() public {
        guard.setMaxValuePerTx(1 ether);
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        ctx.calls[0].value = 0.5 ether;
        assertTrue(_willPayAs(alice, ctx));
    }

    // -------------------------------------------------------------------------
    // SponsorRegistry wiring
    // -------------------------------------------------------------------------

    function test_Registry_SetVaultMaxGasPrice() public {
        guard.setVaultMaxGasPrice(10 gwei);
        assertEq(registry.maxGasPriceOf(address(guard)), 10 gwei);
    }

    function test_Registry_FundAndLock() public {
        vm.deal(address(this), 10 ether);
        guard.setVaultMaxGasPrice(10 gwei);
        guard.fundAndLock{value: 2 ether}();
        assertEq(registry.lockedBalanceOf(address(guard)), 2 ether);
        assertEq(guard.lockedBalance(), 2 ether);
        assertEq(address(guard).balance, 0); // funds went to the registry, not held
    }

    function test_Registry_RequestVaultExit() public {
        vm.deal(address(this), 10 ether);
        guard.fundAndLock{value: 2 ether}();
        guard.requestVaultExit();
        assertEq(registry.lockedBalanceOf(address(guard)), 0);
        (uint256 amount, uint256 readyBlock) = registry.withdrawalOf(address(guard));
        assertEq(amount, 2 ether);
        assertEq(readyBlock, block.number + 256);
    }

    function test_Registry_ClaimVaultExit_SweepsToOwner() public {
        vm.deal(address(this), 10 ether);
        guard.fundAndLock{value: 2 ether}();
        guard.requestVaultExit();

        // Too early: the registry refuses the claim.
        vm.expectRevert("MockRegistry: exit not ready");
        guard.claimVaultExit();

        vm.roll(block.number + 256);
        uint256 ownerBefore = address(this).balance;
        guard.claimVaultExit();
        assertEq(address(this).balance, ownerBefore + 2 ether);
        assertEq(address(guard).balance, 0);
        (uint256 amount,) = registry.withdrawalOf(address(guard));
        assertEq(amount, 0);
    }

    function test_Registry_VaultStatus() public {
        vm.deal(address(this), 10 ether);
        guard.setVaultMaxGasPrice(10 gwei);
        guard.fundAndLock{value: 2 ether}();
        (uint256 lockedWei, uint256 capWei, uint256 pendingWei, uint256 readyBlock) = guard.vaultStatus();
        assertEq(lockedWei, 2 ether);
        assertEq(capWei, 10 gwei);
        assertEq(pendingWei, 0);
        assertEq(readyBlock, 0);

        guard.requestVaultExit();
        (lockedWei, capWei, pendingWei, readyBlock) = guard.vaultStatus();
        assertEq(lockedWei, 0);
        assertEq(pendingWei, 2 ether);
        assertEq(readyBlock, block.number + 256);
    }

    function test_Receive_AcceptsPlainTransfer_AndSweep() public {
        vm.deal(address(this), 10 ether);
        (bool ok,) = payable(address(guard)).call{value: 0.5 ether}("");
        assertTrue(ok);
        assertEq(address(guard).balance, 0.5 ether);

        guard.sweep(payable(bob));
        assertEq(bob.balance, 0.5 ether);
        assertEq(address(guard).balance, 0);
    }

    function test_VaultFunctions_OnlyOwner() public {
        vm.deal(bob, 10 ether);
        bytes memory notOwner = bytes("PharosQuotaGuard: caller is not the owner");

        vm.prank(bob);
        vm.expectRevert(notOwner);
        guard.setVaultMaxGasPrice(10 gwei);

        vm.prank(bob);
        vm.expectRevert(notOwner);
        guard.fundAndLock{value: 1 ether}();

        vm.prank(bob);
        vm.expectRevert(notOwner);
        guard.requestVaultExit();

        vm.prank(bob);
        vm.expectRevert(notOwner);
        guard.claimVaultExit();

        vm.prank(bob);
        vm.expectRevert(notOwner);
        guard.sweep(payable(bob));

        vm.prank(bob);
        vm.expectRevert(notOwner);
        guard.bumpEpoch();

        vm.prank(bob);
        vm.expectRevert(notOwner);
        guard.setMaxCallsPerEpoch(1);
    }

    function test_Constructor_ZeroRegistryReverts() public {
        vm.expectRevert("PharosQuotaGuard: registry is zero");
        new PharosQuotaGuard(address(this), signer, address(0), 100, 0.01 ether, 0);
    }

    // -------------------------------------------------------------------------
    // ERC-165 (SponsorRegistry deposit probes)
    // -------------------------------------------------------------------------

    function test_ERC165_Probes() public view {
        assertTrue(guard.supportsInterface(0x01ffc9a7)); // ERC-165 itself
        assertTrue(guard.supportsInterface(0x1e0cf379)); // ISponsor / willPay
        assertFalse(guard.supportsInterface(0xffffffff)); // invalid: must be false
        assertFalse(guard.supportsInterface(0x12345678)); // unknown: false
    }

    function test_WillPaySelector_IsInterfaceId() public view {
        assertEq(guard.supportsInterface(ISponsor.willPay.selector), true);
        assertEq(ISponsor.willPay.selector, bytes4(0x1e0cf379));
    }

    // -------------------------------------------------------------------------
    // Admin / ownership
    // -------------------------------------------------------------------------

    function test_AdminOnlyOwner() public {
        vm.prank(bob);
        vm.expectRevert("PharosQuotaGuard: caller is not the owner");
        guard.setAllowed(address(target), MockTarget.execute.selector, false, 0);

        vm.prank(bob);
        vm.expectRevert("PharosQuotaGuard: caller is not the owner");
        guard.pause();
    }

    function test_TransferOwnership() public {
        guard.transferOwnership(bob);
        assertEq(guard.owner(), bob);
        vm.prank(bob);
        guard.pause();
        assertTrue(guard.paused());
    }

    function test_SetAllowed_RemovesTarget() public {
        guard.setAllowed(address(target), MockTarget.execute.selector, false, 0);
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.NotAllowlisted));
        assertFalse(_willPayAs(alice, ctx));
    }

    // -------------------------------------------------------------------------
    // Identity isolation (boundary A): a zero-quota account cannot spend
    // -------------------------------------------------------------------------

    function test_IdentityIsolation_ZeroQuotaSenderCannotSpend() public {
        address carol = makeAddr("carol"); // never given a quota
        ISponsor.PaymentContext memory ctx = _baseCtx(carol);
        ctx.payerData = _signVoucher(
            carol, address(target), MockTarget.execute.selector, guard.epoch(), guard.voucherNonce(carol), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.QuotaExceeded));
        assertFalse(_willPayAs(carol, ctx));
        // Alice's quota is untouched by carol's attempt.
        assertEq(_consumed(alice), 0);
    }
}

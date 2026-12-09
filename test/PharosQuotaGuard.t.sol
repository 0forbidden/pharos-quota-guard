// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PharosQuotaGuard} from "../src/PharosQuotaGuard.sol";
import {ISponsor} from "../src/interfaces/ISponsor.sol";

/// @notice Stand-in for the challenge reference app (ReferenceCounter.execute).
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

contract PharosQuotaGuardTest is Test {
    PharosQuotaGuard internal guard;
    MockTarget internal target;

    uint256 internal constant SIGNER_PK = 0xA11CE;
    address internal signer;
    address internal alice;
    address internal bob;

    bytes32 internal constant VOUCHER_TYPEHASH =
        keccak256("Voucher(address sender,address target,bytes4 selector,uint256 expiry,uint256 nonce)");

    event SponsoredApproved(
        address indexed sender,
        address indexed target,
        bytes4 indexed selector,
        uint256 reserveWei,
        uint256 remainingQuotaWei,
        uint256 voucherNonce,
        uint256 period
    );

    function setUp() public {
        signer = vm.addr(SIGNER_PK);
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        target = new MockTarget();

        // owner = this test contract, period 1 day, cooldown 60s,
        // max reserve 0.01 ether per tx, max value 0.
        guard = new PharosQuotaGuard(address(this), signer, 86400, 60, 0.01 ether, 0);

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
        uint256 expiry_,
        uint256 nonce_,
        uint256 pk
    ) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(VOUCHER_TYPEHASH, sender_, target_, selector_, expiry_, nonce_)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", guard.domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encode(
            PharosQuotaGuard.Voucher({
                sender: sender_,
                target: target_,
                selector: selector_,
                expiry: expiry_,
                nonce: nonce_,
                r: r,
                s: s,
                v: v
            })
        );
    }

    /// @dev A fully valid context for alice (voucher nonce read live from the guard).
    function _validCtx(address sender_) internal view returns (ISponsor.PaymentContext memory ctx) {
        ctx = _baseCtx(sender_);
        ctx.payerData = _signVoucher(
            sender_, address(target), MockTarget.execute.selector, block.timestamp + 3600, guard.voucherNonce(sender_), SIGNER_PK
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

    // -------------------------------------------------------------------------
    // Approve path
    // -------------------------------------------------------------------------

    function test_ApproveSuccess_DebitsQuotaAndEmitsEvent() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        uint256 reserve = 100_000 * 1 gwei; // 0.0001 ether
        uint256 period = block.timestamp / 86400;

        vm.expectEmit(true, true, true, true);
        emit SponsoredApproved(alice, address(target), MockTarget.execute.selector, reserve, 0.01 ether - reserve, 0, period);

        vm.prank(alice);
        assertTrue(guard.willPay(ctx));

        assertEq(guard.spentInPeriod(alice), reserve);
        assertEq(guard.spentPeriod(alice), period);
        assertEq(guard.voucherNonce(alice), 1);
        assertEq(guard.lastSponsoredAt(alice), block.timestamp);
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

    // -------------------------------------------------------------------------
    // Reject paths — each asserts willPay returns false AND state is untouched
    // -------------------------------------------------------------------------

    function test_RejectPaused() public {
        guard.pause();
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.Paused));
        assertFalse(_willPayAs(alice, ctx));
        assertEq(guard.spentInPeriod(alice), 0);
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
            alice, address(target), bytes4(0xdeadbeef), block.timestamp + 3600, guard.voucherNonce(alice), SIGNER_PK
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
            bob, address(target), MockTarget.execute.selector, block.timestamp + 3600, guard.voucherNonce(bob), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherMismatch));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherWrongTarget() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        address other = makeAddr("other-target");
        ctx.payerData = _signVoucher(
            alice, other, MockTarget.execute.selector, block.timestamp + 3600, guard.voucherNonce(alice), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherMismatch));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherExpired() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        ctx.payerData = _signVoucher(
            alice, address(target), MockTarget.execute.selector, block.timestamp - 1, guard.voucherNonce(alice), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherExpired));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherBadSignature() public {
        ISponsor.PaymentContext memory ctx = _baseCtx(alice);
        uint256 attackerPk = 0xBAD;
        ctx.payerData = _signVoucher(
            alice, address(target), MockTarget.execute.selector, block.timestamp + 3600, guard.voucherNonce(alice), attackerPk
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.BadSignature));
        assertFalse(_willPayAs(alice, ctx));
    }

    function test_RejectVoucherReplay() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx)); // consumes voucher nonce 0

        // Same voucher again: nonce 0 is already used.
        vm.warp(block.timestamp + 61); // move past cooldown so nonce is the binding check
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.VoucherNonceUsed));
        assertFalse(_willPayAs(alice, ctx));
        assertEq(guard.spentInPeriod(alice), 100_000 * 1 gwei); // no second debit
    }

    function test_RejectCooldown() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx));

        // Fresh voucher (nonce 1), but still inside the 60s cooldown.
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertEq(uint8(_reason(ctx2)), uint8(PharosQuotaGuard.RejectReason.CooldownActive));
        assertFalse(_willPayAs(alice, ctx2));
    }

    function test_RejectQuotaExceeded() public {
        // Shrink alice's quota to 0.00015 ether: one 0.0001 reserve fits, two don't.
        guard.setSenderQuota(alice, 0.00015 ether);

        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx));

        vm.warp(block.timestamp + 61);
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertEq(uint8(_reason(ctx2)), uint8(PharosQuotaGuard.RejectReason.QuotaExceeded));
        assertFalse(_willPayAs(alice, ctx2));
        assertEq(guard.spentInPeriod(alice), 100_000 * 1 gwei);
    }

    // -------------------------------------------------------------------------
    // Window rollover / cooldown expiry / voucher rotation
    // -------------------------------------------------------------------------

    function test_QuotaWindowRollover_ResetsBudget() public {
        guard.setSenderQuota(alice, 0.00015 ether);
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx));

        // Next period: spent resets, the same-sized request approves again.
        vm.warp(block.timestamp + 86400);
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx2));
        assertEq(guard.spentInPeriod(alice), 100_000 * 1 gwei);
        assertEq(guard.spentPeriod(alice), block.timestamp / 86400);
    }

    function test_CooldownExpiry_AllowsSecondApproval() public {
        ISponsor.PaymentContext memory ctx = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx));

        vm.warp(block.timestamp + 61);
        ISponsor.PaymentContext memory ctx2 = _validCtx(alice);
        assertTrue(_willPayAs(alice, ctx2));
        assertEq(guard.voucherNonce(alice), 2);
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
            alice, address(target), MockTarget.execute.selector, block.timestamp + 3600, guard.voucherNonce(alice), newPk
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
            carol, address(target), MockTarget.execute.selector, block.timestamp + 3600, guard.voucherNonce(carol), SIGNER_PK
        );
        assertEq(uint8(_reason(ctx)), uint8(PharosQuotaGuard.RejectReason.QuotaExceeded));
        assertFalse(_willPayAs(carol, ctx));
        // Alice's quota is untouched by carol's attempt.
        assertEq(guard.spentInPeriod(alice), 0);
    }
}

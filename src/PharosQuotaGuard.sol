// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ISponsor} from "./interfaces/ISponsor.sol";

/// @title PharosQuotaGuard
/// @notice Track 1 sponsor policy contract for the "Build Gasless on Pharos" challenge.
/// @dev Implements the 8-field `ISponsor.willPay(PaymentContext)` interface (selector
///      0x1e0cf379, ERC-165 id 0x1e0cf379) on Pharos Atlantic Testnet (chain id 688689).
///
///      Policy, in order of checks (cheapest first):
///        1. not paused
///        2. ctx.chainId == block.chainid
///        3. msg.sender == ctx.sender (the Pharos node calls willPay with sender as caller)
///        4. exactly one call, no contract creation
///        5. (target, selector) allowlisted, calldata >= 4 bytes
///        6. call value within the per-tx cap (default 0)
///        7. gasLimit within the per-selector cap
///        8. worst-case reserve (gasLimit * maxFeePerGas) within the global per-tx cap
///        9. EIP-712 voucher in payerData (when vouchers are required)
///       10. per-sender cooldown elapsed
///       11. per-sender quota for the current time-window budget not exceeded
///
///      On approval the worst-case reserve is debited from the sender's quota for the
///      current period, the cooldown timestamp is set, the voucher nonce is consumed,
///      and a SponsoredApproved event is emitted. The debit uses gasLimit * maxFeePerGas
///      as a conservative upper bound: live measurements on Atlantic (2026-12-09) show
///      the protocol settles gasUsed * effectiveGasPrice and the sponsor reserves
///      gasLimit * effectiveGasPrice (~1 gwei), so the on-chain debit is deliberately
///      pessimistic relative to actual settlement.
///
///      All policy rejections return `false` (never revert), so a rejected sponsored
///      transaction can still be included on-chain with status 0 and charged to the
///      sender — the sender-pays boundary case the challenge asks to demonstrate.
///      Rejection also rolls back the authorization frame, so no state is written on
///      the reject path: quota, cooldown and voucher nonces are only touched on approve.
///
///      The contract also implements IERC165 exactly as SponsorRegistry probes it:
///      supportsInterface(0x01ffc9a7) == true, supportsInterface(0xffffffff) == false,
///      supportsInterface(0x1e0cf379) == true.
contract PharosQuotaGuard is ISponsor {
    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------

    /// @notice Machine-readable reason a request was rejected. None == approved.
    enum RejectReason {
        None,
        Paused,
        WrongChain,
        CallerMismatch,
        BadCallCount,
        CreationNotAllowed,
        CalldataTooShort,
        NotAllowlisted,
        ValueTooHigh,
        GasCapExceeded,
        ReserveCapExceeded,
        VoucherRequired,
        VoucherMismatch,
        VoucherExpired,
        VoucherNonceUsed,
        BadSignature,
        CooldownActive,
        QuotaExceeded
    }

    /// @notice Off-chain authorization carried in PaymentContext.payerData.
    /// @dev payerData MUST be exactly abi.encode(Voucher) — 8 words, 256 bytes, all
    ///      static fields so a malformed payerData can be rejected without reverting.
    ///      The voucher binds sender + target + selector + expiry + a per-sender
    ///      nonce, and is signed over the EIP-712 domain of this contract.
    struct Voucher {
        address sender;
        address target;
        bytes4 selector;
        uint256 expiry;
        uint256 nonce;
        bytes32 r;
        bytes32 s;
        uint8 v;
    }

    /// @dev Read-only evaluation result shared by willPay and evaluate().
    struct CheckResult {
        RejectReason reason;
        address target;
        bytes4 selector;
        uint256 reserve;
        uint256 period;
        uint256 effectiveSpent;
    }

    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    bytes32 private constant _DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant _VOUCHER_TYPEHASH =
        keccak256("Voucher(address sender,address target,bytes4 selector,uint256 expiry,uint256 nonce)");
    bytes32 private constant _EIP712_NAME_HASH = keccak256(bytes("PharosQuotaGuard"));
    bytes32 private constant _EIP712_VERSION_HASH = keccak256(bytes("1"));

    /// @dev secp256k1 curve order / 2 — signatures with s above this are malleable.
    uint256 private constant _SECP256K1_HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    /// @dev ERC-165 interface ids probed by SponsorRegistry on deposit / top-up.
    bytes4 private constant _INTERFACE_ID_ERC165 = 0x01ffc9a7;
    bytes4 private constant _INTERFACE_ID_ISPONSOR = 0x1e0cf379;

    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event SponsoredApproved(
        address indexed sender,
        address indexed target,
        bytes4 indexed selector,
        uint256 reserveWei,
        uint256 remainingQuotaWei,
        uint256 voucherNonce,
        uint256 period
    );
    event AllowlistUpdated(address indexed target, bytes4 indexed selector, bool allowed, uint256 gasCap);
    event SenderQuotaUpdated(address indexed sender, uint256 quotaWei);
    event PeriodSecondsUpdated(uint256 periodSeconds);
    event CooldownSecondsUpdated(uint256 cooldownSeconds);
    event MaxReservePerTxUpdated(uint256 maxReserveWei);
    event MaxValuePerTxUpdated(uint256 maxValueWei);
    event VoucherSignerUpdated(address indexed signer);
    event VouchersRequiredUpdated(bool required);
    event Paused(address indexed account);
    event Unpaused(address indexed account);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // -------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------

    address public owner;
    bool public paused;

    /// @notice Length of one quota budget window in seconds (default 1 day).
    uint256 public periodSeconds;
    /// @notice Minimum seconds between two sponsored txs from the same sender.
    uint256 public cooldownSeconds;
    /// @notice Global cap on the worst-case reserve (gasLimit * maxFeePerGas) per tx.
    uint256 public maxReservePerTx;
    /// @notice Cap on call value per sponsored tx (default 0: value transfer forbidden).
    uint256 public maxValuePerTx;

    /// @notice Address authorized to sign vouchers (EIP-712).
    address public voucherSigner;
    /// @notice When true, payerData must carry a valid voucher. Owner can disable
    ///         for allowlist-only deployments.
    bool public vouchersRequired;

    /// @notice allowed[target][selector] — the only calls this sponsor will fund.
    mapping(address => mapping(bytes4 => bool)) public allowed;
    /// @notice selectorGasCap[target][selector] — max gasLimit per call.
    mapping(address => mapping(bytes4 => uint256)) public selectorGasCap;
    /// @notice senderQuota[sender] — worst-case reserve budget per period, in wei.
    mapping(address => uint256) public senderQuota;

    /// @notice spentInPeriod[sender] — reserve debited in spentPeriod[sender].
    mapping(address => uint256) public spentInPeriod;
    /// @notice spentPeriod[sender] — period id the spentInPeriod value belongs to.
    mapping(address => uint256) public spentPeriod;
    /// @notice lastSponsoredAt[sender] — timestamp of the sender's last approved tx.
    mapping(address => uint256) public lastSponsoredAt;
    /// @notice voucherNonce[sender] — next voucher nonce the sender must present.
    mapping(address => uint256) public voucherNonce;

    bytes32 private immutable _cachedDomainSeparator;
    uint256 private immutable _cachedChainId;
    uint256 private _status;

    // -------------------------------------------------------------------------
    // Modifiers
    // -------------------------------------------------------------------------

    modifier onlyOwner() {
        require(msg.sender == owner, "PharosQuotaGuard: caller is not the owner");
        _;
    }

    modifier nonReentrant() {
        require(_status != _ENTERED, "PharosQuotaGuard: reentrant call");
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    /// @param _owner Admin of this sponsor.
    /// @param _voucherSigner EIP-712 voucher signer (may be the owner or a backend).
    /// @param _periodSeconds Quota window length, seconds (e.g. 86400 for 1 day).
    /// @param _cooldownSeconds Minimum seconds between sponsored txs per sender.
    /// @param _maxReservePerTxWei Global per-tx worst-case reserve cap, wei.
    /// @param _maxValuePerTxWei Per-tx call value cap, wei (0 = no value transfer).
    constructor(
        address _owner,
        address _voucherSigner,
        uint256 _periodSeconds,
        uint256 _cooldownSeconds,
        uint256 _maxReservePerTxWei,
        uint256 _maxValuePerTxWei
    ) {
        require(_owner != address(0), "PharosQuotaGuard: owner is zero");
        require(_voucherSigner != address(0), "PharosQuotaGuard: signer is zero");
        require(_periodSeconds > 0, "PharosQuotaGuard: period is zero");

        owner = _owner;
        voucherSigner = _voucherSigner;
        periodSeconds = _periodSeconds;
        cooldownSeconds = _cooldownSeconds;
        maxReservePerTx = _maxReservePerTxWei;
        maxValuePerTx = _maxValuePerTxWei;
        vouchersRequired = true;
        _status = _NOT_ENTERED;

        _cachedChainId = block.chainid;
        _cachedDomainSeparator = _buildDomainSeparator();
    }

    // -------------------------------------------------------------------------
    // ISponsor
    // -------------------------------------------------------------------------

    /// @notice Pharos node authorization hook. Called non-statically with
    ///         msg.sender == ctx.sender, at call depth 1, before the tx body.
    /// @dev Returns false (never reverts) on any policy rejection, so the
    ///      authorization frame is rolled back and the tx may be included with
    ///      status 0 charged to the sender. On approval, writes persist even if
    ///      the tx body later reverts.
    function willPay(PaymentContext calldata ctx) external override nonReentrant returns (bool willing) {
        CheckResult memory c = _evaluate(ctx, true);
        if (c.reason != RejectReason.None) return false;

        // --- Approve: all writes happen here, and only here. ---
        uint256 period = c.period;
        if (spentPeriod[ctx.sender] != period) {
            spentPeriod[ctx.sender] = period;
            spentInPeriod[ctx.sender] = c.reserve;
        } else {
            spentInPeriod[ctx.sender] += c.reserve;
        }
        lastSponsoredAt[ctx.sender] = block.timestamp;

        uint256 usedVoucherNonce = 0;
        if (vouchersRequired) {
            usedVoucherNonce = voucherNonce[ctx.sender];
            voucherNonce[ctx.sender] = usedVoucherNonce + 1;
        }

        uint256 remaining = senderQuota[ctx.sender] - spentInPeriod[ctx.sender];
        emit SponsoredApproved(
            ctx.sender, c.target, c.selector, c.reserve, remaining, usedVoucherNonce, period
        );
        return true;
    }

    // -------------------------------------------------------------------------
    // Preflight (off-chain evaluation)
    // -------------------------------------------------------------------------

    /// @notice Dry-run a PaymentContext against the policy without writing state.
    /// @dev The caller check is skipped here: a preflight caller is not the sender.
    ///      The node enforces msg.sender == ctx.sender at authorization time.
    /// @return approved True when willPay would return true for this context.
    /// @return reason RejectReason (None when approved).
    /// @return reserveWei Worst-case reserve (gasLimit * maxFeePerGas) when approved,
    ///         otherwise the reserve that would have been charged.
    /// @return remainingQuotaWei Sender quota left in the current period, before this tx.
    function evaluate(PaymentContext calldata ctx)
        external
        view
        returns (bool approved, RejectReason reason, uint256 reserveWei, uint256 remainingQuotaWei)
    {
        CheckResult memory c = _evaluate(ctx, false);
        uint256 quota = senderQuota[ctx.sender];
        uint256 remaining = quota > c.effectiveSpent ? quota - c.effectiveSpent : 0;
        return (c.reason == RejectReason.None, c.reason, c.reserve, remaining);
    }

    // -------------------------------------------------------------------------
    // ERC-165 (probed by SponsorRegistry on deposit / top-up)
    // -------------------------------------------------------------------------

    /// @dev Reports ERC-165 itself and ISponsor (0x1e0cf379). 0xffffffff is false.
    function supportsInterface(bytes4 interfaceId) external view returns (bool) {
        return interfaceId == _INTERFACE_ID_ERC165 || interfaceId == _INTERFACE_ID_ISPONSOR;
    }

    // -------------------------------------------------------------------------
    // Admin (owner only)
    // -------------------------------------------------------------------------

    function setAllowed(address target, bytes4 selector, bool isAllowed, uint256 gasCap) external onlyOwner {
        require(target != address(0), "PharosQuotaGuard: target is zero");
        allowed[target][selector] = isAllowed;
        selectorGasCap[target][selector] = gasCap;
        emit AllowlistUpdated(target, selector, isAllowed, gasCap);
    }

    function setSenderQuota(address sender, uint256 quotaWei) external onlyOwner {
        require(sender != address(0), "PharosQuotaGuard: sender is zero");
        senderQuota[sender] = quotaWei;
        emit SenderQuotaUpdated(sender, quotaWei);
    }

    function setPeriodSeconds(uint256 _periodSeconds) external onlyOwner {
        require(_periodSeconds > 0, "PharosQuotaGuard: period is zero");
        periodSeconds = _periodSeconds;
        emit PeriodSecondsUpdated(_periodSeconds);
    }

    function setCooldownSeconds(uint256 _cooldownSeconds) external onlyOwner {
        cooldownSeconds = _cooldownSeconds;
        emit CooldownSecondsUpdated(_cooldownSeconds);
    }

    function setMaxReservePerTx(uint256 _maxReservePerTxWei) external onlyOwner {
        maxReservePerTx = _maxReservePerTxWei;
        emit MaxReservePerTxUpdated(_maxReservePerTxWei);
    }

    function setMaxValuePerTx(uint256 _maxValuePerTxWei) external onlyOwner {
        maxValuePerTx = _maxValuePerTxWei;
        emit MaxValuePerTxUpdated(_maxValuePerTxWei);
    }

    function setVoucherSigner(address _voucherSigner) external onlyOwner {
        require(_voucherSigner != address(0), "PharosQuotaGuard: signer is zero");
        voucherSigner = _voucherSigner;
        emit VoucherSignerUpdated(_voucherSigner);
    }

    function setVouchersRequired(bool _required) external onlyOwner {
        vouchersRequired = _required;
        emit VouchersRequiredUpdated(_required);
    }

    function pause() external onlyOwner {
        paused = true;
        emit Paused(msg.sender);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit Unpaused(msg.sender);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "PharosQuotaGuard: new owner is zero");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    // -------------------------------------------------------------------------
    // Internal evaluation
    // -------------------------------------------------------------------------

    /// @dev All policy checks, read-only. `enforceCaller` is true for willPay and
    ///      false for the off-chain evaluate() preflight helper.
    function _evaluate(PaymentContext calldata ctx, bool enforceCaller)
        internal
        view
        returns (CheckResult memory c)
    {
        c.period = block.timestamp / periodSeconds;

        if (paused) return _reject(c, RejectReason.Paused);
        if (ctx.chainId != block.chainid) return _reject(c, RejectReason.WrongChain);
        if (enforceCaller && msg.sender != ctx.sender) return _reject(c, RejectReason.CallerMismatch);
        if (ctx.calls.length != 1) return _reject(c, RejectReason.BadCallCount);

        ISponsor.Call calldata call = ctx.calls[0];
        if (call.to == address(0)) return _reject(c, RejectReason.CreationNotAllowed);
        if (call.data.length < 4) return _reject(c, RejectReason.CalldataTooShort);

        c.target = call.to;
        c.selector = bytes4(call.data[:4]);

        if (!allowed[c.target][c.selector]) return _reject(c, RejectReason.NotAllowlisted);
        if (call.value > maxValuePerTx) return _reject(c, RejectReason.ValueTooHigh);
        if (ctx.gasLimit > selectorGasCap[c.target][c.selector]) return _reject(c, RejectReason.GasCapExceeded);

        // Worst-case reserve, with an explicit overflow guard: a reserve that does
        // not fit in uint256 is treated as exceeding the per-tx cap, not a revert.
        if (ctx.maxFeePerGas != 0 && ctx.gasLimit > type(uint256).max / ctx.maxFeePerGas) {
            return _reject(c, RejectReason.ReserveCapExceeded);
        }
        c.reserve = uint256(ctx.gasLimit) * ctx.maxFeePerGas;
        if (c.reserve > maxReservePerTx) return _reject(c, RejectReason.ReserveCapExceeded);

        if (vouchersRequired) {
            RejectReason vr = _checkVoucher(ctx, c.target, c.selector);
            if (vr != RejectReason.None) return _reject(c, vr);
        }

        // A sender that never sponsored (lastSponsoredAt == 0) is not in cooldown.
        // Without the zero guard, a fresh sender would be "cooling down" whenever
        // block.timestamp < cooldownSeconds (e.g. block.timestamp == 1 in tests).
        uint256 lastAt = lastSponsoredAt[ctx.sender];
        if (lastAt != 0 && block.timestamp < lastAt + cooldownSeconds) {
            return _reject(c, RejectReason.CooldownActive);
        }

        c.effectiveSpent = spentPeriod[ctx.sender] == c.period ? spentInPeriod[ctx.sender] : 0;
        if (c.effectiveSpent + c.reserve > senderQuota[ctx.sender]) {
            return _reject(c, RejectReason.QuotaExceeded);
        }
        return c;
    }

    function _reject(CheckResult memory c, RejectReason reason) private pure returns (CheckResult memory) {
        c.reason = reason;
        return c;
    }

    /// @dev Validates the EIP-712 voucher carried in payerData.
    ///      payerData must be exactly abi.encode(Voucher) (256 bytes, static fields).
    function _checkVoucher(PaymentContext calldata ctx, address target, bytes4 selector)
        internal
        view
        returns (RejectReason)
    {
        if (ctx.payerData.length == 0) return RejectReason.VoucherRequired;
        if (ctx.payerData.length != 256) return RejectReason.VoucherRequired;

        Voucher memory v = abi.decode(ctx.payerData, (Voucher));
        if (v.sender != ctx.sender) return RejectReason.VoucherMismatch;
        if (v.target != target) return RejectReason.VoucherMismatch;
        if (v.selector != selector) return RejectReason.VoucherMismatch;
        if (v.expiry < block.timestamp) return RejectReason.VoucherExpired;
        if (v.nonce != voucherNonce[ctx.sender]) return RejectReason.VoucherNonceUsed;

        bytes32 structHash = keccak256(
            abi.encode(_VOUCHER_TYPEHASH, v.sender, v.target, v.selector, v.expiry, v.nonce)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));
        if (_recover(digest, v.r, v.s, v.v) != voucherSigner) return RejectReason.BadSignature;
        return RejectReason.None;
    }

    // -------------------------------------------------------------------------
    // EIP-712 / ECDSA
    // -------------------------------------------------------------------------

    function _domainSeparator() internal view returns (bytes32) {
        if (block.chainid == _cachedChainId) return _cachedDomainSeparator;
        return _buildDomainSeparator();
    }

    function _buildDomainSeparator() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                _DOMAIN_TYPEHASH,
                _EIP712_NAME_HASH,
                _EIP712_VERSION_HASH,
                block.chainid,
                address(this)
            )
        );
    }

    /// @notice Exposes the EIP-712 domain separator (for off-chain voucher signing).
    function domainSeparator() external view returns (bytes32) {
        return _domainSeparator();
    }

    /// @dev ecrecover with low-s malleability guard. Returns address(0) on bad input.
    function _recover(bytes32 digest, bytes32 r, bytes32 s, uint8 v) internal pure returns (address) {
        if (uint256(r) == 0 || uint256(s) == 0) return address(0);
        if (uint256(s) > _SECP256K1_HALF_N) return address(0);
        if (v != 27 && v != 28) return address(0);
        return ecrecover(digest, v, r, s);
    }
}

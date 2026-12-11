// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Pharos sponsored-transaction payer interface (official spec).
/// @dev Source: PharosNetwork/pharos-proposal, proposals/sponsored_transaction.md
///      (EIP: Sponsored Transactions, TX_TYPE 0x53). Selector verified locally:
///      cast sig "willPay((uint256,address,uint64,uint64,uint256,uint256,(address,uint256,bytes)[],bytes))"
///      == 0x1e0cf379. The interface contains only `willPay`; its ERC-165 id is
///      therefore the function selector 0x1e0cf379. Do not add functions here:
///      that would change the id and SponsorRegistry deposits would reject the contract.
///      IERC-165 is detected separately by SponsorRegistry.
interface ISponsor {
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

    /// @dev Non-static. The protocol calls this with `sender` as `msg.sender` before the body.
    ///      A `true` return keeps this frame's writes even if the body later reverts.
    function willPay(PaymentContext calldata ctx) external returns (bool willing);
}

/// @notice SponsorRegistry vault interface (Atlantic: 0x6971878d08a820dcd2ac83a879752788ade4f6c5).
/// @dev A payer must set a gas-price cap and lock funds above the water level
///      (max txs per block x per-tx gas limit x maxGasPrice) before the node will
///      sponsor anything through it: ~205 PROS at a 10 gwei cap, ~45 PROS at 2 gwei.
///      Exit is all-or-nothing: `withdraw` takes the full locked balance, stops
///      sponsorship while pending, and `claim` releases the funds to the payer
///      after `getWithdrawDelayBlocks()` blocks (256 on Atlantic, ~6 minutes).
interface ISponsorRegistry {
    /// @notice Lock `msg.value` in the vault for the caller (the payer itself).
    function lock() external payable;

    /// @notice Lock `msg.value` in the vault for `sponsor` (the payer).
    function lockFor(address sponsor) external payable;

    /// @notice PROS currently locked for `sponsor`.
    function lockedBalanceOf(address sponsor) external view returns (uint256);

    /// @notice Set the caller's vault gas-price cap. Call before locking;
    ///         raising the cap also raises the water level.
    function setMaxGasPrice(uint256 maxGasPrice) external;

    /// @notice Gas-price cap for `sponsor` (0 = unset, cannot sponsor).
    function maxGasPriceOf(address sponsor) external view returns (uint256);

    /// @dev `amount` must equal the full locked balance. Sponsorship stops
    ///      while the exit is pending.
    function withdraw(uint256 amount) external;

    /// @dev Callable once `getWithdrawDelayBlocks()` blocks have passed since
    ///      `withdraw`; sends the pending amount to the caller (the payer).
    function claim() external;

    /// @notice Pending exit for `sponsor`: amount (0 = none) and the block
    ///         from which `claim` succeeds.
    function withdrawalOf(address sponsor) external view returns (uint256 amount, uint256 readyBlock);

    /// @notice Blocks between `withdraw` and a successful `claim`.
    function getWithdrawDelayBlocks() external view returns (uint256);
}

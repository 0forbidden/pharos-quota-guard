// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Script, console} from "forge-std/Script.sol";
import {PharosQuotaGuard} from "../src/PharosQuotaGuard.sol";

/// @notice Deploys PharosQuotaGuard to Pharos Atlantic Testnet (chain id 688689).
///
/// @dev Usage (no private keys are stored in this repo — pass the deployer key
///      via the shell, e.g. cast wallet / --private-key, or a keystore):
///
///        export GUARD_OWNER=<admin address>
///        export VOUCHER_SIGNER=<EIP-712 voucher signer address>
///        export REGISTRY=0x6971878d08a820dcd2ac83a879752788ade4f6c5   # optional, Atlantic SponsorRegistry
///        export MAX_CALLS_PER_EPOCH=100              # optional, default 100 (0 = cap disabled)
///        export MAX_RESERVE_PER_TX_WEI=10000000000000000   # optional, 0.01 PROS
///        export MAX_VALUE_PER_TX_WEI=0               # optional, default 0
///
///        forge script script/Deploy.s.sol:Deploy \
///          --rpc-url https://atlantic.dplabs-internal.com \
///          --broadcast --private-key $DEPLOYER_PK
///
///      NOTE: `forge script` dry-runs fail against the public Atlantic RPC with
///      PARAM_VERIFY_ERROR (see DEPLOY.md). The proven bypass is
///      `cast send --create` with the creation bytecode + ABI-encoded
///      constructor args, which skips forge's simulation entirely.
///
///      After deployment, configure the guard (as GUARD_OWNER), in this order:
///        1. setVaultMaxGasPrice(10 gwei)   — BEFORE locking; sets the water
///           level (~205 PROS at 10 gwei, ~45 PROS at 2 gwei)
///        2. setAllowed(target, selector, true, gasCap) for each permitted call
///        3. setSenderQuota(sender, quotaWei) for each funded sender
///        4. fundAndLock{value: ...}() once funding is in hand (or the funder
///           calls SponsorRegistry.lockFor(guard) directly)
///      Do NOT commit a real .env: see .gitignore (*.env, .secrets/).
contract Deploy is Script {
    /// @dev Atlantic SponsorRegistry (starter-kit config.atlantic.json).
    address internal constant DEFAULT_REGISTRY = 0x6971878D08a820dCd2ac83a879752788aDE4F6C5;

    function run() external {
        address owner = vm.envOr("GUARD_OWNER", msg.sender);
        address voucherSigner = vm.envOr("VOUCHER_SIGNER", msg.sender);
        address registry = vm.envOr("REGISTRY", DEFAULT_REGISTRY);
        uint256 maxCallsPerEpoch = vm.envOr("MAX_CALLS_PER_EPOCH", uint256(100));
        uint256 maxReservePerTx = vm.envOr("MAX_RESERVE_PER_TX_WEI", uint256(0.01 ether));
        uint256 maxValuePerTx = vm.envOr("MAX_VALUE_PER_TX_WEI", uint256(0));

        vm.startBroadcast();
        PharosQuotaGuard guard = new PharosQuotaGuard(
            owner, voucherSigner, registry, maxCallsPerEpoch, maxReservePerTx, maxValuePerTx
        );
        vm.stopBroadcast();

        console.log("PharosQuotaGuard deployed at:", address(guard));
        console.log("owner:", guard.owner());
        console.log("voucherSigner:", guard.voucherSigner());
        console.log("registry:", address(guard.registry()));
        console.log("epoch:", guard.epoch());
        console.log("maxCallsPerEpoch:", guard.maxCallsPerEpoch());
        console.log("maxReservePerTx (wei):", guard.maxReservePerTx());
        console.log("ISponsor selector / ERC-165 id: 0x1e0cf379");
    }
}

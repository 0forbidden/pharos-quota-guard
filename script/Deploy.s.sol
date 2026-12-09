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
///        export PERIOD_SECONDS=86400        # optional, default 86400 (1 day)
///        export COOLDOWN_SECONDS=60         # optional, default 60
///        export MAX_RESERVE_PER_TX_WEI=10000000000000000   # optional, 0.01 PHRS
///        export MAX_VALUE_PER_TX_WEI=0      # optional, default 0
///
///        forge script script/Deploy.s.sol:Deploy \
///          --rpc-url https://atlantic.dplabs-internal.com \
///          --broadcast --private-key $DEPLOYER_PK
///
///      After deployment, configure the guard (as GUARD_OWNER):
///        * setAllowed(target, selector, true, gasCap) for each permitted call
///        * setSenderQuota(sender, quotaWei) for each funded sender
///        * fund this contract's SponsorRegistry vault via lock()/lockFor()
///          — the Registry probes supportsInterface(0x1e0cf379) on deposit.
///      Do NOT commit a real .env: see .gitignore (*.env, .secrets/).
contract Deploy is Script {
    function run() external {
        address owner = vm.envOr("GUARD_OWNER", msg.sender);
        address voucherSigner = vm.envOr("VOUCHER_SIGNER", msg.sender);
        uint256 periodSeconds = vm.envOr("PERIOD_SECONDS", uint256(86400));
        uint256 cooldownSeconds = vm.envOr("COOLDOWN_SECONDS", uint256(60));
        uint256 maxReservePerTx = vm.envOr("MAX_RESERVE_PER_TX_WEI", uint256(0.01 ether));
        uint256 maxValuePerTx = vm.envOr("MAX_VALUE_PER_TX_WEI", uint256(0));

        vm.startBroadcast();
        PharosQuotaGuard guard = new PharosQuotaGuard(
            owner, voucherSigner, periodSeconds, cooldownSeconds, maxReservePerTx, maxValuePerTx
        );
        vm.stopBroadcast();

        console.log("PharosQuotaGuard deployed at:", address(guard));
        console.log("owner:", guard.owner());
        console.log("voucherSigner:", guard.voucherSigner());
        console.log("periodSeconds:", guard.periodSeconds());
        console.log("cooldownSeconds:", guard.cooldownSeconds());
        console.log("maxReservePerTx (wei):", guard.maxReservePerTx());
        console.log("ISponsor selector / ERC-165 id: 0x1e0cf379");
    }
}

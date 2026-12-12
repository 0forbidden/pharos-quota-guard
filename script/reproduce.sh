#!/usr/bin/env bash
# reproduce.sh — deploy your own PharosQuotaGuard on Atlantic and configure it,
# exactly the way the live instance (0xa438cebe…) was deployed.
#
# Usage:
#   DEPLOYER_PK=0x... SENDER=0x... ./script/reproduce.sh [--dry-run]
#
# Env:
#   DEPLOYER_PK   private key of the deployer (becomes owner + voucher signer)
#   SENDER        address that gets a 0.02 PROS/epoch quota (your test sender)
#   RPC           default https://atlantic.dplabs-internal.com
#   REGISTRY      default SponsorRegistry 0x6971878d08a820dcd2ac83a879752788ade4f6c5
#   TARGET        allowlisted app, default ReferenceApp 0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983
#   SELECTOR      allowlisted selector, default 0xa444f5e9 (run(uint256))
#   GAS_CAP       per-selector gas cap, default 200000
#   CAP_GWEI      registry max gas price, default 10
#
# Notes:
#   - The public RPC rejects `forge script` dry-runs (PARAM_VERIFY_ERROR), so
#     this uses `cast send --create`, and pins --gas-price: with the default
#     maxFeePerGas the upfront gasLimit × maxFeePerGas reservation can exceed
#     a small deployer balance and fail with INSUFFICIENT_BALANCE.
#   - Funding the vault (lockFor) is a separate step: anyone can call
#     SponsorRegistry.lockFor(guard) with value; the water level at a 10 gwei
#     cap is ~205 PROS. On Atlantic testnet, ask the Pharos team (Track 1
#     funding) or lock your own testnet PROS.
set -euo pipefail
export PATH="$HOME/.foundry/bin:$PATH"

RPC="${RPC:-https://atlantic.dplabs-internal.com}"
REGISTRY="${REGISTRY:-0x6971878d08a820dcd2ac83a879752788ade4f6c5}"
TARGET="${TARGET:-0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983}"
SELECTOR="${SELECTOR:-0xa444f5e9}"
GAS_CAP="${GAS_CAP:-200000}"
CAP_GWEI="${CAP_GWEI:-10}"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

: "${DEPLOYER_PK:?set DEPLOYER_PK}"
: "${SENDER:?set SENDER}"
OWNER=$(cast wallet address --private-key "$DEPLOYER_PK")
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

run() {
  if [ "$DRY_RUN" = 1 ]; then echo "+ $*" | sed "s/$DEPLOYER_PK/<pk>/g"; else "$@"; fi
}

echo "== build"
run forge build --root "$ROOT"

BYTECODE=$(python3 -c "import json;print(json.load(open('$ROOT/out/PharosQuotaGuard.sol/PharosQuotaGuard.json'))['bytecode']['object'])" 2>/dev/null || echo "<bytecode>")
ARGS=$(cast abi-encode "constructor(address,address,address,uint256,uint256,uint256)" \
  "$OWNER" "$OWNER" "$REGISTRY" 100 10000000000000000 0)

echo "== deploy (owner = voucher signer = $OWNER)"
if [ "$DRY_RUN" = 1 ]; then
  echo "+ cast send --rpc-url $RPC --private-key <pk> --gas-limit 4000000 --gas-price 1100000000 --create <bytecode> $ARGS"
  GUARD="<guard-address>"
else
  GUARD=$(cast send --rpc-url "$RPC" --private-key "$DEPLOYER_PK" \
    --gas-limit 4000000 --gas-price 1100000000 \
    --create "$BYTECODE" "$ARGS" --json | python3 -c "import sys,json;print(json.load(sys.stdin)['contractAddress'])")
fi
echo "guard: $GUARD"

echo "== set registry cap ${CAP_GWEI} gwei (before any funding)"
run cast send --rpc-url "$RPC" --private-key "$DEPLOYER_PK" --gas-price 1100000000 \
  "$GUARD" "setVaultMaxGasPrice(uint256)" $((CAP_GWEI * 1000000000))

echo "== allowlist $TARGET $SELECTOR (gas cap $GAS_CAP)"
run cast send --rpc-url "$RPC" --private-key "$DEPLOYER_PK" --gas-price 1100000000 \
  "$GUARD" "setAllowed(address,bytes4,bool,uint256)" "$TARGET" "$SELECTOR" true "$GAS_CAP"

echo "== quota for sender $SENDER (0.02 PROS/epoch)"
run cast send --rpc-url "$RPC" --private-key "$DEPLOYER_PK" --gas-price 1100000000 \
  "$GUARD" "setSenderQuota(address,uint256)" "$SENDER" 20000000000000000

cat <<EOF

Done. Next steps:
  1. Fund the vault: SponsorRegistry.lockFor($GUARD) with value
     (water level ~205 PROS at a 10 gwei cap).
  2. Issue a voucher: EIP-712 sign Voucher(sender, target, selector, epoch,
     nonce) with the signer key; payerData = abi.encode(voucher) (256 bytes).
     Domain: name PharosQuotaGuard, version 1, chainId 688689,
     verifyingContract $GUARD (see SUBMISSION_PROOF.md §7).
  3. Send a sponsored tx, e.g. with the starter kit:
     ./lab send --payer $GUARD --account A --to $TARGET \\
       --data ${SELECTOR}0000000000000000000000000000000000000000000000000000000000000001 \\
       --gas-limit $GAS_CAP --payer-data <voucher-hex> --broadcast
EOF

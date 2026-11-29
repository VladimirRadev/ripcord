#!/usr/bin/env bash
# Deploys the whole Ripcord testnet setup in dependency order:
#   1. origin market  (Unichain Sepolia): rcETH/rcUSD tokens + Uniswap v4 pool the reactive contract watches
#   2. destination market (Base Sepolia): rcETH/rcUSD tokens + Uniswap v4 pool the vault sells into
#   3. RipcordReactive on Reactive Lasna, subscribed to the origin pool's Swap events
#   4. bindVault on Lasna with the vault's precomputed address, so the reactive contract is subscribed to the
#      vault's rule events before the vault exists (no rule can be created unwatched)
#   5. RipcordVault on Base Sepolia, authorising that reactive contract (checked against the precomputed address)
# Requires: PK (testnet deployer key) and the four RPC URLs below in the environment.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${PK:?set PK to the testnet deployer private key}"
UNICHAIN_SEPOLIA_RPC=${UNICHAIN_SEPOLIA_RPC:-https://sepolia.unichain.org}
BASE_SEPOLIA_RPC=${BASE_SEPOLIA_RPC:-https://sepolia.base.org}
LASNA_RPC=${LASNA_RPC:-https://lasna-rpc.rnk.dev/}

# Official addresses (docs.uniswap.org/contracts/v4/deployments, dev.reactive.network/origins-and-destinations)
UNI_POOL_MANAGER=0x00B036B58a818B1BC34d502D3fE730Db729e62AC
UNI_LIQUIDITY_ROUTER=0x5fa728C0A5cfd51BEe4B060773f50554c0C8A7AB
BASE_POOL_MANAGER=0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408
BASE_LIQUIDITY_ROUTER=0x37429cD17Cb1454C34E7F50b09725202Fd533039
BASE_CALLBACK_PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585

D=deployments
mkdir -p "$D"
json() { python3 -I -c "import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$1" "$2"; }

if [ ! -f "$D/unichain-sepolia.market.json" ]; then
  POOL_MANAGER=$UNI_POOL_MANAGER LIQUIDITY_ROUTER=$UNI_LIQUIDITY_ROUTER MARKET_OUT=$D/unichain-sepolia.market.json \
    forge script script/DeployMarket.s.sol --rpc-url "$UNICHAIN_SEPOLIA_RPC" --private-key "$PK" --broadcast --slow
fi

if [ ! -f "$D/base-sepolia.market.json" ]; then
  POOL_MANAGER=$BASE_POOL_MANAGER LIQUIDITY_ROUTER=$BASE_LIQUIDITY_ROUTER MARKET_OUT=$D/base-sepolia.market.json \
    forge script script/DeployMarket.s.sol --rpc-url "$BASE_SEPOLIA_RPC" --private-key "$PK" --broadcast --slow
fi

if [ ! -f "$D/lasna.reactive.json" ]; then
  ORIGIN_MARKET=$D/unichain-sepolia.market.json DEST_CHAIN_ID=84532 REACTIVE_OUT=$D/lasna.reactive.json \
    forge script script/DeployReactive.s.sol --rpc-url "$LASNA_RPC" --private-key "$PK" --broadcast --slow
fi
REACTIVE=$(json "$D/lasna.reactive.json" reactive)

if [ ! -f "$D/base-sepolia.vault.json" ]; then
  ME=$(cast wallet address --private-key "$PK")
  NONCE=$(cast nonce "$ME" --rpc-url "$BASE_SEPOLIA_RPC")
  PREDICTED=$(cast compute-address "$ME" --nonce "$NONCE" | awk '{print $NF}')
  BOUND=$(cast call "$REACTIVE" 'vault()(address)' --rpc-url "$LASNA_RPC")
  if [ "$BOUND" = "0x0000000000000000000000000000000000000000" ]; then
    cast send "$REACTIVE" 'bindVault(address)' "$PREDICTED" --rpc-url "$LASNA_RPC" --private-key "$PK" >/dev/null
    BOUND=$PREDICTED
  fi
  [ "$(cast to-check-sum-address "$BOUND")" = "$(cast to-check-sum-address "$PREDICTED")" ] ||
    { echo "reactive is bound to $BOUND but the next vault would be $PREDICTED" >&2; exit 1; }
  DEST_MARKET=$D/base-sepolia.market.json REACTIVE=$REACTIVE CALLBACK_PROXY=$BASE_CALLBACK_PROXY \
    VAULT_OUT=$D/base-sepolia.vault.json \
    forge script script/DeployVault.s.sol --rpc-url "$BASE_SEPOLIA_RPC" --private-key "$PK" --broadcast --slow
  [ "$(cast to-check-sum-address "$(json "$D/base-sepolia.vault.json" vault)")" = "$(cast to-check-sum-address "$PREDICTED")" ] ||
    { echo "vault landed at an unexpected address" >&2; exit 1; }
fi
VAULT=$(json "$D/base-sepolia.vault.json" vault)

echo "reactive (Lasna)      $REACTIVE"
echo "vault (Base Sepolia)  $VAULT"

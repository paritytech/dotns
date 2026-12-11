#!/usr/bin/env bash
#
# Shared gas-price helper for the deploy scripts. This file is SOURCED, not
# executed, by run.sh and factory.sh.
#
# forge prices a whole script at the eth_gasPrice it reads when the script
# starts, and on pallet-revive that is exactly the base fee, so a base-fee rise
# mid-stage rejects the next transaction. Each stage is broadcast at twice the
# current price instead. pallet-revive caps the effective gas price at the base
# fee and pays no tip, so the margin costs nothing.

# Prints `--with-gas-price <wei>` for the current price on RPC_URL.
deploy_gas_price_args() {
  local price
  price=$(cast gas-price --rpc-url "$RPC_URL")
  printf -- '--with-gas-price %s' "$((price * 2))"
}

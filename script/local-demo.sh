#!/usr/bin/env bash
# Plays out the PactLiquidity demo story on a local anvil chain (DEMO ONLY, anvil's public test keys).
#
#   anvil &
#   DEMO_CURATOR_KEYS=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d,0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a \
#     forge script script/DeployPact.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
#     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
#   (cd web && npm run sync)
#   ./script/local-demo.sh          # RPC=http://127.0.0.1:<port> ./script/local-demo.sh for anvil on another port
#
# Story: traders generate fees -> the price leaves every vault's range -> Pact Labs fixes Seat A within hours, the
# approval and 2-of-3 vaults are fixed by proposal -> Range Desk neglects Seat B for a day -> a reporter slashes
# Range Desk -> Delta Works takes the now-free Seat B and fixes it -> more trading, fees collected, seat tax paid.
set -euo pipefail
cd "$(dirname "$0")/.."

RPC=${RPC:-http://127.0.0.1:8545}
K0=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 # deployer, "Pact Labs"
K1=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d # "Range Desk"
K2=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a # "Delta Works"
K3=0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6 # reporter
C1=$(cast wallet address $K1); C2=$(cast wallet address $K2); C0=$(cast wallet address $K0)

FACTORY=$(node -e "console.log(require('./web/src/generated/deployments.json')['31337'].factory)")
ROUTER=$(node -e "console.log(require('./web/src/generated/deployments.json')['31337'].router)")
field() { cast call "$FACTORY" "vaultAt(uint256)((address,address,address,uint64))" "$1" --rpc-url "$RPC" | tr -d '()' | cut -d, -f"$2" | tr -d ' '; }
VAULTS=$(cast call "$FACTORY" "vaultCount()(uint256)" --rpc-url "$RPC" | awk '{print $1}')
[ "$VAULTS" -ge 4 ] || { echo "Found $VAULTS vault(s), the story needs 4: deploy with DEMO_CURATOR_KEYS as shown above." >&2; exit 1; }
SEAT_A_M=$(field 0 2); SEAT_B_V=$(field 1 1); SEAT_B_M=$(field 1 2); APPR_M=$(field 2 2); COLL_M=$(field 3 2)

send() { local key=$1; shift; cast send --private-key "$key" --rpc-url "$RPC" "$@" >/dev/null; }
warp() { cast rpc evm_increaseTime "$1" --rpc-url "$RPC" >/dev/null; cast rpc evm_mine --rpc-url "$RPC" >/dev/null; }
# Arguments go after `--`, so a negative tick isn't read as a flag.
act() { forge script script/DemoActivity.s.sol --sig "$1" --rpc-url "$RPC" --broadcast --private-key $K0 -- "${@:2}" >/dev/null 2>&1; }

RANGE=$(cast call "$SEAT_B_V" "activeRange()(int24,int24)" --rpc-url "$RPC" | awk '{print $1}' | tr '\n' ' ')
LO=$(echo $RANGE | cut -d' ' -f1); HI=$(echo $RANGE | cut -d' ' -f2); C=$(( (LO + HI) / 2 ))
NEW_LO=$((C - 900)); NEW_HI=$((C - 300))

echo "1/7 traders generate fees";              act "swaps(address,address,uint256)" $FACTORY $ROUTER 3; warp 7200
echo "2/7 the price falls out of every range"; act "moveTo(address,address,int24)" $FACTORY $ROUTER $((C - 600))
echo "3/7 curators react at different speeds"
warp 1800;  send $K0 "$SEAT_A_M" "rebalance(int24,int24)" -- $NEW_LO $NEW_HI          # Pact Labs: 30 minutes
APPR_ID=$(cast call "$APPR_M" "proposalCount()(uint256)" --rpc-url "$RPC" | awk '{print $1}')
warp 7200;  send $K1 "$APPR_M" "propose(int24,int24)" -- $NEW_LO $NEW_HI           # approval vault: 2.5 hours
            send $K0 "$APPR_M" "approve(uint256)" "$APPR_ID"
            send $K0 "$APPR_M" "execute(uint256)" "$APPR_ID"
COLL_ID=$(cast call "$COLL_M" "proposalCount()(uint256)" --rpc-url "$RPC" | awk '{print $1}')
warp 14400; send $K1 "$COLL_M" "propose(int24,int24)" -- $NEW_LO $NEW_HI           # 2-of-3 vault: 6.5 hours
            send $K2 "$COLL_M" "approve(uint256)" "$COLL_ID"   # second signer
            send $K0 "$COLL_M" "execute(uint256)" "$COLL_ID"
echo "4/7 Range Desk neglects Seat B for over a day"; warp 64000
echo "5/7 a reporter slashes Range Desk on Seat B";  send $K3 "$SEAT_B_M" "slash(address)" "$C1"
echo "6/7 Delta Works takes the free seat and fixes Seat B"
WETH=$(cast call "$SEAT_B_M" "bondToken()(address)" --rpc-url "$RPC")
send $K0 "$WETH" "mint(address,uint256)" "$C2" 1000000000000000000
send $K2 "$WETH" "approve(address,uint256)" "$SEAT_B_M" 1000000000000000000
send $K2 "$SEAT_B_M" "buySeat(uint256,uint256,uint256)" 0 80000000000000000 30000000000000000
send $K2 "$SEAT_B_M" "rebalance(int24,int24)" -- $NEW_LO $NEW_HI
echo "7/7 more trading; fees collected; seat tax paid to LPs"
act "swaps(address,address,uint256)" $FACTORY $ROUTER 3; warp 3600
for i in 0 1 2 3; do send $K0 "$(field $i 1)" "collectFees()"; done
send $K0 "$SEAT_A_M" "settleSeatTax()"; send $K0 "$SEAT_B_M" "settleSeatTax()"
echo "done. Seat B holder: $(cast call "$SEAT_B_M" "seatHolder()(address)" --rpc-url "$RPC") (Delta Works = $C2)"

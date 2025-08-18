// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Script.sol";
import {CurveBaseAprOracleRing} from "contracts/CurveBaseAprOracleRing.sol";

/*
Deployment Script (Base L2)
==========================
Uses Foundry broadcast to deploy the CurveBaseAprOracleRing contract to Base (chain id 8453).

Environment variables required (add to .env – NEVER commit private key / mnemonic):
  export BASE_RPC_URL="https://base-mainnet.g.alchemy.com/v2/…"   # or other provider
  export PRIVATE_KEY="0xYOUR_PRIVATE_KEY"                         # deployer EOA key (hex, no quotes optional)
  export CURVE_LP_ADDRESS=0x...                                    # pool address (already in your .env for mainnet; set Base pool)
  export CAPACITY=64                                               # uint (>=8, <=8192)
  export MAX_LOOKBACK=86400                                        # seconds (>=3600). Must satisfy (CAPACITY-1)*1800 >= MAX_LOOKBACK given default minInterval=1800

Optional (post-deploy) you can call setParams() via cast if you wish to change minInterval / lookback / tolerance. The constructor enforces span with default minInterval=1800.

Run (simulation / dry-run, no tx sent):
  forge script script/DeployCurveBaseAprOracleRing.s.sol:DeployCurveBaseAprOracleRing \
    --fork-url $BASE_RPC_URL -vvvv

Broadcast (sends tx):
  forge script script/DeployCurveBaseAprOracleRing.s.sol:DeployCurveBaseAprOracleRing \
    --rpc-url $BASE_RPC_URL --broadcast -vvvv

(Optionally add --verify if you configure etherscan/api-key for Base in foundry.toml).
*/

contract DeployCurveBaseAprOracleRing is Script {
    function run() external returns (CurveBaseAprOracleRing oracle) {
        // Load env vars
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address pool = vm.envAddress("CURVE_LP_ADDRESS");
        uint256 capRaw = vm.envUint("CAPACITY");
        uint256 lookback = vm.envUint("MAX_LOOKBACK");
        require(capRaw <= type(uint16).max, "cap>uint16");
        uint16 capacity = uint16(capRaw);

        vm.startBroadcast(pk);
        oracle = new CurveBaseAprOracleRing(pool, capacity, lookback);
        vm.stopBroadcast();

        console2.log("CurveBaseAprOracleRing deployed", address(oracle));
        console2.log("  pool", pool);
        console2.log("  capacity", capacity);
        console2.log("  maxLookback", lookback);
    }
}

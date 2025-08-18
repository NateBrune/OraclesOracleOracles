// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Script.sol";
import {CurveBaseAprOracleRing} from "contracts/CurveBaseAprOracleRingV2.sol";

/*
Deploy using a Foundry keystore account (imported via `cast wallet import deployer`).
No PRIVATE_KEY env required; pass `--account deployer` on forge script CLI.
Env vars required:
  CURVE_LP_ADDRESS
  CAPACITY
  MAX_LOOKBACK
Example:
  forge script script/DeployWithAccount.s.sol:DeployWithAccount \
    --rpc-url $BASE_RPC_URL --account deployer --broadcast -vvvv
*/
contract DeployWithAccount is Script {
    function run() external returns (CurveBaseAprOracleRing oracle) {
    address pool = vm.envAddress("CURVE_LP_ADDRESS");

    // Support correct CAPACITY var, common typo CAPCITY, else default 64
    uint256 capRaw;
    if (vm.envExists("CAPACITY")) {
      capRaw = vm.envUint("CAPACITY");
    } else if (vm.envExists("CAPCITY")) { // typo fallback
      capRaw = vm.envUint("CAPCITY");
    } else {
      capRaw = 64; // sane default
    }

    // MAX_LOOKBACK (default 86400 if unset)
    uint256 lookback = vm.envOr("MAX_LOOKBACK", uint256(86400));
        require(capRaw <= type(uint16).max, "cap>uint16");
        uint16 capacity = uint16(capRaw);

        // forge handles unlocking the keystore account specified on CLI
        vm.startBroadcast();
        oracle = new CurveBaseAprOracleRing(pool, capacity, lookback);
        vm.stopBroadcast();

        console2.log("Deployed (acct script) oracle", address(oracle));
    }
}

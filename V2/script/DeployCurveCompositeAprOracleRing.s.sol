// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Script.sol";
import "../contracts/CurveCompositeAprOracleRing.sol";

contract DeployCurveCompositeAprOracleRingScript is Script {
    function run() external {
        address pool = vm.envAddress("CURVE_LP_ADDRESS");
        uint256 maxLookback = vm.envUint("MAX_LOOKBACK");
        uint16 capacity = uint16(vm.envUint("CAPACITY"));
        uint256 minInterval = vm.envUint("MIN_INTERVAL");
        address[] memory valueIndexAddresses = new address[](1);
        valueIndexAddresses[0] = vm.envAddress("VALUE_INDEX_ADDRESS");
        uint96[] memory weights = new uint96[](1);
        weights[0] = uint96(1e18); // 100% weight for single index

        vm.startBroadcast();
        CurveCompositeAprOracleRing instance = new CurveCompositeAprOracleRing(
            pool,
            maxLookback,
            capacity,
            minInterval,
            valueIndexAddresses,
            weights
        );
        vm.stopBroadcast();
        console.log("Deployed CurveCompositeAprOracleRing at:", address(instance));
    }
}

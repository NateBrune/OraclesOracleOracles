// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Script.sol";
import {UniV3TwapIndexRingV2} from "contracts/ValueIndexUniswapRing.sol";
import {IUniswapV3PoolLike} from "contracts/interfaces/IUniswapV3PoolLike.sol";

/*
Deploy UniV3TwapIndexRingV2 for cbETH/WETH on Base (or any chain) using a Foundry keystore account.

Required / optional env vars:
  UNIV3_POOL          (address)  Required: existing Uniswap V3 pool address (cbETH/WETH)
  ASSET_TOKEN         (address)  Required: cbETH token address
  BASE_TOKEN          (address)  Required: WETH token address ("base" side of the index)
  TWAP_WINDOW         (uint32)   Optional: seconds (default 300)
  CAPACITY            (uint16)   Optional: ring capacity (default 289 => spans 30d @ 2.5h)
  MIN_INTERVAL        (uint256)  Optional: min seconds between stored samples (default 9000 = 2.5h)
  MAX_LOOKBACK        (uint256)  Optional: max lookback seconds (default 30 days)

Example:
  forge script script/DeployCbEthValueIndex.s.sol:DeployCbEthValueIndex \
    --rpc-url $BASE_RPC_URL --account deployer --broadcast -vvvv \
    --sig "run()" \
    --slow

Span Constraint:
  Ensure (capacity-1) * MIN_INTERVAL >= MAX_LOOKBACK else historical queries may revert.

After deployment you can call snapshot() periodically (keeper / automation) to build history.
*/
contract DeployCbEthValueIndex is Script {
    function run() external returns (UniV3TwapIndexRingV2 idx) {
        address pool = vm.envAddress("UNIV3_POOL");
        address asset = vm.envAddress("ASSET_TOKEN");
        address base = vm.envAddress("BASE_TOKEN");
        uint32 window = uint32(vm.envOr("TWAP_WINDOW", uint256(300))); // 5m TWAP window
        
        // Defaults target 30d history with 2.5h spacing: span = (289-1)*9000 = 2,592,000s
        uint256 capRaw = vm.envOr("CAPACITY", uint256(289));
        require(capRaw <= type(uint16).max, "cap>u16");
        uint16 capacity = uint16(capRaw);

        uint256 minInterval = vm.envOr("MIN_INTERVAL", uint256(9000)); // 2.5h
        uint256 maxLookback = vm.envOr("MAX_LOOKBACK", uint256(30 days));

        // Enforce span requirement strictly: (capacity-1)*minInterval must cover maxLookback
        uint256 span = (capacity - 1) * minInterval;
        require(span >= maxLookback, "span<lookback");

        vm.startBroadcast();
        idx = new UniV3TwapIndexRingV2(pool, asset, base, window, capacity, minInterval, maxLookback);
        vm.stopBroadcast();

        console2.log("UniV3TwapIndexRingV2 deployed", address(idx));
        console2.log("  pool", pool);
        console2.log("  asset", asset);
        console2.log("  base", base);
        console2.log("  window", window);
        console2.log("  capacity", capacity);
        console2.log("  minInterval", minInterval);
        console2.log("  maxLookback", maxLookback);
    }
}

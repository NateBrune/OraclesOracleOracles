// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

// Minimalistic mock of Uniswap V3 pool for TWAP oracle testing.
contract MockUniV3Pool {
    struct Observation { int56 tickCumulative; uint32 blockTimestamp; }

    address public immutable token0Addr;
    address public immutable token1Addr;

    int24 public currentTick;
    uint160 public sqrtPriceX96; // not strictly needed for TWAP path

    Observation[] public observations; // append-only simplified (no circular behavior)

    constructor(address _token0, address _token1, int24 _tick) {
        token0Addr = _token0; token1Addr = _token1; currentTick = _tick;
        sqrtPriceX96 = 0; // unused
        observations.push(Observation({tickCumulative: 0, blockTimestamp: uint32(block.timestamp)}));
    }

    function setTick(int24 t) external {
        // Advance one synthetic observation at current timestamp with cumulative progression
        int56 lastCum = observations[observations.length-1].tickCumulative;
        uint32 lastTs = observations[observations.length-1].blockTimestamp;
        if (block.timestamp == lastTs) {
            currentTick = t; return; // same block update
        }
        int56 newCum = lastCum + int56(currentTick) * int56(uint56(block.timestamp - lastTs));
        observations.push(Observation({tickCumulative: newCum, blockTimestamp: uint32(block.timestamp)}));
        currentTick = t;
    }

    // Advance time helper (for tests via vm.warp then setTick or explicit call)

    function token0() external view returns (address) { return token0Addr; }
    function token1() external view returns (address) { return token1Addr; }

    function slot0() external view returns (
        uint160 sqrtP,
        int24 tick,
        uint16 observationIndex,
        uint16 observationCardinality,
        uint16 observationCardinalityNext,
        uint8 feeProtocol,
        bool unlocked
    ) {
        return (sqrtPriceX96, currentTick, uint16(observations.length-1), uint16(observations.length), uint16(observations.length), 0, true);
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        uint len = secondsAgos.length;
        tickCumulatives = new int56[](len);
        secondsPerLiquidityCumulativeX128s = new uint160[](len);
        for (uint i; i < len; ++i) {
            uint32 secondsAgo = secondsAgos[i];
            uint32 targetTs = uint32(block.timestamp) - secondsAgo;
            // linear search for simplicity; test scale small
            // Find two surrounding observations
            Observation memory prev = observations[0];
            for (uint j=1; j<observations.length; j++) {
                Observation memory obs = observations[j];
                if (obs.blockTimestamp == targetTs) { tickCumulatives[i] = obs.tickCumulative; break; }
                if (obs.blockTimestamp > targetTs) {
                    // interpolate cumulative: prevCum + tick * dt
                    int56 cum = prev.tickCumulative + int56(currentTick) * int56(uint56(targetTs - prev.blockTimestamp));
                    tickCumulatives[i] = cum;
                    break;
                }
                prev = obs;
                if (j == observations.length-1) {
                    // target newer than last recorded cumulative: extend using last tick
                    int56 cum2 = obs.tickCumulative + int56(currentTick) * int56(uint56(targetTs - obs.blockTimestamp));
                    tickCumulatives[i] = cum2;
                }
            }
        }
    }
}

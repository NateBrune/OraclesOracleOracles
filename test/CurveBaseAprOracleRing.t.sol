// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import {MockCurvePool} from "contracts/mocks/MockCurvePool.sol";
import {CurveBaseAprOracleRing} from "contracts/CurveBaseAprOracleRing.sol";

contract CurveBaseAprOracleRingTest is Test {
    MockCurvePool pool;
    CurveBaseAprOracleRing oracle;

    uint16 constant CAP = 64;

    function setUp() public {
        pool = new MockCurvePool(1_000_000_000_000_000_000); // 1.0 * 1e18
        oracle = new CurveBaseAprOracleRing(address(pool), CAP, 400 days);
        // reduce interval for tests
        vm.prank(oracle.owner());
        oracle.setParams(60, 400 days, 10); // 1 min minInterval, 0.1% tolerance
    }

    function _advance(uint256 secs, uint256 newVp) internal {
        // jump time and set vp then snapshot
        vm.warp(block.timestamp + secs);
        pool.set_virtual_price(newVp);
        oracle.snapshot();
    }

    function testInitialSnapshot() public {
        oracle.snapshot();
        (uint256 ts, uint256 vp) = oracle.latest();
        assertEq(vp, 1e18);
        assertEq(ts, block.timestamp);
    }

    function testAPRWindowLinear() public {
        oracle.snapshot();
        // Simulate ~0.1% growth over 1 day
        uint256 start = block.timestamp;
        // daily growth 10 bps -> new vp = 1.001 * 1e18
        _advance(24 hours, 1_001_000_000_000_000_000);
        // APR for 1d window ~ 0.001 * 365 = 0.365 -> 36.5% *1e18
        uint256 aprWad = oracle.aprForWindow(24 hours);
        // Accept small deviation due to integer rounding
        assertApproxEqRel(aprWad, uint256(365_000_000_000_000_000), 1e15); // 0.1% tolerance
    }

    function testObserveBatch() public {
        oracle.snapshot();
        _advance(2 hours, 1_000_500_000_000_000_000); // +0.05%
        _advance(2 hours, 1_001_000_000_000_000_000); // +0.1%
        uint32[] memory lookbacks = new uint32[](3);
        lookbacks[0] = 0;
        lookbacks[1] = 2 hours;
        lookbacks[2] = 4 hours;
        uint256[] memory vps = oracle.observe(lookbacks);
        assertEq(vps.length, 3);
        assertEq(vps[0], 1_001_000_000_000_000_000);
        // 2h ago between middle and latest => interpolation slightly below 1.001
        assertGt(vps[1], 1_000_500_000_000_000_000); // should be > mid vp
        assertLt(vps[1], 1_001_000_000_000_000_000);
        assertEq(vps[2], 1_000_000_000_000_000_000);
    }

    function testCapacityWrap() public {
        oracle.snapshot();
        uint256 base = 1e18;
        for (uint256 i; i < CAP + 5; ++i) {
            _advance(61, base + (i+1)*1e14); // +1e-4 each minute
        }
        // oldest should have advanced beyond first
        (uint256 oldestTs, uint256 oldestVp) = oracle.oldest();
        (uint256 newestTs, uint256 newestVp) = oracle.latest();
        assertTrue(newestTs > oldestTs);
        assertTrue(newestVp > oldestVp);
        // window smaller than total span
        uint256 aprShort = oracle.aprForWindow(3600); // 1h
        assertGt(aprShort, 0);
    }

    function testAprBetweenSubrange() public {
        oracle.snapshot();
        _advance(3 hours, 1_000_300_000_000_000_000); // +0.03%
        _advance(3 hours, 1_000_600_000_000_000_000); // +0.06%
        _advance(3 hours, 1_000_900_000_000_000_000); // +0.09%
        // APR between 9h..3h ago (middle growth) vs full 9h window
        uint256 subApr = oracle.aprBetween(9 hours, 3 hours);
        uint256 fullApr = oracle.aprForWindow(9 hours);
        assertGt(fullApr, subApr);
    }
}

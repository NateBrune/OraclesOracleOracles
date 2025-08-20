// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import "../contracts/CurveBaseAprOracleRingV2.sol";

contract MockCurvePoolV2 {
    uint256 public vp;
    constructor(uint256 _vp) { vp = _vp; }
    function setVp(uint256 _vp) external { vp = _vp; }
    function get_virtual_price() external view returns (uint256) { return vp; }
}

contract CurveBaseAprOracleRingV2Test is Test {
    MockCurvePoolV2 pool;
    CurveBaseAprOracleRing oracle;

    uint16 constant CAPACITY = 64;
    uint256 constant MAX_LOOKBACK = 30 days; // <= (CAPACITY-1)*1800? (63*1800 = 113400 < 30d) so need larger capacity for production; fine for tests using shorter windows.

    function setUp() public {
        pool = new MockCurvePoolV2(1e18);
        // Pick parameters so constructor span check passes:
        // Need MAX_LOOKBACK <= (capacity-1)*minInterval (minInterval default 1800)
        // For CAPACITY=64 => span = 113,400 seconds (~31.5h)
    // Use custom 1800s interval for existing test timing assumptions
    oracle = new CurveBaseAprOracleRing(address(pool), 100_000, CAPACITY, 1800); // pool, lookback, capacity, interval (< span ( (64-1)*1800 ))
        // Fast-forward a bit to avoid secondsAgo edge in early tests
        vm.warp(block.timestamp + 1);
    }

    // --- Helpers ---
    function _warpAndBump(uint256 secs, uint256 newVp) internal {
        vm.warp(block.timestamp + secs);
        pool.setVp(newVp);
    }
    function _snapshot() internal {
        oracle.snapshot();
    }

    // --- Constructor / Span ---
    function testConstructorSpanEnforcedV2() public {
        // Revert when requested lookback exceeds span: (8-1)*1800 = 12600
        vm.expectRevert(CurveBaseAprOracleRing.SpanInsufficient.selector);
    new CurveBaseAprOracleRing(address(pool), 12_601, 8, 1800);
    }

    function testConstructorDefaultCapacityV2() public {
        // Using 30d lookback with capacity=288 and minInterval=9000 will exceed span ((288-1)*9000=2,583,000 < 2,592,000)
        // So expect span revert if we try full 30d; then deploy with 29d lookback.
    vm.expectRevert(CurveBaseAprOracleRing.SpanInsufficient.selector);
    new CurveBaseAprOracleRing(address(pool), 30 days, 0, 0);
    CurveBaseAprOracleRing d = new CurveBaseAprOracleRing(address(pool), 29 days, 0, 0);
        assertEq(d.count(), 0);
    }

    function testConstructorBadPoolV2() public {
        vm.expectRevert(bytes("pool=0"));
    new CurveBaseAprOracleRing(address(0), 3600, 8, 1800);
    }

    function testConstructorBadCapLowV2() public {
        vm.expectRevert(bytes("bad cap"));
    new CurveBaseAprOracleRing(address(pool), 3600, 4, 1800);
    }

    function testConstructorBadCapHighV2() public {
        vm.expectRevert(bytes("bad cap"));
    new CurveBaseAprOracleRing(address(pool), 3600, 9000, 1800);
    }

    function testConstructorBadLookbackLowV2() public {
        vm.expectRevert(bytes("bad lookback"));
    new CurveBaseAprOracleRing(address(pool), 1800, 8, 1800); // < 1 hour
    }

    function testConstructorBadLookbackHighV2() public {
        vm.expectRevert(bytes("bad lookback"));
    new CurveBaseAprOracleRing(address(pool), 731 days, 8, 1800); // > 730 days
    }

    // --- Snapshot first write ---
    function testInitialSnapshotV2() public {
        assertEq(oracle.count(), 0);
        _snapshot();
        (uint256 tsLatest, uint256 vpLatest) = oracle.latest();
        assertEq(oracle.count(), 1);
        assertEq(vpLatest, 1e18);
        assertEq(tsLatest, block.timestamp);
    }

    function testInitialSnapshotVpZeroRevertsV2() public {
        // New instance with pool vp set to 0
        MockCurvePoolV2 pool2 = new MockCurvePoolV2(0);
    CurveBaseAprOracleRing oracle2 = new CurveBaseAprOracleRing(address(pool2), 7 * 1800, 8, 1800);
        vm.expectRevert(bytes("vp=0"));
        oracle2.snapshot();
    }

    function testSameBlockRevertV2() public {
        _snapshot();
        vm.expectRevert(bytes("same block"));
        oracle.snapshot();
    }

    function testMinIntervalSkipV2() public {
        _snapshot();
        uint16 before = oracle.count();
        // Advance less than minInterval (1800)
        _warpAndBump(600, 1e18 + 10);
        uint256 ret = oracle.snapshot(); // silent skip
        assertEq(ret, 1e18 + 10);
        assertEq(oracle.count(), before);
    }

    function testToleratedDecreaseAcceptedV2() public {
        _snapshot();
        // Advance >= minInterval
        _warpAndBump(1800, 1e18 - (1e18 * 2 / 10_000)); // 2 bps drop (tolerance 5)
        _snapshot();
        (, uint256 vpLatest) = oracle.latest();
        assertApproxEqAbs(vpLatest, 1e18 - (1e18 * 2 / 10_000), 1); // exact drop stored
    }

    function testToleratedDecreaseAtLimitV2() public {
        _snapshot();
        _warpAndBump(1800, 1e18 - (1e18 * 5 / 10_000)); // exact 5 bps drop
        _snapshot();
        (, uint256 vpLatest) = oracle.latest();
        assertApproxEqAbs(vpLatest, 1e18 - (1e18 * 5 / 10_000), 1);
    }

    function testExcessiveDecreaseRevertsV2() public {
        _snapshot();
        _warpAndBump(1800, 1e18 - (1e18 * 10 / 10_000)); // 10 bps > 5 bps tolerance
        vm.expectRevert(bytes("vp drop"));
        oracle.snapshot();
    }

    // --- setParams ---
    function testSetParamsSuccessV2() public {
        // New minInterval 900, maxLookback must be <= (64-1)*900 = 56,700
        oracle.setParams(900, 50_000, 7);
        assertEq(oracle.minInterval(), 900);
        assertEq(oracle.maxLookback(), 50_000);
        assertEq(oracle.tolerateDecreaseBps(), 7);
    }

    function testSetParamsSpanEnforcedV2() public {
        vm.expectRevert(CurveBaseAprOracleRing.SpanInsufficient.selector);
        oracle.setParams(900, 56_701, 5);
    }

    function testSetParamsBadIntervalRevertsV2() public {
        vm.expectRevert(bytes("bad interval"));
        oracle.setParams(30, 1000, 5);
    }

    function testSetParamsBadIntervalHighRevertsV2() public {
        vm.expectRevert(bytes("bad interval"));
        oracle.setParams(2 days + 1, 50_000, 5);
    }

    function testSetParamsBadLookbackRevertsV2() public {
        vm.expectRevert(bytes("bad lookback"));
        oracle.setParams(120, 30 minutes, 5); // < 1 hour
    }

    function testSetParamsBadLookbackHighV2() public {
        vm.expectRevert(bytes("bad lookback"));
        oracle.setParams(120, 731 days, 5);
    }

    function testSetParamsHighBpsRevertsV2() public {
        vm.expectRevert(bytes("bps high"));
        oracle.setParams(120, 4000, 20_001);
    }

    function testSetParamsToleranceAtLimitV2() public {
        oracle.setParams(900, 50_000, 10_000); // at limit
        assertEq(oracle.tolerateDecreaseBps(), 10_000);
    }

    function testSetParamsNotOwnerRevertsV2() public {
        vm.prank(address(0xB0B));
        vm.expectRevert(bytes("not owner"));
        oracle.setParams(900, 50_000, 5);
    }

    // --- Ownership ---
    function testTransferOwnershipV2() public {
        address newOwner = address(0xBEEF);
        oracle.transferOwnership(newOwner);
        assertEq(oracle.owner(), newOwner);
        vm.prank(newOwner);
        oracle.setParams(1200, 60_000, 6); // works
    }

    function testTransferOwnershipZeroRevertsV2() public {
        vm.expectRevert(bytes("0 owner"));
        oracle.transferOwnership(address(0));
    }

    // --- Consult & Interpolation ---
    function testConsultInterpolationV2() public {
        _snapshot(); // t0
        uint256 base = 1e18;
        for (uint256 i = 1; i <= 5; i++) {
            _warpAndBump(1800, base + i * 1e15); // +0.001 per step approx
            _snapshot();
        }
    // Interpolate halfway between the last two snapshots (t4 and t5)
    // Last snapshot (t5) at now, previous (t4) 1800s ago. Midpoint => secondsAgo = 900.
    uint256 midSecondsAgo = 900; // half an interval ago
    uint256 vpInterpolated = oracle.consult(midSecondsAgo);
    uint256 vpBefore = base + 4 * 1e15; // t4 value (1.004)
    uint256 vpAfter = base + 5 * 1e15;  // t5 value (1.005)
    uint256 expected = vpBefore + (vpAfter - vpBefore) / 2; // 1.0045
    assertEq(vpInterpolated, expected);
    }

    function testConsultExactHistoricalV2() public {
        _snapshot(); // t0
        // create 3 more snapshots at 30 minute intervals
        for (uint256 i = 1; i <= 3; i++) {
            _warpAndBump(1800, 1e18 + i * 1e14);
            _snapshot();
        }
    // We have snapshots t0,t1,t2,t3 with t3=now. Target t2 which is 1800*1 seconds ago (one interval).
    uint256 secondsAgo = 1800; // distance from now to t2
    uint256 vp = oracle.consult(secondsAgo);
    assertEq(vp, 1e18 + 2 * 1e14);
    }

    function testConsultLoopWrapBranchV2() public {
        // Use small capacity oracle to force wrap and exercise idx==0 backward branch.
    CurveBaseAprOracleRing small = new CurveBaseAprOracleRing(address(pool), 7 * 1800, 8, 1800);
        vm.warp(block.timestamp + 1);
        // produce 10 snapshots (capacity 8) to ensure multiple wraps
        for (uint256 i; i < 10; i++) {
            pool.setVp(1e18 + i * 1e13);
            vm.warp(block.timestamp + 1800);
            small.snapshot();
        }
        // Query a secondsAgo that requires crossing the index 0 boundary inside scan.
        // Latest snapshot now; pick one 5 intervals ago => requires loop iterations > index wrap.
        uint256 secondsAgo = 1800 * 5;
        uint256 vp = small.consult(secondsAgo);
        assertGt(vp, 0); // sanity
    }

    function testConsultExactOldestV2() public {
        // Create a few snapshots with main oracle (capacity 64 so no wrap yet)
        _snapshot(); // t0
        for (uint256 i = 1; i <= 4; i++) {
            _warpAndBump(1800, 1e18 + i * 1e14);
            _snapshot();
        }
        (uint256 oldestTs, uint256 oldestVp) = oracle.oldest();
        uint256 secondsAgo = block.timestamp - oldestTs;
        uint256 vp = oracle.consult(secondsAgo);
        assertEq(vp, oldestVp);
    }

    function testConsultExactLatestV2() public {
        _snapshot();
        _warpAndBump(1800, 1e18 + 1e14);
        _snapshot();
        uint256 latest = oracle.consult(0);
        (, uint256 vpLatest) = oracle.latest();
        assertEq(latest, vpLatest);
    }

    function testConsultNoObsRevertsV2() public {
    CurveBaseAprOracleRing fresh = new CurveBaseAprOracleRing(address(pool), 7 * 1800, 8, 1800);
        vm.expectRevert(bytes("no obs"));
        fresh.consult(0);
    }

    function testConsultOverMaxLookbackRevertsV2() public {
        _snapshot();
    uint256 ml = oracle.maxLookback();
    vm.expectRevert(bytes(">maxLookback"));
    oracle.consult(ml + 1);
    }

    function testConsultStartOlderThanOldestRevertsV2() public {
        _snapshot();
        // move forward just one interval and snapshot again
        _warpAndBump(1800, 1e18 + 1);
        _snapshot();
    // compute age of oldest precisely
    (uint256 oldestTs, ) = oracle.oldest();
    uint256 age = block.timestamp - oldestTs; // age of oldest observation
    vm.expectRevert(bytes("too old"));
    oracle.consult(age + 1); // request beyond retained history
    }

    function testConsultTooOldRevertsSecondCheckV2() public {
        _snapshot(); // t0
        _warpAndBump(1800, 1e18 + 1);
        _snapshot(); // t1
        uint256 age = 1800;
        // Ask for slightly older than oldest (t1 - (age+1) < t0)
        vm.expectRevert(bytes("too old"));
        oracle.consult(age + 1);
    }

    function testConsultSecondsAgoGreaterThanNowRevertsV2() public {
        _snapshot();
        uint256 ask = block.timestamp + 10; // > now
        // Ensure ask <= maxLookback (default is 100k)
        vm.expectRevert(bytes("too old"));
        oracle.consult(ask);
    }

    // --- APR ---
    function testAprForWindowV2() public {
        _snapshot();
        // Simulate 6 hours growth: increase VP by 0.03% (3 bps)
        _warpAndBump(6 hours, 1e18 + (1e18 * 3 / 10_000));
        _snapshot();
        uint256 apr = oracle.aprForWindow(6 hours);
        // Expected APR ≈ 0.0003 * (365d / 6h) = 0.0003 * 1460 ≈ 0.438 => 43.8%
        // apr (wad) ~ 0.438e18
        assertApproxEqRel(apr, 438e15, 5e15); // allow small rounding tolerance
    }

    function testAprForWindowFewObsRevertsV2() public {
        // Only one observation (after first snapshot)
        _snapshot();
        vm.expectRevert(bytes("few obs"));
        oracle.aprForWindow(1 hours);
    }

    function testAprForWindowZeroRevertsV2() public {
        _snapshot();
        vm.expectRevert(bytes("bad window"));
        oracle.aprForWindow(0);
    }

    function testAprForWindowOverMaxLookbackRevertsV2() public {
        _snapshot();
        // Need at least 2 observations to avoid few obs revert
        _warpAndBump(1800, 1e18 + 1);
        _snapshot();
        uint256 over = oracle.maxLookback() + 1;
        vm.expectRevert(bytes("bad window"));
        oracle.aprForWindow(over);
    }

    function testAprBetweenV2() public {
        _snapshot();
        _warpAndBump(4 hours, 1e18 + (1e18 * 2 / 10_000)); // +2 bps over 4h
        _snapshot();
        _warpAndBump(4 hours, 1e18 + (1e18 * 4 / 10_000)); // +2 more bps
        _snapshot();
        // APR between 8h..4h (the second growth segment, 2 bps over 4h)
        uint256 aprSeg = oracle.aprBetween(8 hours, 4 hours);
        // 0.0002 * (365d / 4h) = 0.0002 * 2190 ≈ 0.438 => ~43.8%
        assertApproxEqRel(aprSeg, 438e15, 5e15);
    }

    function testAprForWindowZeroReturnV2() public {
        _snapshot();
        _warpAndBump(6 hours, 1e18); // flat
        _snapshot();
        uint256 apr = oracle.aprForWindow(6 hours);
        assertEq(apr, 0);
    }

    function testAprBetweenZeroReturnV2() public {
        _snapshot();
        _warpAndBump(4 hours, 1e18); // flat
        _snapshot();
        _warpAndBump(4 hours, 1e18); // still flat
        _snapshot();
        uint256 aprSeg = oracle.aprBetween(8 hours, 4 hours);
        assertEq(aprSeg, 0);
    }

    function testAprBetweenBadRangeRevertsV2() public {
    uint256 ml = oracle.maxLookback();
    vm.expectRevert(bytes("bad range"));
    oracle.aprBetween(ml + 1, 0);
    }

    function testAprBetweenOrderRevertsV2() public {
        vm.expectRevert(bytes("order"));
        oracle.aprBetween(1 hours, 2 hours);
    }

    // --- Observe Batch ---
    function testObserveBatchV2() public {
        _snapshot();
        _warpAndBump(1800, 1e18 + 5e14);
        _snapshot();
        _warpAndBump(1800, 1e18 + 10e14);
        _snapshot();
        uint32[] memory arr = new uint32[](3);
        arr[0] = 0;
        arr[1] = 1800;
        arr[2] = 3600;
        uint256[] memory vps = oracle.observe(arr);
        assertEq(vps.length, 3);
        assertGt(vps[0], vps[1]);
        assertGt(vps[1], vps[2]);
    }

    // --- Wrap / Ring behavior ---
    function testCapacityWrapV2() public {
        // Use small capacity contract to force wrap quickly
    CurveBaseAprOracleRing small = new CurveBaseAprOracleRing(address(pool), 7 * 1800, 8, 1800);
        vm.warp(block.timestamp + 1);
        // Fill capacity
        for (uint256 i; i < 8; i++) {
            pool.setVp(1e18 + i * 1e14);
            vm.warp(block.timestamp + 1800);
            small.snapshot();
        }
        (uint256 oldestTsBefore,) = small.oldest();
        // Add one more to wrap
        pool.setVp(1e18 + 9 * 1e14);
        vm.warp(block.timestamp + 1800);
        small.snapshot();
        (uint256 oldestTsAfter,) = small.oldest();
        assertGt(oldestTsAfter, oldestTsBefore);
        assertEq(small.count(), 8); // stays at capacity
    }

    // --- Latest / Oldest helpers when empty ---
    function testLatestOldestEmptyV2() public {
        // New isolated instance
    CurveBaseAprOracleRing empty = new CurveBaseAprOracleRing(address(pool), 7 * 1800, 8, 1800);
        (uint256 lts, uint256 lvp) = empty.latest();
        (uint256 ots, uint256 ovp) = empty.oldest();
        assertEq(lts, 0);
        assertEq(lvp, 0);
        assertEq(ots, 0);
        assertEq(ovp, 0);
    }
}
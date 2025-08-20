// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import {UniV3TwapIndexRingV2} from "../contracts/ValueIndexUniswapRing.sol";
import {IUniswapV3PoolLike} from "../contracts/interfaces/IUniswapV3PoolLike.sol";
import {RingBufferIndex} from "../contracts/libraries/RingBufferIndex.sol"; // for error selector

// Minimal mock: supplies observe() cumulative ticks and token layout.
contract MockUniV3PoolSimple is IUniswapV3PoolLike {
    int24 public tick; // current mean tick we want the oracle to read
    address public immutable _token0;
    address public immutable _token1;

    constructor(address t0, address t1, int24 tick_) { _token0 = t0; _token1 = t1; tick = tick_; }

    function setTick(int24 t) external { tick = t; }

    function token0() external view returns (address) { return _token0; }
    function token1() external view returns (address) { return _token1; }

    // Uniswap-compatible signature we rely on (simplified): returns cumulative ticks at secondsAgo.
    function observe(uint32[] calldata secondsAgos) external view returns (int56[] memory tickCumulatives, uint160[] memory) {
        uint len = secondsAgos.length;
        tickCumulatives = new int56[](len);
        for (uint i; i < len; ++i) {
            uint32 secs = secondsAgos[i];
            // Uniswap: cumulativeTick(now - secs) = cumulativeTick(now) - tick * secs for constant tick.
            // Let cumulativeTick(now)=0 so older snapshot is negative for positive tick.
            if (secs == 0) {
                tickCumulatives[i] = 0; // latest
            } else {
                tickCumulatives[i] = -int56(int256(tick) * int256(uint256(secs)));
            }
        }
    }

    function slot0() external view returns (
        uint160 sqrtPriceX96,
        int24 tick_,
        uint16 observationIndex,
        uint16 observationCardinality,
        uint16 observationCardinalityNext,
        uint8 feeProtocol,
        bool unlocked
    ) {
        // Provide minimally consistent values. sqrtPrice just derived from tick via rough placeholder (not used by tested code).
        // We'll return tick_ for completeness; other values zeroed / defaults.
        tick_ = tick;
        sqrtPriceX96 = 1 << 96; // dummy 1.0 price sqrt
        unlocked = true;
    }
}

// Helper pool to exercise negative tick remainder rounding (delta % window != 0) branch
contract MockUniV3PoolRemainder is IUniswapV3PoolLike {
    int24 public tick; address public immutable _token0; address public immutable _token1;
    constructor(address t0,address t1,int24 t){_token0=t0;_token1=t1;tick=t;}
    function setTick(int24 t) external {tick=t;}
    function token0() external view returns(address){return _token0;}
    function token1() external view returns(address){return _token1;}
    function observe(uint32[] calldata secondsAgos) external view returns (int56[] memory tcs, uint160[] memory) {
        uint len=secondsAgos.length; tcs=new int56[](len);
        for(uint i; i<len; ++i){ uint32 s=secondsAgos[i]; if(s==0){ tcs[i]=0; } else { int56 baseVal = -int56(int256(tick) * int256(uint256(s))); if(tick<0){ baseVal += 1; } tcs[i]=baseVal; } }
    }
    function slot0() external view returns (
        uint160 sqrtPriceX96,
        int24 tick_,
        uint16 observationIndex,
        uint16 observationCardinality,
        uint16 observationCardinalityNext,
        uint8 feeProtocol,
        bool unlocked
    ) {
        sqrtPriceX96 = 1 << 96; // dummy 1.0
        tick_ = tick;
        unlocked = true;
    }
}

contract ValueIndexUniswapRingTest is Test {
    uint256 constant WAD = 1e18;

    MockUniV3PoolSimple pool;
    UniV3TwapIndexRingV2 indexer;

    address constant ASSET = address(0xA1);
    address constant BASE  = address(0xB1);

    function setUp() public {
        // asset = token0, base = token1 so price path uses direct branch
        pool = new MockUniV3PoolSimple(ASSET, BASE, 100); // arbitrary positive tick
        indexer = new UniV3TwapIndexRingV2(address(pool), ASSET, BASE, 300, 16, 60, 6 hours);
    }

    // ---------------- Constructor / Param Reverts ----------------
    function testConstructorZeroAddressReverts() public {
        vm.expectRevert(bytes("zero"));
        new UniV3TwapIndexRingV2(address(0), ASSET, BASE, 300, 16, 60, 6 hours);
    }

    function testConstructorBadWindowLowReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadWindow.selector);
        new UniV3TwapIndexRingV2(address(pool), ASSET, BASE, 299, 16, 60, 6 hours);
    }

    function testConstructorBadWindowHighReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadWindow.selector);
        new UniV3TwapIndexRingV2(address(pool), ASSET, BASE, uint32(7 days + 1), 16, 60, 6 hours);
    }

    function testConstructorBadMinIntervalReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        new UniV3TwapIndexRingV2(address(pool), ASSET, BASE, 300, 16, 59, 6 hours);
    }

    function testConstructorBadMaxLookbackReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        new UniV3TwapIndexRingV2(address(pool), ASSET, BASE, 300, 16, 60, 30 minutes);
    }

    // ---------------- Snapshot Paths ----------------
    function testInitialSnapshotWrites() public {
        (uint256 ts0, uint256 val0) = indexer.latest();
        assertEq(ts0, 0, "pre no ts");
        uint256 v = indexer.snapshot();
        assertGt(v, 0, "value");
        (uint256 ts1, uint256 val1) = indexer.latest();
        assertEq(val1, v, "stored v");
        assertEq(ts1, block.timestamp, "ts written");
    }

    function testSnapshotSameBlockIdempotent() public {
        indexer.snapshot();
        (uint256 ts1, uint256 val1) = indexer.latest();
        uint256 v2 = indexer.snapshot();
        (uint256 ts2, uint256 val2) = indexer.latest();
        assertEq(ts1, ts2, "same block");
        assertEq(val1, val2, "unchanged");
        assertEq(v2, val1, "returned last");
    }

    function testSnapshotSpacingGuard() public {
        indexer.snapshot();
        vm.warp(block.timestamp + 30); // < minInterval (60)
        uint256 before = indexer.snapshot();
        (uint256 ts2,) = indexer.latest();
        assertEq(ts2, block.timestamp - 30, "no new write");
        assertGt(before, 0, "value returned");
    }

    function testSnapshotMonotonicClampOnDecrease() public {
        indexer.snapshot();
        vm.warp(block.timestamp + 120); // > minInterval
        // Increase tick => higher value
        pool.setTick(120);
        uint256 incVal = indexer.snapshot();
        vm.warp(block.timestamp + 120);
        // Decrease tick sharply; raw TWAP would fall, contract should clamp
        pool.setTick(10);
        uint256 decVal = indexer.snapshot();
        assertEq(decVal, incVal, "clamped non-decreasing");
    }

    // ---------------- APR Computations ----------------
    function _advanceAndGrow(int24 newTick, uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        pool.setTick(newTick);
        indexer.snapshot();
    }

    function testAprForWindowPositive() public {
        indexer.snapshot();
        _advanceAndGrow(150, 120); // growth 1
        _advanceAndGrow(180, 120); // growth 2
        uint256 apr = indexer.aprForWindow(240);
        assertGt(apr, 0, "apr>0");
    }

    function testAprForWindowZeroWhenFlat() public {
        indexer.snapshot();
        vm.warp(block.timestamp + 120);
        indexer.snapshot(); // same tick -> flat
        uint256 apr = indexer.aprForWindow(120);
        assertEq(apr, 0, "flat -> 0 apr");
    }

    function testAprForWindowBadParamsReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.aprForWindow(0);
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.aprForWindow(7 hours); // > maxLookback (6h)
    }

    function testAprForWindowNoHistoryReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.NoHistory.selector);
        indexer.aprForWindow(60);
    }

    function testAprBetweenPositive() public {
        indexer.snapshot();
        _advanceAndGrow(130, 60);
        _advanceAndGrow(160, 60);
        uint256 apr = indexer.aprBetween(120, 0);
        assertGt(apr, 0, "apr>0");
    }

    function testAprBetweenOrderReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.aprBetween(0, 60); // startAgo <= endAgo
    }

    function testAprBetweenTooFarReverts() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.aprBetween(7 hours, 0); // > maxLookback
    }

    function testAprBetweenZeroReturn() public {
        indexer.snapshot();
        vm.warp(block.timestamp + 180);
        indexer.snapshot(); // unchanged tick
        uint256 apr = indexer.aprBetween(180, 0);
        assertEq(apr, 0, "no growth -> 0");
    }

    // -------- Interpolation & Oldest / Capacity Paths --------
    function testConsultInterpolationBetweenSnapshots() public {
        uint256 v0 = indexer.snapshot();
        uint256 t0 = block.timestamp;
        vm.warp(block.timestamp + 120); // > minInterval so we write again
        pool.setTick(150);
        uint256 v1 = indexer.snapshot();
        uint256 t1 = block.timestamp;
        // Advance a bit so 'now' > t1 allowing interpolation target strictly between t0 & t1
        vm.warp(block.timestamp + 30);
        // target halfway between t0 and t1
        uint256 targetTs = t0 + (t1 - t0)/2;
        uint256 secondsAgo = block.timestamp - targetTs;
        uint256 interp = indexer.consult(secondsAgo);
        assertGt(interp, 0, "interp>0");
        // linear interpolation ensures value between v0 and v1 (non-decreasing due to possible clamp)
        if (v1 >= v0) {
            assertGe(interp, v0, "interp>=v0");
            assertLe(interp, v1, "interp<=v1");
        }
    }

    function testOldestAfterMultipleWrites() public {
        indexer.snapshot();
        vm.warp(block.timestamp + 120); pool.setTick(110); indexer.snapshot();
        vm.warp(block.timestamp + 120); pool.setTick(120); indexer.snapshot();
        (uint256 tsOld,) = indexer.oldest();
        assertGt(tsOld, 0, "oldest ts set");
    }

    function testConstructorCapacityDefaultUses288() public {
        UniV3TwapIndexRingV2 defIdx = new UniV3TwapIndexRingV2(address(pool), ASSET, BASE, 300, 0, 60, 6 hours);
        assertEq(defIdx.capacity(), 288, "default capacity 288");
    }

    function testConsultTargetTooOldReverts() public {
    // Need at least one observation; consult() reverts early if secondsAgo > maxLookback
    indexer.snapshot();
    // Advance so newest timestamp != block.timestamp for realism
    vm.warp(block.timestamp + 120);
    indexer.snapshot();
    uint256 tooFar = indexer.maxLookback() + 1;
    vm.expectRevert(RingBufferIndex.TargetTooOld.selector);
    indexer.consult(tooFar);
    }

    // -------- Additional setParams boundary reverts --------
    function testSetParamsRevertsHighMinInterval() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.setParams(2 days + 1, 5 hours);
    }
    function testSetParamsRevertsLookbackLow() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.setParams(120, 30 minutes);
    }
    function testSetParamsRevertsLookbackHigh() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.setParams(120, 731 days);
    }

    // -------- Negative tick remainder rounding branch --------
    function testNegativeTickRemainderRoundingBranch() public {
        MockUniV3PoolRemainder remPool = new MockUniV3PoolRemainder(ASSET, BASE, -123);
        UniV3TwapIndexRingV2 remIdx = new UniV3TwapIndexRingV2(address(remPool), ASSET, BASE, 300, 8, 60, 3 hours);
        remIdx.snapshot();
        vm.warp(block.timestamp + 600);
        remPool.setTick(-130);
        uint256 v2 = remIdx.snapshot();
        assertGt(v2, 0, "value>0");
    }

    // ---------------- Admin ----------------
    function testSetParamsSuccess() public {
        indexer.setParams(90, 5 hours);
        // no revert implies success; fetch again via public (not provided) so just call apr revert boundary next
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.aprForWindow(6 hours); // now > new maxLookback
    }

    function testSetParamsRevertsBad() public {
        vm.expectRevert(UniV3TwapIndexRingV2.BadParams.selector);
        indexer.setParams(30, 5 hours); // minInterval too low
    }

    function testSetParamsNotOwner() public {
        vm.prank(address(0xDEAD));
        vm.expectRevert(UniV3TwapIndexRingV2.NotOwner.selector);
        indexer.setParams(120, 5 hours);
    }

    function testTransferOwnership() public {
        indexer.transferOwnership(address(0xBEEF));
        vm.prank(address(0xBEEF));
        indexer.setParams(120, 5 hours); // should succeed under new owner
    }

    function testTransferOwnershipZeroReverts() public {
        vm.expectRevert(bytes("zero"));
        indexer.transferOwnership(address(0));
    }

    // -------- Additional Branch Coverage --------
    function testInversePricingBranch() public {
        // Deploy with asset as token1 (inverse branch) by swapping order in pool
        MockUniV3PoolSimple poolInv = new MockUniV3PoolSimple(BASE, ASSET, 100); // token0=BASE, token1=ASSET
        UniV3TwapIndexRingV2 inv = new UniV3TwapIndexRingV2(address(poolInv), ASSET, BASE, 300, 8, 60, 3 hours);
    uint256 v0 = inv.snapshot();
    vm.warp(block.timestamp + 400); // advance > window for distinct sample
    poolInv.setTick(150); // modify tick
    uint256 v1 = inv.snapshot();
    assertTrue(v1 > 0 && v0 > 0, "values nonzero");
    // Monotonic (may clamp upward or equal depending on ratio)
    assertGe(v1, v0, "inverse index monotonic");
    }

    function testLayoutRevert() public {
        // Deploy pool with neither ordering matching expected layout (asset=token0 AND base=token0 or both token1)
        // Use asset=ASSET, base=BASE but pool tokens both different to force revert: set pool tokens unrelated
        address OTHER = address(0xDEAD);
        MockUniV3PoolSimple badPool = new MockUniV3PoolSimple(OTHER, OTHER, 100); // token0==token1 unrealistic but triggers layout revert
        UniV3TwapIndexRingV2 inv = new UniV3TwapIndexRingV2(address(badPool), ASSET, BASE, 300, 8, 60, 3 hours);
        vm.expectRevert(bytes("layout"));
        inv.snapshot();
    }

    function testNegativeTickRoundingDown() public {
        MockUniV3PoolSimple negPool = new MockUniV3PoolSimple(ASSET, BASE, -101); // negative tick should exercise rounding branch
        UniV3TwapIndexRingV2 neg = new UniV3TwapIndexRingV2(address(negPool), ASSET, BASE, 300, 8, 60, 3 hours);
        neg.snapshot();
        vm.warp(block.timestamp + 400);
        negPool.setTick(-205); // further negative
        neg.snapshot();
        uint256 apr = neg.aprForWindow(300);
        // apr could be zero if clamped; ensure no revert and value in range
        assertTrue(apr <= 1e20, "apr bounded");
    }
}

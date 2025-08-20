// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import {CurveCompositeAprOracleRing} from "../contracts/CurveCompositeAprOracleRing.sol";
import {IAprOracle} from "../contracts/interfaces/IAprOracle.sol";
import {IValueIndex} from "../contracts/interfaces/IValueIndex.sol";

// --- Mocks ---
contract MockCurvePool {
    uint256 public vp = 1e18;
    event SetVP(uint256 vp);
    function setVirtualPrice(uint256 v) external { vp = v; emit SetVP(v); }
    function get_virtual_price() external view returns (uint256) { return vp; }
}

contract MockValueIndex is IValueIndex {
    uint256 public idx = 1e18;
    address public assetAddr;
    address public baseAddr;
    event SetIdx(uint256 idx);
    constructor(address a, address b) { assetAddr = a; baseAddr = b; }
    function setIndex(uint256 v) external { idx = v; emit SetIdx(v); }
    function currentIndex() external view override returns (uint256 indexWad) { return idx; }
    function asset() external view override returns (address) { return assetAddr; }
    function base() external view override returns (address) { return baseAddr; }
}

contract CurveCompositeAprOracleRingTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant YEAR = 365 days;

    MockCurvePool pool;
    MockValueIndex intrinsicIdx; // single intrinsic index
    CurveCompositeAprOracleRing oracleNoIntrinsic;
    CurveCompositeAprOracleRing oracleWithIntrinsic;
    CurveCompositeAprOracleRing oraclePartialIntrinsic;

    function setUp() public {
        pool = new MockCurvePool();
    intrinsicIdx = new MockValueIndex(address(0xCB), address(0xEE));

        // No intrinsic indices
        address[] memory emptyAddrs = new address[](0);
        uint96[] memory emptyWeights = new uint96[](0);
    oracleNoIntrinsic = new CurveCompositeAprOracleRing(address(pool), 1 hours, 64, 60, emptyAddrs, emptyWeights);

        // Full intrinsic weight (100%)
        address[] memory oneAddr = new address[](1);
        oneAddr[0] = address(intrinsicIdx);
        uint96[] memory oneW = new uint96[](1);
        oneW[0] = uint96(WAD); // 1.0 weight
    oracleWithIntrinsic = new CurveCompositeAprOracleRing(address(pool), 1 hours, 64, 60, oneAddr, oneW);

        // Partial intrinsic weight (50%)
        address[] memory oneAddr2 = new address[](1);
        oneAddr2[0] = address(intrinsicIdx);
        uint96[] memory oneW2 = new uint96[](1);
        oneW2[0] = uint96(WAD / 2); // 0.5 weight
    oraclePartialIntrinsic = new CurveCompositeAprOracleRing(address(pool), 1 hours, 64, 60, oneAddr2, oneW2);
    }

    function _advance(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
    }

    function testInitialSnapshotNoIntrinsic() public {
        oracleNoIntrinsic.snapshot();
        (uint256 ts, uint256 vp, uint256 intr) = oracleNoIntrinsic.latest();
        assertEq(vp, 1e18, "vp baseline");
        assertEq(intr, 1e18, "intr baseline");
        assertEq(ts, block.timestamp, "ts match");
    }

    function testFeeEqualsRawWhenNoIntrinsic() public {
        oracleNoIntrinsic.snapshot();
        _advance(3600);
    pool.setVirtualPrice(1_010 * 1e15); // 1.010e18
        oracleNoIntrinsic.snapshot();
        uint256 raw = oracleNoIntrinsic.rawAprForWindow(3600);
        uint256 fee = oracleNoIntrinsic.aprForWindow(3600);
        uint256 intr = oracleNoIntrinsic.intrinsicAprForWindow(3600);
        assertEq(intr, 0, "no intrinsic growth");
        assertEq(raw, fee, "raw == fee");
        assertGt(fee, 0, "positive apr");
    }

    function testIntrinsicRemovesFeeApr() public {
        // total vp up 2%, intrinsic up 2% -> fee APR = 0
        oracleWithIntrinsic.snapshot();
        intrinsicIdx.setIndex(1e18); // explicit baseline
        _advance(3600);
    intrinsicIdx.setIndex(1_02 * 1e16); // 1.02e18 (2% up)
    pool.setVirtualPrice(1_02 * 1e16); // 1.02e18
        oracleWithIntrinsic.snapshot();
        uint256 raw = oracleWithIntrinsic.rawAprForWindow(3600);
        uint256 fee = oracleWithIntrinsic.aprForWindow(3600);
        uint256 intr = oracleWithIntrinsic.intrinsicAprForWindow(3600);
        assertGt(raw, 0, "raw positive");
        assertGt(intr, 0, "intr positive");
        assertEq(fee, 0, "fee stripped");
    }

    function testPartialIntrinsicBlending() public {
        // vp +3%, intrinsic +2% with 50% weight -> intrinsic composite ~+1%
        oraclePartialIntrinsic.snapshot();
        intrinsicIdx.setIndex(1e18);
        _advance(3600);
    intrinsicIdx.setIndex(1_02 * 1e16); // 1.02e18 (+2%)
    pool.setVirtualPrice(1_03 * 1e16); // 1.03e18 (+3%)
        oraclePartialIntrinsic.snapshot();
        uint256 raw = oraclePartialIntrinsic.rawAprForWindow(3600); // ~3% annualized
        uint256 fee = oraclePartialIntrinsic.aprForWindow(3600);     // ~ (3% vs blended intrinsic 1%) => ~2%
        uint256 intr = oraclePartialIntrinsic.intrinsicAprForWindow(3600); // ~1%
        assertGt(raw, fee, "raw > fee");
        assertGt(fee, intr, "fee > intrinsic");
        assertGt(intr, 0, "intrinsic >0");
    }

    function testAprBetweenWindowOrdering() public {
        oracleNoIntrinsic.snapshot();
        _advance(1800);
        pool.setVirtualPrice(1_01 * 1e16); // 1.01e18
        oracleNoIntrinsic.snapshot();
        _advance(1800);
        pool.setVirtualPrice(1_02 * 1e16); // 1.02e18
        oracleNoIntrinsic.snapshot();
        uint256 feeSlice = oracleNoIntrinsic.aprBetween(3600, 1800); // first half hour
        uint256 feeRecent = oracleNoIntrinsic.aprBetween(1800, 0);   // second half hour
        assertGt(feeRecent, 0, "recent >0");
        assertGt(feeSlice, 0, "slice >0");
    }

    function testSpacingGuard() public {
        oracleNoIntrinsic.snapshot();
    uint256 beforeCount = oracleNoIntrinsic.vpRbCount();
        oracleNoIntrinsic.snapshot(); // same block, should skip write
    uint256 afterCount = oracleNoIntrinsic.vpRbCount();
        assertEq(beforeCount, afterCount, "no extra write same block");
    }

    function testFeeAprZeroWhenIntrinsicOutpacesVp() public {
        // vp +2%, intrinsic +5% => vpRatio < intrRatio => fee APR 0
        oracleWithIntrinsic.snapshot();
        intrinsicIdx.setIndex(1e18);
        vm.warp(block.timestamp + 3600);
        intrinsicIdx.setIndex(1_05 * 1e16); // +5%
        pool.setVirtualPrice(1_02 * 1e16);  // +2%
        oracleWithIntrinsic.snapshot();
        uint256 fee = oracleWithIntrinsic.aprForWindow(3600);
        assertEq(fee, 0, "fee apr zero when intrinsic dominates");
    }

    function testAprBetweenZeroWhenVpFlat() public {
        oracleNoIntrinsic.snapshot();
        vm.warp(block.timestamp + 1800);
        pool.setVirtualPrice(1e18); // unchanged
        oracleNoIntrinsic.snapshot();
        uint256 fee = oracleNoIntrinsic.aprBetween(1800, 0);
        assertEq(fee, 0, "flat vp -> zero fee apr");
    }

    // -------- Additional Admin / Error / Edge Branch Coverage --------
    function testSetParamsCompositeReverts() public {
        // Not owner
        vm.prank(address(0xBEEF));
        vm.expectRevert(CurveCompositeAprOracleRing.NotOwner.selector);
        oracleWithIntrinsic.setParams(60, 2 hours);
        // Interval low
        vm.expectRevert(bytes("interval"));
        oracleWithIntrinsic.setParams(30, 2 hours);
        // Interval high
        vm.expectRevert(bytes("interval"));
        oracleWithIntrinsic.setParams(3 days, 2 hours);
        // Lookback low
        vm.expectRevert(bytes("lookback"));
        oracleWithIntrinsic.setParams(120, 30 minutes);
        // Lookback high
        vm.expectRevert(bytes("lookback"));
        oracleWithIntrinsic.setParams(120, 800 days);
    }

    function testSetParamsCompositeSuccess() public {
    // capacity=64 => span = (64-1)*newMin must be >= newLook
    // pick smaller lookback so SpanInsufficient does not trigger
    uint256 newMin = 120; // 2m
    uint256 newLook = 2 hours; // 7200s < 63*120=7560
    oracleWithIntrinsic.setParams(newMin, newLook);
        assertEq(oracleWithIntrinsic.minInterval(), newMin, "min set");
        assertEq(oracleWithIntrinsic.maxLookback(), newLook, "lookback set");
    }

    function testTransferOwnershipCompositeReverts() public {
        // Not owner
        vm.prank(address(0xABCD));
        vm.expectRevert(CurveCompositeAprOracleRing.NotOwner.selector);
        oracleWithIntrinsic.transferOwnership(address(0xDD));
        // Zero
        vm.expectRevert(bytes("0"));
        oracleWithIntrinsic.transferOwnership(address(0));
    }

    function testTransferOwnershipCompositeSuccess() public {
        oracleWithIntrinsic.transferOwnership(address(0xDAC));
        vm.prank(address(0xDAC));
        oracleWithIntrinsic.setParams(600, 4 hours); // proves new owner
        assertEq(oracleWithIntrinsic.owner(), address(0xDAC));
    }

    function testAprForWindowRevertsComposite() public {
        oracleWithIntrinsic.snapshot();
        vm.expectRevert(bytes("window"));
        oracleWithIntrinsic.aprForWindow(0);
        vm.expectRevert(bytes("few")); // requires >=2 obs
        oracleWithIntrinsic.aprForWindow(3600);
    }

    function testRawAndIntrinsicWindowRevertsComposite() public {
        oracleWithIntrinsic.snapshot();
        vm.expectRevert(bytes("window"));
        oracleWithIntrinsic.rawAprForWindow(0);
        vm.expectRevert(bytes("few"));
        oracleWithIntrinsic.rawAprForWindow(600);
        vm.expectRevert(bytes("window"));
        oracleWithIntrinsic.intrinsicAprForWindow(0);
    }

    function testAprBetweenRangeRevertsComposite() public {
        oracleWithIntrinsic.snapshot();
        vm.expectRevert(bytes("order"));
        oracleWithIntrinsic.aprBetween(100, 100); // start==end
    uint256 mlb = oracleWithIntrinsic.maxLookback();
    assertEq(mlb, 1 hours, "baseline lookback");
    vm.expectRevert(bytes("range"));
    oracleWithIntrinsic.aprBetween(mlb + 1, 0); // start>maxLookback
    }

    function testGrowthFactorsBetweenRangeRevertComposite() public {
        oracleWithIntrinsic.snapshot();
        vm.warp(block.timestamp + 1800);
        pool.setVirtualPrice(1_01 * 1e16);
        oracleWithIntrinsic.snapshot();
    uint256 mlb = oracleWithIntrinsic.maxLookback();
    assertEq(mlb, 1 hours, "baseline lookback");
    vm.expectRevert(bytes("range"));
    oracleWithIntrinsic.growthFactorsBetween(mlb + 1, 0);
    }

    function testFeeAprZeroWhenVpShrinks() public {
        // vp decreases; intrinsic flat => fee apr zero
        oracleWithIntrinsic.snapshot();
        vm.warp(block.timestamp + 3600);
        pool.setVirtualPrice(99_00 * 1e14); // 0.99e18 (simulate drop)
        oracleWithIntrinsic.snapshot();
        uint256 fee = oracleWithIntrinsic.aprForWindow(3600);
        assertEq(fee, 0, "vp shrink -> fee 0");
    }

    function testSnapshotSpacingGuardWithIntrinsic() public {
        oracleWithIntrinsic.snapshot();
        uint16 beforeVp = oracleWithIntrinsic.vpRbCount();
        uint16 beforeIntr = oracleWithIntrinsic.intrinsicRbCount();
        // increase intrinsic idx value but within spacing
        intrinsicIdx.setIndex(1_001 * 1e15); // +0.1%
        vm.warp(block.timestamp + 30); // < minInterval(60)
        oracleWithIntrinsic.snapshot();
        assertEq(oracleWithIntrinsic.vpRbCount(), beforeVp, "no vp write");
        assertEq(oracleWithIntrinsic.intrinsicRbCount(), beforeIntr, "no intr write");
    }

    function testSnapshotSameBlockWithIntrinsic() public {
        oracleWithIntrinsic.snapshot();
        intrinsicIdx.setIndex(1_001 * 1e15);
        uint16 beforeVp = oracleWithIntrinsic.vpRbCount();
        oracleWithIntrinsic.snapshot(); // same block
        assertEq(oracleWithIntrinsic.vpRbCount(), beforeVp, "same block skip");
    }

    // ---------------- Additional Coverage ----------------
    function testConstructorWeightSumTooHighReverts() public {
        address[] memory addrs = new address[](2);
        addrs[0] = address(intrinsicIdx);
        addrs[1] = address(intrinsicIdx); // reuse same for simplicity
        uint96[] memory weights = new uint96[](2);
        weights[0] = uint96(6e17); // 0.6
        weights[1] = uint96(5e17); // 0.5 -> sum 1.1e18 > 1e18
    // Use capacity large enough so span > lookback (avoid SpanInsufficient short-circuit)
    vm.expectRevert(CurveCompositeAprOracleRing.WeightSumTooHigh.selector);
    new CurveCompositeAprOracleRing(address(pool), 1 hours, 64, 60, addrs, weights);
    }

    function testIndexCountAndOldestEmpty() public {
        // before any snapshot oldest returns zeros
        (uint256 ts, uint256 vp, uint256 intr) = oracleNoIntrinsic.oldest();
        assertEq(ts, 0); assertEq(vp, 0); assertEq(intr, 0);
        uint256 count = oracleWithIntrinsic.indexCount();
        assertEq(count, 1, "one intrinsic index configured");
    }

    function testGrowthFactorsBetweenFewReverts() public {
        oracleNoIntrinsic.snapshot(); // only one observation in each ring for vp/intr
        vm.expectRevert(bytes("few"));
        oracleNoIntrinsic.growthFactorsBetween(300, 0);
    }

    function testGrowthFactorsBetweenOrderReverts() public {
        oracleNoIntrinsic.snapshot();
        vm.warp(block.timestamp + 600);
        pool.setVirtualPrice(1_01 * 1e16); // growth
        oracleNoIntrinsic.snapshot();
        vm.expectRevert(bytes("order"));
        oracleNoIntrinsic.growthFactorsBetween(0, 300);
    }

    function testSetParamsSpanInsufficientReverts() public {
        // capacity 64, propose new minInterval big then new maxLookback beyond span
        // span = (64-1)*1000 = 63000 try set lookback 70000
        vm.expectRevert(CurveCompositeAprOracleRing.SpanInsufficient.selector);
        oracleNoIntrinsic.setParams(1000, 70_000);
    }

    function testCompositeNoIntrinsicGrowthKeepsFeeEqualsRaw() public {
        oracleWithIntrinsic.snapshot();
        // advance with vp growth but intrinsic index flat (we never change intrinsicIdx)
        vm.warp(block.timestamp + 1800);
        pool.setVirtualPrice(1_02 * 1e16); // +2%
        oracleWithIntrinsic.snapshot();
        uint256 raw = oracleWithIntrinsic.rawAprForWindow(1800);
        uint256 fee = oracleWithIntrinsic.aprForWindow(1800);
        uint256 intr = oracleWithIntrinsic.intrinsicAprForWindow(1800);
        assertEq(intr, 0, "no intrinsic growth");
        assertEq(raw, fee, "fee==raw when intrinsic flat");
    }

    function testDualIntrinsicBlending() public {
        // Two intrinsic indices weights 0.3 + 0.4 (sum 0.7) ensure blended growth
        MockValueIndex idx2 = new MockValueIndex(address(0xDD), address(0xEE));
        address[] memory addrs = new address[](2);
        addrs[0] = address(intrinsicIdx);
        addrs[1] = address(idx2);
        uint96[] memory weights = new uint96[](2);
        weights[0] = uint96(3e17); // 0.3
        weights[1] = uint96(4e17); // 0.4
    // capacity increased so span > 2h ( (128-1)*60 = 7620 > 7200 )
    CurveCompositeAprOracleRing dual = new CurveCompositeAprOracleRing(address(pool), 2 hours, 128, 60, addrs, weights);
        dual.snapshot();
        // Grow first index +2%, second +5%
        intrinsicIdx.setIndex(1_02 * 1e16);
        idx2.setIndex(1_05 * 1e16);
        vm.warp(block.timestamp + 3600);
        pool.setVirtualPrice(1_06 * 1e16); // +6% total vp
        dual.snapshot();
        uint256[] memory g = dual.growthFactorsBetween(3600,0);
        uint256 vpGF = g[0];
        uint256 intrGF = g[1];
        // Intrinsic blended should be between 1.02% and 1.05% weighted (approx 0.3*2% + 0.4*5% = 0.3*0.02 +0.4*0.05 = 0.006 + 0.02 = 0.026 => 2.6%)
        // Allow wide relative tolerance since using integer math
        assertGt(intrGF, 1_02 * 1e16, "blended > lower idx growth");
        assertLt(intrGF, 1_05 * 1e16 + 1e14, "blended < upper idx growth");
        // Fee growth factor vpGF / intrGF should be >1
        uint256 feeGF = (vpGF * 1e18)/intrGF;
        assertGt(feeGF, 1e18, "fee growth positive");
    }

    function testGrowthFactorsBetweenBreakdown() public {
        // Setup with partial intrinsic index to ensure blended intrinsic recorded
        oraclePartialIntrinsic.snapshot();
        intrinsicIdx.setIndex(1e18);
        _advance(1800); // 30m
        intrinsicIdx.setIndex(1_01 * 1e16); // +1%
        pool.setVirtualPrice(1_015 * 1e15); // +1.5%
        oraclePartialIntrinsic.snapshot();
        _advance(1800); // another 30m
        intrinsicIdx.setIndex(1_02 * 1e16); // +2% total
        pool.setVirtualPrice(1_03 * 1e16); // +3% total
        oraclePartialIntrinsic.snapshot();

        // Fetch growth factors: [vpGF, intrGF]
        uint256[] memory factors = oraclePartialIntrinsic.growthFactorsBetween(3600, 0);
        uint256 vpGF = factors[0];
        uint256 intrGF = factors.length > 1 ? factors[1] : 1e18;
        assertGt(vpGF, intrGF, "vp growth > intrinsic");
        assertGt(vpGF, WAD, "vp grew");
        assertGt(intrGF, WAD, "intr grew");

        // Derive fee growth factor and APRs
        uint256 feeGF = (vpGF * WAD) / intrGF; // vp growth net intrinsic
        assertGt(feeGF, WAD, "fee growth >1");

        uint256 feeApr = oraclePartialIntrinsic.aprForWindow(3600);
        uint256 rawApr = oraclePartialIntrinsic.rawAprForWindow(3600);
        uint256 intrinsicApr = oraclePartialIntrinsic.intrinsicAprForWindow(3600);
        assertGt(rawApr, 0, "raw apr>0");
        assertGt(intrinsicApr, 0, "intr apr>0");
        assertGt(feeApr, 0, "fee apr>0");
        assertGt(rawApr, feeApr, "raw>fee");
        assertGt(feeApr, intrinsicApr, "fee>intr");

        // Validate stored index weight via public indexConfigs accessor
    (IValueIndex idxContract, uint96 w, uint256 lastVal) = oraclePartialIntrinsic.indexConfigs(0);
    assertEq(address(idxContract), address(intrinsicIdx), "index addr");
        assertEq(w, uint96(WAD/2), "weight 0.5");
        assertGt(lastVal, 0, "lastVal set");
    }
}

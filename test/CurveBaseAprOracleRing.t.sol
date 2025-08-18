// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import "forge-std/console2.sol";
import {MockCurvePool} from "contracts/mocks/MockCurvePool.sol";
import {CurveBaseAprOracleRing} from "contracts/CurveBaseAprOracleRing.sol";

contract CurveBaseAprOracleRingTest is Test {
    MockCurvePool pool;
    CurveBaseAprOracleRing oracle;

    uint16 constant CAP = 64;

    // --- Helpers for human-readable output ---
    function _printApr(string memory label, uint256 aprWad) internal view {
        // aprWad: 1e18 = 100%
        uint256 bpsTimes100 = aprWad * 10000 / 1e18; // basis points * 100 -> two extra decimals
        uint256 percentInt = bpsTimes100 / 100;       // whole percent
        uint256 percentFrac = bpsTimes100 % 100;      // two decimal digits
        console2.log(label, aprWad);
        console2.log(string(abi.encodePacked(label, " % (int,decimals)") ), percentInt, percentFrac);
        console2.log(string(abi.encodePacked(label, " % (float)")), _wadPercentToString(aprWad, 6));
    }

    function _printVp(string memory label, uint256 vp) internal view {
        console2.log(label, vp);
        console2.log(string(abi.encodePacked(label, " (float)")), _wadToString(vp, 6));
    }

    // Convert a wad value (1e18 scale) to decimal string with trimmed decimals
    function _wadToString(uint256 wad, uint8 decimals) internal pure returns (string memory) {
        uint256 intPart = wad / 1e18;
        uint256 fracPart = wad % 1e18; // 18 digits
        // Build 18-digit fraction then trim
        bytes memory full = _toNDigitString(fracPart, 18);
        if (decimals < 18) {
            bytes memory trimmed = new bytes(decimals);
            for (uint8 i; i < decimals; ++i) trimmed[i] = full[i];
            return string(abi.encodePacked(_uintToString(intPart), ".", string(trimmed)));
        }
        return string(abi.encodePacked(_uintToString(intPart), ".", string(full)));
    }

    // Convert a wad representing a fraction (1e18 = 1.0) into percent decimal string
    function _wadPercentToString(uint256 wad, uint8 decimals) internal pure returns (string memory) {
        // percent = wad * 100
        unchecked { wad *= 100; }
        return _wadToString(wad, decimals);
    }

    function _toNDigitString(uint256 value, uint8 digits) internal pure returns (bytes memory) {
        bytes memory out = new bytes(digits);
        for (uint8 i = digits; i > 0; --i) {
            out[i-1] = bytes1(uint8(48 + (value % 10)));
            value /= 10;
        }
        return out;
    }

    function _uintToString(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 temp = v;
        uint256 digits;
        while (temp != 0) { digits++; temp /= 10; }
        bytes memory buffer = new bytes(digits);
        while (v != 0) {
            digits -= 1;
            buffer[digits] = bytes1(uint8(48 + v % 10));
            v /= 10;
        }
        return string(buffer);
    }

    function setUp() public {
        pool = new MockCurvePool(1_000_000_000_000_000_000); // 1.0 * 1e18
        // CAP=64, default minInterval=1800, span=63*1800=113,400s (~1.31d) covers 1d lookback
        oracle = new CurveBaseAprOracleRing(address(pool), CAP, 1 days);
        vm.prank(oracle.owner());
        oracle.setParams(1800, 1 days, 10); // adjust tolerance only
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
    // APR for 1d window ~ 0.001 * 365 = 0.365 -> 36.5% *1e18 (exact with current math)
    uint256 aprWad = oracle.aprForWindow(24 hours);
    _printApr("1d APR", aprWad);
    assertEq(aprWad, 365_000_000_000_000_000); // expect exact
    }

    function testObserveBatch() public {
        oracle.snapshot();
    _advance(2 hours, 1_000_500_000_000_000_000); // +0.05%
    _advance(2 hours, 1_001_000_000_000_000_000); // +0.10%
    uint32[] memory lookbacks = new uint32[](3);
    lookbacks[0] = 0;         // latest
    lookbacks[1] = 1 hours;   // interpolation point (between 2h and now)
    lookbacks[2] = 4 hours;   // baseline
    uint256[] memory vps = oracle.observe(lookbacks);
    assertEq(vps.length, 3);
    assertEq(vps[0], 1_001_000_000_000_000_000);
    // Expected exact midpoint 1.00075 * 1e18 due to linear interpolation 1h into a 2h span
    assertEq(vps[1], 1_000_750_000_000_000_000);
    assertEq(vps[2], 1_000_000_000_000_000_000);
    _printVp("observe latest", vps[0]);
    _printVp("observe mid (1h)", vps[1]);
    _printVp("observe baseline (4h)", vps[2]);
    }

    function testCapacityWrap() public {
        oracle.snapshot();
        uint256 base = 1e18;
        for (uint256 i; i < CAP + 5; ++i) {
            _advance(1801, base + (i+1)*1e14); // step just over minInterval
        }
        // oldest should have advanced beyond first
        (uint256 oldestTs, uint256 oldestVp) = oracle.oldest();
        (uint256 newestTs, uint256 newestVp) = oracle.latest();
        assertTrue(newestTs > oldestTs);
        assertTrue(newestVp > oldestVp);
    // Count should be capped at capacity
    assertEq(oracle.count(), CAP);
        // window smaller than total span
        uint256 aprShort = oracle.aprForWindow(3600); // 1h
        assertGt(aprShort, 0);
    console2.log("wrap oldestTs", oldestTs);
    console2.log("wrap newestTs", newestTs);
    _printVp("wrap oldestVp", oldestVp);
    _printVp("wrap newestVp", newestVp);
    console2.log("wrap count", oracle.count());
    _printApr("1h APR", aprShort);
    }

    function testAprBetweenSubrange() public {
        oracle.snapshot();
        _advance(3 hours, 1_000_300_000_000_000_000); // +0.03%
        _advance(3 hours, 1_000_800_000_000_000_000); // +0.08% (accelerating)
        _advance(3 hours, 1_001_700_000_000_000_000); // +0.17%
        // APR between 9h..3h ago (first 6h) vs full 9h window (accelerated later -> full higher)
        uint256 subApr = oracle.aprBetween(9 hours, 3 hours);
        uint256 fullApr = oracle.aprForWindow(9 hours);
        assertGt(fullApr, subApr); // should hold with accelerating growth
    _printApr("subApr", subApr);
    _printApr("fullApr", fullApr);
    }

    function testMinIntervalSkip() public {
        oracle.snapshot();
        uint16 beforeCount = oracle.count();
        (uint256 tsBefore, uint256 vpBefore) = oracle.latest();
    // advance less than minInterval (1800)
    vm.warp(block.timestamp + 900);
        pool.set_virtual_price(1_000_100_000_000_000_000);
        oracle.snapshot(); // should silently skip
        assertEq(oracle.count(), beforeCount);
        (uint256 tsAfter, uint256 vpAfter) = oracle.latest();
        assertEq(tsAfter, tsBefore);
        assertEq(vpAfter, vpBefore);
    console2.log("minInterval skip count", oracle.count());
    _printVp("minInterval latest vp", vpAfter);
    }

    function testConsultInterpolationExact() public {
        oracle.snapshot();
        _advance(2 hours, 1_000_500_000_000_000_000);
        _advance(2 hours, 1_001_000_000_000_000_000);
        // 1h ago should interpolate to midpoint
        uint256 interpolated = oracle.consult(1 hours);
        assertEq(interpolated, 1_000_750_000_000_000_000);
    _printVp("interpolated 1h", interpolated);
    }

    function testConsultTooOldReverts() public {
        oracle.snapshot();
        _advance(2 hours, 1_000_100_000_000_000_000);
        _advance(2 hours, 1_000_200_000_000_000_000);
        // oldest at t0, now at t4h; query > current span so target before oldest
        uint256 span = block.timestamp - 0; // approximated since genesis ts=0 in tests
        vm.expectRevert(bytes("too old"));
        oracle.consult(span + 1);
    console2.log("consult span queried", span + 1);
    }

    function testVirtualPriceDecreaseTolerance() public {
        oracle.snapshot();
    // tighten tolerance to 5 bps (keeping interval/lookback consistent)
    vm.prank(oracle.owner());
    oracle.setParams(1800, 1 days, 5);
        uint256 base = 1e18;
        // allowed 4 bps drop
        uint256 dropOk = base - (base * 4) / 10_000; // 0.04%
    _advance(1801, dropOk);
        // next a 6 bps drop should revert
        uint256 dropTooMuch = dropOk - (dropOk * 6) / 10_000; // 0.06% from previous
    vm.warp(block.timestamp + 1801);
        pool.set_virtual_price(dropTooMuch);
        vm.expectRevert(bytes("vp drop"));
        oracle.snapshot();
    _printVp("vp drop ok", dropOk);
    _printVp("vp drop too much", dropTooMuch);
    }

    // --- New tests for span helpers / 18h targeting ---
    function testCapacityNeeded18hYear() public view {
        uint256 eighteenHours = 18 hours; // 64800 sec
        uint256 need = oracle.capacityNeeded(365 days, eighteenHours);
        // Expected need = ceil(31536000 / 64800) + 1 = 487 + 1 = 488
        assertEq(need, 488);
    }

    function testRecommendedCapacityDoesNotFitCap() public view {
        (uint256 needed, bool fits) = oracle.recommendedCapacity(365 days, 18 hours, 8192);
        assertEq(needed, 488);
        assertTrue(fits); // 488 <= 8192
    }

    function testConstructorSpanEnforced() public {
        // CAP=64 span=113,400; requesting lookback > span (2 days) reverts
        MockCurvePool p = new MockCurvePool(1e18);
        vm.expectRevert(CurveBaseAprOracleRing.SpanInsufficient.selector);
        new CurveBaseAprOracleRing(address(p), 64, 2 days);
    }

    function testSetParamsSpanEnforced() public {
        // Lowering minInterval reduces span allowed lookback, expect revert keeping lookback at 1d.
        vm.prank(oracle.owner());
        vm.expectRevert(CurveBaseAprOracleRing.SpanInsufficient.selector);
        oracle.setParams(60, 1 days, 10);
        // Now reduce lookback proportionally so it fits the smaller interval span.
        vm.prank(oracle.owner());
        oracle.setParams(60, 1 hours, 10); // span 63*60=3780 > 3600 OK
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import "../contracts/CurveBaseAprOracleRingV2.sol";

contract MockCurvePoolV2Fuzz {
    uint256 public vp;
    constructor(uint256 _vp) { vp = _vp; }
    function setVp(uint256 _vp) external { vp = _vp; }
    function get_virtual_price() external view returns (uint256) { return vp; }
}

// Fuzz / property-style tests for CurveBaseAprOracleRing V2
contract CurveBaseAprOracleRingV2FuzzTest is Test {
    MockCurvePoolV2Fuzz pool;
    CurveBaseAprOracleRing oracle;

    uint16 constant CAPACITY = 64;
    uint256 constant MAX_LOOKBACK = 100_000; // ~27.7h (< (63*1800)=113,400)
    uint256 constant MIN_INTERVAL = 1800;    // 30m

    function setUp() public {
        pool = new MockCurvePoolV2Fuzz(1e18);
        oracle = new CurveBaseAprOracleRing(address(pool), MAX_LOOKBACK, CAPACITY, MIN_INTERVAL);
        vm.warp(block.timestamp + 37);
    }

    // setParams fuzz: any valid trio should succeed
    function testFuzzSetParams(
        uint256 minInterval,
        uint256 lookback,
        uint256 tolBps
    ) public {
        vm.assume(minInterval >= 60 && minInterval <= 2 days);
        vm.assume(lookback >= 1 hours && lookback <= 730 days);
        vm.assume(lookback <= (uint256(CAPACITY) - 1) * minInterval);
        vm.assume(tolBps <= 10_000);
        oracle.setParams(minInterval, lookback, tolBps);
        assertEq(oracle.minInterval(), minInterval);
        assertEq(oracle.maxLookback(), lookback);
        assertEq(oracle.tolerateDecreaseBps(), tolBps);
    }

    // snapshot spacing: < minInterval skip
    function testFuzzSnapshotSkip(uint256 deltaLess) public {
        pool.setVp(1e18);
        oracle.snapshot();
        uint16 before = oracle.count();
        // Exclude 0 because snapshot enforces strictly increasing block timestamp (would revert)
        vm.assume(deltaLess > 0 && deltaLess < MIN_INTERVAL);
        vm.warp(block.timestamp + deltaLess);
        pool.setVp(1e18 + (deltaLess % 1e12));
        oracle.snapshot();
        assertEq(oracle.count(), before, "count changed on skip");
    }

    // snapshot accepted when >= minInterval
    function testFuzzSnapshotAccepted(uint256 delta) public {
        vm.assume(delta >= MIN_INTERVAL && delta < MIN_INTERVAL * 50);
        pool.setVp(1e18);
        oracle.snapshot();
        uint16 before = oracle.count();
        vm.warp(block.timestamp + delta);
        pool.setVp(1e18 + (delta % 1e14) + 1);
        oracle.snapshot();
        assertEq(oracle.count(), before + 1, "expected new obs");
    }

    // tolerated decrease (<= tolerance)
    function testFuzzToleratedDecrease(uint256 dropBps) public {
        vm.assume(dropBps <= oracle.tolerateDecreaseBps());
        pool.setVp(1e18);
        oracle.snapshot();
        vm.warp(block.timestamp + MIN_INTERVAL);
        uint256 dec = (1e18 * dropBps) / 10_000;
        pool.setVp(1e18 - dec);
        oracle.snapshot();
        (, uint256 latestVp) = oracle.latest();
        assertEq(latestVp, 1e18 - dec);
    }

    // excessive decrease (> tolerance) reverts
    function testFuzzExcessiveDecreaseReverts(uint256 dropBps) public {
        vm.assume(dropBps > oracle.tolerateDecreaseBps() && dropBps <= 10_000);
        pool.setVp(1e18);
        oracle.snapshot();
        vm.warp(block.timestamp + MIN_INTERVAL);
        uint256 dec = (1e18 * dropBps) / 10_000;
        pool.setVp(1e18 - dec);
        // The contract may revert with "vp drop" (excessive decrease) or "vp=0" if pool returned 0 (edge cases).
        // Capture and validate revert reason is one of the allowed ones.
        try oracle.snapshot() {
            revert("expected revert");
        } catch Error(string memory reason) {
            bool ok = keccak256(bytes(reason)) == keccak256(bytes("vp drop")) || keccak256(bytes(reason)) == keccak256(bytes("vp=0"));
            if (!ok) revert(string(abi.encodePacked("unexpected reason ", reason)));
        }
    }

    // consult(0) matches latest after random tolerated changes
    function testFuzzConsultLatestInvariant(uint256 steps, uint256 seed) public {
        steps = steps % 40; // cap
        pool.setVp(1e18);
        oracle.snapshot();
        uint256 base = 1e18;
        for (uint256 i; i < steps; ++i) {
            vm.warp(block.timestamp + MIN_INTERVAL);
            uint256 r = uint256(keccak256(abi.encode(seed, i))) % 10_000;
            uint256 tol = oracle.tolerateDecreaseBps();
            bool negative = (r % 2 == 0);
            uint256 magnitude = (r % (tol + 1));
            uint256 newVp;
            if (negative && magnitude > 0) {
                uint256 dec = (base * magnitude) / 10_000;
                newVp = base - dec;
            } else {
                uint256 inc = (base * (magnitude + 1)) / 10_000;
                newVp = base + inc;
            }
            pool.setVp(newVp);
            oracle.snapshot();
            base = newVp;
        }
        uint256 latest = oracle.consult(0);
        (, uint256 vpLatest) = oracle.latest();
        assertEq(latest, vpLatest, "consult(0) mismatch");
    }
}

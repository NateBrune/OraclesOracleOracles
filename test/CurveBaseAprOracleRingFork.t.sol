// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import {CurveBaseAprOracleRing} from "contracts/CurveBaseAprOracleRing.sol";

interface ICurvePoolLikeRing { function get_virtual_price() external view returns (uint256); }

// Mainnet fork test using real Curve pool at C_LP_ADDRESS
contract CurveBaseAprOracleRingForkTest is Test {
    address public constant POOL = 0xa4c567c662349BeC3D0fB94C4e7f85bA95E208e4;
    uint256 forkId;

    function setUp() public {
        string memory rpc = vm.envString("RPC_URL");
        forkId = vm.createFork(rpc);
        vm.selectFork(forkId);
    }

    function testSnapshotAndMinIntervalOnRealPool() public {
        // capacity 64, default minInterval=1800, span=113,400s (~1.31d) so 1 day lookback passes enforcement
        CurveBaseAprOracleRing oracle = new CurveBaseAprOracleRing(POOL, 64, 1 days);
        uint256 vp0 = oracle.snapshot();
        assertGt(vp0, 0, "vp0=0");
        assertEq(oracle.count(), 1);

        uint256 t0 = block.timestamp;
        vm.warp(t0 + 1700); // < minInterval -> skip
        uint256 vpSkip = oracle.snapshot();
        assertEq(oracle.count(), 1, "skip fail");
        assertGt(vpSkip, 0);

        vm.warp(t0 + 1801); // >= minInterval -> store
        oracle.snapshot();
        assertEq(oracle.count(), 2, "second snapshot");

        uint256 apr = oracle.aprForWindow(1800); // 30m APR
        // Sanity: extremely large APR unlikely over 30m; cap at 1000% (10e18)
        assertLt(apr, 10e18, "apr implausible");
    }

    function testLargerCapacityDeploymentAndApr() public {
        // Larger capacity for multi‑day lookback: cap=256 span=255*1800≈5.31d ; choose 5d lookback
        CurveBaseAprOracleRing oracle = new CurveBaseAprOracleRing(POOL, 256, 5 days);
        oracle.snapshot();
    // Need at least a full 1h span before requesting a 1h APR window; two minIntervals (2*1800) + 1s > 1h
    vm.warp(block.timestamp + 3601);
        oracle.snapshot();
        uint256 apr1h = oracle.aprForWindow(3600);
        assertLt(apr1h, 10e18, "1h apr high");
    }

    function testConsultLatestRealPool() public {
        CurveBaseAprOracleRing oracle = new CurveBaseAprOracleRing(POOL, 64, 1 days);
        oracle.snapshot();
        (uint256 ts, uint256 vpLatest) = oracle.latest();
        assertGt(ts, 0);
        assertGt(vpLatest, 0);
        uint256 vpConsult = oracle.consult(0);
        assertEq(vpConsult, vpLatest);
    }
}

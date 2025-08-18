// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/*
 * Curve Base APR Oracle (Simple Version)
 * -------------------------------------
 * Tracks the base (fee) APR of a Curve pool using ONLY endpoint virtual prices.
 * We intentionally avoid cumulative log math; for expected APR ranges (0–100%)
 * a simple linear annualization of the total return is sufficient.
 *
 * Definitions:
 *   V0  = base virtual price (first snapshot after reset)
 *   Vn  = latest virtual price (most recent snapshot)
 *   t0  = timestamp of base snapshot
 *   tn  = timestamp of latest snapshot
 *   R   = Vn / V0 - 1   (simple total return over interval)
 *   linearAPR = R * (SECONDS_PER_YEAR / (tn - t0))  (no inner compounding)
 *
 * We DO NOT store every intermediate snapshot or log returns; just base + last.
 * Snapshot cadence (e.g. every 30–60 minutes) is maintained off-chain (Gelato / keeper).
 * Only storage updates when a snapshot is called.
 *
 * Features:
 *  - minInterval prevents spamming / redundant calls.
 *  - monotonic enforcement optional via tolerateDecreaseBps parameter.
 *  - resetBase() lets an operator roll the measurement window (e.g., after >N days or abnormal event).
 *  - Returns both raw total return (since base) and annualized linear APR (1e18 fixed point).
 *
 * Safety Notes:
 *  - Virtual price is generally non-decreasing; small downward blips can occur (admin fee claims, reorgs).
 *  - tolerateDecreaseBps allows minor decreases (e.g. 5 = 0.05%). Larger drops reset is recommended.
 *  - For huge time spans (multi-year) integer operations remain safe given typical VP magnitudes.
 *
 * This is a minimal prototype; audit before production.
 */

interface ICurvePoolLikeSimple { function get_virtual_price() external view returns (uint256); }

contract CurveBaseAprOracleSimple {
    uint256 public constant SECONDS_PER_YEAR = 365 days;
    uint256 public constant WAD = 1e18;

    address public immutable pool;
    address public owner;

    // Base window state
    uint256 public baseTs;   // t0
    uint256 public baseVp;   // V0 (1e18 scale)

    // Last snapshot
    uint256 public lastTs;   // tn
    uint256 public lastVp;   // Vn

    // Parameters
    uint256 public minInterval = 1800;        // Minimum seconds between snapshots (default 30m)
    uint256 public tolerateDecreaseBps = 5;   // Allow VP decrease up to N bps (default 5 = 0.05%)

    event Snapshot(uint256 ts, uint256 vp, uint256 baseVp, uint256 baseTs);
    event ResetBase(uint256 ts, uint256 vp);
    event ParametersChanged(uint256 minInterval, uint256 tolerateDecreaseBps);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }

    constructor(address _pool) {
        require(_pool != address(0), "pool=0");
        pool = _pool;
        owner = msg.sender;
    }

    // --- Admin ---
    function setParams(uint256 _minInterval, uint256 _tolerateDecreaseBps) external onlyOwner {
        require(_minInterval >= 60 && _minInterval <= 2 days, "bad interval");
        require(_tolerateDecreaseBps <= 10_000, "bps too high");
        minInterval = _minInterval;
        tolerateDecreaseBps = _tolerateDecreaseBps; // e.g. 5 means 0.05%
        emit ParametersChanged(_minInterval, _tolerateDecreaseBps);
    }

    function transferOwnership(address n) external onlyOwner { require(n!=address(0), "0 owner"); emit OwnerTransferred(owner,n); owner = n; }

    // Reset measurement window to current VP (after extreme event or scheduled roll)
    function resetBase() external onlyOwner {
        uint256 vp = ICurvePoolLikeSimple(pool).get_virtual_price();
        require(vp > 0, "vp=0");
        baseTs = block.timestamp;
        baseVp = vp;
        lastTs = baseTs;
        lastVp = vp;
        emit ResetBase(baseTs, vp);
    }

    // Keeper call: record new last VP.
    function snapshot() external returns (uint256 newVp) {
        newVp = ICurvePoolLikeSimple(pool).get_virtual_price();
        require(newVp > 0, "vp=0");
        uint256 ts = block.timestamp;

        if (baseTs == 0) {
            baseTs = ts;
            baseVp = newVp;
            lastTs = ts;
            lastVp = newVp;
            emit Snapshot(ts, newVp, baseVp, baseTs);
            return newVp;
        }
        require(ts > lastTs, "same block");
        require(ts - lastTs >= minInterval, "interval");

        if (newVp < lastVp) {
            // Allow small tolerated decrease; else revert for operator attention
            uint256 decrease = lastVp - newVp; // safe since newVp < lastVp
            // Convert to bps of lastVp: decrease * 10_000 / lastVp
            uint256 bps = (decrease * 10_000) / lastVp;
            require(bps <= tolerateDecreaseBps, "vp drop");
        }
        // Update last only (do NOT modify base unless admin reset)
        lastTs = ts;
        lastVp = newVp;
        emit Snapshot(ts, newVp, baseVp, baseTs);
    }

    struct AprData { uint256 totalReturnWad; uint256 linearAprWad; uint256 startTs; uint256 endTs; uint256 baseVp; uint256 lastVp; uint256 intervalSeconds; }

    function apr() external view returns (AprData memory out) {
        if (baseTs == 0 || lastTs <= baseTs) return out;
        uint256 dt = lastTs - baseTs;
        if (dt == 0) return out;
        // ratio (scaled 1e18)
        uint256 ratio = (lastVp * WAD) / baseVp; // >=0
        uint256 totalReturnWad; // (ratio - 1) * 1e18, guard underflow
        if (ratio >= WAD) {
            totalReturnWad = ratio - WAD;
        } else {
            // Negative total return (should be rare); represent as zero for APR to avoid negative yield confusion.
            totalReturnWad = 0;
        }
        uint256 linearAprWad = (totalReturnWad * SECONDS_PER_YEAR) / dt;
        out = AprData({
            totalReturnWad: totalReturnWad,
            linearAprWad: linearAprWad,
            startTs: baseTs,
            endTs: lastTs,
            baseVp: baseVp,
            lastVp: lastVp,
            intervalSeconds: dt
        });
    }
}

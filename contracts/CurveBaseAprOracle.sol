// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/*
 * Curve Base APR Oracle (cumulative log growth)
 * --------------------------------------------
 * Purpose: Track base (fee) APR of a Curve pool by periodically snapshotting
 * its get_virtual_price() and accumulating a discrete approximation of the
 * natural log growth integral.
 *
 * Theory:
 *  Virtual price V(t) is (near) monotonically increasing from retained fees.
 *  For times t0..tn with virtual prices V0..Vn we can approximate the
 *  continuously compounded annual rate r by accumulating log returns:
 *      ln(Vi / V_{i-1}) over the interval (ti - t_{i-1}).
 *  A time‑weighted average per‑second continuous rate is:
 *      R = ( sum ln(Vi/V_{i-1}) ) / (tn - t0)
 *  Annualized continuous APR = exp(R * SECONDS_PER_YEAR) - 1.
 *  We also supply a simple linear APR: (Vn/V0 - 1) * (SECONDS_PER_YEAR / (tn - t0)).
 *
 *  This contract stores:
 *    - last virtual price (lastVp)
 *    - last timestamp (lastTs)
 *    - cumulativeLog (sum of ln(Vi/V_{i-1}) scaled by 1e18)
 *    - first timestamp used for cumulative window (baseTs)
 *    - base virtual price (baseVp)
 *
 *  Access pattern:
 *    1. Keeper (e.g. Gelato) calls snapshot() periodically (e.g. every 30-60m).
 *    2. Readers call apr() to get both linear and continuous APR metrics.
 *
 *  Gas optimization considerations:
 *    - We avoid storing every checkpoint; only aggregate cumulative log sum.
 *    - We keep the starting (base) values so linear APR can be computed.
 *    - Snapshot reverts if called again in the same block or if no increase.
 *      (Optionally allow equal VP to avoid blocking; here we treat equal as no-op.)
 *    - Optionally a max gap / stale check could be added.
 *
 *  Numerical details:
 *    - We use natural log approximation via a series for small deltas to avoid full precision division cost.
 *      However an exact ln via fixed point is also feasible. Here we implement a fixed-point ln inspired by
 *      classic approach splitting x into mantissa * 2^k then series for mantissa in [1,2).
 *    - Simplicity trade: we implement a small internal ln1p for |x| <= ~1e-4 using first 3 terms and fallback to
 *      full ln for larger ratios (still bounded since VP drift is slow).
 *
 *  WARNING: This is a prototype. Thorough audit needed before production use.
 */

interface ICurvePoolLike {
    function get_virtual_price() external view returns (uint256);
}

contract CurveBaseAprOracle {
    uint256 public constant SECONDS_PER_YEAR = 365 days;
    uint256 public constant WAD = 1e18;

    address public immutable pool;

    uint256 public baseTs;          // timestamp of baseVp
    uint256 public baseVp;          // scaled 1e18
    uint256 public lastTs;          // last snapshot timestamp
    uint256 public lastVp;          // last virtual price (1e18)
    uint256 public cumulativeLog;   // sum of ln(Vi/V_{i-1}) * 1e18

    uint256 public minInterval = 1800; // 30m default
    address public owner;

    event Snapshot(uint256 ts, uint256 vp, uint256 lastVp, uint256 cumulativeLog);
    event ParametersChanged(uint256 minInterval);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }

    constructor(address _pool) {
        require(_pool != address(0), "pool=0");
        pool = _pool;
        owner = msg.sender;
    }

    // --- Admin ---
    function setMinInterval(uint256 _s) external onlyOwner {
        require(_s >= 60 && _s <= 2 days, "bad interval");
        minInterval = _s;
        emit ParametersChanged(_s);
    }

    function transferOwnership(address n) external onlyOwner { require(n!=address(0), "0 owner"); emit OwnerTransferred(owner,n); owner=n; }

    // --- Snapshot Logic ---
    function snapshot() external returns (uint256 newVp) {
        newVp = ICurvePoolLike(pool).get_virtual_price();
        require(newVp > 0, "vp=0");
        uint256 ts = block.timestamp;

        if (lastTs == 0) {
            // first snapshot
            baseTs = ts;
            baseVp = newVp;
            lastTs = ts;
            lastVp = newVp;
            cumulativeLog = 0; // ln(V0/V0)=0
            emit Snapshot(ts, newVp, 0, 0);
            return newVp;
        }
        require(ts > lastTs, "same block");
        require(ts - lastTs >= minInterval, "interval");
        if (newVp == lastVp) {
            // no change -> update timestamp to extend window but don't add log (optional design choice)
            lastTs = ts;
            emit Snapshot(ts, newVp, lastVp, cumulativeLog);
            return newVp;
        }
        require(newVp > lastVp, "vp not inc"); // enforce monotonic increase for cleanliness

        // ratio = newVp / lastVp as 1e18 fixed
        uint256 ratioWad = (newVp * WAD) / lastVp;
        // deltaLog = ln(ratio) * 1e18
        uint256 deltaLog = _lnWad(ratioWad);
        cumulativeLog += deltaLog; // unchecked ok; growth bounded; can add overflow check if desired
        lastTs = ts;
        lastVp = newVp;
        emit Snapshot(ts, newVp, lastVp, cumulativeLog);
    }

    // --- View APRs ---
    struct AprData { uint256 linearAprWad; uint256 continuousAprWad; uint256 intervalSeconds; uint256 startTs; uint256 endTs; uint256 baseVp; uint256 lastVp; uint256 cumulativeLog; }

    function apr() external view returns (AprData memory out) {
        if (baseTs == 0 || lastTs <= baseTs) {
            return out; // zeroed
        }
        uint256 dt = lastTs - baseTs;
        if (dt == 0) { return out; }
        // Linear APR: (Vn/V0 - 1) * (YEAR / dt)
        uint256 ratioWad = (lastVp * WAD) / baseVp; // >=1e18
        uint256 simpleReturnWad = ratioWad - WAD;   // (ratio-1) * 1e18
        uint256 linearAprWad = (simpleReturnWad * SECONDS_PER_YEAR) / dt; // annualized

        // Continuous APR: exp( (sum ln ratios)/dt * YEAR ) - 1
        // cumulativeLog already ln(Vn/V0)*1e18
        uint256 contRateWad = (cumulativeLog * SECONDS_PER_YEAR) / dt; // ln growth * YEAR scaled 1e18
        uint256 continuousAprWad = _expWad(contRateWad) - WAD;

        out = AprData({
            linearAprWad: linearAprWad,
            continuousAprWad: continuousAprWad,
            intervalSeconds: dt,
            startTs: baseTs,
            endTs: lastTs,
            baseVp: baseVp,
            lastVp: lastVp,
            cumulativeLog: cumulativeLog
        });
    }

    // --- Fixed Point Math (inspired by PRBMath but trimmed) ---
    // ln(x) where x is WAD (1e18) fixed, returns WAD scaled natural log.
    function _lnWad(uint256 x) internal pure returns (uint256) {
        require(x > 0, "ln 0");
        // If x is very close to 1e18, use series ln(1 + y) with y = (x-1e18)/1e18
        if (x > 999_999_900_000_000_000 && x < 1_000_000_100_000_000_000) {
            int256 y = int256(x) - int256(WAD); // ~[-1e8,1e8]
            // y_scaled = y / 1e18 in fixed -> we keep WAD scaling in each term
            // ln(1+y) ≈ y - y^2/2 + y^3/3 (truncate). All operations in 1e18 scale.
            int256 y2 = (y * y) / int256(WAD);
            int256 y3 = (y2 * y) / int256(WAD);
            int256 series = y - (y2 / 2) + (y3 / 3);
            if (series < 0) return uint256(int256(series));
            return uint256(series);
        }
        // General case: use change of base ln(x) = ln(2)*k + ln(mantissa)
        // Normalize x to [1e18, 2e18)
        uint256 k = 0;
        while (x >= 2 * WAD) { x >>= 1; k++; }
        while (x < WAD) { x <<= 1; k--; }
        // x in [1,2)
        // Use series ln(x) = 2 * (z + z^3/3 + z^5/5 + ...) with z=(x-1)/(x+1), limited terms
        int256 z = int256((x - WAD) * WAD / (x + WAD)); // WAD scale
        int256 z2 = (z * z) / int256(WAD);
        int256 z3 = (z2 * z) / int256(WAD);
        int256 z5 = (z3 * z2) / int256(WAD);
        int256 z7 = (z5 * z2) / int256(WAD);
        int256 series_sum = z + (z3 / 3) + (z5 / 5) + (z7 / 7); // more terms => more precision
        int256 lnMantissa = 2 * series_sum; // still WAD
        // ln(2) * k
        int256 LN2 = 693147180559945309; // ln(2) * 1e18
        int256 result = lnMantissa + int256(int256(LN2) * int256(int256(k)));
        if (result < 0) return 0; // VP ratios should not decrease
        return uint256(result);
    }

    // exp(x) where x is WAD fixed, returns WAD fixed.
    function _expWad(uint256 x) internal pure returns (uint256) {
        // Simple Taylor for small positive x (ratios expected small). Not robust for large x > ~1e20.
        // For safety clamp extreme values.
        if (x > 80e18) { // about exp(80) enormous; clamp
            return type(uint256).max / 2;
        }
        // Convert to int for signed series terms though x expected >=0 here.
        int256 xi = int256(x);
        int256 term = int256(WAD);
        int256 sum = term; // 1
        // x^n / n!
        for (uint8 i = 1; i < 10; ++i) {
            term = (term * xi) / int256(WAD) / int256(int8(i));
            sum += term;
            if (term == 0) break;
        }
        if (sum < 0) return 0;
        return uint256(sum);
    }
}

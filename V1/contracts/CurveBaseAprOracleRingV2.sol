// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/*
 * Curve Base APR Oracle (Ring Buffer)
 * ----------------------------------
 * Maintains a bounded ring buffer of virtual price (vp) observations and exposes
 * interpolation + APR helpers. Conceptually similar to Uniswap V3's oracle window.
 *
 * Design Highlights:
 *  - Fixed-size circular array of Observation{timestamp,vp} with overwrite-on-wrap.
 *  - consult(secondsAgo) walks backward linearly and interpolates between the two
 *    surrounding observations. (O(n) worst case; acceptable for modest capacity.)
 *  - APR derived from virtual price growth: (vpEnd/vpStart - 1) annualized.
 *  - Near‑monotonic vp enforced; small configurable decreases tolerated for pools
 *    that experience minor rounding / rebasing quirks.
 */

interface ICurvePoolLikeRing { function get_virtual_price() external view returns (uint256); }

import {ICurveBaseAprOracle} from "./interfaces/ICurveBaseAprOracle.sol";
import {IAprOracle} from "./interfaces/IAprOracle.sol";

contract CurveBaseAprOracleRing is ICurveBaseAprOracle {
    uint256 private constant SECONDS_PER_YEAR = 365 days;
    uint256 private constant WAD = 1e18;

    struct Observation { uint32 timestamp; uint224 vp; }

    address private immutable _pool;
    address private _owner;

    // --- Ring buffer state ---
    Observation[] public observations; // Fills to capacity then overwrites circularly
    uint16 public immutable capacity;  // Max retained observations
    uint16 public count;               // Number of valid observations (<= capacity)
    uint16 private nextIndex;          // Next write slot (0..capacity-1)

    // Errors
    error SpanInsufficient();

    // Parameters
    uint256 public minInterval = 9000;        // Minimum seconds between stored snapshots (default ~2.5h)
    uint256 public maxLookback = 365 days;    // Maximum query horizon
    uint256 public tolerateDecreaseBps = 5;   // Allowed vp decrease (bps) before revert (0.05%)

    // Events declared in ICurveBaseAprOracle

    modifier onlyOwner() { require(msg.sender == _owner, "not owner"); _; }

    /* Constructor
     * _capacity           0 => default 288 (≈30d span at default interval)
     * _customMinInterval  0 => default 9000s (~2.5h)
     * Span check ensures (capacity-1)*minInterval >= _maxLookback so queries always succeed.
     */
    constructor(address pool_, uint256 _maxLookback, uint16 _capacity, uint256 _customMinInterval) {
        require(pool_ != address(0), "pool=0");
        uint16 resolvedCapacity = _capacity == 0 ? 288 : _capacity; // default capacity when 0 sentinel provided
        require(resolvedCapacity >= 8 && resolvedCapacity <= 8192, "bad cap");
        require(_maxLookback >= 1 hours && _maxLookback <= 730 days, "bad lookback");
        if (_customMinInterval != 0) {
            require(_customMinInterval >= 60 && _customMinInterval <= 2 days, "bad interval");
            minInterval = _customMinInterval;
        }
        _pool = pool_;
        _owner = msg.sender;
        capacity = resolvedCapacity;
        maxLookback = _maxLookback;
        if (_maxLookback > maxTheoreticalSpan()) revert SpanInsufficient(); // span guarantee
        emit Params(minInterval, maxLookback, tolerateDecreaseBps, capacity);
    }

    // --- Admin ---
    function setParams(uint256 _minInterval, uint256 _maxLookback, uint256 _tolerateDecreaseBps) external onlyOwner {
        require(_minInterval >= 60 && _minInterval <= 2 days, "bad interval");
        require(_maxLookback >= 1 hours && _maxLookback <= 730 days, "bad lookback");
        require(_tolerateDecreaseBps <= 10_000, "bps high");
        // Check span using the new minInterval BEFORE committing
        if (_maxLookback > (uint256(capacity) - 1) * _minInterval) revert SpanInsufficient();
        minInterval = _minInterval;
        maxLookback = _maxLookback;
        tolerateDecreaseBps = _tolerateDecreaseBps; // e.g. 5 -> 0.05%
        emit Params(minInterval, maxLookback, tolerateDecreaseBps, capacity);
    }

    // --- Span helper views ---
    // Maximum historical seconds guaranteed if snapshots are taken at minInterval cadence.
    function maxTheoreticalSpan() public view returns (uint256) {
        return (uint256(capacity) - 1) * minInterval;
    }

    function transferOwnership(address n) external onlyOwner { require(n!=address(0), "0 owner"); emit OwnerTransferred(_owner,n); _owner = n; }

    // owner() getter matching interfaces
    function owner() external view override returns (address) { return _owner; }

    function pool() external view override returns (address) { return _pool; }

    function snapshot() external override returns (uint256 newVp) {
        newVp = ICurvePoolLikeRing(_pool).get_virtual_price();
        require(newVp != 0, "vp=0");

        uint256 ts = block.timestamp;
        uint16 _count = count;

        // First observation initializes buffer.
        if (_count == 0) {
            _write(ts, newVp);
            return newVp;
        }

        // Load latest once.
        uint16 latestIdx = _latestIndex();
        Observation storage latestObs = observations[latestIdx];

        // Prevent multiple writes in same block.
        require(ts > latestObs.timestamp, "same block");

        // Enforce spacing (silent no-op skip preserving return value).
        if (ts - latestObs.timestamp < minInterval) return newVp;

        // Tolerate small decreases only.
        if (newVp < latestObs.vp) {
            uint256 dec = uint256(latestObs.vp) - newVp;
            uint256 bps = dec * 10_000 / uint256(latestObs.vp); // basis points drop
            require(bps <= tolerateDecreaseBps, "vp drop");
        }

        _write(ts, newVp);
        return newVp;
    }

    // Internal single write routine
    function _write(uint256 ts, uint256 vp) internal {
        uint16 writeIndex = nextIndex;
        if (count < capacity) {
            observations.push(Observation({timestamp: uint32(ts), vp: uint224(vp)}));
            count += 1;
        } else {
            observations[writeIndex] = Observation({timestamp: uint32(ts), vp: uint224(vp)});
        }
        unchecked {
            nextIndex = (writeIndex + 1 == capacity) ? 0 : writeIndex + 1;
        }
        emit Snapshot(writeIndex, ts, vp);
    }

    // --- Internal helper: fetch observation by relative index from newest ---
    function _latestIndex() internal view returns (uint16) {
        require(count > 0, "no obs");
        if (nextIndex == 0) return capacity - 1; // wrapped
        return nextIndex - 1;
    }

    function _oldestIndex() internal view returns (uint16) {
        // Caller must ensure count > 0 (consult() and oldest() already guard or early return).
        if (count < capacity) return 0; // not wrapped yet
        return nextIndex; // after full wrap, nextIndex points to oldest
    }

    // --- Consult virtual price secondsAgo (with linear interpolation) ---
    function consult(uint256 secondsAgo) public view returns (uint256) {
        require(secondsAgo <= maxLookback, ">maxLookback");
        require(count > 0, "no obs");
        require(secondsAgo <= block.timestamp, "too old");

        uint256 targetTs = block.timestamp - secondsAgo;
        uint16 latestIdx = _latestIndex();
        Observation memory newestObs = observations[latestIdx];
        if (targetTs >= newestObs.timestamp) return uint256(newestObs.vp);

        // Check oldest bound.
        uint16 oldestIdx = _oldestIndex();
        Observation memory oldestObs = observations[oldestIdx];
        require(targetTs >= oldestObs.timestamp, "too old");

        // Linear backward scan with interpolation.
        Observation memory afterObs = newestObs;
        uint16 idx = latestIdx;
        for (uint16 traversed; traversed < count; ) {
            Observation memory obs = observations[idx];
            if (obs.timestamp == targetTs) return uint256(obs.vp);
            if (obs.timestamp < targetTs) {
                uint256 dt = afterObs.timestamp - obs.timestamp; // > 0 due to ordering
                uint256 dvp = uint256(afterObs.vp) - uint256(obs.vp);
                uint256 dtTarget = targetTs - obs.timestamp;
                return uint256(obs.vp) + (dvp * dtTarget) / dt;
            }
            afterObs = obs;
            idx = (idx == 0) ? capacity - 1 : idx - 1;
            unchecked { traversed++; }
        }
        assert(false); // unreachable
        return 0;
    }

    // APR for a single window ending now (secondsAgo=window to now)
    function aprForWindow(uint256 windowSeconds) external view override returns (uint256 linearAprWad) {
        require(windowSeconds > 0 && windowSeconds <= maxLookback, "bad window");
        require(count >= 2, "few obs");
        uint256 vpStart = consult(windowSeconds);
        uint256 vpEnd = consult(0);
        if (vpEnd <= vpStart) return 0; // flat or negative
        uint256 ratio = (vpEnd * WAD) / vpStart; // >= 1e18
        uint256 totalReturn = ratio - WAD;
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / windowSeconds;
    }

    // APR between two offsets (startAgo > endAgo), e.g. 48h..24h ago.
    function aprBetween(uint256 startAgo, uint256 endAgo) external view override returns (uint256 linearAprWad) {
        require(startAgo > endAgo, "order");
        uint256 window = startAgo - endAgo;
        require(window > 0 && startAgo <= maxLookback, "bad range");
        uint256 vpStart = consult(startAgo);
        uint256 vpEnd = consult(endAgo);
        if (vpEnd <= vpStart) return 0;
        uint256 ratio = (vpEnd * WAD) / vpStart;
        uint256 totalReturn = ratio - WAD;
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / window;
    }

    // Batch observe: returns virtual prices for each secondsAgo provided.
    // secondsAgos[i] = 0 -> latest, like Uniswap V3 style interface (order independent).
    function observe(uint32[] calldata secondsAgos) external view returns (uint256[] memory vps) {
        uint256 len = secondsAgos.length;
        vps = new uint256[](len);
        for (uint256 i; i < len; ++i) {
            vps[i] = consult(secondsAgos[i]);
        }
    }

    // Latest observation helper
    function latest() external view returns (uint256 ts, uint256 vp) {
        if (count == 0) return (0,0);
        Observation memory o = observations[_latestIndex()];
        return (o.timestamp, uint256(o.vp));
    }

    // Oldest retained observation helper
    function oldest() external view returns (uint256 ts, uint256 vp) {
        if (count == 0) return (0,0);
        uint16 idx = _oldestIndex();
        Observation memory o = observations[idx];
        return (o.timestamp, uint256(o.vp));
    }
}

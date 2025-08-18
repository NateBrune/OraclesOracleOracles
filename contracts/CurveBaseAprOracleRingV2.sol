// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/*
 * Curve Base APR Oracle (Ring Buffer Version)
 * ------------------------------------------
 * Stores a bounded history of virtual price observations in a ring buffer
 * allowing APR queries over arbitrary windows (e.g. 1h, 7h, 30d, 1y) up to a
 * configured maximum lookback. Similar conceptual model to Uniswap V3 oracle.
 *
 * Storage model:
 *  - mapping(uint32 => Observation) observations keyed by strictly increasing sequence number (seq)
 *  - lastSeq: latest sequence number written
 *  - count: number of stored observations (<= capacity)
 *  - capacity: maximum retained observations
 *  - We logically evict old observations when count == capacity by letting them fall outside the (lastSeq - capacity + 1 .. lastSeq) window.
 *
 * Observation packing:
 *  struct Observation { uint32 timestamp; uint224 vp; }
 *  - vp is get_virtual_price() (1e18 scale) assumed < 2^224.
 *
 * Query algorithm (consult):
 *  - Given secondsAgo -> targetTs = now - secondsAgo
 *  - If targetTs >= latest.timestamp return latest.vp
 *  - Else iterate backwards from lastSeq until an observation with timestamp <= targetTs found (obsBefore)
 *    capturing the first greater (obsAfter) to optionally interpolate.
 *  - Simple linear interpolation between obsBefore and obsAfter if target is between them.
 *  - If target earlier than oldest retained timestamp => revert (exceeds lookback).
 *
 * APR calculation:
 *  - For window W: vpStart = consult(W), vpEnd = consult(0)
 *    totalReturn = max(0, vpEnd/vpStart - 1)
 *    linearAPR = totalReturn * (SECONDS_PER_YEAR / W)
 *  - All fixed point math scaled 1e18.
 *
 * NOTE: Virtual price is expected near-monotonic. Small tolerated decreases allowed via tolerateDecreaseBps.
 *
 * This prototype favors simplicity over absolute gas optimality (backward scan is O(n) worst-case).
 * For large capacity a binary search index could be added later by storing an array of sequences.
 */

interface ICurvePoolLikeRing { function get_virtual_price() external view returns (uint256); }

contract CurveBaseAprOracleRing {
    uint256 public constant SECONDS_PER_YEAR = 365 days;
    uint256 public constant WAD = 1e18;

    struct Observation { uint32 timestamp; uint224 vp; }

    address public immutable pool;
    address public owner;

    // Fixed-size circular buffer
    Observation[] public observations; // grows until capacity, then overwritten circularly
    uint16 public immutable capacity;  // maximum retained observations
    uint16 public count;               // number of valid observations (<= capacity)
    uint16 public nextIndex;           // slot to write next (0..capacity-1)

    // Errors
    error SpanInsufficient();

    // Parameters
    uint256 public minInterval = 1800;        // min seconds between stored snapshots
    uint256 public maxLookback = 365 days;    // maximum query window
    uint256 public tolerateDecreaseBps = 5;   // allowed vp decrease in bps (0.05%)

    event Snapshot(uint16 index, uint256 ts, uint256 vp);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);
    event Params(uint256 minInterval, uint256 maxLookback, uint256 tolerateDecreaseBps, uint16 capacity);

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }

    constructor(address _pool, uint16 _capacity, uint256 _maxLookback) {
        require(_pool != address(0), "pool=0");
        require(_capacity >= 8 && _capacity <= 8192, "bad cap");
        require(_maxLookback >= 1 hours && _maxLookback <= 730 days, "bad lookback");
        pool = _pool;
        owner = msg.sender;
        capacity = _capacity;
        maxLookback = _maxLookback;
        // Enforce span guarantee at deployment using default minInterval (can only tighten by increasing minInterval or capacity via new deploy)
        if (_maxLookback > maxTheoreticalSpan()) revert SpanInsufficient();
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
        if (capacity <= 1) return 0;
        return (uint256(capacity) - 1) * minInterval;
    }

    function transferOwnership(address n) external onlyOwner { require(n!=address(0), "0 owner"); emit OwnerTransferred(owner,n); owner = n; }

    function snapshot() external returns (uint256 newVp) {
            newVp = ICurvePoolLikeRing(pool).get_virtual_price();
            require(newVp != 0, "vp=0");

            uint256 ts = block.timestamp;
            uint16 _count = count;

            // Fast path: first observation
            if (_count == 0) {
                _write(ts, newVp);
                return newVp;
            }

            // Load latest once
            uint16 latestIdx = _latestIndex();
            Observation storage latestObs = observations[latestIdx];

            // Block duplication guard
            require(ts > latestObs.timestamp, "same block");

            // Minimum spacing (silent skip)
            if (ts - latestObs.timestamp < minInterval) return newVp;

            // Tolerated decrease check
            if (newVp < latestObs.vp) {
                uint256 dec = uint256(latestObs.vp) - newVp;
                // bps = dec / latest * 10_000
                uint256 bps = dec * 10_000 / uint256(latestObs.vp);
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
        require(count > 0, "no obs");
        if (count < capacity) return 0; // not wrapped yet
        return nextIndex; // slot to be overwritten next holds oldest? Actually nextIndex points to oldest after full wrap
    }

    // --- Consult virtual price secondsAgo (with linear interpolation) ---
    function consult(uint256 secondsAgo) public view returns (uint256 vp) {
        require(secondsAgo <= maxLookback, ">maxLookback");
        require(count > 0, "no obs");
        // Prevent underflow when secondsAgo exceeds current timestamp
        require(secondsAgo <= block.timestamp, "too old");
            uint256 targetTs = block.timestamp - secondsAgo;
        Observation memory newestObs = observations[_latestIndex()];
        if (targetTs >= newestObs.timestamp) return uint256(newestObs.vp);
        Observation memory oldestObs = observations[_oldestIndex()];
        require(targetTs >= oldestObs.timestamp, "too old");
            // Backward linear scan through circular buffer
        Observation memory afterObs = newestObs;
            uint16 traversed;
            uint16 idx = _latestIndex();
            while (traversed < count) {
                Observation memory obs = observations[idx];
                if (obs.timestamp == targetTs) return uint256(obs.vp);
                if (obs.timestamp < targetTs) {
                    uint256 dt = afterObs.timestamp - obs.timestamp;
                    if (dt == 0) return uint256(obs.vp);
                    uint256 dtTarget = targetTs - obs.timestamp;
                    uint256 dvp = uint256(afterObs.vp) - uint256(obs.vp);
                    return uint256(obs.vp) + (dvp * dtTarget) / dt;
                }
                afterObs = obs;
                // move backwards
                if (idx == 0) {
                    idx = capacity - 1;
                } else {
                    unchecked { idx -= 1; }
                }
                traversed++;
            }
        return uint256(oldestObs.vp); // fallback (shouldn't reach)
    }

    // APR for a single window ending now (secondsAgo=window to now)
    function aprForWindow(uint256 windowSeconds) external view returns (uint256 linearAprWad) {
        require(windowSeconds > 0 && windowSeconds <= maxLookback, "bad window");
        require(count >= 2, "few obs");
        uint256 vpStart = consult(windowSeconds);
        uint256 vpEnd = consult(0);
        if (vpStart == 0 || vpEnd <= vpStart) return 0;
        uint256 ratio = (vpEnd * WAD) / vpStart; // >=1e18
        uint256 totalReturn = ratio - WAD; // (ratio-1) *1e18
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / windowSeconds;
    }

    // APR between two offsets (startAgo > endAgo), e.g. 48h..24h ago.
    function aprBetween(uint256 startAgo, uint256 endAgo) external view returns (uint256 linearAprWad) {
        require(startAgo > endAgo, "order");
        uint256 window = startAgo - endAgo;
        require(window > 0 && startAgo <= maxLookback, "bad range");
        uint256 vpStart = consult(startAgo);
        uint256 vpEnd = consult(endAgo);
        if (vpStart == 0 || vpEnd <= vpStart) return 0;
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
        Observation memory o = observations[_oldestIndex()];
        return (o.timestamp, uint256(o.vp));
    }
}

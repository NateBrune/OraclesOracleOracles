// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IAprOracle} from "./interfaces/IAprOracle.sol";
import {IValueIndex} from "./interfaces/IValueIndex.sol";
import {RingBufferIndex} from "./libraries/RingBufferIndex.sol";

// Minimal Curve pool subset
interface ICurvePoolLike { function get_virtual_price() external view returns (uint256); }

/// @title CurveCompositeAprOracleRing
/// @notice Curve pool virtual price based APR oracle with intrinsic yield adjustment using one or more IValueIndex sources.
/// @dev Stores a ring buffer of Observation{timestamp, virtualPrice, intrinsicIndex}. The intrinsicIndex is a
///      synthetic cumulative index (1e18 scale) representing only the intrinsic yield portion (e.g. cbETH staking rewards)
///      aggregated across configured value indices using linear weight blending. Fee APR is derived by removing intrinsic
///      growth from total virtual price growth. aprForWindow / aprBetween return FEE-ONLY (net of intrinsic) APR.
///      Additional helper views expose raw (total) and intrinsic APR components.

// THIS FILE IS BUGGED, PLEASE USE V2. WEIGHTS SHOULD NOT BE FIXED at DEPLOY TIME


contract CurveCompositeAprOracleRing is IAprOracle {
    using RingBufferIndex for RingBufferIndex.Data;

    // Constants
    uint256 private constant WAD = 1e18;
    uint256 private constant SECONDS_PER_YEAR = 365 days;

    // ------------------ Data Structures ------------------
    struct IndexConfig { IValueIndex index; uint96 weight; uint256 lastValue; }

    // ------------------ Immutable Config ------------------
    address private immutable _pool; // Curve pool address
    uint16  public immutable capacity; // ring capacity

    // ------------------ Storage ------------------
    address private _owner;
    RingBufferIndex.Data private vpRb;      // virtual price observations
    RingBufferIndex.Data private intrRb;    // intrinsic composite index observations

    // Parameters
    uint256 public minInterval = 9000;     // min seconds between stored snapshots
    uint256 public maxLookback = 365 days; // max query horizon

    // Composite intrinsic index state
    uint256 public compositeIntrinsicIndex = 1e18; // cumulative intrinsic growth (starts at 1e18)
    IndexConfig[] public indexConfigs;             // configured intrinsic indices

    // ------------------ Errors ------------------
    error NotOwner();
    error BadParams();
    error SpanInsufficient();
    error WeightSumTooHigh();

    // ------------------ Events ------------------
    event Snapshot(uint16 idx, uint256 ts, uint256 vp, uint256 intrinsicIndex);
    event Params(uint256 minInterval, uint256 maxLookback, uint16 capacity);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);
    event IndicesConfigured(uint256 count, uint256 weightSum);

    // ------------------ Modifiers ------------------
    modifier onlyOwner() { if (msg.sender != _owner) revert NotOwner(); _; }

    // ------------------ Constructor ------------------
    constructor(
        address pool_,
        uint256 maxLookback_,
        uint16 capacity_,
        uint256 customMinInterval_,
        address[] memory valueIndexAddresses,
        uint96[] memory weights
    ) {
        require(pool_ != address(0), "pool=0");
        uint16 resolvedCapacity = capacity_ == 0 ? 288 : capacity_;
        require(resolvedCapacity >= 8 && resolvedCapacity <= 8192, "cap");
        require(maxLookback_ >= 1 hours && maxLookback_ <= 730 days, "lookback");
        if (customMinInterval_ != 0) {
            require(customMinInterval_ >= 60 && customMinInterval_ <= 2 days, "interval");
            minInterval = customMinInterval_;
        }
    _pool = pool_;
    _owner = msg.sender;
    capacity = resolvedCapacity;
    maxLookback = maxLookback_;
    if (maxLookback_ > maxTheoreticalSpan()) revert SpanInsufficient();
    // init ring buffers
    vpRb.init(resolvedCapacity);
    intrRb.init(resolvedCapacity);
    _configureIndices(valueIndexAddresses, weights); // may be empty
        emit Params(minInterval, maxLookback, capacity);
    }

    // ------------------ Index Configuration ------------------
    function _configureIndices(address[] memory addrs, uint96[] memory weights) internal {
        uint len = addrs.length;
        require(len == weights.length, "len");
        uint256 sum; compositeIntrinsicIndex = WAD; // reset (constructor only)
        for (uint i; i < len; ++i) {
            if (addrs[i] == address(0)) continue; // skip zero (allow sparse)
            sum += weights[i];
            indexConfigs.push(IndexConfig({
                index: IValueIndex(addrs[i]),
                weight: weights[i],
                lastValue: 0 // populated on first snapshot
            }));
        }
        if (sum > 1e18) revert WeightSumTooHigh();
        emit IndicesConfigured(indexConfigs.length, sum);
    }

    // View number of configured indices
    function indexCount() external view returns (uint256) { return indexConfigs.length; }

    // ------------------ Admin ------------------
    function setParams(uint256 newMinInterval, uint256 newMaxLookback) external onlyOwner {
        require(newMinInterval >= 60 && newMinInterval <= 2 days, "interval");
        require(newMaxLookback >= 1 hours && newMaxLookback <= 730 days, "lookback");
        // span guarantee with new minInterval
        if (newMaxLookback > (uint256(capacity) - 1) * newMinInterval) revert SpanInsufficient();
        minInterval = newMinInterval;
        maxLookback = newMaxLookback;
        emit Params(minInterval, maxLookback, capacity);
    }
    function transferOwnership(address n) external onlyOwner { require(n != address(0), "0"); emit OwnerTransferred(_owner, n); _owner = n; }

    // ------------------ Span Helper ------------------
    function maxTheoreticalSpan() public view returns (uint256) { return (uint256(capacity) - 1) * minInterval; }

    // ------------------ Core: Snapshot ------------------
    function snapshot() external override returns (uint256 newVp) {
        newVp = ICurvePoolLike(_pool).get_virtual_price();
        require(newVp != 0, "vp=0");
        uint256 ts = block.timestamp;

        // Build blended intrinsic step return: 1 + sum_i(weight_i * (ratio_i - 1))
        uint256 blendedExcess; // excess over 1e18 aggregated
        for (uint i; i < indexConfigs.length; ++i) {
            IndexConfig storage cfg = indexConfigs[i];
            uint256 val = cfg.index.currentIndex();
            require(val > 0, "idx0");
            if (cfg.lastValue == 0) { cfg.lastValue = val; continue; }
            uint256 ratio = (val * WAD) / cfg.lastValue; // scaled 1e18
            if (ratio > WAD) {
                blendedExcess += (ratio - WAD) * cfg.weight / WAD; // weight_i * excess
            }
            cfg.lastValue = val;
        }
        if (blendedExcess > 0) {
            compositeIntrinsicIndex = (compositeIntrinsicIndex * (WAD + blendedExcess)) / WAD;
        }

        // Read latest vp timestamp (if any) for spacing
        (uint256 lastTs, ) = vpRb.latest();
        if (lastTs != 0) {
            if (ts == lastTs) return newVp; // same block
            if (ts - lastTs < minInterval) return newVp; // spacing guard
        }
        // Write both series
        uint16 idx = vpRb.write(ts, newVp);
        intrRb.write(ts, compositeIntrinsicIndex);
        emit Snapshot(idx, ts, newVp, compositeIntrinsicIndex);
        return newVp;
    }

    // Dual consult: independent interpolation on each ring
    function _consultDual(uint256 secondsAgo) internal view returns (uint256 vp, uint256 intrinsic) {
        vp = vpRb.consult(secondsAgo, maxLookback);
        intrinsic = intrRb.consult(secondsAgo, maxLookback);
    }

    // Public single dimension consults (virtual price only / intrinsic only)
    function consultVp(uint256 secondsAgo) external view returns (uint256) { return vpRb.consult(secondsAgo, maxLookback); }
    function consultIntrinsic(uint256 secondsAgo) external view returns (uint256) { return intrRb.consult(secondsAgo, maxLookback); }

    // ------------------ APR Computations ------------------
    // IAprOracle: returns FEE-ONLY APR (virtual price growth net intrinsic)
    function aprForWindow(uint256 windowSeconds) external view override returns (uint256 linearAprWad) {
        require(windowSeconds > 0 && windowSeconds <= maxLookback, "window");
    require(vpRb.count >= 2, "few");
        (uint256 vpStart, uint256 intrStart) = _consultDual(windowSeconds);
        (uint256 vpEnd, uint256 intrEnd) = _consultDual(0);
        if (vpEnd <= vpStart || intrEnd == 0 || intrStart == 0) return 0;
        uint256 vpRatio = (vpEnd * WAD) / vpStart;            // total growth factor
        uint256 intrRatio = (intrEnd * WAD) / intrStart;      // intrinsic growth factor
        if (vpRatio <= intrRatio) return 0;                   // no fee growth (or negative)
        uint256 feeRatio = (vpRatio * WAD) / intrRatio;       // net fee-only growth factor
        uint256 totalReturn = feeRatio - WAD;                 // excess over 1
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / windowSeconds;
    }

    function aprBetween(uint256 startAgo, uint256 endAgo) external view override returns (uint256 linearAprWad) {
        require(startAgo > endAgo, "order");
        uint256 span = startAgo - endAgo; require(span > 0 && startAgo <= maxLookback, "range");
    require(vpRb.count >= 2, "few");
        (uint256 vpStart, uint256 intrStart) = _consultDual(startAgo);
        (uint256 vpEnd, uint256 intrEnd) = _consultDual(endAgo);
        if (vpEnd <= vpStart || intrEnd == 0 || intrStart == 0) return 0;
        uint256 vpRatio = (vpEnd * WAD) / vpStart;
        uint256 intrRatio = (intrEnd * WAD) / intrStart;
        if (vpRatio <= intrRatio) return 0;
        uint256 feeRatio = (vpRatio * WAD) / intrRatio;
        uint256 totalReturn = feeRatio - WAD;
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / span;
    }

    // Raw (total) APR including intrinsic growth
    function rawAprForWindow(uint256 windowSeconds) external view returns (uint256) {
        require(windowSeconds > 0 && windowSeconds <= maxLookback, "window");
    require(vpRb.count >= 2, "few");
        (uint256 vpStart,) = _consultDual(windowSeconds);
        (uint256 vpEnd,) = _consultDual(0);
        if (vpEnd <= vpStart) return 0;
        uint256 ratio = (vpEnd * WAD) / vpStart;
        return ( (ratio - WAD) * SECONDS_PER_YEAR) / windowSeconds;
    }

    // Intrinsic-only APR (composite index growth)
    function intrinsicAprForWindow(uint256 windowSeconds) external view returns (uint256) {
        require(windowSeconds > 0 && windowSeconds <= maxLookback, "window");
    require(vpRb.count >= 2, "few");
        (,uint256 intrStart) = _consultDual(windowSeconds);
        (,uint256 intrEnd) = _consultDual(0);
        if (intrEnd <= intrStart) return 0;
        uint256 ratio = (intrEnd * WAD) / intrStart;
        return ( (ratio - WAD) * SECONDS_PER_YEAR) / windowSeconds;
    }

    /// @notice Growth factors between two offsets packaged into a single dynamic array.
    /// @dev Returns array[0] = virtual price growth factor (vpEnd / vpStart, 1e18 scale),
    ///      array[1] = composite intrinsic growth factor (intrEnd / intrStart). Per-index
    ///      historical growth factors are not provided because individual index histories
    ///      are not stored (only blended composite). Extending to per-index would require
    ///      adding dedicated ring buffers or that underlying indices expose historical consults.
    function growthFactorsBetween(uint256 startAgo, uint256 endAgo) external view returns (uint256[] memory factors) {
        require(startAgo > endAgo, "order");
        uint256 span = startAgo - endAgo; require(span > 0 && startAgo <= maxLookback, "range");
        require(vpRb.count >= 2 && intrRb.count >= 2, "few");
        (uint256 vpStart, uint256 intrStart) = _consultDual(startAgo);
        (uint256 vpEnd, uint256 intrEnd) = _consultDual(endAgo);
        factors = new uint256[](2);
        if (vpEnd == 0 || vpStart == 0) { return factors; }
        factors[0] = (vpEnd * WAD) / vpStart; // vp growth factor
        if (intrStart > 0 && intrEnd > 0) {
            factors[1] = (intrEnd * WAD) / intrStart;
        } else {
            factors[1] = WAD; // neutral if intrinsic unavailable
        }
    }

    // ------------------ Basic Views ------------------
    function pool() external view override returns (address) { return _pool; }
    function owner() external view override returns (address) { return _owner; }
    function latest() external view returns (uint256 ts, uint256 vp, uint256 intrinsic) {
        (uint256 tsVp, uint256 vpVal) = vpRb.latest();
        if (tsVp == 0) return (0,0,0);
        (, uint256 intrVal) = intrRb.latest();
        return (tsVp, vpVal, intrVal);
    }
    function oldest() external view returns (uint256 ts, uint256 vp, uint256 intrinsic) {
        (uint256 tsVp, uint256 vpVal) = vpRb.oldest();
        if (tsVp == 0) return (0,0,0);
        (, uint256 intrVal) = intrRb.oldest();
        return (tsVp, vpVal, intrVal);
    }

    // Test helpers (non-critical): expose ring counts
    function vpRbCount() external view returns (uint16) { return vpRb.count; }
    function intrinsicRbCount() external view returns (uint16) { return intrRb.count; }
}

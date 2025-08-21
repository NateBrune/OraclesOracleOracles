// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IAprOracle} from "./interfaces/IAprOracle.sol";
import {IValueIndex} from "./interfaces/IValueIndex.sol";
import {RingBufferIndex} from "./libraries/RingBufferIndex.sol";

interface ICurvePoolLike {
    function get_virtual_price() external view returns (uint256);
    function balances(uint256 i) external view returns (uint256);
    function coins(uint256 i) external view returns (address);
    function N_COINS() external view returns (uint256);
}

contract CurveCompositeAprOracleRingV2 is IAprOracle {
    using RingBufferIndex for RingBufferIndex.Data;

    uint256 private constant WAD = 1e18;
    uint256 private constant SECONDS_PER_YEAR = 365 days;

    struct IndexConfig { IValueIndex index; uint256 lastValue; }

    address private immutable _pool;
    uint16  public immutable capacity;
    address private _owner;
    RingBufferIndex.Data private vpRb;
    RingBufferIndex.Data private intrRb;

    uint256 public minInterval = 9000;
    uint256 public maxLookback = 365 days;
    uint256 public compositeIntrinsicIndex = 1e18;
    IndexConfig[] public indexConfigs;

    // ------------------ Errors ------------------
    error NotOwner();
    error BadParams();
    error SpanInsufficient();

    // ------------------ Events ------------------
    event Snapshot(uint16 idx, uint256 ts, uint256 vp, uint256 intrinsicIndex);
    event Params(uint256 minInterval, uint256 maxLookback, uint16 capacity);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);
    event IndicesConfigured(uint256 count);

    // ------------------ Modifiers ------------------
    modifier onlyOwner() { if (msg.sender != _owner) revert NotOwner(); _; }

    constructor(
        address pool_,
        uint256 maxLookback_,
        uint16 capacity_,
        uint256 customMinInterval_,
        address[] memory valueIndexAddresses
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
        vpRb.init(resolvedCapacity);
        intrRb.init(resolvedCapacity);
        _configureIndices(valueIndexAddresses);
        emit Params(minInterval, maxLookback, capacity);
    }

    function _configureIndices(address[] memory addrs) internal {
        uint len = addrs.length;
        compositeIntrinsicIndex = WAD;
        for (uint i; i < len; ++i) {
            if (addrs[i] == address(0)) continue;
            indexConfigs.push(IndexConfig({
                index: IValueIndex(addrs[i]),
                lastValue: 0
            }));
        }
        emit IndicesConfigured(indexConfigs.length);
    }

    function indexCount() external view returns (uint256) { return indexConfigs.length; }

    // ------------------ Admin ------------------
    function setParams(uint256 newMinInterval, uint256 newMaxLookback) external onlyOwner {
        require(newMinInterval >= 60 && newMinInterval <= 2 days, "interval");
        require(newMaxLookback >= 1 hours && newMaxLookback <= 730 days, "lookback");
        if (newMaxLookback > (uint256(capacity) - 1) * newMinInterval) revert SpanInsufficient();
        minInterval = newMinInterval;
        maxLookback = newMaxLookback;
        emit Params(minInterval, maxLookback, capacity);
    }
    function transferOwnership(address n) external onlyOwner { require(n != address(0), "0"); emit OwnerTransferred(_owner, n); _owner = n; }

    // ------------------ Span Helper ------------------
    function maxTheoreticalSpan() public view returns (uint256) { return (uint256(capacity) - 1) * minInterval; }

    function getDynamicWeights() public view returns (uint256[] memory weights) {
        uint256 n = indexConfigs.length;
        weights = new uint256[](n);
        uint256 total;
        ICurvePoolLike curvePool = ICurvePoolLike(_pool);
        for (uint i = 0; i < n; ++i) {
            uint256 bal = curvePool.balances(i);
            weights[i] = bal;
            total += bal;
        }
        // Normalize to WAD
        for (uint i = 0; i < n; ++i) {
            weights[i] = total > 0 ? (weights[i] * WAD) / total : 0;
        }
    }

    function snapshot() external override returns (uint256 newVp) {
        newVp = ICurvePoolLike(_pool).get_virtual_price();
        require(newVp != 0, "vp=0");
        uint256 ts = block.timestamp;
        uint256 blendedExcess;
        uint256[] memory weights = getDynamicWeights();
        for (uint i; i < indexConfigs.length; ++i) {
            IndexConfig storage cfg = indexConfigs[i];
            uint256 val = cfg.index.currentIndex();
            require(val > 0, "idx0");
            if (cfg.lastValue == 0) { cfg.lastValue = val; continue; }
            uint256 ratio = (val * WAD) / cfg.lastValue;
            if (ratio > WAD) {
                blendedExcess += (ratio - WAD) * weights[i] / WAD;
            }
            cfg.lastValue = val;
        }
        if (blendedExcess > 0) {
            compositeIntrinsicIndex = (compositeIntrinsicIndex * (WAD + blendedExcess)) / WAD;
        }
        (uint256 lastTs, ) = vpRb.latest();
        if (lastTs != 0) {
            if (ts == lastTs) return newVp;
            if (ts - lastTs < minInterval) return newVp;
        }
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
    // Composite APR: total growth including all factors
    function aprForWindow(uint256 windowSeconds) external view override returns (uint256 linearAprWad) {
        require(windowSeconds > 0 && windowSeconds <= maxLookback, "window");
        require(vpRb.count >= 2, "few");
        (uint256 vpStart, uint256 intrStart) = _consultDual(windowSeconds);
        (uint256 vpEnd, uint256 intrEnd) = _consultDual(0);
        if (vpEnd <= vpStart || intrEnd <= intrStart) return 0;
        // Composite APR: (vpEnd/intrStart - 1) * SECONDS_PER_YEAR / windowSeconds
        uint256 compositeRatio = (vpEnd * WAD) / intrStart;
        uint256 totalReturn = compositeRatio - WAD;
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / windowSeconds;
    }

    function aprBetween(uint256 startAgo, uint256 endAgo) external view override returns (uint256 linearAprWad) {
    require(startAgo > endAgo, "order");
    uint256 windowSpan = startAgo - endAgo; require(windowSpan > 0 && startAgo <= maxLookback, "range");
    require(vpRb.count >= 2, "few");
    (uint256 vpStart, uint256 intrStart) = _consultDual(startAgo);
    (uint256 vpEnd, uint256 intrEnd) = _consultDual(endAgo);
    if (vpEnd <= vpStart || intrEnd <= intrStart) return 0;
    uint256 compositeRatio = (vpEnd * WAD) / intrStart;
    uint256 totalReturn = compositeRatio - WAD;
    linearAprWad = (totalReturn * SECONDS_PER_YEAR) / windowSpan;
    }

    // Growth factors for the most recent window
    function growthFactorsForWindow(uint256 windowSeconds) external view returns (uint256[] memory factors) {
        require(windowSeconds > 0 && windowSeconds <= maxLookback, "window");
        require(vpRb.count >= 2 && intrRb.count >= 2, "few");
        (uint256 vpStart, uint256 intrStart) = _consultDual(windowSeconds);
        (uint256 vpEnd, uint256 intrEnd) = _consultDual(0);
        factors = new uint256[](2);
        if (vpEnd == 0 || vpStart == 0) { return factors; }
        factors[0] = (vpEnd * WAD) / vpStart; // vp growth factor
        if (intrStart > 0 && intrEnd > 0) {
            factors[1] = (intrEnd * WAD) / intrStart;
        } else {
            factors[1] = WAD; // neutral if intrinsic unavailable
        }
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

    // ...other views and APR calculations can be copied from V1, replacing weights with getDynamicWeights()...
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IValueIndex} from "./interfaces/IValueIndex.sol";
import {IUniswapV3PoolLike} from "./interfaces/IUniswapV3PoolLike.sol";
import {TickMathLite} from "./libraries/TickMathLite.sol";
import {RingBufferIndex} from "./libraries/RingBufferIndex.sol";

/// @title ValueIndexUniV3Ring
/// @notice Monotonically increasing (expected) asset:base index (base units per 1 asset) using
///         Uniswap V3 arithmetic mean tick TWAP sampled into a ring buffer for historical APR queries.
/// @dev For non-rebasing receipt tokens (e.g., cbETH) index growth approximates intrinsic yield plus
///      premium/discount drift. For rebasing (stETH) you would instead plug a deterministic index.
contract UniV3TwapIndexRingV2 is IValueIndex {
    using RingBufferIndex for RingBufferIndex.Data;

    // --- Constants ---
    uint256 private constant WAD = 1e18;
    uint256 private constant SECONDS_PER_YEAR = 365 days;

    // --- Storage ---
    IUniswapV3PoolLike public immutable pool;
    address public immutable asset; // e.g. cbETH
    address public immutable base;  // e.g. WETH
    uint32  public immutable window; // TWAP window (seconds)

    RingBufferIndex.Data private rb;

    // Parameters
    uint256 public minInterval;     // minimum seconds between stored samples
    uint256 public maxLookback;     // max consult horizon

    address public owner;

    // --- Events ---
    event ValueSnapshot(uint16 index, uint256 ts, uint256 value);
    event ValueParams(uint256 minInterval, uint256 maxLookback);
    event ValueOwnerTransferred(address indexed oldOwner, address indexed newOwner);

    // --- Errors ---
    error NotOwner();
    error BadWindow();
    error BadParams();
    error NoHistory();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor(
        address pool_,
        address asset_,
        address base_,
        uint32  window_,
        uint16  capacity_,
        uint256 minInterval_,
        uint256 maxLookback_
    ) {
        require(pool_!=address(0) && asset_!=address(0) && base_!=address(0), "zero");
        if (window_ < 300 || window_ > 7 days) revert BadWindow();
        if (minInterval_ < 60 || minInterval_ > 2 days) revert BadParams();
        if (maxLookback_ < 1 hours || maxLookback_ > 730 days) revert BadParams();
        pool = IUniswapV3PoolLike(pool_);
        asset = asset_;
        base  = base_;
        window = window_;
        owner = msg.sender;
        minInterval = minInterval_;
        maxLookback = maxLookback_;
        rb.init(capacity_ == 0 ? 288 : capacity_);
    emit ValueParams(minInterval, maxLookback);
    }

    // --- Admin ---
    function setParams(uint256 minInterval_, uint256 maxLookback_) external onlyOwner {
        if (minInterval_ < 60 || minInterval_ > 2 days) revert BadParams();
        if (maxLookback_ < 1 hours || maxLookback_ > 730 days) revert BadParams();
        minInterval = minInterval_;
        maxLookback = maxLookback_;
    emit ValueParams(minInterval, maxLookback);
    }

    function transferOwnership(address n) external onlyOwner { require(n!=address(0), "zero"); emit ValueOwnerTransferred(owner,n); owner = n; }

    // --- Sampling ---
    function snapshot() external returns (uint256 newValue) {
        newValue = _twapIndex();
        (uint256 ts, uint256 lastVal) = rb.latest();
        if (lastVal == 0) { // no history yet
            uint16 idx0 = rb.write(block.timestamp, newValue);
            emit ValueSnapshot(idx0, block.timestamp, newValue);
            return newValue;
        }
        if (block.timestamp == ts) return lastVal; // idempotent within block
        if (block.timestamp - ts < minInterval) return lastVal; // spacing guard
        if (newValue < lastVal) {
            // Allow small negative drift? For strict monotonic assume no decrease (clamp).
            newValue = lastVal; // clamp to maintain monotonic non-decreasing sequence
        }
        uint16 widx = rb.write(block.timestamp, newValue);
    emit ValueSnapshot(widx, block.timestamp, newValue);
    }

    // TWAP tick -> price (base per asset) * 1e18
    function _twapIndex() internal view returns (uint256) {
        uint32 w = window;
        uint32[] memory secs = new uint32[](2);
        secs[0] = w; secs[1] = 0;
        (int56[] memory tickCumulatives,) = pool.observe(secs);
        int56 delta = tickCumulatives[1] - tickCumulatives[0];
        int24 meanTick = int24(delta / int56(uint56(w)));
        if (delta < 0 && (delta % int56(uint56(w)) != 0)) meanTick -= 1;
        return _priceFromTick(meanTick);
    }

    function _priceFromTick(int24 tick) internal view returns (uint256 priceWad) {
        (address t0, address t1) = (pool.token0(), pool.token1());
        bool assetIsToken0 = (t0 == asset);
        bool baseIsToken0  = (t0 == base);
        uint160 sqrtPriceX96 = TickMathLite.getSqrtRatioAtTick(tick);
        uint256 ratioX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
        if (assetIsToken0 && !baseIsToken0) {
            priceWad = (ratioX192 * 1e18) >> 192; // token1 per token0
        } else if (!assetIsToken0 && baseIsToken0) {
            priceWad = (uint256(1e18) << 192) / ratioX192; // inverse
        } else {
            revert("layout");
        }
    }

    // --- Reads ---
    function latest() external view returns (uint256 ts, uint256 value) { return rb.latest(); }
    function oldest() external view returns (uint256 ts, uint256 value) { return rb.oldest(); }
    function capacity() external view returns (uint16) { return rb.capacity; }
    function count() external view returns (uint16) { return rb.count; }

    // IValueIndex
    function currentIndex() external view override returns (uint256 indexWad) { return _twapIndex(); }

    function consult(uint256 secondsAgo) public view returns (uint256) { return rb.consult(secondsAgo, maxLookback); }

    function aprForWindow(uint256 windowSeconds) external view returns (uint256 linearAprWad) {
        if (windowSeconds == 0 || windowSeconds > maxLookback) revert BadParams();
        if (rb.count < 2) revert NoHistory();
        uint256 start = consult(windowSeconds);
        uint256 end = consult(0);
        if (end <= start) return 0;
        uint256 ratio = (end * WAD) / start;
        uint256 totalReturn = ratio - WAD;
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / windowSeconds;
    }

    function aprBetween(uint256 startAgo, uint256 endAgo) external view returns (uint256 linearAprWad) {
        if (startAgo <= endAgo || startAgo > maxLookback) revert BadParams();
        uint256 window = startAgo - endAgo;
        if (window == 0) revert BadParams();
        uint256 start = consult(startAgo);
        uint256 end = consult(endAgo);
        if (end <= start) return 0;
        uint256 ratio = (end * WAD) / start;
        uint256 totalReturn = ratio - WAD;
        linearAprWad = (totalReturn * SECONDS_PER_YEAR) / window;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IAprOracle} from "./IAprOracle.sol";

/// @title ICurveBaseAprOracle
/// @notice Interface for Curve virtual price oracles providing historical interpolation + APR helpers.
/// @dev All return / APR values use 1e18 (wad) scaling. Implementations may vary internally
///      (ring buffer, arrays, etc.) but should preserve semantics.
interface ICurveBaseAprOracle is IAprOracle {
    // --- Events ---
    event Snapshot(uint16 index, uint256 ts, uint256 vp);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);
    event Params(uint256 minInterval, uint256 maxLookback, uint256 tolerateDecreaseBps, uint16 capacity);

    // --- Configuration / Introspection ---
    function capacity() external view returns (uint16);              // Max retained observations
    function count() external view returns (uint16);                 // Current number stored (<= capacity)
    function minInterval() external view returns (uint256);          // Minimum spacing enforced between snapshots
    function maxLookback() external view returns (uint256);          // Hard cap on historical query horizon
    function tolerateDecreaseBps() external view returns (uint256);  // Allowed vp drop before revert (basis points)

    // --- Admin ---
    function setParams(uint256 _minInterval, uint256 _maxLookback, uint256 _tolerateDecreaseBps) external;
    function transferOwnership(address newOwner) external;

    // --- Reads ---
    function consult(uint256 secondsAgo) external view returns (uint256 vp); // Interpolated vp at offset
    function observe(uint32[] calldata secondsAgos) external view returns (uint256[] memory vps);
    function latest() external view returns (uint256 ts, uint256 vp);
    function oldest() external view returns (uint256 ts, uint256 vp);
}

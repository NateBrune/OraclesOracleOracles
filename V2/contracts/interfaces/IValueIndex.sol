// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @title IValueIndex
/// @notice Monotonically non-decreasing index for an asset relative to a base (e.g. ETH per cbETH)
/// @dev Returns 1e18 scaled value (base units per 1 asset unit). Some implementations may use
///      market TWAPs (approximate) while others use deterministic share conversions.
interface IValueIndex {
    function asset() external view returns (address);
    function base() external view returns (address);
    function currentIndex() external view returns (uint256 indexWad);
}

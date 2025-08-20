// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @title ICurvePoolLikeMinimal
/// @notice Minimal subset of Curve pool functions required for reward APR oracle TVL calculations.
interface ICurvePoolLikeMinimal {
    function get_virtual_price() external view returns (uint256); // May be unused in some contexts
    function price_oracle() external view returns (uint256);      // cbETH/ETH (1e18)
    function balances(uint256 i) external view returns (uint256); // Raw token balance
}

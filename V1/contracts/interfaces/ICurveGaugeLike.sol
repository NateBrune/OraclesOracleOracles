// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @title ICurveGaugeLike
/// @notice Minimal CRV inflation interface (legacy LiquidityGauge style)
interface ICurveGaugeLike {
    function inflation_rate() external view returns (uint256); // CRV/sec (1e18)
}

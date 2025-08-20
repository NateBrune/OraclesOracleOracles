// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @dev Minimal mock for testing; exposes mutable virtual price (1e18 scale).
contract MockCurvePool {
    uint256 public vp; // virtual price (1e18)

    event SetVP(uint256 vp);

    constructor(uint256 _vp) { vp = _vp; }

    function set_virtual_price(uint256 _vp) external { vp = _vp; emit SetVP(_vp); }
    function get_virtual_price() external view returns (uint256) { return vp; }
}

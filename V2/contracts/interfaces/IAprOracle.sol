// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @title IAprOracle
/// @notice Minimal surface for APR oracles consumed by higher‑level systems.
/// @dev Deliberately tiny to ease integration, auditing, and adapter writing.
interface IAprOracle {
    /// @notice Record a new observation / internal state update.
    /// @return newVp Optional value meaningful to implementation (e.g. new virtual price).
    function snapshot() external returns (uint256 newVp);

    /// @notice Linearized APR over a window ending "now".
    /// @param windowSeconds Length of lookback window in seconds (must be > 0).
    /// @return linearAprWad Annualized simple (non‑compounded) APR scaled by 1e18.
    function aprForWindow(uint256 windowSeconds) external view returns (uint256 linearAprWad);

    /// @notice APR between two historical offsets (startAgo > endAgo).
    /// @param startAgo Seconds ago for the start of the interval.
    /// @param endAgo Seconds ago for the end of the interval.
    /// @return linearAprWad Annualized simple APR (1e18 scale).
    function aprBetween(uint256 startAgo, uint256 endAgo) external view returns (uint256 linearAprWad);

    /// @return Address of the underlying pool / primitive whose returns are measured.
    function pool() external view returns (address);

    /// @return Current owner / admin of the oracle instance (may be address(0) if relinquished).
    function owner() external view returns (address);
}

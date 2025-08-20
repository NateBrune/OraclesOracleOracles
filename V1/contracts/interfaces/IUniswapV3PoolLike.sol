// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @title IUniswapV3PoolLike (slot0 subset)
interface IUniswapV3PoolLike {
    function slot0() external view returns (
        uint160 sqrtPriceX96,
        int24 tick,
        uint16 observationIndex,
        uint16 observationCardinality,
        uint16 observationCardinalityNext,
        uint8 feeProtocol,
        bool unlocked
    );
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IDEXRouter
/// @notice Minimal swap interface the buyback uses to turn treasury profit into $COPULA before
///         burning it. A concrete adapter wraps the chain's router (Uniswap v4 / Ramses on Elysium).
interface IDEXRouter {
    /// @notice Swap `amountIn` of `tokenIn` for at least `minOut` of `tokenOut`, sent to `to`.
    /// @return amountOut Amount of `tokenOut` received.
    function swapExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address to)
        external
        returns (uint256 amountOut);
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title PriceMath
/// @notice Conversions between Uniswap v4 `sqrtPriceX96` and plain 18-decimal prices.
/// @dev A "price" here is always "units of token1 per unit of token0", scaled by 1e18, in raw token units.
///      `invert` turns it into "token0 per token1". All prices Ripcord stores are 1e18-scaled.
library PriceMath {
    uint256 internal constant ONE = 1e18;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q192 = 1 << 192;

    /// @dev Uniswap v4 TickMath bounds (exclusive for price limits).
    uint160 internal constant MIN_SQRT_PRICE = 4295128739;
    uint160 internal constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342;

    /// @dev Upper bound for any price Ripcord accepts (1e18 * 1e18). Keeps every conversion overflow-free.
    uint256 internal constant MAX_PRICE = 1e36;

    /// @notice token1-per-token0 price (1e18) from a v4 sqrtPriceX96.
    function toPrice(uint160 sqrtPriceX96) internal pure returns (uint256) {
        // (sqrtP^2 / 2^192) * 1e18, split in two mulDivs so no intermediate overflows 256 bits.
        uint256 priceX96 = Math.mulDiv(sqrtPriceX96, sqrtPriceX96, Q96);
        return Math.mulDiv(priceX96, ONE, Q96);
    }

    /// @notice 1 / price, both 1e18-scaled. A zero price maps to the maximum value.
    function invert(uint256 price) internal pure returns (uint256) {
        if (price == 0) return type(uint256).max;
        return Math.mulDiv(ONE, ONE, price);
    }

    /// @notice sqrtPriceX96 for a token1-per-token0 price (1e18), clamped into the open v4 range.
    function toSqrtPriceX96(uint256 price) internal pure returns (uint160) {
        if (price > MAX_PRICE) price = MAX_PRICE;
        uint256 root = Math.sqrt(Math.mulDiv(price, Q192, ONE));
        if (root <= MIN_SQRT_PRICE) return MIN_SQRT_PRICE + 1;
        if (root >= MAX_SQRT_PRICE) return MAX_SQRT_PRICE - 1;
        // forge-lint: disable-next-line(unsafe-typecast) root < MAX_SQRT_PRICE < 2^160 (checked above)
        return uint160(root);
    }

    /// @notice Price of the base asset in the quote asset (1e18), given which side of the pool the base sits on.
    function basePrice(uint160 sqrtPriceX96, bool baseIsToken0) internal pure returns (uint256) {
        uint256 p = toPrice(sqrtPriceX96);
        return baseIsToken0 ? p : invert(p);
    }
}

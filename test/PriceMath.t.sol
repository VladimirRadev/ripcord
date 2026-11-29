// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {PriceMath} from "../src/libraries/PriceMath.sol";

contract PriceMathTest is Test {
    function test_oneToOne() public pure {
        assertEq(PriceMath.toPrice(uint160(1 << 96)), 1e18);
        assertEq(PriceMath.toSqrtPriceX96(1e18), uint160(1 << 96));
    }

    function test_knownValue_3000() public pure {
        // sqrt(3000) * 2^96, the sqrtPriceX96 Uniswap uses for a 3000:1 pool.
        uint160 sqrtP = PriceMath.toSqrtPriceX96(3_000e18);
        assertEq(sqrtP, 4339505179874779489431521786241); // floor(sqrt(3000 * 2^192))
        assertApproxEqRel(PriceMath.toPrice(sqrtP), 3_000e18, 1e6);
    }

    function test_basePrice_followsPoolOrientation() public pure {
        uint160 sqrtP = PriceMath.toSqrtPriceX96(3_000e18);
        assertApproxEqRel(PriceMath.basePrice(sqrtP, true), 3_000e18, 1e6);
        assertApproxEqRel(PriceMath.basePrice(sqrtP, false), uint256(1e18) / 3_000, 1e6);
    }

    function test_clampsToTheV4Range() public pure {
        assertEq(PriceMath.toSqrtPriceX96(0), PriceMath.MIN_SQRT_PRICE + 1);
        assertEq(PriceMath.toSqrtPriceX96(type(uint256).max), PriceMath.toSqrtPriceX96(PriceMath.MAX_PRICE));
        assertLt(PriceMath.toSqrtPriceX96(PriceMath.MAX_PRICE), PriceMath.MAX_SQRT_PRICE);
    }

    /// Round trip price -> sqrtPriceX96 -> price loses at most 1e-12 relative plus one unit of rounding.
    function testFuzz_roundTrip(uint256 price) public pure {
        price = bound(price, 1e9, 1e33); // 1e-9 .. 1e15 quote per base
        uint256 back = PriceMath.toPrice(PriceMath.toSqrtPriceX96(price));
        assertApproxEqAbs(back, price, price / 1e12 + 1);
        assertLe(back, price, "rounding never overstates the price");
    }

    /// The conversion is monotonic, so comparing sqrt prices and comparing prices agree.
    function testFuzz_monotonic(uint160 a, uint160 b) public pure {
        a = uint160(bound(a, PriceMath.MIN_SQRT_PRICE, PriceMath.MAX_SQRT_PRICE));
        b = uint160(bound(b, PriceMath.MIN_SQRT_PRICE, PriceMath.MAX_SQRT_PRICE));
        if (a <= b) assertLe(PriceMath.toPrice(a), PriceMath.toPrice(b));
        else assertGe(PriceMath.toPrice(a), PriceMath.toPrice(b));
    }

    function testFuzz_invertIsAnInvolution(uint256 price) public pure {
        price = bound(price, 1e9, 1e27);
        assertApproxEqRel(PriceMath.invert(PriceMath.invert(price)), price, 1e9);
    }
}

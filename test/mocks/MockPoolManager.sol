// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey, SwapParams, IUnlockCallback} from "../../src/interfaces/IUniswapV4.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";

/// @notice Offline stand-in for the Uniswap v4 PoolManager with the same unlock / swap / sync / settle / take
///         flow. It swaps at a fixed `basePrice` (quote per base, 1e18), can fill only part of an order, and
///         enforces the v4 price-limit rule (the limit must lie on the far side of the current price). The real
///         PoolManager is exercised by the Base Sepolia fork test.
contract MockPoolManager {
    error ManagerLocked();
    error PriceLimitAlreadyExceeded(uint160 current, uint160 limit);
    error CurrencyNotSettled();
    error Forced();

    address public immutable base;
    bool public immutable baseIs0;
    uint256 public basePrice; // quote per base, 1e18
    uint256 public destinationPriceOverride; // when set, extsload reports this base price instead of basePrice
    uint256 public fillBps = 10_000;
    bool public forceRevert;

    bool internal _unlocked;
    address internal _synced;
    uint256 internal _syncedBalance;
    mapping(address currency => int256) internal _delta; // + = manager owes caller, - = caller owes manager
    address[2] internal _touched;

    constructor(address base_, address quote_, uint256 basePrice_) {
        base = base_;
        baseIs0 = base_ < quote_;
        basePrice = basePrice_;
    }

    /// @dev Every slot reads as a slot0 whose sqrtPriceX96 encodes the current base price.
    function extsload(bytes32) external view returns (bytes32) {
        uint256 p = destinationPriceOverride != 0 ? destinationPriceOverride : basePrice;
        return bytes32(uint256(PriceMath.toSqrtPriceX96(baseIs0 ? p : PriceMath.invert(p))));
    }

    function setDestinationPriceOverride(uint256 p) external {
        destinationPriceOverride = p;
    }

    function setBasePrice(uint256 basePrice_) external {
        basePrice = basePrice_;
    }

    function setFillBps(uint256 bps) external {
        fillBps = bps;
    }

    function setForceRevert(bool v) external {
        forceRevert = v;
    }

    function unlock(bytes calldata data) external returns (bytes memory result) {
        _unlocked = true;
        result = IUnlockCallback(msg.sender).unlockCallback(data);
        for (uint256 i; i < 2; ++i) {
            if (_touched[i] != address(0) && _delta[_touched[i]] != 0) revert CurrencyNotSettled();
        }
        _unlocked = false;
    }

    function swap(PoolKey memory key, SwapParams memory params, bytes calldata) external returns (int256) {
        if (!_unlocked) revert ManagerLocked();
        if (forceRevert) revert Forced();
        _touched = [key.currency0, key.currency1];

        uint160 current = PriceMath.toSqrtPriceX96(baseIs0 ? basePrice : PriceMath.invert(basePrice));
        if (params.zeroForOne ? params.sqrtPriceLimitX96 >= current : params.sqrtPriceLimitX96 <= current) {
            revert PriceLimitAlreadyExceeded(current, params.sqrtPriceLimitX96);
        }

        uint256 amountIn = uint256(-params.amountSpecified) * fillBps / 10_000;
        bool sellingBase = params.zeroForOne == baseIs0;
        uint256 amountOut = sellingBase ? amountIn * basePrice / 1e18 : amountIn * 1e18 / basePrice;
        (int128 a0, int128 a1) = params.zeroForOne
            ? (-int128(int256(amountIn)), int128(int256(amountOut)))
            : (int128(int256(amountOut)), -int128(int256(amountIn)));
        _delta[key.currency0] += a0;
        _delta[key.currency1] += a1;
        // Caller-side delta: negative = caller owes the manager.
        return (int256(a0) << 128) | int256(uint256(uint128(a1)));
    }

    function sync(address currency) external {
        _synced = currency;
        _syncedBalance = IERC20(currency).balanceOf(address(this));
    }

    function settle() external payable returns (uint256 paid) {
        paid = IERC20(_synced).balanceOf(address(this)) - _syncedBalance;
        _delta[_synced] += int256(paid);
        _synced = address(0);
    }

    function take(address currency, address to, uint256 amount) external {
        _delta[currency] -= int256(amount);
        IERC20(currency).transfer(to, amount);
    }
}

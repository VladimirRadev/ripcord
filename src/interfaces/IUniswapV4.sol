// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice The slice of the Uniswap v4 PoolManager that Ripcord uses.
/// @dev The v4 user-defined value types are replaced by their underlying types
///      (Currency -> address, IHooks -> address, BalanceDelta -> int256, PoolId -> bytes32),
///      which leaves the ABI unchanged. Source of truth: github.com/Uniswap/v4-core.
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    /// @dev Negative = exact input, positive = exact output (v4 convention).
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

struct ModifyLiquidityParams {
    int24 tickLower;
    int24 tickUpper;
    int256 liquidityDelta;
    bytes32 salt;
}

interface IPoolManager {
    /// @notice Emitted by the PoolManager for every swap. Ripcord's reactive contract subscribes to it.
    event Swap(
        bytes32 indexed id,
        address indexed sender,
        int128 amount0,
        int128 amount1,
        uint160 sqrtPriceX96,
        uint128 liquidity,
        int24 tick,
        uint24 fee
    );

    function unlock(bytes calldata data) external returns (bytes memory);
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
    /// @notice Reads one storage slot of the PoolManager (used to read a pool's slot0 / sqrtPriceX96).
    function extsload(bytes32 slot) external view returns (bytes32 value);
}

interface IUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

/// @notice Uniswap's own test routers, deployed by Uniswap on the public testnets.
///         Used only by the deployment and demo scripts to seed liquidity and move prices.
interface IPoolModifyLiquidityTest {
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes memory hookData)
        external
        payable
        returns (int256 delta);
}

interface IPoolSwapTest {
    struct TestSettings {
        bool takeClaims;
        bool settleUsingBurn;
    }

    function swap(PoolKey memory key, SwapParams memory params, TestSettings memory testSettings, bytes memory hookData)
        external
        payable
        returns (int256 delta);
}

library PoolIdLib {
    function toId(PoolKey memory key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }
}

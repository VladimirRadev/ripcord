// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {MockToken} from "../src/mocks/MockToken.sol";
import {
    IPoolManager,
    IPoolModifyLiquidityTest,
    ModifyLiquidityParams,
    PoolKey,
    PoolIdLib
} from "../src/interfaces/IUniswapV4.sol";
import {PriceMath} from "../src/libraries/PriceMath.sol";

/// @notice Deploys a reproducible rcETH/rcUSD market on one chain: two open-mint test tokens and a Uniswap v4
///         pool (0.3 %, tick spacing 60, no hooks) on the chain's official PoolManager, seeded with full-range
///         liquidity through Uniswap's PoolModifyLiquidityTest router.
/// @dev env: POOL_MANAGER, LIQUIDITY_ROUTER, MARKET_OUT (json path), optional PRICE (quote per base, 1e18).
contract DeployMarket is Script {
    using PoolIdLib for PoolKey;

    int24 internal constant TICK_SPACING = 60;
    int24 internal constant FULL_RANGE = 887_220; // largest multiple of 60 inside v4's tick range
    // Full-range liquidity L = sqrt(x * y): 100 rcETH against 300 000 rcUSD at 3 000.
    int256 internal constant LIQUIDITY = 5_477_225_575_051_661_134_569;

    function run() external {
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        IPoolModifyLiquidityTest router = IPoolModifyLiquidityTest(vm.envAddress("LIQUIDITY_ROUTER"));
        uint256 price = vm.envOr("PRICE", uint256(3_000e18));
        string memory out = vm.envString("MARKET_OUT");

        vm.startBroadcast();
        address me = msg.sender;
        MockToken base = new MockToken("Ripcord Test Ether", "rcETH");
        MockToken quote = new MockToken("Ripcord Test Dollar", "rcUSD");
        base.mint(me, 1_000_000e18);
        quote.mint(me, 1_000_000_000e18);

        bool baseIs0 = address(base) < address(quote);
        PoolKey memory key = PoolKey({
            currency0: baseIs0 ? address(base) : address(quote),
            currency1: baseIs0 ? address(quote) : address(base),
            fee: 3000,
            tickSpacing: TICK_SPACING,
            hooks: address(0)
        });
        pm.initialize(key, PriceMath.toSqrtPriceX96(baseIs0 ? price : PriceMath.invert(price)));

        base.approve(address(router), type(uint256).max);
        quote.approve(address(router), type(uint256).max);
        router.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -FULL_RANGE, tickUpper: FULL_RANGE, liquidityDelta: LIQUIDITY, salt: bytes32(0)
            }),
            ""
        );
        vm.stopBroadcast();

        string memory j = "market";
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeAddress(j, "poolManager", address(pm));
        vm.serializeAddress(j, "base", address(base));
        vm.serializeAddress(j, "quote", address(quote));
        vm.serializeAddress(j, "currency0", key.currency0);
        vm.serializeAddress(j, "currency1", key.currency1);
        vm.serializeBool(j, "baseIsToken0", baseIs0);
        vm.serializeUint(j, "fee", key.fee);
        vm.serializeInt(j, "tickSpacing", key.tickSpacing);
        vm.serializeUint(j, "initialPrice", price);
        string memory json = vm.serializeBytes32(j, "poolId", key.toId());
        vm.writeJson(json, out);

        console2.log("base  (rcETH)", address(base));
        console2.log("quote (rcUSD)", address(quote));
        console2.log("poolId");
        console2.logBytes32(key.toId());
    }
}

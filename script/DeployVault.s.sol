// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {RipcordVault} from "../src/RipcordVault.sol";
import {IPoolManager, PoolKey} from "../src/interfaces/IUniswapV4.sol";

/// @notice Deploys RipcordVault on the destination chain, authorising the given reactive contract and selling
///         into the destination market's v4 pool.
/// @dev env: DEST_MARKET (json from DeployMarket), REACTIVE (RipcordReactive address on Reactive Network),
///      CALLBACK_PROXY (Reactive callback proxy on this chain), VAULT_OUT (json path),
///      optional VAULT_FUNDING (wei of native gas token for callback fees, default 0.002 ether),
///      optional MIN_RULE_AMOUNT (smallest escrow per rule, default 0.01 base tokens).
contract DeployVault is Script {
    function run() external {
        string memory market = vm.readFile(vm.envString("DEST_MARKET"));
        PoolKey memory key = PoolKey({
            currency0: vm.parseJsonAddress(market, ".currency0"),
            currency1: vm.parseJsonAddress(market, ".currency1"),
            fee: uint24(vm.parseJsonUint(market, ".fee")),
            tickSpacing: int24(vm.parseJsonInt(market, ".tickSpacing")),
            hooks: address(0)
        });
        address base = vm.parseJsonAddress(market, ".base");
        IPoolManager pm = IPoolManager(vm.parseJsonAddress(market, ".poolManager"));
        address reactive = vm.envAddress("REACTIVE");
        address proxy = vm.envAddress("CALLBACK_PROXY");
        uint256 funding = vm.envOr("VAULT_FUNDING", uint256(0.002 ether));
        uint256 minAmount = vm.envOr("MIN_RULE_AMOUNT", uint256(0.01e18));

        vm.startBroadcast();
        RipcordVault vault = new RipcordVault{value: funding}(proxy, reactive, pm, key, base, minAmount);
        vm.stopBroadcast();

        string memory j = "vault";
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeAddress(j, "callbackProxy", proxy);
        vm.serializeAddress(j, "reactive", reactive);
        vm.serializeUint(j, "minAmount", minAmount);
        string memory json = vm.serializeAddress(j, "vault", address(vault));
        vm.writeJson(json, vm.envString("VAULT_OUT"));
        console2.log("RipcordVault", address(vault));
    }
}

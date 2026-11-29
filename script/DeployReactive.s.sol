// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {RipcordReactive} from "../src/RipcordReactive.sol";

/// @notice Deploys RipcordReactive on Reactive Network (Lasna), subscribed to the origin market's v4 pool.
/// @dev env: ORIGIN_MARKET (json from DeployMarket), DEST_CHAIN_ID, REACTIVE_OUT (json path),
///      optional REACTIVE_FUNDING (wei of lREACT sent with the deployment, default 1 lREACT).
contract DeployReactive is Script {
    function run() external {
        string memory market = vm.readFile(vm.envString("ORIGIN_MARKET"));
        uint256 originChainId = vm.parseJsonUint(market, ".chainId");
        address poolManager = vm.parseJsonAddress(market, ".poolManager");
        bytes32 poolId = vm.parseJsonBytes32(market, ".poolId");
        bool baseIsToken0 = vm.parseJsonBool(market, ".baseIsToken0");
        uint256 destChainId = vm.envUint("DEST_CHAIN_ID");
        uint256 funding = vm.envOr("REACTIVE_FUNDING", uint256(1 ether));

        vm.startBroadcast();
        RipcordReactive rc =
            new RipcordReactive{value: funding}(originChainId, poolManager, poolId, baseIsToken0, destChainId);
        vm.stopBroadcast();

        string memory j = "reactive";
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeUint(j, "originChainId", originChainId);
        vm.serializeUint(j, "destinationChainId", destChainId);
        string memory json = vm.serializeAddress(j, "reactive", address(rc));
        vm.writeJson(json, vm.envString("REACTIVE_OUT"));
        console2.log("RipcordReactive", address(rc));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {RipcordReactive} from "../src/RipcordReactive.sol";
import {RipcordVault} from "../src/RipcordVault.sol";
import {Kind} from "../src/interfaces/IRipcordVault.sol";
import {IPoolManager, PoolKey} from "../src/interfaces/IUniswapV4.sol";
import {MockToken} from "../src/mocks/MockToken.sol";
import {MockSystem} from "./mocks/MockSystem.sol";
import {MockPoolManager} from "./mocks/MockPoolManager.sol";
import {LogBuilder} from "./utils/LogBuilder.sol";

/// @notice The whole loop in one process: real vault events are fed to the reactive contract exactly as the
///         network would deliver them, and the callback it requests is delivered back to the vault the way the
///         callback proxy does it (first argument overwritten with the reactive contract's address).
contract FullLoopTest is Test, LogBuilder {
    address internal constant PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;

    MockSystem internal sys;
    RipcordReactive internal rc;
    RipcordVault internal vault;
    MockToken internal base;
    MockToken internal quote;
    address internal alice = makeAddr("alice");
    address internal safe = makeAddr("safe");

    function setUp() public {
        vm.etch(SYSTEM_ADDR, address(new MockSystem()).code);
        sys = MockSystem(payable(SYSTEM_ADDR));
        rc = new RipcordReactive(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, true, DEST_CHAIN);

        base = new MockToken("Ripcord Test Ether", "rcETH");
        quote = new MockToken("Ripcord Test Dollar", "rcUSD");
        bool baseIs0 = address(base) < address(quote);
        PoolKey memory key = PoolKey({
            currency0: baseIs0 ? address(base) : address(quote),
            currency1: baseIs0 ? address(quote) : address(base),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });
        MockPoolManager pm = new MockPoolManager(address(base), address(quote), 2_760e18); // destination followed the drop
        quote.mint(address(pm), 1_000_000e18);
        vault = new RipcordVault(PROXY, address(rc), IPoolManager(address(pm)), key, address(base), 0.01e18);
        rc.bindVault(address(vault));

        base.mint(alice, 5e18);
        vm.prank(alice);
        base.approve(address(vault), type(uint256).max);
    }

    /// Relay every vault log of the last call to the reactive contract (destination -> Reactive).
    function _relayVaultLogs() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vault)) continue;
            IReactive.LogRecord memory r;
            r.chainId = DEST_CHAIN;
            r.contractAddress = address(vault);
            r.topic0 = uint256(logs[i].topics[0]);
            if (logs[i].topics.length > 1) r.topic1 = uint256(logs[i].topics[1]);
            if (logs[i].topics.length > 2) r.topic2 = uint256(logs[i].topics[2]);
            if (logs[i].topics.length > 3) r.topic3 = uint256(logs[i].topics[3]);
            r.data = logs[i].data;
            r.opCode = logs[i].topics.length;
            vm.prank(SYSTEM_ADDR);
            rc.react(r);
        }
    }

    /// Deliver callback `i` the way the callback proxy does (Reactive -> destination).
    function _deliver(uint256 i) internal {
        MockSystem.Callback memory cb = sys.callbackAt(i);
        assertEq(cb.recipient, address(vault));
        assertEq(cb.chainId, DEST_CHAIN);
        bytes memory payload = cb.payload;
        address sender = cb.sender;
        assembly {
            mstore(add(payload, 36), sender) // overwrite the address placeholder (bytes 4..36)
        }
        vm.prank(PROXY);
        (bool ok,) = address(vault).call{gas: cb.gasLimit}(payload);
        assertTrue(ok, "callback reverted");
    }

    function test_loop_userRuleToOriginCrashToDestinationSale() public {
        // 1. user arms a stop-loss on the destination chain
        vm.recordLogs();
        vm.prank(alice);
        uint256 id = vault.createRule(Kind.StopLoss, 2e18, 2_800e18, 2_700e18, safe);
        _relayVaultLogs();
        assertEq(rc.activeCount(), 1, "reactive mirrored the rule from the vault event");

        // 2. origin pool trades above the trigger: nothing happens
        vm.prank(SYSTEM_ADDR);
        rc.react(_swapLogForPrice(2_900e18, true));
        assertEq(sys.callbackCount(), 0);

        // 3. origin pool crashes through the trigger: reactive requests the callback
        vm.prank(SYSTEM_ADDR);
        rc.react(_swapLogForPrice(2_750e18, true));
        assertEq(sys.callbackCount(), 1);

        // 4. callback reaches the vault, which sells on the destination pool
        vm.recordLogs();
        _deliver(0);
        assertEq(quote.balanceOf(safe), 5_520e18);
        (,,, RipcordVault.Status status,,,,) = vault.rules(id);
        assertEq(uint8(status), uint8(RipcordVault.Status.Executed));

        // 5. the vault's RuleDisarmed(Executed) flows back; the mirror is already clean and stays so
        _relayVaultLogs();
        assertEq(rc.activeCount(), 0);
        assertEq(rc.highestStop(), 0);
    }

    function test_loop_updateBeforeTheTriggerArrivesIsSafe() public {
        vm.recordLogs();
        vm.prank(alice);
        uint256 id = vault.createRule(Kind.StopLoss, 1e18, 2_800e18, 2_700e18, safe);
        _relayVaultLogs();

        vm.prank(SYSTEM_ADDR);
        rc.react(_swapLogForPrice(2_750e18, true)); // fires for epoch 1

        vm.prank(alice);
        vault.updateRule(id, 2_000e18, 1_900e18); // user lowers the stop before the callback lands

        _deliver(0); // stale epoch-1 callback
        assertEq(quote.balanceOf(safe), 0, "stale trigger must not sell");
        (,,, RipcordVault.Status status,,,,) = vault.rules(id);
        assertEq(uint8(status), uint8(RipcordVault.Status.Armed));
    }
}

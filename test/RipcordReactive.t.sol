// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {RipcordReactive} from "../src/RipcordReactive.sol";
import {Kind, DisarmReason, IRipcordVault} from "../src/interfaces/IRipcordVault.sol";
import {IPoolManager} from "../src/interfaces/IUniswapV4.sol";
import {PriceMath} from "../src/libraries/PriceMath.sol";
import {MockSystem} from "./mocks/MockSystem.sol";
import {LogBuilder} from "./utils/LogBuilder.sol";

contract RipcordReactiveTest is Test, LogBuilder {
    MockSystem internal sys;
    RipcordReactive internal rc;
    address internal constant VAULT = address(0xBEEF);

    function setUp() public {
        vm.etch(SYSTEM_ADDR, address(new MockSystem()).code);
        sys = MockSystem(payable(SYSTEM_ADDR));
        rc = new RipcordReactive(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, true, DEST_CHAIN);
        rc.bindVault(VAULT);
    }

    // ---------------------------------------------------------------- helpers

    function _react(IReactive.LogRecord memory r) internal {
        vm.prank(SYSTEM_ADDR);
        rc.react(r);
    }

    function _arm(uint256 id, uint32 epoch, Kind kind, uint128 trigger) internal {
        _react(_armedLog(VAULT, id, epoch, kind, trigger));
    }

    function _price(uint256 price) internal {
        _react(_swapLogForPrice(price, true));
    }

    function _decodeCallback(uint256 i)
        internal
        view
        returns (uint256 ruleId, uint32 epoch, uint256 observedPrice, MockSystem.Callback memory cb)
    {
        cb = sys.callbackAt(i);
        bytes memory payload = cb.payload;
        bytes4 sel;
        assembly {
            sel := mload(add(payload, 32))
        }
        assertEq(sel, IRipcordVault.executeRule.selector, "callback selector");
        bytes memory args = new bytes(payload.length - 4);
        for (uint256 k; k < args.length; ++k) {
            args[k] = payload[k + 4];
        }
        address rvm;
        (rvm, ruleId, epoch, observedPrice,,) = abi.decode(args, (address, uint256, uint32, uint256, uint256, uint256));
        assertEq(rvm, address(0), "first argument is the rvm placeholder");
    }

    // ---------------------------------------------------------------- subscriptions

    function test_topicConstantsMatchTheEventSelectors() public view {
        assertEq(rc.SWAP_TOPIC0(), uint256(IPoolManager.Swap.selector));
        assertEq(rc.RULE_ARMED_TOPIC0(), uint256(IRipcordVault.RuleArmed.selector));
        assertEq(rc.RULE_DISARMED_TOPIC0(), uint256(IRipcordVault.RuleDisarmed.selector));
    }

    function test_constructor_subscribesToTheWatchedPoolOnly() public view {
        MockSystem.Subscription memory s = sys.subscription(0);
        assertEq(s.subscriber, address(rc));
        assertEq(s.chainId, ORIGIN_CHAIN);
        assertEq(s.contractAddr, POOL_MANAGER);
        assertEq(s.topic0, uint256(IPoolManager.Swap.selector));
        assertEq(s.topic1, uint256(POOL_ID), "filters on the pool id");
        assertEq(s.topic2, REACTIVE_IGNORE);
        assertEq(s.topic3, REACTIVE_IGNORE);
    }

    function test_bindVault_subscribesToTheVaultControlPlane() public view {
        assertEq(sys.subscriptionCount(), 3);
        MockSystem.Subscription memory armed = sys.subscription(1);
        MockSystem.Subscription memory disarmed = sys.subscription(2);
        assertEq(armed.chainId, DEST_CHAIN);
        assertEq(armed.contractAddr, VAULT);
        assertEq(armed.topic0, uint256(IRipcordVault.RuleArmed.selector));
        assertEq(disarmed.contractAddr, VAULT);
        assertEq(disarmed.topic0, uint256(IRipcordVault.RuleDisarmed.selector));
        assertEq(rc.vault(), VAULT);
    }

    function test_bindVault_onlyOwner_onlyOnce() public {
        RipcordReactive fresh = new RipcordReactive(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, true, DEST_CHAIN);
        vm.prank(address(0xBAD));
        vm.expectRevert(RipcordReactive.NotOwner.selector);
        fresh.bindVault(VAULT);

        vm.expectRevert(RipcordReactive.ZeroAddress.selector);
        fresh.bindVault(address(0));

        fresh.bindVault(VAULT);
        vm.expectRevert(RipcordReactive.VaultAlreadyBound.selector);
        fresh.bindVault(address(0xCAFE));
    }

    // ---------------------------------------------------------------- authorization

    function test_react_rejectsAnyCallerButTheSystemContract() public {
        IReactive.LogRecord memory r = _swapLogForPrice(2_000e18, true);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDR));
        rc.react(r);
    }

    // ---------------------------------------------------------------- mirroring

    function test_armedLog_mirrorsTheRule() public {
        _arm(7, 1, Kind.StopLoss, 2_800e18);
        (uint128 trigger, uint32 epoch, Kind kind, bool armed,,) = rc.rules(7);
        assertEq(trigger, 2_800e18);
        assertEq(epoch, 1);
        assertEq(uint8(kind), uint8(Kind.StopLoss));
        assertTrue(armed);
        assertEq(rc.highestStop(), 2_800e18);
        assertEq(rc.activeCount(), 1);
    }

    function test_armedLog_withNewEpochMovesTheTrigger() public {
        _arm(7, 1, Kind.StopLoss, 2_800e18);
        _arm(7, 2, Kind.StopLoss, 2_500e18);
        (uint128 trigger, uint32 epoch,,,,) = rc.rules(7);
        assertEq(trigger, 2_500e18);
        assertEq(epoch, 2);
        assertEq(rc.highestStop(), 2_500e18);
        assertEq(rc.activeCount(), 1, "updated in place, not duplicated");
    }

    function test_armedLog_staleOrDuplicateEpochIsIgnored() public {
        _arm(7, 2, Kind.StopLoss, 2_500e18);
        _arm(7, 1, Kind.StopLoss, 2_900e18); // older epoch arrives late
        _arm(7, 2, Kind.StopLoss, 2_900e18); // duplicate epoch
        (uint128 trigger, uint32 epoch,,,,) = rc.rules(7);
        assertEq(trigger, 2_500e18);
        assertEq(epoch, 2);
    }

    function test_disarmedLog_removesTheRule() public {
        _arm(7, 1, Kind.StopLoss, 2_800e18);
        _arm(8, 1, Kind.StopLoss, 2_600e18);
        _react(_disarmedLog(VAULT, 7, 1, DisarmReason.Cancelled));
        (,,, bool armed,,) = rc.rules(7);
        assertFalse(armed);
        assertEq(rc.highestStop(), 2_600e18, "cache recomputed after removing the top rule");
        _price(2_700e18);
        assertEq(sys.callbackCount(), 0, "cancelled rule never fires");
    }

    function test_disarmedLog_forOlderEpochKeepsTheNewRule() public {
        _arm(7, 1, Kind.StopLoss, 2_800e18);
        _arm(7, 2, Kind.StopLoss, 2_800e18);
        _react(_disarmedLog(VAULT, 7, 1, DisarmReason.Failed));
        (,,, bool armed,,) = rc.rules(7);
        assertTrue(armed);
    }

    function test_controlPlaneLogsFromAnotherContractAreIgnored() public {
        _react(_armedLog(address(0xEE), 7, 1, Kind.StopLoss, 2_800e18));
        assertEq(rc.activeCount(), 0);
    }

    function test_mirrorIsBoundedByMaxActiveRules() public {
        uint256 max = rc.MAX_ACTIVE_RULES();
        for (uint256 i = 1; i <= max; ++i) {
            _arm(i, 1, Kind.StopLoss, uint128(1_000e18 + i));
        }
        vm.expectEmit(true, false, false, false, address(rc));
        emit RipcordReactive.MirrorFull(max + 1);
        _arm(max + 1, 1, Kind.StopLoss, 2_000e18);
        assertEq(rc.activeCount(), max);
    }

    // ---------------------------------------------------------------- triggering

    function test_stopLoss_doesNotFireAboveTrigger() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        _price(2_900e18);
        assertEq(sys.callbackCount(), 0);
        assertApproxEqRel(rc.lastPrice(), 2_900e18, 1e9);
    }

    function test_stopLoss_firesOnceWhenPriceCrossesTrigger() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        _price(2_700e18);
        assertEq(sys.callbackCount(), 1);

        (uint256 ruleId, uint32 epoch, uint256 observed, MockSystem.Callback memory cb) = _decodeCallback(0);
        assertEq(ruleId, 1);
        assertEq(epoch, 1);
        assertApproxEqRel(observed, 2_700e18, 1e9);
        assertEq(cb.sender, address(rc));
        assertEq(cb.chainId, DEST_CHAIN);
        assertEq(cb.recipient, VAULT);
        assertEq(cb.gasLimit, rc.CALLBACK_GAS_LIMIT());

        (,,, bool listed,, uint40 firedAt) = rc.rules(1);
        assertTrue(listed, "stays listed until the vault answers");
        assertEq(firedAt, block.timestamp);
        _price(2_600e18);
        assertEq(sys.callbackCount(), 1, "a pending rule does not fire again");
    }

    function test_vaultAnswerDisarmed_removesThePendingRule() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        _price(2_700e18);
        _react(_disarmedLog(VAULT, 1, 1, DisarmReason.Executed));
        assertEq(rc.activeCount(), 0);
        assertEq(rc.highestStop(), 0);
        vm.warp(block.timestamp + 1 days);
        _price(2_600e18);
        assertEq(sys.callbackCount(), 1, "an executed rule never fires again");
    }

    function test_vaultAnswerReArmed_firesAgainOnTheNextCrossing() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        _price(2_700e18); // fires epoch 1
        _arm(1, 2, Kind.StopLoss, 2_800e18); // vault could not confirm on its pool: re-armed as epoch 2
        _price(2_750e18);
        assertEq(sys.callbackCount(), 2, "no wait: the vault answered");
        (, uint32 epoch,,) = _decodeCallback(1);
        assertEq(epoch, 2);
    }

    function test_lostCallback_isRetriedAfterTimeout() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        _price(2_700e18); // fires; the callback never arrives, so the vault never answers
        vm.warp(block.timestamp + rc.RETRY_AFTER() - 1);
        _price(2_650e18);
        assertEq(sys.callbackCount(), 1, "still waiting for the answer");
        vm.warp(block.timestamp + 1);
        _price(2_650e18);
        assertEq(sys.callbackCount(), 2, "retried with the same epoch");
        (uint256 ruleId, uint32 epoch,,) = _decodeCallback(1);
        assertEq(ruleId, 1);
        assertEq(epoch, 1);
    }

    function test_takeProfit_firesWhenPriceRisesToTrigger() public {
        _arm(1, 1, Kind.TakeProfit, 3_500e18);
        _price(3_400e18);
        assertEq(sys.callbackCount(), 0);
        _price(3_600e18);
        assertEq(sys.callbackCount(), 1);
        _react(_disarmedLog(VAULT, 1, 1, DisarmReason.Executed));
        assertEq(rc.lowestTakeProfit(), type(uint256).max, "no take-profit left");
    }

    function test_onlyCrossedRulesFire() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        _arm(2, 1, Kind.StopLoss, 2_500e18);
        _arm(3, 1, Kind.TakeProfit, 3_500e18);
        _price(2_700e18);
        assertEq(sys.callbackCount(), 1);
        (uint256 ruleId,,,) = _decodeCallback(0);
        assertEq(ruleId, 1);
        assertEq(rc.highestStop(), 2_800e18, "the fired rule is pending, still listed");
        assertEq(rc.lowestTakeProfit(), 3_500e18);
    }

    function test_rearmAfterFireMakesTheRuleLiveAgain() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        _price(2_700e18);
        _react(_disarmedLog(VAULT, 1, 1, DisarmReason.Failed));
        _arm(1, 2, Kind.StopLoss, 2_800e18);
        _price(2_750e18);
        assertEq(sys.callbackCount(), 2);
        (, uint32 epoch,,) = _decodeCallback(1);
        assertEq(epoch, 2);
    }

    function test_triggersPerEventAreCapped_restFireOnTheNextCrossingSwap() public {
        uint256 cap = rc.MAX_TRIGGERS_PER_EVENT();
        for (uint256 i = 1; i <= cap + 2; ++i) {
            _arm(i, 1, Kind.StopLoss, 2_800e18);
        }
        _price(2_700e18);
        assertEq(sys.callbackCount(), cap);
        _price(2_690e18); // a later swap, still below the trigger
        assertEq(sys.callbackCount(), cap + 2, "the two leftovers fire, the pending six do not repeat");
    }

    function test_triggersPerEventAreCapped_leftoversWaitIfThePriceRecovers() public {
        uint256 cap = rc.MAX_TRIGGERS_PER_EVENT();
        for (uint256 i = 1; i <= cap + 2; ++i) {
            _arm(i, 1, Kind.StopLoss, 2_800e18);
        }
        _price(2_700e18);
        _price(2_900e18); // recovered: the leftovers stay armed, they did not fire
        assertEq(sys.callbackCount(), cap);
        _price(2_790e18);
        assertEq(sys.callbackCount(), cap + 2, "they fire on the next crossing");
    }

    function test_swapsFromAnotherPoolChainOrManagerAreIgnored() public {
        _arm(1, 1, Kind.StopLoss, 2_800e18);
        uint160 low = PriceMath.toSqrtPriceX96(2_000e18);
        _react(_swapLogAt(ORIGIN_CHAIN, POOL_MANAGER, keccak256("other pool"), low));
        _react(_swapLogAt(1, POOL_MANAGER, POOL_ID, low));
        _react(_swapLogAt(ORIGIN_CHAIN, address(0xDEAD), POOL_ID, low));
        assertEq(sys.callbackCount(), 0);
    }

    function test_baseAsToken1_pricesAreInverted() public {
        RipcordReactive inv = new RipcordReactive(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, false, DEST_CHAIN);
        inv.bindVault(VAULT);
        vm.startPrank(SYSTEM_ADDR);
        inv.react(_armedLog(VAULT, 1, 1, Kind.StopLoss, 2_800e18));
        inv.react(_swapLogForPrice(2_900e18, false));
        assertEq(sys.callbackCount(), 0);
        inv.react(_swapLogForPrice(2_700e18, false));
        vm.stopPrank();
        assertEq(sys.callbackCount(), 1);
        assertApproxEqRel(inv.lastPrice(), 2_700e18, 1e9);
    }

    // ---------------------------------------------------------------- funds

    function test_withdraw_onlyOwner() public {
        vm.deal(address(rc), 1 ether);
        vm.prank(address(0xBAD));
        vm.expectRevert(RipcordReactive.NotOwner.selector);
        rc.withdraw(payable(address(0xBAD)), 1 ether);

        rc.withdraw(payable(address(0x1234)), 0.4 ether);
        assertEq(address(0x1234).balance, 0.4 ether);
    }

    function test_constructorAcceptsFunding() public {
        RipcordReactive funded =
            new RipcordReactive{value: 0.5 ether}(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, true, DEST_CHAIN);
        assertEq(address(funded).balance, 0.5 ether);
    }
}

/// @notice Gas-realistic system contract: like the real one it emits `CallbackRequest` instead of storing it.
contract LeanSystem {
    event CallbackRequest(
        uint256 indexed chainId, address indexed sender, address indexed recipient, uint8 version, bytes configuration
    );

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external {
        emit CallbackRequest(c.chainId, msg.sender, c.recipient, 0, abi.encode(c));
    }
}

contract RipcordReactiveGasTest is Test, LogBuilder {
    /// Worst case for one reactive transaction: a full mirror (64 rules) where the walk has to visit every rule
    /// and the per-event cap of callbacks is spent on the last ones. Lasna adds ~42k gas of system overhead on
    /// top of what is measured here; the total must stay inside the 900 000 gas cap for react().
    function test_worstCaseReactFitsTheGasCap() public {
        vm.etch(SYSTEM_ADDR, address(new LeanSystem()).code);
        RipcordReactive rc = new RipcordReactive(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, true, DEST_CHAIN);
        rc.bindVault(address(0xBEEF));
        vm.startPrank(SYSTEM_ADDR);
        uint256 max = rc.MAX_ACTIVE_RULES();
        uint256 cap = rc.MAX_TRIGGERS_PER_EVENT();
        for (uint256 i = 1; i <= max; ++i) {
            // the first rules sit far below the crash price, only the last `cap` cross it
            uint128 trigger = i <= max - cap ? uint128(1_000e18 + i) : uint128(2_800e18 + i);
            rc.react(_armedLog(address(0xBEEF), i, 1, Kind.StopLoss, trigger));
        }
        IReactive.LogRecord memory crash = _swapLogForPrice(2_000e18, true);
        vm.cool(address(rc)); // storage is cold in a fresh reactive transaction
        vm.recordLogs();
        uint256 g = gasleft();
        rc.react(crash);
        uint256 used = g - gasleft();
        vm.stopPrank();
        emit log_named_uint("worst-case react gas", used);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 requests;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == SYSTEM_ADDR) ++requests;
        }
        assertEq(requests, cap, "the last rules fired");
        assertLt(used, 700_000);
    }

    /// The common case: a swap that crosses nothing costs the same no matter how many rules are armed.
    function test_hotPathIsConstantInTheNumberOfRules() public {
        vm.etch(SYSTEM_ADDR, address(new LeanSystem()).code);
        RipcordReactive rc = new RipcordReactive(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, true, DEST_CHAIN);
        rc.bindVault(address(0xBEEF));
        vm.startPrank(SYSTEM_ADDR);
        rc.react(_armedLog(address(0xBEEF), 1, 1, Kind.StopLoss, 2_000e18));
        rc.react(_swapLogForPrice(2_999e18, true)); // first tick initialises lastPrice / lastOriginBlock
        IReactive.LogRecord memory tick = _swapLogForPrice(3_000e18, true);
        vm.cool(address(rc));
        uint256 g = gasleft();
        rc.react(tick);
        uint256 one = g - gasleft();
        for (uint256 i = 2; i <= rc.MAX_ACTIVE_RULES(); ++i) {
            rc.react(_armedLog(address(0xBEEF), i, 1, Kind.StopLoss, 2_000e18));
        }
        tick = _swapLogForPrice(3_001e18, true);
        vm.cool(address(rc));
        g = gasleft();
        rc.react(tick);
        uint256 many = g - gasleft();
        vm.stopPrank();
        emit log_named_uint("hot path gas, 1 rule", one);
        emit log_named_uint("hot path gas, 64 rules", many);
        assertApproxEqAbs(one, many, 200);
    }
}

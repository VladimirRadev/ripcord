// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {RipcordVault} from "../src/RipcordVault.sol";
import {Kind, DisarmReason, IRipcordVault} from "../src/interfaces/IRipcordVault.sol";
import {IPoolManager, PoolKey} from "../src/interfaces/IUniswapV4.sol";
import {MockToken} from "../src/mocks/MockToken.sol";
import {MockPoolManager} from "./mocks/MockPoolManager.sol";

contract RipcordVaultTest is Test {
    address internal constant PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585; // Base Sepolia callback proxy
    address internal constant RVM = address(0x5EAC7); // the reactive contract on Lasna
    address internal alice = makeAddr("alice");
    address internal safe = makeAddr("alice-safe");

    MockToken internal base;
    MockToken internal quote;
    MockPoolManager internal pm;
    RipcordVault internal vault;

    function setUp() public {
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
        pm = new MockPoolManager(address(base), 3_000e18);
        quote.mint(address(pm), 1_000_000e18);
        base.mint(address(pm), 1_000e18);

        vault = new RipcordVault(PROXY, RVM, IPoolManager(address(pm)), key, address(base), 0);

        base.mint(alice, 10e18);
        vm.prank(alice);
        base.approve(address(vault), type(uint256).max);
    }

    // ---------------------------------------------------------------- helpers

    function _create(Kind kind, uint128 amount, uint128 trigger, uint128 limit) internal returns (uint256 id) {
        vm.prank(alice);
        id = vault.createRule(kind, amount, trigger, limit, safe);
    }

    function _callback(uint256 id, uint32 epoch, uint256 observed) internal {
        vm.prank(PROXY);
        vault.executeRule(RVM, id, epoch, observed, 123, 0xabc);
    }

    function _status(uint256 id) internal view returns (RipcordVault.Status s) {
        (,,, s,,,,) = vault.rules(id);
    }

    // ---------------------------------------------------------------- create / update / cancel

    function test_createRule_escrowsTokensAndAnnounces() public {
        vm.expectEmit(true, true, false, true, address(vault));
        emit IRipcordVault.RuleArmed(1, alice, 1, Kind.StopLoss, 2_800e18, 2_700e18, 1e18, safe);
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        assertEq(id, 1);
        assertEq(base.balanceOf(address(vault)), 1e18);
        assertEq(vault.armedCount(), 1);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Armed));
    }

    function test_createRule_rejectsNonsense() public {
        vm.startPrank(alice);
        vm.expectRevert(RipcordVault.InvalidRule.selector);
        vault.createRule(Kind.StopLoss, 0, 2_800e18, 2_700e18, safe); // no amount
        vm.expectRevert(RipcordVault.InvalidRule.selector);
        vault.createRule(Kind.StopLoss, 1e18, 2_800e18, 2_900e18, safe); // limit above trigger
        vm.expectRevert(RipcordVault.InvalidRule.selector);
        vault.createRule(Kind.StopLoss, 1e18, 2_800e18, 0, safe); // no limit
        vm.expectRevert(RipcordVault.InvalidRule.selector);
        vault.createRule(Kind.StopLoss, 1e18, 1e37, 1e18, safe); // out of range
        vm.expectRevert(RipcordVault.InvalidRule.selector);
        vault.createRule(Kind.StopLoss, 1e18, 2_800e18, 2_700e18, address(0)); // no recipient
        vm.stopPrank();
    }

    function test_createRule_enforcesTheMinimumEscrow() public {
        RipcordVault strict =
            new RipcordVault(PROXY, RVM, IPoolManager(address(pm)), vault.poolKey(), address(base), 0.01e18);
        vm.startPrank(alice);
        base.approve(address(strict), type(uint256).max);
        vm.expectRevert(RipcordVault.InvalidRule.selector);
        strict.createRule(Kind.StopLoss, 0.01e18 - 1, 2_800e18, 2_700e18, safe);
        strict.createRule(Kind.StopLoss, 0.01e18, 2_800e18, 2_700e18, safe);
        vm.stopPrank();
    }

    function test_createRule_boundedByMaxArmedRules() public {
        uint256 max = vault.MAX_ARMED_RULES();
        base.mint(alice, max * 1e18);
        for (uint256 i; i < max; ++i) {
            _create(Kind.StopLoss, 1, 2_800e18, 2_700e18);
        }
        vm.prank(alice);
        vm.expectRevert(RipcordVault.TooManyArmedRules.selector);
        vault.createRule(Kind.StopLoss, 1, 2_800e18, 2_700e18, safe);
    }

    function test_cancelRule_returnsTheEscrow() public {
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        vm.expectEmit(true, false, false, true, address(vault));
        emit IRipcordVault.RuleDisarmed(id, 1, DisarmReason.Cancelled);
        vm.prank(alice);
        vault.cancelRule(id);
        assertEq(base.balanceOf(alice), 10e18);
        assertEq(vault.armedCount(), 0);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Cancelled));

        vm.prank(alice);
        vm.expectRevert(RipcordVault.WrongStatus.selector);
        vault.cancelRule(id);
    }

    function test_onlyTheOwnerManagesARule() public {
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        vm.startPrank(address(0xBAD));
        vm.expectRevert(RipcordVault.NotRuleOwner.selector);
        vault.cancelRule(id);
        vm.expectRevert(RipcordVault.NotRuleOwner.selector);
        vault.updateRule(id, 2_000e18, 1_900e18);
        vm.stopPrank();
    }

    function test_updateRule_bumpsEpochAndReannounces() public {
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        vm.expectEmit(true, true, false, true, address(vault));
        emit IRipcordVault.RuleArmed(id, alice, 2, Kind.StopLoss, 2_500e18, 2_400e18, 1e18, safe);
        vm.prank(alice);
        vault.updateRule(id, 2_500e18, 2_400e18);
        assertEq(vault.armedCount(), 1);

        // a trigger computed against epoch 1 is now stale
        _callback(id, 1, 2_700e18);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Armed));
    }

    // ---------------------------------------------------------------- callback authorization

    function test_executeRule_onlyThroughTheCallbackProxy() public {
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), PROXY));
        vault.executeRule(RVM, id, 1, 2_700e18, 1, 1);
    }

    function test_executeRule_onlyFromTheBoundReactiveContract() public {
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        vm.prank(PROXY);
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, address(0xEE), RVM));
        vault.executeRule(address(0xEE), id, 1, 2_700e18, 1, 1);
    }

    function test_unlockCallback_onlyFromThePoolManager() public {
        vm.expectRevert(RipcordVault.OnlyPoolManager.selector);
        vault.unlockCallback(abi.encode(uint256(1)));
    }

    // ---------------------------------------------------------------- execution

    function test_stopLoss_sellsIntoTheDestinationPool() public {
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        vm.expectEmit(true, false, false, true, address(vault));
        emit RipcordVault.RuleExecuted(id, 1, 1e18, 3_000e18, 0, 2_750e18, 123, 0xabc);
        _callback(id, 1, 2_750e18);

        assertEq(quote.balanceOf(safe), 3_000e18, "proceeds go to the rule's recipient");
        assertEq(base.balanceOf(address(vault)), 0);
        assertEq(vault.armedCount(), 0);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Executed));

        _callback(id, 1, 2_700e18); // a duplicate delivery is a no-op
        assertEq(quote.balanceOf(safe), 3_000e18);
    }

    function test_takeProfit_sells() public {
        uint256 id = _create(Kind.TakeProfit, 2e18, 2_900e18, 2_850e18);
        _callback(id, 1, 2_950e18);
        assertEq(quote.balanceOf(safe), 6_000e18);
    }

    function test_partialFill_refundsTheRestToTheOwner() public {
        pm.setFillBps(4_000); // the price limit stopped the swap after 40 %
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        _callback(id, 1, 2_750e18);
        assertEq(quote.balanceOf(safe), 1_200e18);
        assertEq(base.balanceOf(alice), 9e18 + 0.6e18, "unsold part back to the owner");
        assertEq(base.balanceOf(address(vault)), 0);
    }

    function test_conditionNotMet_isIgnored() public {
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        vm.expectEmit(true, false, false, true, address(vault));
        emit RipcordVault.CallbackIgnored(id, 1, RipcordVault.IgnoreReason.ConditionNotMet);
        _callback(id, 1, 2_900e18);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Armed));
        assertEq(quote.balanceOf(safe), 0);
    }

    function test_destinationBelowLimit_failsSafelyAndKeepsTheEscrow() public {
        // Destination pool already trades at 2 600, below the 2 700 limit: v4 refuses the swap.
        pm.setBasePrice(2_600e18);
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);

        vm.expectEmit(true, false, false, true, address(vault));
        emit IRipcordVault.RuleDisarmed(id, 1, DisarmReason.Failed);
        _callback(id, 1, 2_750e18);

        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Failed));
        assertEq(base.balanceOf(address(vault)), 1e18, "nothing sold below the limit");
        assertEq(vault.armedCount(), 0);

        // the owner can re-arm (new epoch) ...
        vm.prank(alice);
        vault.updateRule(id, 2_800e18, 2_500e18);
        assertEq(vault.armedCount(), 1);
        _callback(id, 2, 2_750e18);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Executed));
        assertEq(quote.balanceOf(safe), 2_600e18);
    }

    function test_failedRule_canBeCancelled() public {
        pm.setForceRevert(true);
        uint256 id = _create(Kind.StopLoss, 1e18, 2_800e18, 2_700e18);
        _callback(id, 1, 2_750e18);
        vm.prank(alice);
        vault.cancelRule(id);
        assertEq(base.balanceOf(alice), 10e18);
    }

    function test_vaultCanBeFundedAndSettlesDebt() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(vault).call{value: 0.1 ether}("");
        assertTrue(ok);
        vm.mockCall(PROXY, abi.encodeWithSignature("debt(address)", address(vault)), abi.encode(uint256(0.01 ether)));
        vm.etch(PROXY, hex"00"); // give the proxy code so the payment call is not rejected
        vault.coverDebt();
        assertEq(address(vault).balance, 0.09 ether);
    }
}

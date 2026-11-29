// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {RipcordReactive} from "../src/RipcordReactive.sol";
import {Kind, DisarmReason} from "../src/interfaces/IRipcordVault.sol";
import {MockSystem} from "./mocks/MockSystem.sol";
import {LogBuilder} from "./utils/LogBuilder.sol";

/// @notice Drives the reactive contract with random arm / update / disarm / vault-answer / time / price events and
///         keeps a plain model of which rules are listed and when they last fired. Every requested callback is
///         checked against the model.
contract MirrorHandler is Test, LogBuilder {
    RipcordReactive public immutable rc;
    MockSystem public immutable sys;
    address public immutable vault;
    uint256 public constant IDS = 20;

    struct Model {
        uint32 epoch;
        Kind kind;
        uint128 trigger;
        bool listed;
        uint40 firedAt;
    }

    mapping(uint256 => Model) public model;
    uint256 internal _seenCallbacks;

    // ghost failure counters (must stay 0)
    uint256 public badFires; // callback for a rule that was not listed, wrong epoch, condition false, or still pending
    uint256 public missedFires; // under budget, yet an eligible crossed rule did not fire
    uint256 public priceEvents;
    uint256 public fires;

    constructor(RipcordReactive rc_, MockSystem sys_, address vault_) {
        rc = rc_;
        sys = sys_;
        vault = vault_;
    }

    function arm(uint256 idSeed, bool takeProfit, uint256 triggerSeed) external {
        uint256 id = bound(idSeed, 1, IDS);
        Model storage m = model[id];
        uint32 epoch = m.epoch + 1;
        Kind kind = takeProfit ? Kind.TakeProfit : Kind.StopLoss;
        uint128 trigger = uint128(bound(triggerSeed, 1_000e18, 5_000e18));
        _react(_armedLog(vault, id, epoch, kind, trigger));
        model[id] = Model({epoch: epoch, kind: kind, trigger: trigger, listed: true, firedAt: 0});
    }

    /// The vault could not confirm a trigger and re-announces the same rule with a new epoch.
    function vaultReArms(uint256 idSeed) external {
        uint256 id = bound(idSeed, 1, IDS);
        Model storage m = model[id];
        if (!m.listed || m.firedAt == 0) return;
        _react(_armedLog(vault, id, m.epoch + 1, m.kind, m.trigger));
        m.epoch += 1;
        m.firedAt = 0;
    }

    function staleArm(uint256 idSeed, uint256 triggerSeed) external {
        uint256 id = bound(idSeed, 1, IDS);
        Model storage m = model[id];
        if (m.epoch == 0) return;
        _react(_armedLog(vault, id, m.epoch, Kind.StopLoss, uint128(bound(triggerSeed, 1_000e18, 5_000e18))));
    }

    function disarm(uint256 idSeed, uint8 reasonSeed) external {
        uint256 id = bound(idSeed, 1, IDS);
        Model storage m = model[id];
        if (m.epoch == 0) return;
        _react(_disarmedLog(vault, id, m.epoch, DisarmReason(reasonSeed % 3)));
        m.listed = false;
        m.firedAt = 0;
    }

    function wait(uint256 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 0, 2 * rc.RETRY_AFTER()));
    }

    function price(uint256 priceSeed) external {
        uint256 p = bound(priceSeed, 1_000e18, 5_000e18);
        _react(_swapLogForPrice(p, true));
        ++priceEvents;
        uint256 observed = rc.lastPrice();

        uint256 n = sys.callbackCount();
        uint256 firedNow = n - _seenCallbacks;
        for (uint256 i = _seenCallbacks; i < n; ++i) {
            (uint256 id, uint32 epoch, uint256 at) = _decode(sys.callbackAt(i).payload);
            Model storage m = model[id];
            if (!m.listed || m.epoch != epoch || !_holds(m, at) || at != observed || !_eligible(m)) ++badFires;
            m.firedAt = uint40(block.timestamp);
            ++fires;
        }
        _seenCallbacks = n;

        if (firedNow < rc.MAX_TRIGGERS_PER_EVENT()) {
            for (uint256 id = 1; id <= IDS; ++id) {
                Model storage m = model[id];
                if (m.listed && _holds(m, observed) && _eligible(m)) ++missedFires;
            }
        }
    }

    function _holds(Model storage m, uint256 at) internal view returns (bool) {
        return m.kind == Kind.StopLoss ? at <= m.trigger : at >= m.trigger;
    }

    /// Not fired yet for this epoch, or the vault's answer is overdue. A rule that fired in this very
    /// transaction has firedAt == now and is therefore not eligible.
    function _eligible(Model storage m) internal view returns (bool) {
        return m.firedAt == 0 || block.timestamp >= uint256(m.firedAt) + rc.RETRY_AFTER();
    }

    function _react(IReactive.LogRecord memory r) internal {
        vm.prank(SYSTEM_ADDR);
        rc.react(r);
    }

    function _decode(bytes memory payload) internal pure returns (uint256 id, uint32 epoch, uint256 at) {
        bytes memory args = new bytes(payload.length - 4);
        for (uint256 k; k < args.length; ++k) {
            args[k] = payload[k + 4];
        }
        (, id, epoch, at,,) = abi.decode(args, (address, uint256, uint32, uint256, uint256, uint256));
    }
}

contract RipcordReactiveInvariantTest is Test, LogBuilder {
    RipcordReactive internal rc;
    MockSystem internal sys;
    MirrorHandler internal handler;

    function setUp() public {
        vm.etch(SYSTEM_ADDR, address(new MockSystem()).code);
        sys = MockSystem(payable(SYSTEM_ADDR));
        rc = new RipcordReactive(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, true, DEST_CHAIN);
        rc.bindVault(address(0xBEEF));
        handler = new MirrorHandler(rc, sys, address(0xBEEF));
        targetContract(address(handler));
    }

    function invariant_everyCallbackWasDeserved() public view {
        assertEq(handler.badFires(), 0);
    }

    function invariant_noEligibleRuleIsLeftBehind() public view {
        assertEq(handler.missedFires(), 0);
    }

    function invariant_mirrorMatchesTheModel() public view {
        uint256 listed;
        uint256 highest;
        uint256 lowest = type(uint256).max;
        for (uint256 id = 1; id <= handler.IDS(); ++id) {
            (uint32 epoch, Kind kind, uint128 trigger, bool on, uint40 firedAt) = handler.model(id);
            (uint128 rTrigger, uint32 rEpoch, Kind rKind, bool rListed,, uint40 rFiredAt) = rc.rules(id);
            assertEq(rListed, on, "listed flag");
            if (epoch > 0) assertEq(rEpoch, epoch, "epoch");
            if (!on) continue;
            ++listed;
            assertEq(rTrigger, trigger);
            assertEq(uint8(rKind), uint8(kind));
            assertEq(rFiredAt, firedAt, "pending since");
            if (kind == Kind.StopLoss && trigger > highest) highest = trigger;
            if (kind == Kind.TakeProfit && trigger < lowest) lowest = trigger;
        }
        assertEq(rc.activeCount(), listed, "active count");
        assertEq(rc.highestStop(), highest, "highest stop cache");
        assertEq(rc.lowestTakeProfit(), lowest, "lowest take-profit cache");
    }

    function invariant_listSlotsAreConsistent() public view {
        for (uint256 k; k < 2; ++k) {
            uint256[] memory ids = rc.activeRuleIds(Kind(k));
            for (uint256 i; i < ids.length; ++i) {
                (,, Kind kind, bool listed, uint16 slot,) = rc.rules(ids[i]);
                assertTrue(listed);
                assertEq(uint8(kind), k);
                assertEq(slot, i + 1);
            }
        }
    }

    function afterInvariant() external view {
        // Make sure the run actually exercised triggering, not just bookkeeping.
        assertGt(handler.priceEvents(), 0);
    }
}

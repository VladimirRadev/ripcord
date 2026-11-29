// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {RipcordReactive} from "../src/RipcordReactive.sol";
import {Kind, DisarmReason} from "../src/interfaces/IRipcordVault.sol";
import {MockSystem} from "./mocks/MockSystem.sol";
import {LogBuilder} from "./utils/LogBuilder.sol";

/// @notice Drives the reactive contract with random arm / update / disarm / price events and keeps a plain
///         model of which rules should be armed. Every requested callback is checked against the model.
contract MirrorHandler is Test, LogBuilder {
    RipcordReactive public immutable rc;
    MockSystem public immutable sys;
    address public immutable vault;
    uint256 public constant IDS = 20;

    struct Model {
        uint32 epoch;
        Kind kind;
        uint128 trigger;
        bool armed;
    }

    mapping(uint256 => Model) public model;
    mapping(bytes32 => bool) internal _fired;
    uint256 internal _seenCallbacks;

    // ghost failure counters (must stay 0)
    uint256 public badFires; // callback for a rule that was not armed, wrong epoch, or condition false
    uint256 public doubleFires; // same (rule, epoch) fired twice
    uint256 public missedFires; // under budget, yet an armed rule whose condition holds was left armed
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
        m.epoch = epoch;
        m.kind = kind;
        m.trigger = trigger;
        m.armed = true;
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
        m.armed = false;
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
            bool holds = m.kind == Kind.StopLoss ? at <= m.trigger : at >= m.trigger;
            if (!m.armed || m.epoch != epoch || !holds || at != observed) ++badFires;
            bytes32 key = keccak256(abi.encode(id, epoch));
            if (_fired[key]) ++doubleFires;
            _fired[key] = true;
            m.armed = false;
            ++fires;
        }
        _seenCallbacks = n;

        if (firedNow < rc.MAX_TRIGGERS_PER_EVENT()) {
            for (uint256 id = 1; id <= IDS; ++id) {
                Model storage m = model[id];
                if (!m.armed) continue;
                bool holds = m.kind == Kind.StopLoss ? observed <= m.trigger : observed >= m.trigger;
                if (holds) ++missedFires;
            }
        }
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

    function invariant_noRuleFiresTwicePerEpoch() public view {
        assertEq(handler.doubleFires(), 0);
    }

    function invariant_noCrossedRuleIsLeftBehind() public view {
        assertEq(handler.missedFires(), 0);
    }

    function invariant_mirrorMatchesTheModel() public view {
        uint256 armed;
        uint256 highest;
        uint256 lowest = type(uint256).max;
        for (uint256 id = 1; id <= handler.IDS(); ++id) {
            (uint32 epoch, Kind kind, uint128 trigger, bool on) = handler.model(id);
            (uint128 rTrigger, uint32 rEpoch, Kind rKind, bool rArmed,) = rc.rules(id);
            assertEq(rArmed, on, "armed flag");
            if (epoch > 0) assertEq(rEpoch, epoch, "epoch");
            if (!on) continue;
            ++armed;
            assertEq(rTrigger, trigger);
            assertEq(uint8(rKind), uint8(kind));
            if (kind == Kind.StopLoss && trigger > highest) highest = trigger;
            if (kind == Kind.TakeProfit && trigger < lowest) lowest = trigger;
        }
        assertEq(rc.activeCount(), armed, "active count");
        assertEq(rc.highestStop(), highest, "highest stop cache");
        assertEq(rc.lowestTakeProfit(), lowest, "lowest take-profit cache");
    }

    function invariant_listSlotsAreConsistent() public view {
        for (uint256 k; k < 2; ++k) {
            uint256[] memory ids = rc.activeRuleIds(Kind(k));
            for (uint256 i; i < ids.length; ++i) {
                (,, Kind kind, bool armed, uint16 slot) = rc.rules(ids[i]);
                assertTrue(armed);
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

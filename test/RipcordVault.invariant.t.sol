// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {RipcordVault} from "../src/RipcordVault.sol";
import {Kind} from "../src/interfaces/IRipcordVault.sol";
import {IPoolManager, PoolKey} from "../src/interfaces/IUniswapV4.sol";
import {MockToken} from "../src/mocks/MockToken.sol";
import {MockPoolManager} from "./mocks/MockPoolManager.sol";

/// @notice Random owners create, update, cancel and get callbacks on rules while the destination pool's price,
///         fill ratio and availability change. The vault must always hold exactly the escrow it owes.
contract VaultHandler is Test {
    address internal constant PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
    address internal constant RVM = address(0x5EAC7);

    RipcordVault public immutable vault;
    MockToken public immutable base;
    MockToken public immutable quote;
    MockPoolManager public immutable pm;
    address[3] public actors = [address(0xA1), address(0xA2), address(0xA3)];

    uint256 public escrowIn; // tokens owners deposited
    uint256 public escrowOut; // tokens returned to owners (cancel / refund) + sold into the pool
    uint256 public executions;

    constructor(RipcordVault vault_, MockToken base_, MockToken quote_, MockPoolManager pm_) {
        vault = vault_;
        base = base_;
        quote = quote_;
        pm = pm_;
        for (uint256 i; i < 3; ++i) {
            base.mint(actors[i], 1_000_000e18);
            vm.prank(actors[i]);
            base.approve(address(vault), type(uint256).max);
        }
    }

    function create(uint256 actorSeed, bool tp, uint128 amount, uint128 trigger, uint128 limit) external {
        address a = actors[actorSeed % 3];
        amount = uint128(bound(amount, 1, 100e18));
        trigger = uint128(bound(trigger, 1_000e18, 5_000e18));
        limit = uint128(bound(limit, 500e18, trigger));
        if (vault.armedCount() >= vault.MAX_ARMED_RULES() || vault.armedOf(a) >= vault.MAX_ARMED_PER_OWNER()) return;
        vm.prank(a);
        vault.createRule(tp ? Kind.TakeProfit : Kind.StopLoss, amount, trigger, limit, a);
        escrowIn += amount;
    }

    function update(uint256 idSeed, uint128 trigger, uint128 limit) external {
        uint256 id = _existing(idSeed);
        if (id == 0) return;
        (address owner,,, RipcordVault.Status s,,,,) = vault.rules(id);
        if (s != RipcordVault.Status.Armed && s != RipcordVault.Status.Failed) return;
        if (
            s == RipcordVault.Status.Failed
                && (vault.armedCount() >= vault.MAX_ARMED_RULES()
                    || vault.armedOf(owner) >= vault.MAX_ARMED_PER_OWNER())
        ) return;
        trigger = uint128(bound(trigger, 1_000e18, 5_000e18));
        limit = uint128(bound(limit, 500e18, trigger));
        vm.prank(owner);
        vault.updateRule(id, trigger, limit);
    }

    function cancel(uint256 idSeed) external {
        uint256 id = _existing(idSeed);
        if (id == 0) return;
        (address owner,,, RipcordVault.Status s,, uint128 amount,,) = vault.rules(id);
        if (s != RipcordVault.Status.Armed && s != RipcordVault.Status.Failed) return;
        vm.prank(owner);
        vault.cancelRule(id);
        escrowOut += amount;
    }

    function callback(uint256 idSeed, uint256 observed, bool stale) external {
        uint256 id = _existing(idSeed);
        if (id == 0) return;
        (address owner, uint32 epoch,,,,,,) = vault.rules(id);
        observed = bound(observed, 500e18, 6_000e18);
        uint256 ownerBefore = base.balanceOf(owner);
        uint256 vaultBefore = base.balanceOf(address(vault));
        vm.prank(PROXY);
        vault.executeRule(RVM, id, stale ? epoch + 1 : epoch, observed, 1, 1);
        // whatever left the vault went to the pool (sold) or back to the owner (refund)
        escrowOut += vaultBefore - base.balanceOf(address(vault));
        if (base.balanceOf(owner) > ownerBefore) ++executions;
    }

    function market(uint256 price, uint256 fillBps, bool down) external {
        pm.setBasePrice(bound(price, 500e18, 6_000e18));
        pm.setFillBps(bound(fillBps, 0, 10_000));
        pm.setForceRevert(down);
    }

    function _existing(uint256 seed) internal view returns (uint256) {
        uint256 n = vault.nextRuleId() - 1;
        return n == 0 ? 0 : 1 + seed % n;
    }
}

contract RipcordVaultInvariantTest is Test {
    RipcordVault internal vault;
    MockToken internal base;
    VaultHandler internal handler;

    function setUp() public {
        base = new MockToken("Ripcord Test Ether", "rcETH");
        MockToken quote = new MockToken("Ripcord Test Dollar", "rcUSD");
        bool baseIs0 = address(base) < address(quote);
        PoolKey memory key = PoolKey({
            currency0: baseIs0 ? address(base) : address(quote),
            currency1: baseIs0 ? address(quote) : address(base),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });
        MockPoolManager pm = new MockPoolManager(address(base), address(quote), 3_000e18);
        quote.mint(address(pm), type(uint128).max);
        vault = new RipcordVault(
            0x476F44b11F5C942c58f4c8E3d0300E5710743585,
            address(0x5EAC7),
            IPoolManager(address(pm)),
            key,
            address(base),
            1
        );
        handler = new VaultHandler(vault, base, quote, pm);
        targetContract(address(handler));
    }

    /// The vault's token balance is exactly the sum of the escrows it still owes.
    function invariant_balanceEqualsOpenEscrow() public view {
        uint256 open;
        uint256 armed;
        for (uint256 id = 1; id < vault.nextRuleId(); ++id) {
            (,,, RipcordVault.Status s,, uint128 amount,,) = vault.rules(id);
            if (s == RipcordVault.Status.Armed || s == RipcordVault.Status.Failed) open += amount;
            else assertEq(amount, 0, "closed rules hold nothing");
            if (s == RipcordVault.Status.Armed) ++armed;
        }
        assertEq(base.balanceOf(address(vault)), open, "balance == open escrow");
        assertEq(vault.armedCount(), armed, "armedCount");
        uint256 perOwner;
        for (uint256 i; i < 3; ++i) {
            perOwner += vault.armedOf(handler.actors(i));
        }
        assertEq(perOwner, armed, "per-owner counters add up");
    }

    /// Conservation: deposits = still escrowed + paid out (refunds, cancels, sales).
    function invariant_tokensAreConserved() public view {
        assertEq(handler.escrowIn(), base.balanceOf(address(vault)) + handler.escrowOut());
    }
}

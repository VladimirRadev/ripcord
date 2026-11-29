// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {RipcordVault} from "../../src/RipcordVault.sol";
import {Kind} from "../../src/interfaces/IRipcordVault.sol";
import {
    IPoolManager,
    IPoolModifyLiquidityTest,
    IPoolSwapTest,
    ModifyLiquidityParams,
    PoolKey,
    SwapParams
} from "../../src/interfaces/IUniswapV4.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";
import {MockToken} from "../../src/mocks/MockToken.sol";

/// @notice Runs the vault against the real Uniswap v4 deployment on a Base Sepolia fork.
///         Skipped unless BASE_SEPOLIA_RPC_URL is set, e.g.
///         BASE_SEPOLIA_RPC_URL=https://sepolia.base.org forge test --match-path 'test/fork/*'
abstract contract RipcordVaultForkTest is Test {
    IPoolManager internal constant PM = IPoolManager(0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408);
    IPoolModifyLiquidityTest internal constant LIQ =
        IPoolModifyLiquidityTest(0x37429cD17Cb1454C34E7F50b09725202Fd533039);
    IPoolSwapTest internal constant SWAP = IPoolSwapTest(0x8B5bcC363ddE2614281aD875bad385E0A785D3B9);
    address internal constant PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
    address internal constant RVM = address(0x5EAC7);
    int24 internal constant FULL_RANGE = 887_220;
    int256 internal constant LIQUIDITY = 5_477_225_575_051_661_134_569; // 100 rcETH / 300k rcUSD at 3000

    MockToken internal base;
    MockToken internal quote;
    PoolKey internal key;
    bool internal baseIs0;
    RipcordVault internal vault;
    address internal alice = makeAddr("alice");
    address internal safe = makeAddr("safe");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);

        MockToken t1 = new MockToken("Ripcord Test Ether", "rcETH");
        MockToken t2 = new MockToken("Ripcord Test Dollar", "rcUSD");
        (base, quote) = _baseIsCurrency0() == (address(t1) < address(t2)) ? (t1, t2) : (t2, t1);
        baseIs0 = address(base) < address(quote);
        key = PoolKey({
            currency0: baseIs0 ? address(base) : address(quote),
            currency1: baseIs0 ? address(quote) : address(base),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });
        PM.initialize(key, PriceMath.toSqrtPriceX96(baseIs0 ? 3_000e18 : PriceMath.invert(3_000e18)));
        base.mint(address(this), 1_000_000e18);
        quote.mint(address(this), 1_000_000_000e18);
        base.approve(address(LIQ), type(uint256).max);
        quote.approve(address(LIQ), type(uint256).max);
        base.approve(address(SWAP), type(uint256).max);
        quote.approve(address(SWAP), type(uint256).max);
        LIQ.modifyLiquidity(key, ModifyLiquidityParams(-FULL_RANGE, FULL_RANGE, LIQUIDITY, bytes32(0)), "");

        vault = new RipcordVault(PROXY, RVM, PM, key, address(base), 0.01e18);
        base.mint(alice, 100e18);
        vm.prank(alice);
        base.approve(address(vault), type(uint256).max);
    }

    function _baseIsCurrency0() internal pure virtual returns (bool);

    function _rule(uint128 amount, uint128 trigger, uint128 limit) internal returns (uint256 id) {
        vm.prank(alice);
        id = vault.createRule(Kind.StopLoss, amount, trigger, limit, safe);
    }

    function _fire(uint256 id, uint32 epoch) internal {
        vm.prank(PROXY);
        vault.executeRule(RVM, id, epoch, 2_750e18, 1, 1);
    }

    function _status(uint256 id) internal view returns (RipcordVault.Status s) {
        (,,, s,,,,) = vault.rules(id);
    }

    /// Push the pool's base price to `price` with an exact-input sale bounded by that price.
    function _moveBasePriceDownTo(uint256 price) internal {
        SWAP.swap(
            key,
            SwapParams({
                zeroForOne: baseIs0,
                amountSpecified: -1_000_000e18,
                sqrtPriceLimitX96: PriceMath.toSqrtPriceX96(baseIs0 ? price : PriceMath.invert(price))
            }),
            IPoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    function test_fork_destinationPriceReadsTheRealPool() public {
        assertApproxEqRel(vault.destinationPrice(), 3_000e18, 1e12);
        _moveBasePriceDownTo(2_790e18);
        assertApproxEqRel(vault.destinationPrice(), 2_790e18, 1e12);
    }

    function test_fork_stopLossSellsOnRealV4() public {
        _moveBasePriceDownTo(2_790e18); // the destination market followed the origin below 2 800
        uint256 id = _rule(1e18, 2_800e18, 2_700e18);
        _fire(id, 1);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Executed));
        uint256 got = quote.balanceOf(safe);
        // 1 rcETH into a ~100 rcETH pool at 2 790: 0.3 % fee + ~1 % impact.
        assertGt(got, 2_700e18);
        assertLt(got, 2_790e18);
        assertEq(base.balanceOf(address(vault)), 0);
    }

    function test_fork_destinationNotCrossed_reArmsWithoutSelling() public {
        uint256 id = _rule(1e18, 2_800e18, 2_700e18); // pool still at 3 000
        _fire(id, 1);
        (, uint32 epoch,, RipcordVault.Status s,,,,) = vault.rules(id);
        assertEq(uint8(s), uint8(RipcordVault.Status.Armed));
        assertEq(epoch, 2, "re-announced for the reactive mirror");
        assertEq(base.balanceOf(address(vault)), 1e18);
    }

    function test_fork_limitStopsTheSaleAndRefundsTheRest() public {
        _moveBasePriceDownTo(2_940e18);
        uint256 id = _rule(20e18, 2_950e18, 2_900e18);
        uint256 aliceBefore = base.balanceOf(alice);
        _fire(id, 1);
        uint256 refunded = base.balanceOf(alice) - aliceBefore;
        assertGt(refunded, 0, "partial fill at the limit");
        assertLt(refunded, 20e18);
        uint256 got = quote.balanceOf(safe);
        uint256 sold = 20e18 - refunded;
        assertGe(got * 1e18 / sold, 2_900e18, "average price after the fee never below the limit");
    }

    /// Reviewer case: pool at 2 905, limit 2 900. Selling there nets 2 905 * 0.997 = 2 896 < 2 900, so the vault
    /// must not sell at all (before the fee adjustment it sold at an average of 2 893.79).
    function test_fork_nearTheLimit_neverSellsBelowItAfterTheFee() public {
        _moveBasePriceDownTo(2_905e18);
        uint256 id = _rule(20e18, 2_950e18, 2_900e18);
        _fire(id, 1);
        assertEq(quote.balanceOf(safe), 0);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Failed));
        assertEq(base.balanceOf(address(vault)), 20e18);
    }

    function test_fork_poolAlreadyBelowLimit_failsAndKeepsEscrow() public {
        _moveBasePriceDownTo(2_600e18);
        uint256 id = _rule(1e18, 2_800e18, 2_700e18);
        _fire(id, 1);
        assertEq(uint8(_status(id)), uint8(RipcordVault.Status.Failed));
        assertEq(base.balanceOf(address(vault)), 1e18);
        vm.prank(alice);
        vault.cancelRule(id);
        assertEq(base.balanceOf(alice), 100e18);
    }
}

contract RipcordVaultForkBaseIsCurrency0Test is RipcordVaultForkTest {
    function _baseIsCurrency0() internal pure override returns (bool) {
        return true;
    }
}

contract RipcordVaultForkBaseIsCurrency1Test is RipcordVaultForkTest {
    function _baseIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {Kind, DisarmReason, IRipcordVault} from "../../src/interfaces/IRipcordVault.sol";
import {IPoolManager} from "../../src/interfaces/IUniswapV4.sol";
import {PriceMath} from "../../src/libraries/PriceMath.sol";

/// @notice Builds the `LogRecord`s the Reactive Network would hand to `react()`.
abstract contract LogBuilder {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    uint256 internal constant REACTIVE_IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    uint256 internal constant ORIGIN_CHAIN = 1301; // Unichain Sepolia
    uint256 internal constant DEST_CHAIN = 84532; // Base Sepolia
    address internal constant POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    bytes32 internal constant POOL_ID = keccak256("rcETH/rcUSD");

    uint256 internal _logNonce;

    function _swapLog(uint160 sqrtPriceX96) internal returns (IReactive.LogRecord memory r) {
        return _swapLogAt(ORIGIN_CHAIN, POOL_MANAGER, POOL_ID, sqrtPriceX96);
    }

    function _swapLogAt(uint256 chainId, address pm, bytes32 poolId, uint160 sqrtPriceX96)
        internal
        returns (IReactive.LogRecord memory r)
    {
        r.chainId = chainId;
        r.contractAddress = pm;
        r.topic0 = uint256(IPoolManager.Swap.selector);
        r.topic1 = uint256(poolId);
        r.topic2 = uint256(uint160(address(0x5157)));
        r.data = abi.encode(int128(-1e18), int128(3000e18), sqrtPriceX96, uint128(1e21), int24(0), uint24(3000));
        r.opCode = 3;
        _stamp(r);
    }

    /// @dev Swap log whose base price (quote per base) is ~`price`, for a pool with the given orientation.
    function _swapLogForPrice(uint256 price, bool baseIsToken0) internal returns (IReactive.LogRecord memory) {
        uint256 p = baseIsToken0 ? price : PriceMath.invert(price);
        return _swapLog(PriceMath.toSqrtPriceX96(p));
    }

    function _armedLog(address vault, uint256 ruleId, uint32 epoch, Kind kind, uint128 trigger)
        internal
        returns (IReactive.LogRecord memory r)
    {
        r.chainId = DEST_CHAIN;
        r.contractAddress = vault;
        r.topic0 = uint256(IRipcordVault.RuleArmed.selector);
        r.topic1 = ruleId;
        r.topic2 = uint256(uint160(address(0xA11CE)));
        r.data = abi.encode(epoch, kind, trigger, uint128(trigger / 2), uint128(1e18), address(0xA11CE));
        r.opCode = 3;
        _stamp(r);
    }

    function _disarmedLog(address vault, uint256 ruleId, uint32 epoch, DisarmReason reason)
        internal
        returns (IReactive.LogRecord memory r)
    {
        r.chainId = DEST_CHAIN;
        r.contractAddress = vault;
        r.topic0 = uint256(IRipcordVault.RuleDisarmed.selector);
        r.topic1 = ruleId;
        r.data = abi.encode(epoch, reason);
        r.opCode = 2;
        _stamp(r);
    }

    function _stamp(IReactive.LogRecord memory r) private {
        ++_logNonce;
        r.blockNumber = 1_000_000 + _logNonce;
        r.blockHash = uint256(keccak256(abi.encode("block", _logNonce)));
        r.txHash = uint256(keccak256(abi.encode("tx", _logNonce)));
        r.logIndex = 0;
    }
}

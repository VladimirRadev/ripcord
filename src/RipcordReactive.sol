// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {Kind, DisarmReason, IRipcordVault} from "./interfaces/IRipcordVault.sol";
import {PriceMath} from "./libraries/PriceMath.sol";

/// @title RipcordReactive
/// @notice Reactive contract (Reactive Network / Lasna) that watches one Uniswap v4 pool on an origin chain and
///         fires stop-loss / take-profit callbacks to a RipcordVault on a destination chain.
/// @dev Two kinds of events reach `react()`:
///      1. Data plane: `Swap` from the v4 PoolManager on the origin chain, filtered to one pool id. Each swap
///         carries the new `sqrtPriceX96`, which becomes the observed price.
///      2. Control plane: `RuleArmed` / `RuleDisarmed` from the vault on the destination chain. Users only ever
///         talk to the vault; this contract keeps a mirror of the armed rules by following those events.
///      The hot path (a swap that crosses no trigger) is O(1): the contract caches the highest stop-loss trigger
///      and the lowest take-profit trigger and only walks the rule lists when the price crosses one of them.
///      A fired rule stays listed as *pending* until the vault answers: `RuleDisarmed` (sold, failed, cancelled)
///      removes it, `RuleArmed` with a new epoch (the vault could not confirm the trigger) re-arms it. If no
///      answer arrives within `RETRY_AFTER` seconds (a lost callback), the next crossing fires it again.
contract RipcordReactive is AbstractReactive {
    // ------------------------------------------------------------------ constants

    /// @dev keccak256 of the event signatures; the tests pin them to `IPoolManager.Swap.selector` etc.
    uint256 public constant SWAP_TOPIC0 =
        uint256(keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)"));
    uint256 public constant RULE_ARMED_TOPIC0 =
        uint256(keccak256("RuleArmed(uint256,address,uint32,uint8,uint128,uint128,uint128,address)"));
    uint256 public constant RULE_DISARMED_TOPIC0 = uint256(keccak256("RuleDisarmed(uint256,uint32,uint8)"));

    /// @notice Gas forwarded to the destination callback (a v4 swap plus bookkeeping needs ~300k).
    uint64 public constant CALLBACK_GAS_LIMIT = 1_000_000;
    /// @notice Same bound as the vault enforces, so the mirror can always hold every armed rule.
    uint256 public constant MAX_ACTIVE_RULES = 64;
    /// @notice Callbacks requested per reactive transaction; keeps `react()` well below the 900k gas cap even
    ///         with a full mirror (worst case measured in RipcordReactiveGasTest). Crossed rules beyond the cap stay
    ///         armed and fire on the next swap that still crosses their trigger.
    uint256 public constant MAX_TRIGGERS_PER_EVENT = 6;
    /// @notice Seconds (Reactive Network time) a fired rule waits for the vault's answer before it may fire again.
    uint256 public constant RETRY_AFTER = 60;

    // ------------------------------------------------------------------ configuration

    address public immutable owner;
    uint256 public immutable originChainId;
    address public immutable poolManager;
    bytes32 public immutable poolId;
    /// @notice True when the base asset (the one rules sell) is currency0 of the watched pool.
    bool public immutable baseIsToken0;
    uint256 public immutable destinationChainId;
    /// @notice The RipcordVault on the destination chain; bound once, after it is deployed.
    address public vault;

    // ------------------------------------------------------------------ state

    struct MirroredRule {
        uint128 trigger;
        uint32 epoch;
        Kind kind;
        bool listed; // armed, or fired and waiting for the vault's answer
        uint16 slot; // index + 1 inside the list for its kind; 0 = not listed
        uint40 firedAt; // Reactive Network timestamp of the last trigger for this epoch; 0 = not fired
    }

    mapping(uint256 ruleId => MirroredRule) public rules;
    uint256[] internal _stopIds;
    uint256[] internal _takeProfitIds;

    /// @notice Highest trigger among listed stop-loss rules (0 when none). A price above it fires no stop-loss.
    uint256 public highestStop;
    /// @notice Lowest trigger among listed take-profit rules (max when none). A price below it fires nothing.
    uint256 public lowestTakeProfit = type(uint256).max;

    /// @notice Last observed base price (quote per base, 1e18) and the origin block it came from.
    uint256 public lastPrice;
    uint256 public lastOriginBlock;

    // ------------------------------------------------------------------ events / errors

    event VaultBound(address indexed vault);
    event PriceObserved(uint256 price, uint256 originBlock);
    event RuleMirrored(uint256 indexed ruleId, uint32 epoch, Kind kind, uint128 trigger);
    event RuleUnmirrored(uint256 indexed ruleId, uint32 epoch);
    event RuleTriggered(
        uint256 indexed ruleId,
        uint32 epoch,
        Kind kind,
        uint128 trigger,
        uint256 observedPrice,
        uint256 originBlock,
        uint256 originTxHash
    );
    event MirrorFull(uint256 indexed ruleId);

    error NotOwner();
    error ZeroAddress();
    error VaultAlreadyBound();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ setup

    /// @dev `payable` so the deployer can fund the contract's lREACT balance in the same transaction.
    constructor(
        uint256 originChainId_,
        address poolManager_,
        bytes32 poolId_,
        bool baseIsToken0_,
        uint256 destinationChainId_
    ) payable {
        if (poolManager_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        originChainId = originChainId_;
        poolManager = poolManager_;
        poolId = poolId_;
        baseIsToken0 = baseIsToken0_;
        destinationChainId = destinationChainId_;

        SYSTEM.subscribe(originChainId_, poolManager_, SWAP_TOPIC0, uint256(poolId_), REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice Binds the destination vault (deployed after this contract, with this contract's address baked in)
    ///         and subscribes to its two control-plane events. Can be done exactly once.
    function bindVault(address vault_) external onlyOwner {
        if (vault_ == address(0)) revert ZeroAddress();
        if (vault != address(0)) revert VaultAlreadyBound();
        vault = vault_;
        SYSTEM.subscribe(
            destinationChainId, vault_, RULE_ARMED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
        SYSTEM.subscribe(
            destinationChainId, vault_, RULE_DISARMED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
        emit VaultBound(vault_);
    }

    // ------------------------------------------------------------------ react

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external onlySystem {
        if (log_.topic0 == SWAP_TOPIC0) {
            if (log_.chainId != originChainId || log_.contractAddress != poolManager || bytes32(log_.topic1) != poolId)
            {
                return;
            }
            (,, uint160 sqrtPriceX96,,,) = abi.decode(log_.data, (int128, int128, uint160, uint128, int24, uint24));
            _onPrice(PriceMath.basePrice(sqrtPriceX96, baseIsToken0), log_.blockNumber, log_.txHash);
            return;
        }

        address vault_ = vault;
        if (vault_ == address(0) || log_.chainId != destinationChainId || log_.contractAddress != vault_) return;

        if (log_.topic0 == RULE_ARMED_TOPIC0) {
            (uint32 epoch, Kind kind, uint128 trigger,,,) =
                abi.decode(log_.data, (uint32, Kind, uint128, uint128, uint128, address));
            _onArmed(log_.topic1, epoch, kind, trigger);
        } else if (log_.topic0 == RULE_DISARMED_TOPIC0) {
            (uint32 epoch,) = abi.decode(log_.data, (uint32, DisarmReason));
            _onDisarmed(log_.topic1, epoch);
        }
    }

    // ------------------------------------------------------------------ data plane

    function _onPrice(uint256 price, uint256 originBlock, uint256 originTxHash) internal {
        lastPrice = price;
        lastOriginBlock = originBlock;
        emit PriceObserved(price, originBlock);

        // Hot path: the price sits between every stop-loss and every take-profit.
        if (price > highestStop && price < lowestTakeProfit) return;

        uint256 budget = MAX_TRIGGERS_PER_EVENT;
        if (price <= highestStop) budget = _fire(_stopIds, price, originBlock, originTxHash, budget);
        if (price >= lowestTakeProfit && budget > 0) _fire(_takeProfitIds, price, originBlock, originTxHash, budget);
    }

    function _fire(uint256[] storage ids, uint256 price, uint256 originBlock, uint256 originTxHash, uint256 budget)
        internal
        returns (uint256)
    {
        for (uint256 i; i < ids.length && budget > 0; ++i) {
            uint256 id = ids[i];
            MirroredRule storage r = rules[id];
            bool crossed = r.kind == Kind.StopLoss ? price <= r.trigger : price >= r.trigger;
            if (!crossed) continue;
            if (r.firedAt != 0 && block.timestamp < r.firedAt + RETRY_AFTER) continue; // awaiting the vault

            r.firedAt = uint40(block.timestamp);
            --budget;

            emit RuleTriggered(id, r.epoch, r.kind, r.trigger, price, originBlock, originTxHash);
            // SYSTEM is the trusted Reactive Network system contract; state is final before this call.
            // forge-lint: disable-start(reentrancy-no-eth, calls-loop)
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: destinationChainId,
                    recipient: vault,
                    gasLimit: CALLBACK_GAS_LIMIT,
                    payload: abi.encodeCall(
                        IRipcordVault.executeRule, (address(0), id, r.epoch, price, originBlock, originTxHash)
                    )
                })
            );
            // forge-lint: disable-end(reentrancy-no-eth, calls-loop)
        }
        return budget;
    }

    // ------------------------------------------------------------------ control plane

    function _onArmed(uint256 id, uint32 epoch, Kind kind, uint128 trigger) internal {
        MirroredRule storage r = rules[id];
        if (epoch <= r.epoch) return; // stale or duplicate notification

        if (r.listed) _remove(r);
        r.epoch = epoch;
        r.kind = kind;
        r.trigger = trigger;
        r.firedAt = 0;

        if (activeCount() >= MAX_ACTIVE_RULES) {
            emit MirrorFull(id);
            return;
        }

        r.listed = true;
        if (kind == Kind.StopLoss) {
            _stopIds.push(id);
            // forge-lint: disable-next-line(unsafe-typecast) length <= MAX_ACTIVE_RULES (64)
            r.slot = uint16(_stopIds.length);
            if (trigger > highestStop) highestStop = trigger;
        } else {
            _takeProfitIds.push(id);
            // forge-lint: disable-next-line(unsafe-typecast) length <= MAX_ACTIVE_RULES (64)
            r.slot = uint16(_takeProfitIds.length);
            if (trigger < lowestTakeProfit) lowestTakeProfit = trigger;
        }
        emit RuleMirrored(id, epoch, kind, trigger);
    }

    function _onDisarmed(uint256 id, uint32 epoch) internal {
        MirroredRule storage r = rules[id];
        if (epoch < r.epoch) return; // the rule was re-armed after this notification was emitted
        r.epoch = epoch;
        if (!r.listed) return;
        _remove(r);
        emit RuleUnmirrored(id, epoch);
    }

    function _remove(MirroredRule storage r) internal {
        bool isStop = r.kind == Kind.StopLoss;
        uint256[] storage ids = isStop ? _stopIds : _takeProfitIds;
        _unlist(ids, r);
        r.listed = false;
        r.firedAt = 0;
        if (isStop) {
            if (r.trigger == highestStop) highestStop = _extreme(ids, true);
        } else {
            if (r.trigger == lowestTakeProfit) lowestTakeProfit = _extreme(ids, false);
        }
    }

    function _unlist(uint256[] storage ids, MirroredRule storage r) internal {
        uint256 index = r.slot - 1;
        uint256 lastId = ids[ids.length - 1];
        ids[index] = lastId;
        // forge-lint: disable-next-line(unsafe-typecast) index < MAX_ACTIVE_RULES (64)
        rules[lastId].slot = uint16(index + 1);
        ids.pop();
        r.slot = 0;
    }

    function _extreme(uint256[] storage ids, bool max) internal view returns (uint256 best) {
        best = max ? 0 : type(uint256).max;
        for (uint256 i; i < ids.length; ++i) {
            uint256 t = rules[ids[i]].trigger;
            if (max ? t > best : t < best) best = t;
        }
    }

    // ------------------------------------------------------------------ views

    function activeCount() public view returns (uint256) {
        return _stopIds.length + _takeProfitIds.length;
    }

    function activeRuleIds(Kind kind) external view returns (uint256[] memory) {
        return kind == Kind.StopLoss ? _stopIds : _takeProfitIds;
    }

    // ------------------------------------------------------------------ funds

    /// @notice Settles any debt with the system contract from this contract's balance. Open to anyone,
    ///         so a third party can top the contract up and restart it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Returns unused lREACT to the owner.
    function withdraw(address payable to, uint256 amount) external onlyOwner {
        _pay(to, amount);
    }
}

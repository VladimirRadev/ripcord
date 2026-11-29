// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {Kind, DisarmReason, IRipcordVault} from "./interfaces/IRipcordVault.sol";
import {IPoolManager, IUnlockCallback, PoolKey, SwapParams, PoolIdLib} from "./interfaces/IUniswapV4.sol";
import {PriceMath} from "./libraries/PriceMath.sol";

/// @title RipcordVault
/// @notice Destination-chain half of Ripcord. A user escrows base tokens here together with a rule
///         ("sell if the price falls to 2 800, never below 2 700, send the proceeds to my safe address").
///         When the reactive contract on Reactive Network sees the trigger crossed on the origin chain, the
///         callback proxy calls `executeRule`. The vault then
///           1. confirms the trigger on its own pool (the destination pool's price must be past the trigger too),
///           2. sells the escrow on Uniswap v4 with a price limit that keeps the average price, after the pool
///              fee, at or above the rule's limit.
///         The callback cannot pick the amount, the pool, the price limit or the recipient: all of those come
///         from the rule the owner stored here. Every delivered callback ends in an event the reactive contract
///         follows (`RuleDisarmed` or a re-announced `RuleArmed`), so its mirror never goes stale.
contract RipcordVault is IRipcordVault, AbstractCallback, IUnlockCallback {
    using SafeERC20 for IERC20;
    using PoolIdLib for PoolKey;

    enum Status {
        None,
        Armed,
        Executed,
        Cancelled,
        Failed
    }

    enum IgnoreReason {
        NotArmedOrStale, // the rule changed or closed after the trigger was computed: nothing to do
        OriginNotCrossed, // the reported origin price does not satisfy the stored rule: re-armed
        DestinationNotCrossed // the destination pool has not moved past the trigger: re-armed
    }

    struct Rule {
        address owner;
        uint32 epoch;
        Kind kind;
        Status status;
        address recipient;
        uint128 amount;
        uint128 trigger;
        uint128 limit;
    }

    /// @notice Same bound as the reactive mirror, so every armed rule is always watched.
    uint256 public constant MAX_ARMED_RULES = 64;
    /// @notice Armed rules per owner, so one account cannot take every shared slot.
    uint256 public constant MAX_ARMED_PER_OWNER = 8;
    /// @dev Uniswap v4 `Pool.State` mapping slot inside the PoolManager (v4-core StateLibrary.POOLS_SLOT).
    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6));

    IPoolManager public immutable poolManager;
    address public immutable baseToken;
    address public immutable quoteToken;
    bool public immutable baseIsCurrency0;
    uint24 public immutable poolFee;
    int24 public immutable poolTickSpacing;
    address public immutable poolHooks;
    bytes32 public immutable poolId;
    /// @notice Smallest escrow a rule may hold. Armed slots are shared, so dust rules must not be free to create.
    uint256 public immutable minAmount;

    uint256 public nextRuleId = 1;
    uint256 public armedCount;
    mapping(address owner => uint256) public armedOf;
    mapping(uint256 ruleId => Rule) public rules;

    event RuleExecuted(
        uint256 indexed ruleId,
        uint32 epoch,
        uint256 sold,
        uint256 received,
        uint256 refunded,
        uint256 observedPrice,
        uint256 originBlock,
        uint256 originTxHash
    );
    event CallbackIgnored(uint256 indexed ruleId, uint32 epoch, IgnoreReason reason);
    event ExecutionFailed(uint256 indexed ruleId, uint32 epoch, bytes reason);

    error InvalidRule();
    error NotRuleOwner();
    error WrongStatus();
    error TooManyArmedRules();
    error OnlyPoolManager();
    error BaseNotInPool();
    error ZeroAddress();
    error UnsupportedPool();

    /// @param callbackProxy_ Reactive Network callback proxy on this chain (pays out and authenticates callbacks).
    /// @param reactive_ The RipcordReactive contract on Reactive Network allowed to trigger callbacks.
    /// @param poolManager_ Uniswap v4 PoolManager on this chain.
    /// @param key_ The v4 pool rules sell into (static fee, no hooks).
    /// @param baseToken_ The token rules sell (must be one side of `key_`); the other side is what they receive.
    /// @param minAmount_ Smallest escrow per rule, in base token units.
    constructor(
        address callbackProxy_,
        address reactive_,
        IPoolManager poolManager_,
        PoolKey memory key_,
        address baseToken_,
        uint256 minAmount_
    ) payable AbstractCallback(IPayable(payable(callbackProxy_)), reactive_) {
        if (callbackProxy_ == address(0) || reactive_ == address(0) || address(poolManager_) == address(0)) {
            revert ZeroAddress();
        }
        if (baseToken_ != key_.currency0 && baseToken_ != key_.currency1) revert BaseNotInPool();
        if (key_.fee >= 1_000_000 || key_.hooks != address(0)) revert UnsupportedPool(); // static fee, no hooks
        poolManager = poolManager_;
        baseToken = baseToken_;
        baseIsCurrency0 = baseToken_ == key_.currency0;
        quoteToken = baseIsCurrency0 ? key_.currency1 : key_.currency0;
        poolFee = key_.fee;
        poolTickSpacing = key_.tickSpacing;
        poolHooks = key_.hooks;
        poolId = key_.toId();
        minAmount = minAmount_;
    }

    // ------------------------------------------------------------------ owner actions

    /// @notice Escrow `amount` base tokens and arm a rule.
    /// @param trigger Price (quote per base, 1e18) at which the rule fires.
    /// @param limit Lowest average price (quote per base, 1e18, after the pool fee) the vault may sell at.
    ///        Must be <= trigger.
    /// @param recipient Where the quote tokens go (e.g. a cold wallet).
    function createRule(Kind kind, uint128 amount, uint128 trigger, uint128 limit, address recipient)
        external
        returns (uint256 ruleId)
    {
        if (amount == 0 || amount < minAmount || recipient == address(0)) revert InvalidRule();
        _checkPrices(trigger, limit);
        _takeSlot(msg.sender);

        ruleId = nextRuleId++;
        rules[ruleId] = Rule({
            owner: msg.sender,
            epoch: 1,
            kind: kind,
            status: Status.Armed,
            recipient: recipient,
            amount: amount,
            trigger: trigger,
            limit: limit
        });

        IERC20(baseToken).safeTransferFrom(msg.sender, address(this), amount);
        emit RuleArmed(ruleId, msg.sender, 1, kind, trigger, limit, amount, recipient);
    }

    /// @notice Change the prices of an armed rule, or re-arm a failed one. Starts a new epoch, so any trigger the
    ///         reactive contract computed for the old prices is rejected when it arrives.
    function updateRule(uint256 ruleId, uint128 trigger, uint128 limit) external {
        Rule storage r = _owned(ruleId);
        if (r.status != Status.Armed && r.status != Status.Failed) revert WrongStatus();
        _checkPrices(trigger, limit);
        if (r.status == Status.Failed) {
            _takeSlot(r.owner);
            r.status = Status.Armed;
        }
        r.trigger = trigger;
        r.limit = limit;
        _announce(ruleId, r);
    }

    /// @notice Withdraw the escrow of an armed or failed rule.
    function cancelRule(uint256 ruleId) external {
        Rule storage r = _owned(ruleId);
        if (r.status == Status.Armed) _releaseSlot(r.owner);
        else if (r.status != Status.Failed) revert WrongStatus();
        r.status = Status.Cancelled;
        uint256 amount = r.amount;
        r.amount = 0;
        IERC20(baseToken).safeTransfer(r.owner, amount);
        emit RuleDisarmed(ruleId, r.epoch, DisarmReason.Cancelled);
    }

    // ------------------------------------------------------------------ callback

    /// @inheritdoc IRipcordVault
    function executeRule(
        address rvmId,
        uint256 ruleId,
        uint32 epoch,
        uint256 observedPrice,
        uint256 originBlock,
        uint256 originTxHash
    ) external onlyServiceProvider onlyCallbackSender(rvmId) {
        Rule storage r = rules[ruleId];
        if (r.status != Status.Armed || r.epoch != epoch) {
            // The rule was updated, cancelled or settled after this trigger was computed; the reactive contract
            // already received the RuleArmed / RuleDisarmed event for that change.
            emit CallbackIgnored(ruleId, epoch, IgnoreReason.NotArmedOrStale);
            return;
        }
        // Defence in depth: the reported origin price must satisfy the stored rule ...
        if (!_crossed(r, observedPrice)) {
            emit CallbackIgnored(ruleId, epoch, IgnoreReason.OriginNotCrossed);
            _announce(ruleId, r);
            return;
        }
        // ... and so must the pool we sell into. A swap-and-swap-back on the origin pool (one transaction, no
        // capital at risk) can fake the first condition, but it cannot move this pool at the same time.
        if (!_crossed(r, destinationPrice())) {
            emit CallbackIgnored(ruleId, epoch, IgnoreReason.DestinationNotCrossed);
            _announce(ruleId, r);
            return;
        }

        // Close the rule before any external call; the catch below reopens it as Failed.
        _releaseSlot(r.owner);
        r.status = Status.Executed;
        try poolManager.unlock(abi.encode(ruleId)) returns (bytes memory result) {
            (uint256 sold, uint256 received) = abi.decode(result, (uint256, uint256));
            uint256 refunded = r.amount - sold;
            r.amount = 0;
            if (refunded > 0) IERC20(baseToken).safeTransfer(r.owner, refunded);
            emit RuleExecuted(ruleId, epoch, sold, received, refunded, observedPrice, originBlock, originTxHash);
            emit RuleDisarmed(ruleId, epoch, DisarmReason.Executed);
        } catch (bytes memory reason) {
            // Typically: the destination pool already trades below the limit. Nothing was sold; the escrow stays
            // here until the owner re-arms (updateRule) or withdraws (cancelRule).
            r.status = Status.Failed;
            emit ExecutionFailed(ruleId, epoch, reason);
            emit RuleDisarmed(ruleId, epoch, DisarmReason.Failed);
        }
    }

    /// @notice Uniswap v4 unlock callback: sells the rule's escrow, exact input, bounded by the rule's limit.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        Rule storage r = rules[abi.decode(data, (uint256))];

        int256 delta = poolManager.swap(
            poolKey(),
            SwapParams({
                zeroForOne: baseIsCurrency0,
                amountSpecified: -int256(uint256(r.amount)),
                sqrtPriceLimitX96: sqrtPriceLimit(r.limit)
            }),
            ""
        );

        // BalanceDelta packs amount0 in the upper and amount1 in the lower 128 bits; truncation is the decoding.
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount0 = int128(delta >> 128);
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount1 = int128(delta);
        (int128 baseDelta, int128 quoteDelta) = baseIsCurrency0 ? (amount0, amount1) : (amount1, amount0);
        // Exact-input sale: base delta is <= 0 (we pay), quote delta is >= 0 (we receive).
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 sold = uint256(uint128(-baseDelta));
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 received = uint256(uint128(quoteDelta));

        poolManager.sync(baseToken);
        IERC20(baseToken).safeTransfer(address(poolManager), sold);
        // forge-lint: disable-next-line(unused-return) the paid amount equals `sold` by construction
        poolManager.settle();
        poolManager.take(quoteToken, r.recipient, received);
        return abi.encode(sold, received);
    }

    // ------------------------------------------------------------------ views & funds

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey({
            currency0: baseIsCurrency0 ? baseToken : quoteToken,
            currency1: baseIsCurrency0 ? quoteToken : baseToken,
            fee: poolFee,
            tickSpacing: poolTickSpacing,
            hooks: poolHooks
        });
    }

    /// @notice Current base price (quote per base, 1e18) of the destination pool, read from the PoolManager's slot0.
    function destinationPrice() public view returns (uint256) {
        bytes32 slot0 = poolManager.extsload(keccak256(abi.encodePacked(poolId, POOLS_SLOT)));
        // forge-lint: disable-next-line(unsafe-typecast) sqrtPriceX96 is the low 160 bits of slot0
        return PriceMath.basePrice(uint160(uint256(slot0)), baseIsCurrency0);
    }

    /// @notice The v4 price limit for a sale with average price >= `limit` after the pool fee.
    /// @dev Selling base moves the pool price against base, and the fee is taken from the input, so the marginal
    ///      price the seller gets is pool price * (1 - fee). Stopping the pool at limit / (1 - fee) keeps the
    ///      marginal, and therefore the average, price at or above `limit`. With base = currency0 the v4 price
    ///      (token1 / token0) falls, so the limit is a floor; with base = currency1 it rises, so 1/limit is a ceiling.
    function sqrtPriceLimit(uint256 limit) public view returns (uint160) {
        uint256 poolLimit = (limit * 1_000_000 + (1_000_000 - poolFee) - 1) / (1_000_000 - poolFee); // round up
        return PriceMath.toSqrtPriceX96(baseIsCurrency0 ? poolLimit : PriceMath.invert(poolLimit));
    }

    /// @notice Settles any debt with the callback proxy from this contract's ETH balance. Open to anyone.
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------ internal

    function _crossed(Rule storage r, uint256 price) internal view returns (bool) {
        return r.kind == Kind.StopLoss ? price <= r.trigger : price >= r.trigger;
    }

    /// @dev Starts a new epoch and re-announces the rule, which (re)arms it in the reactive mirror.
    function _announce(uint256 ruleId, Rule storage r) internal {
        uint32 epoch = ++r.epoch;
        emit RuleArmed(ruleId, r.owner, epoch, r.kind, r.trigger, r.limit, r.amount, r.recipient);
    }

    function _takeSlot(address owner) internal {
        if (armedCount >= MAX_ARMED_RULES || armedOf[owner] >= MAX_ARMED_PER_OWNER) revert TooManyArmedRules();
        ++armedCount;
        ++armedOf[owner];
    }

    function _releaseSlot(address owner) internal {
        --armedCount;
        --armedOf[owner];
    }

    function _owned(uint256 ruleId) internal view returns (Rule storage r) {
        r = rules[ruleId];
        if (r.owner != msg.sender) revert NotRuleOwner();
    }

    function _checkPrices(uint128 trigger, uint128 limit) internal pure {
        if (limit == 0 || limit > trigger || trigger > PriceMath.MAX_PRICE) revert InvalidRule();
    }
}

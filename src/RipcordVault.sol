// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {Kind, DisarmReason, IRipcordVault} from "./interfaces/IRipcordVault.sol";
import {IPoolManager, IUnlockCallback, PoolKey, SwapParams} from "./interfaces/IUniswapV4.sol";
import {PriceMath} from "./libraries/PriceMath.sol";

/// @title RipcordVault
/// @notice Destination-chain half of Ripcord. A user escrows base tokens here together with a rule
///         ("sell if the price falls to 2 800, never below 2 700, send the proceeds to my safe address").
///         When the reactive contract on Reactive Network sees the trigger crossed on the origin chain, the
///         callback proxy calls `executeRule`, and the vault sells the escrow on Uniswap v4 with the rule's limit
///         as the v4 price limit. The callback can do nothing else: it cannot pick the amount, the pool, the
///         price limit or the recipient — all of those come from the rule the owner stored here.
contract RipcordVault is IRipcordVault, AbstractCallback, IUnlockCallback {
    using SafeERC20 for IERC20;

    enum Status {
        None,
        Armed,
        Executed,
        Cancelled,
        Failed
    }

    enum IgnoreReason {
        NotArmedOrStale,
        ConditionNotMet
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

    IPoolManager public immutable poolManager;
    address public immutable baseToken;
    address public immutable quoteToken;
    bool public immutable baseIsCurrency0;
    uint24 public immutable poolFee;
    int24 public immutable poolTickSpacing;
    address public immutable poolHooks;
    /// @notice Smallest escrow a rule may hold. Armed slots are shared, so dust rules must not be free to create.
    uint256 public immutable minAmount;

    uint256 public nextRuleId = 1;
    uint256 public armedCount;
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

    /// @param callbackProxy_ Reactive Network callback proxy on this chain (pays out and authenticates callbacks).
    /// @param reactive_ The RipcordReactive contract on Reactive Network allowed to trigger callbacks.
    /// @param poolManager_ Uniswap v4 PoolManager on this chain.
    /// @param key_ The v4 pool rules sell into.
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
        poolManager = poolManager_;
        baseToken = baseToken_;
        baseIsCurrency0 = baseToken_ == key_.currency0;
        quoteToken = baseIsCurrency0 ? key_.currency1 : key_.currency0;
        poolFee = key_.fee;
        poolTickSpacing = key_.tickSpacing;
        poolHooks = key_.hooks;
        minAmount = minAmount_;
    }

    // ------------------------------------------------------------------ owner actions

    /// @notice Escrow `amount` base tokens and arm a rule.
    /// @param trigger Price (quote per base, 1e18) at which the rule fires.
    /// @param limit Worst price (quote per base, 1e18) the vault may sell at. Must be <= trigger.
    /// @param recipient Where the quote tokens go (e.g. a cold wallet).
    function createRule(Kind kind, uint128 amount, uint128 trigger, uint128 limit, address recipient)
        external
        returns (uint256 ruleId)
    {
        if (amount == 0 || amount < minAmount || recipient == address(0)) revert InvalidRule();
        _checkPrices(trigger, limit);
        if (armedCount >= MAX_ARMED_RULES) revert TooManyArmedRules();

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
        ++armedCount;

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
            if (armedCount >= MAX_ARMED_RULES) revert TooManyArmedRules();
            ++armedCount;
            r.status = Status.Armed;
        }
        r.trigger = trigger;
        r.limit = limit;
        uint32 epoch = ++r.epoch;
        emit RuleArmed(ruleId, r.owner, epoch, r.kind, trigger, limit, r.amount, r.recipient);
    }

    /// @notice Withdraw the escrow of an armed or failed rule.
    function cancelRule(uint256 ruleId) external {
        Rule storage r = _owned(ruleId);
        if (r.status == Status.Armed) --armedCount;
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
            emit CallbackIgnored(ruleId, epoch, IgnoreReason.NotArmedOrStale);
            return;
        }
        // Defence in depth: re-check the trigger condition against the rule stored here.
        bool crossed = r.kind == Kind.StopLoss ? observedPrice <= r.trigger : observedPrice >= r.trigger;
        if (!crossed) {
            emit CallbackIgnored(ruleId, epoch, IgnoreReason.ConditionNotMet);
            return;
        }

        // Close the rule before any external call; the catch below reopens it as Failed.
        --armedCount;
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

        // Selling base moves the pool price against base. With base = currency0 the v4 price (token1/token0)
        // falls, so the limit is a floor; with base = currency1 it rises, so the limit is 1/limit as a ceiling.
        uint160 sqrtLimit = PriceMath.toSqrtPriceX96(baseIsCurrency0 ? uint256(r.limit) : PriceMath.invert(r.limit));
        int256 delta = poolManager.swap(
            poolKey(),
            SwapParams({
                zeroForOne: baseIsCurrency0, amountSpecified: -int256(uint256(r.amount)), sqrtPriceLimitX96: sqrtLimit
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

    /// @notice Settles any debt with the callback proxy from this contract's ETH balance. Open to anyone.
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------ internal

    function _owned(uint256 ruleId) internal view returns (Rule storage r) {
        r = rules[ruleId];
        if (r.owner != msg.sender) revert NotRuleOwner();
    }

    function _checkPrices(uint128 trigger, uint128 limit) internal pure {
        if (limit == 0 || limit > trigger || trigger > PriceMath.MAX_PRICE) revert InvalidRule();
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice What a rule does once its trigger price is crossed. Both kinds sell the rule's base tokens for quote tokens.
enum Kind {
    StopLoss, // fires when price <= trigger
    TakeProfit // fires when price >= trigger
}

/// @notice Why a rule stopped being armed. Carried by `RuleDisarmed` so the reactive mirror can follow it.
enum DisarmReason {
    Executed,
    Cancelled,
    Failed
}

/// @notice The destination-chain interface the reactive contract talks to: two control-plane events it
///         subscribes to, and the one callback it sends.
interface IRipcordVault {
    /// @notice A rule became armed (created, or updated / re-armed with a new epoch).
    event RuleArmed(
        uint256 indexed ruleId,
        address indexed owner,
        uint32 epoch,
        Kind kind,
        uint128 trigger,
        uint128 limit,
        uint128 amount,
        address recipient
    );

    /// @notice A rule stopped being armed.
    event RuleDisarmed(uint256 indexed ruleId, uint32 epoch, DisarmReason reason);

    /// @notice Callback delivered by the Reactive Network callback proxy.
    /// @param rvmId Overwritten by the network with the address of the reactive contract that requested the callback.
    function executeRule(
        address rvmId,
        uint256 ruleId,
        uint32 epoch,
        uint256 observedPrice,
        uint256 originBlock,
        uint256 originTxHash
    ) external;
}

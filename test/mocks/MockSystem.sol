// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Stand-in for the Reactive Network system contract at 0x8888…8888.
///         Tests `vm.etch` its runtime code there, then read back what the reactive contract asked for.
contract MockSystem {
    struct Subscription {
        address subscriber;
        uint256 chainId;
        address contractAddr;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
        bool active;
    }

    struct Callback {
        address sender;
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    Subscription[] internal _subs;
    Callback[] internal _callbacks;

    function subscribe(uint256 chainId_, address contract_, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        _subs.push(Subscription(msg.sender, chainId_, contract_, t0, t1, t2, t3, true));
    }

    function unsubscribe(uint256 chainId_, address contract_, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        for (uint256 i; i < _subs.length; ++i) {
            Subscription storage s = _subs[i];
            if (
                s.subscriber == msg.sender && s.chainId == chainId_ && s.contractAddr == contract_ && s.topic0 == t0
                    && s.topic1 == t1 && s.topic2 == t2 && s.topic3 == t3
            ) s.active = false;
        }
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external {
        _callbacks.push(Callback(msg.sender, c.chainId, c.recipient, c.gasLimit, c.payload));
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    receive() external payable {}

    // ---- test helpers ----
    function subscriptionCount() external view returns (uint256) {
        return _subs.length;
    }

    function subscription(uint256 i) external view returns (Subscription memory) {
        return _subs[i];
    }

    function callbackCount() external view returns (uint256) {
        return _callbacks.length;
    }

    function callbackAt(uint256 i) external view returns (Callback memory) {
        return _callbacks[i];
    }
}

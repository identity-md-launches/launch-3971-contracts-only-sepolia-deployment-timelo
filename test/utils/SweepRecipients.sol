// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH05} from "../../src/TimeLockMerkleDropH05.sol";

/// @dev Refuses ETH.
contract RefusingRecipient {
    receive() external payable {
        revert("refused");
    }
}

/// @dev Accepts ETH, but only with enough gas to write three fresh storage slots and a log.
contract GasHungryRecipient {
    event Deposited(address indexed from, uint256 amount, uint256 count);

    mapping(uint256 => uint256) public amounts;
    uint256 public count;
    address public lastFrom;

    receive() external payable {
        amounts[count++] = msg.value;
        lastFrom = msg.sender;
        emit Deposited(msg.sender, msg.value, count);
    }
}

/// @dev Accepts the payment and sends half of it straight back while the sweep is still running.
contract BouncingRecipient {
    receive() external payable {
        (bool ok,) = msg.sender.call{value: msg.value / 2}("");
        require(ok, "bounce failed");
    }
}

/// @dev Runs at the owner's address. When paid it sends one wei back, so that there is something to sweep
/// again, and then calls the sweep a second time, as the owner. Only the reentrancy guard stands in its way:
/// the caller, the time, the recipient and the balance are all fine.
contract BounceAndReenterOwner {
    TimeLockMerkleDropH05 public drop;
    uint256 public payments;
    uint256 public reentriesThatSucceeded;
    bytes public reentryError;

    function arm(TimeLockMerkleDropH05 drop_) external {
        drop = drop_;
    }

    receive() external payable {
        ++payments;
        if (msg.sender != address(drop) || payments % 2 == 0) return;
        (bool bounced,) = address(drop).call{value: 1}("");
        require(bounced, "bounce failed");
        try drop.sweepAfterExpiry(payable(address(this))) {
            ++reentriesThatSucceeded;
        } catch (bytes memory reason) {
            reentryError = reason;
            ++payments; // keep the parity: the next payment is an outer one again
        }
    }
}

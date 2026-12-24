// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Refuses to receive coins.
contract RejectingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}

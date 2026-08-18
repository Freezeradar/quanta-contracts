// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Rejects any native asset transfer — exercises the required
///         "destination that rejects ETH" failure path for sweepNative /
///         ownerWithdrawNative / native recovery.
contract RejectingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}

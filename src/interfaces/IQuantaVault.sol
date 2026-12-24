// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice The part of a vault its own policy calls on the owner's behalf.
interface IQuantaVault {
    function ownerWithdraw(address token, address to, uint256 amount) external;
    function ownerWithdrawNative(address to, uint256 amount) external;
}

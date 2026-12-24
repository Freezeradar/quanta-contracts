// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice The vault functions a policy calls for its owner.
interface IQuantaVault {
    function ownerWithdraw(address token, address to, uint256 amount) external;
    function ownerWithdrawNative(address to, uint256 amount) external;
}

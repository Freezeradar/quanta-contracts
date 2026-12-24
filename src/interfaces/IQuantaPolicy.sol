// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IQuantaPolicy {
    function owner() external view returns (address);
    function operator() external view returns (address);
    function treasury() external view returns (address);
    function backupWallet() external view returns (address);
    function swapEnabled() external view returns (bool);

    /// @notice True for the treasury and for addresses the owner has allowed.
    function isAllowedDestination(address to) external view returns (bool);

    /// @notice True if `to` is the vault with this `index` under this policy.
    function isSiblingVault(address to, uint256 index) external view returns (bool);

    function supportedToken(address token) external view returns (bool);
}

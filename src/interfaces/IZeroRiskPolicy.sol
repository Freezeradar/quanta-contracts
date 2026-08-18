// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IZeroRiskPolicy {
    function owner() external view returns (address);
    function operator() external view returns (address);
    function treasury() external view returns (address);
    function backupWallet() external view returns (address);
    function swapEnabled() external view returns (bool);

    /// @notice True for the treasury, the backup wallet, or any address the
    ///         owner has explicitly allowlisted through the timelocked
    ///         propose/commit flow. Does NOT cover sibling vaults — see
    ///         {isSiblingVault}, which is checked separately by the vault.
    function isAllowedDestination(address to) external view returns (bool);

    /// @notice True if `to` is the deterministic address of a vault under
    ///         this exact policy at `index`.
    function isSiblingVault(address to, uint256 index) external view returns (bool);

    function supportedToken(address token) external view returns (bool);
}

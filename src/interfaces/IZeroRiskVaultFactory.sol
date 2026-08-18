// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IZeroRiskVaultFactory {
    /// @notice Deterministic address of the vault at `index` under `policy`.
    ///         Pure function of (factory, policy, index) — computable before
    ///         deployment and identical regardless of who calls it.
    function computeVaultAddress(address policy, uint256 index) external view returns (address vault);

    /// @notice Deploys the vault at `index` under `policy` if not already
    ///         deployed. Permissionless and idempotent by design: the address
    ///         is bound to (policy, index) by CREATE2, so a third party
    ///         calling this early can only pay the deploy gas, never redirect
    ///         ownership. Required by the independent recovery path.
    function deployVault(address policy, uint256 index) external returns (address vault);

    /// @notice True once `deployVault(policy, index)` has been called.
    function isDeployed(address policy, uint256 index) external view returns (bool);
}

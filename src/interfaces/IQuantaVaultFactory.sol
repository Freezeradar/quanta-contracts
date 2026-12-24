// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IQuantaVaultFactory {
    /// @notice Address of a vault, also before it is deployed.
    function computeVaultAddress(address policy, uint256 index) external view returns (address vault);

    /// @notice Deploys a vault, or returns it if it already exists. Anyone may
    ///         call this; the caller pays the gas and gets no rights.
    function deployVault(address policy, uint256 index) external returns (address vault);

    /// @notice True once the vault has been deployed.
    function isDeployed(address policy, uint256 index) external view returns (bool);
}

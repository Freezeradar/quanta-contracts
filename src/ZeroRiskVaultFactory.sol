// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ZeroRiskVault} from "./ZeroRiskVault.sol";
import {IZeroRiskPolicy} from "./interfaces/IZeroRiskPolicy.sol";
import {IZeroRiskVaultFactory} from "./interfaces/IZeroRiskVaultFactory.sol";

/// @title ZeroRiskVaultFactory
/// @notice One instance per chain, immutable, deploys {ZeroRiskVault}
///         instances via CREATE2 keyed by (policy, index). Deployment is
///         lazy and permissionless: an address is usable as a deposit
///         address the moment it is computed, and the contract only needs to
///         actually exist once something is swept out of it. Permissionless
///         `deployVault` is required by the independent recovery path
///         ({RECOVERY.md}), where a customer with no FreezeRadar backend
///         left must be able to deploy their own undeployed vaults.
/// @dev CREATE2 ADDRESS PREFIX: the EVM computes CREATE2 addresses with a
///      0xff prefix; the TRON Virtual Machine computes them with 0x41
///      instead (see docs.tron.network — TVM vs EVM opcode differences).
///      This is decided by the underlying VM, not by this contract, so
///      `computeVaultAddress`'s manual prediction must match whichever VM it
///      actually runs on. `CREATE2_PREFIX` is set once at deploy time and
///      MUST be 0xff on every EVM deployment of this factory and 0x41 on
///      every TRON deployment — verified by the Phase 1 completion test that
///      deploys a real vault on each testnet and asserts the predicted
///      address matches.
contract ZeroRiskVaultFactory is IZeroRiskVaultFactory {
    bytes1 public immutable CREATE2_PREFIX;

    mapping(address vault => bool deployed) private _deployed;

    event VaultDeployed(address indexed policy, uint256 indexed index, address vault);

    error ZeroPrefix();

    constructor(bytes1 create2Prefix_) {
        if (create2Prefix_ == bytes1(0)) revert ZeroPrefix();
        CREATE2_PREFIX = create2Prefix_;
    }

    function deployVault(address policy, uint256 index) external override returns (address vault) {
        vault = computeVaultAddress(policy, index);
        if (_deployed[vault]) return vault;

        bytes32 salt = _salt(policy, index);
        ZeroRiskVault deployedVault = new ZeroRiskVault{salt: salt}(IZeroRiskPolicy(policy), index);
        require(address(deployedVault) == vault, "address mismatch");

        _deployed[vault] = true;
        emit VaultDeployed(policy, index, vault);
    }

    function isDeployed(address policy, uint256 index) external view override returns (bool) {
        return _deployed[computeVaultAddress(policy, index)];
    }

    function computeVaultAddress(address policy, uint256 index) public view override returns (address vault) {
        bytes32 salt = _salt(policy, index);
        bytes32 initCodeHash = keccak256(_creationCode(policy, index));
        vault =
            address(uint160(uint256(keccak256(abi.encodePacked(CREATE2_PREFIX, address(this), salt, initCodeHash)))));
    }

    function _salt(address policy, uint256 index) internal pure returns (bytes32) {
        return keccak256(abi.encode(policy, index));
    }

    function _creationCode(address policy, uint256 index) internal pure returns (bytes memory) {
        return abi.encodePacked(type(ZeroRiskVault).creationCode, abi.encode(policy, index));
    }
}

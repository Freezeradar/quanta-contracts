// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Clones} from "openzeppelin-contracts/proxy/Clones.sol";
import {Create2} from "openzeppelin-contracts/utils/Create2.sol";
import {QuantaPolicy} from "./QuantaPolicy.sol";
import {QuantaVault} from "./QuantaVault.sol";
import {VaultClone} from "./libraries/VaultClone.sol";
import {IQuantaVaultFactory} from "./interfaces/IQuantaVaultFactory.sol";

/// @title QuantaVaultFactory
/// @notice One instance per chain, immutable. Creates each customer's
///         {QuantaPolicy} and, on demand, the {QuantaVault}s under it.
///
///         A vault address is usable the moment it is computed; the contract
///         only has to exist once something leaves it. `deployVault` is
///         permissionless, because a customer with no FreezeRadar left must be
///         able to deploy their own vaults ({RECOVERY.md}).
/// @dev Policies and vaults are minimal proxies onto two implementations that
///      this factory deploys itself in its constructor. The proxies have no
///      upgrade path: the implementation address is part of their code. A full
///      contract per vault would be easier to audit but costs about 165 TRX
///      each on TRON, so anyone could make FreezeRadar pay that by sending a
///      few cents to a new address.
///
///      Only policies created here count. {computeVaultAddress} reverts for any
///      other address, so nobody can be handed a vault of this factory that
///      obeys somebody else's rules, and checking one storage slot
///      ({isPolicy}) proves that a policy runs the audited code.
///
///      CREATE2 ADDRESS PREFIX: the EVM computes CREATE2 addresses with 0xff,
///      the TRON VM with 0x41. The VM decides, not this contract, so
///      `CREATE2_PREFIX` must be 0xff on every EVM chain and 0x41 on TRON.
contract QuantaVaultFactory is IQuantaVaultFactory {
    bytes1 public immutable CREATE2_PREFIX;
    address public immutable policyImplementation;
    address public immutable vaultImplementation;

    mapping(address policy => bool created) public isPolicy;

    struct PolicyConfig {
        address owner;
        address treasury;
        address backupWallet;
        address operator;
        address[] supportedTokens;
        /// @dev Lets the same wallets have more than one policy.
        bytes32 salt;
    }

    event PolicyCreated(address indexed policy, address indexed owner, address treasury, address backupWallet);
    event VaultDeployed(address indexed policy, uint256 indexed index, address vault);

    error ZeroPrefix();
    error UnknownPolicy(address policy);

    constructor(bytes1 create2Prefix_) {
        if (create2Prefix_ == bytes1(0)) revert ZeroPrefix();
        CREATE2_PREFIX = create2Prefix_;
        policyImplementation = address(new QuantaPolicy(this));
        vaultImplementation = address(new QuantaVault());
    }

    // ---------------------------------------------------------------------
    // Policies
    // ---------------------------------------------------------------------

    /// @notice Creates a policy, or returns it if it exists already. Anyone may
    ///         pay for it: the address depends on every setting, so creating it
    ///         for someone else cannot change what they get.
    function createPolicy(PolicyConfig calldata config) external returns (address policy) {
        policy = computePolicyAddress(config);
        if (isPolicy[policy]) return policy;

        address created = Clones.cloneDeterministic(policyImplementation, _policySalt(config));
        require(created == policy, "address mismatch");
        isPolicy[policy] = true;
        QuantaPolicy(policy)
            .initialize(config.owner, config.treasury, config.backupWallet, config.operator, config.supportedTokens);
        emit PolicyCreated(policy, config.owner, config.treasury, config.backupWallet);
    }

    function computePolicyAddress(PolicyConfig calldata config) public view returns (address) {
        // The init code of OpenZeppelin's Clones.cloneDeterministic.
        bytes memory code = abi.encodePacked(
            hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", policyImplementation, hex"5af43d82803e903d91602b57fd5bf3"
        );
        return _create2Address(_policySalt(config), keccak256(code));
    }

    // ---------------------------------------------------------------------
    // Vaults
    // ---------------------------------------------------------------------

    function deployVault(address policy, uint256 index) external override returns (address vault) {
        vault = computeVaultAddress(policy, index);
        if (vault.code.length > 0) return vault;

        address deployed =
            Create2.deploy(0, _vaultSalt(policy, index), VaultClone.initCode(vaultImplementation, policy, index));
        require(deployed == vault, "address mismatch");
        emit VaultDeployed(policy, index, vault);
    }

    function isDeployed(address policy, uint256 index) external view override returns (bool) {
        return computeVaultAddress(policy, index).code.length > 0;
    }

    function computeVaultAddress(address policy, uint256 index) public view override returns (address vault) {
        if (!isPolicy[policy]) revert UnknownPolicy(policy);
        return _create2Address(
            _vaultSalt(policy, index), keccak256(VaultClone.initCode(vaultImplementation, policy, index))
        );
    }

    // ---------------------------------------------------------------------

    function _policySalt(PolicyConfig calldata config) private pure returns (bytes32) {
        return keccak256(abi.encode(config));
    }

    function _vaultSalt(address policy, uint256 index) private pure returns (bytes32) {
        return keccak256(abi.encode(policy, index));
    }

    function _create2Address(bytes32 salt, bytes32 initCodeHash) private view returns (address) {
        return
            address(uint160(uint256(keccak256(abi.encodePacked(CREATE2_PREFIX, address(this), salt, initCodeHash)))));
    }
}

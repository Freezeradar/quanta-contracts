// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IZeroRiskVaultFactory} from "./interfaces/IZeroRiskVaultFactory.sol";

/// @title ZeroRiskPolicy
/// @notice Per-tenant custody policy. Vaults hold no state of their own and
///         always defer to this contract for authorization decisions.
/// @dev Immutable, non-upgradeable, one instance per Zero Risk tenant per
///      chain. The core asymmetry: destination ADDITIONS and operator
///      ROTATION are timelocked (24h) because they are how an attacker would
///      try to redirect future sweeps; destination REMOVAL and operator
///      REVOCATION are instant, with no timelock, because in an incident a
///      delay is the danger, not the safeguard.
///
///      `owner` holds ultimate, un-timelocked authority via
///      {ZeroRiskVault-ownerWithdraw} — this contract cannot and does not
///      try to add a delay there. Enterprise tenants should set `owner` to a
///      Safe multisig, not rely on this contract to gate that key.
contract ZeroRiskPolicy {
    uint64 public constant DESTINATION_TIMELOCK = 24 hours;
    uint64 public constant OPERATOR_TIMELOCK = 24 hours;

    address public owner;
    address public treasury;
    address public backupWallet;
    address public operator;
    bool public swapEnabled;

    IZeroRiskVaultFactory public immutable factory;

    mapping(address destination => bool allowed) public allowedDestination;
    mapping(address token => bool supported) public supportedToken;

    struct PendingDestination {
        uint64 executableAt;
        bool exists;
    }

    mapping(address destination => PendingDestination) public pendingDestination;

    struct PendingTreasuryBackup {
        address treasury;
        address backupWallet;
        uint64 executableAt;
        bool exists;
    }

    PendingTreasuryBackup public pendingTreasuryBackup;

    struct PendingOperator {
        address operator;
        uint64 executableAt;
        bool exists;
    }

    PendingOperator public pendingOperatorChange;

    event OwnerTransferred(address indexed previousOwner, address indexed newOwner);
    event DestinationProposed(address indexed destination, uint64 executableAt);
    event DestinationProposalCanceled(address indexed destination);
    event DestinationAdded(address indexed destination);
    event DestinationRemoved(address indexed destination);
    event TreasuryBackupProposed(address indexed treasury, address indexed backupWallet, uint64 executableAt);
    event TreasuryBackupProposalCanceled();
    event TreasuryBackupCommitted(address indexed treasury, address indexed backupWallet);
    event OperatorChangeProposed(address indexed operator, uint64 executableAt);
    event OperatorChangeProposalCanceled();
    event OperatorChangeCommitted(address indexed operator);
    event OperatorRevoked(address indexed previousOperator);
    event TokenSupportUpdated(address indexed token, bool supported);
    event SwapEnabledSet(bool enabled);

    error NotOwner();
    error ZeroAddress();
    error NoPendingChange();
    error TimelockNotElapsed(uint64 executableAt);
    error DestinationAlreadyAllowed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        address owner_,
        address treasury_,
        address backupWallet_,
        address operator_,
        IZeroRiskVaultFactory factory_
    ) {
        if (
            owner_ == address(0) || treasury_ == address(0) || backupWallet_ == address(0) || operator_ == address(0)
                || address(factory_) == address(0)
        ) {
            revert ZeroAddress();
        }
        owner = owner_;
        treasury = treasury_;
        backupWallet = backupWallet_;
        operator = operator_;
        factory = factory_;

        emit OwnerTransferred(address(0), owner_);
        emit TreasuryBackupCommitted(treasury_, backupWallet_);
        emit OperatorChangeCommitted(operator_);
    }

    // ---------------------------------------------------------------------
    // Destination allowlist: additions are timelocked, removal is instant
    // ---------------------------------------------------------------------

    function proposeDestination(address destination) external onlyOwner {
        if (destination == address(0)) revert ZeroAddress();
        if (allowedDestination[destination]) revert DestinationAlreadyAllowed();
        uint64 executableAt = uint64(block.timestamp) + DESTINATION_TIMELOCK;
        pendingDestination[destination] = PendingDestination(executableAt, true);
        emit DestinationProposed(destination, executableAt);
    }

    function commitDestination(address destination) external onlyOwner {
        PendingDestination memory p = pendingDestination[destination];
        if (!p.exists) revert NoPendingChange();
        if (block.timestamp < p.executableAt) revert TimelockNotElapsed(p.executableAt);
        delete pendingDestination[destination];
        allowedDestination[destination] = true;
        emit DestinationAdded(destination);
    }

    function cancelPendingDestination(address destination) external onlyOwner {
        if (!pendingDestination[destination].exists) revert NoPendingChange();
        delete pendingDestination[destination];
        emit DestinationProposalCanceled(destination);
    }

    /// @notice Instant, no timelock — deliberate. An emergency response must
    ///         never wait 24 hours to cut off a destination.
    function removeDestination(address destination) external onlyOwner {
        allowedDestination[destination] = false;
        delete pendingDestination[destination];
        emit DestinationRemoved(destination);
    }

    // ---------------------------------------------------------------------
    // Treasury / backup — highest-value destinations, same 24h timelock
    // ---------------------------------------------------------------------

    function proposeDestinations(address treasury_, address backupWallet_) external onlyOwner {
        if (treasury_ == address(0) || backupWallet_ == address(0)) revert ZeroAddress();
        uint64 executableAt = uint64(block.timestamp) + DESTINATION_TIMELOCK;
        pendingTreasuryBackup = PendingTreasuryBackup(treasury_, backupWallet_, executableAt, true);
        emit TreasuryBackupProposed(treasury_, backupWallet_, executableAt);
    }

    function cancelPendingDestinations() external onlyOwner {
        if (!pendingTreasuryBackup.exists) revert NoPendingChange();
        delete pendingTreasuryBackup;
        emit TreasuryBackupProposalCanceled();
    }

    /// @dev Emits {TreasuryBackupCommitted} which the off-chain consolidation
    ///      engine watches to invalidate and re-propose any pending recovery
    ///      whose snapshot destination no longer matches. On-chain,
    ///      {ZeroRiskVault-executeRecovery} independently re-checks the
    ///      snapshot against the live `backupWallet` at execution time, so
    ///      correctness never depends on the off-chain watcher noticing.
    function commitDestinations() external onlyOwner {
        PendingTreasuryBackup memory p = pendingTreasuryBackup;
        if (!p.exists) revert NoPendingChange();
        if (block.timestamp < p.executableAt) revert TimelockNotElapsed(p.executableAt);
        treasury = p.treasury;
        backupWallet = p.backupWallet;
        delete pendingTreasuryBackup;
        emit TreasuryBackupCommitted(p.treasury, p.backupWallet);
    }

    function hasPendingDestinationChange() external view returns (bool) {
        return pendingTreasuryBackup.exists;
    }

    // ---------------------------------------------------------------------
    // Operator — rotation is timelocked, revocation is instant
    // ---------------------------------------------------------------------

    function proposeOperator(address operator_) external onlyOwner {
        if (operator_ == address(0)) revert ZeroAddress();
        uint64 executableAt = uint64(block.timestamp) + OPERATOR_TIMELOCK;
        pendingOperatorChange = PendingOperator(operator_, executableAt, true);
        emit OperatorChangeProposed(operator_, executableAt);
    }

    function cancelPendingOperator() external onlyOwner {
        if (!pendingOperatorChange.exists) revert NoPendingChange();
        delete pendingOperatorChange;
        emit OperatorChangeProposalCanceled();
    }

    function commitOperator() external onlyOwner {
        PendingOperator memory p = pendingOperatorChange;
        if (!p.exists) revert NoPendingChange();
        if (block.timestamp < p.executableAt) revert TimelockNotElapsed(p.executableAt);
        operator = p.operator;
        delete pendingOperatorChange;
        emit OperatorChangeCommitted(p.operator);
    }

    /// @notice Instant, no timelock, callable at any time including while a
    ///         rotation is pending. The customer's single fastest lever to
    ///         cut off automation entirely.
    function revokeOperator() external onlyOwner {
        emit OperatorRevoked(operator);
        operator = address(0);
        delete pendingOperatorChange;
    }

    // ---------------------------------------------------------------------
    // Owner transfer — no timelock. `owner` already holds ultimate authority
    // via ownerWithdraw; gating this setter further would be theatre, not
    // safety. Enterprise customers should make `owner` a Safe multisig.
    // ---------------------------------------------------------------------

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnerTransferred(owner, newOwner);
        owner = newOwner;
    }

    // ---------------------------------------------------------------------
    // Supported token registry — allowlist, never auto-discovered
    // ---------------------------------------------------------------------

    function setSupportedToken(address token, bool supported) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        supportedToken[token] = supported;
        emit TokenSupportUpdated(token, supported);
    }

    function setSwapEnabled(bool enabled) external onlyOwner {
        swapEnabled = enabled;
        emit SwapEnabledSet(enabled);
    }

    // ---------------------------------------------------------------------
    // Views used by vaults
    // ---------------------------------------------------------------------

    /// @notice True if `to` may receive a sweep/recovery/swap payout: the
    ///         treasury, the backup wallet, or an address the owner
    ///         explicitly allowlisted. Does not cover sibling vaults — see
    ///         {isSiblingVault}.
    function isAllowedDestination(address to) public view returns (bool) {
        if (to == treasury || to == backupWallet) return true;
        return allowedDestination[to];
    }

    /// @notice True if `to` is the deterministic address of a vault under
    ///         this exact policy at `index`. O(1): no enumeration, no
    ///         per-vault allowlist entry required. Lets the consolidation
    ///         engine sweep into a brand-new weekly/monthly vault without a
    ///         24h round trip, while still cryptographically confining the
    ///         operator to this policy's own vault tree — `index` alone
    ///         cannot forge an address belonging to a different policy.
    function isSiblingVault(address to, uint256 index) external view returns (bool) {
        return factory.computeVaultAddress(address(this), index) == to;
    }
}

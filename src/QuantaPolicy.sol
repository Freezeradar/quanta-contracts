// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {IQuantaVault} from "./interfaces/IQuantaVault.sol";
import {IQuantaVaultFactory} from "./interfaces/IQuantaVaultFactory.sol";

/// @title QuantaPolicy
/// @notice Per-tenant custody policy. Vaults hold no state of their own and
///         always defer to this contract for authorization decisions.
/// @dev Non-upgradeable, one instance per Quanta tenant per chain, created
///      and initialized in one transaction by {QuantaVaultFactory}. The core asymmetry: destination ADDITIONS and operator
///      ROTATION are timelocked (24h) because they are how an attacker would
///      try to redirect future sweeps; destination REMOVAL and operator
///      REVOCATION are instant, with no timelock, because in an incident a
///      delay is the danger, not the safeguard.
///
///      `owner` holds ultimate, un-timelocked authority via
///      {QuantaVault-ownerWithdraw} — this contract cannot and does not
///      try to add a delay there. Enterprise tenants should set `owner` to a
///      Safe multisig, not rely on this contract to gate that key.
contract QuantaPolicy {
    uint64 public constant DESTINATION_TIMELOCK = 24 hours;
    uint64 public constant OPERATOR_TIMELOCK = 24 hours;

    address public owner;
    address public pendingOwner;
    address public treasury;
    address public backupWallet;
    address public operator;
    bool public swapEnabled;

    IQuantaVaultFactory public immutable factory;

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

    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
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
    error NotPendingOwner();
    error ZeroAddress();
    error NoPendingChange();
    error TimelockNotElapsed(uint64 executableAt);
    error DestinationAlreadyAllowed();
    error NotFactory();
    error AlreadyInitialized();
    error OperatorCannotHoldFunds();
    error BackupIsOwner();
    error NothingToWithdraw(uint256 index, address token);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @dev Runs once, for the implementation every policy points to. `factory`
    ///      is immutable, so all policies share it. The implementation itself is
    ///      never initialized and only the factory could do so.
    constructor(IQuantaVaultFactory factory_) {
        if (address(factory_) == address(0)) revert ZeroAddress();
        factory = factory_;
    }

    function initialize(
        address owner_,
        address treasury_,
        address backupWallet_,
        address operator_,
        address[] calldata supportedTokens_
    ) external {
        if (msg.sender != address(factory)) revert NotFactory();
        if (owner != address(0)) revert AlreadyInitialized();
        if (owner_ == address(0) || treasury_ == address(0) || backupWallet_ == address(0) || operator_ == address(0))
        {
            revert ZeroAddress();
        }
        // Recovery exists for a lost owner key; the same key twice is none.
        if (backupWallet_ == owner_) revert BackupIsOwner();
        _requireNotOperator(operator_, owner_);
        _requireNotOperator(operator_, treasury_);
        _requireNotOperator(operator_, backupWallet_);

        owner = owner_;
        treasury = treasury_;
        backupWallet = backupWallet_;
        operator = operator_;
        emit OwnerTransferred(address(0), owner_);
        emit TreasuryBackupCommitted(treasury_, backupWallet_);
        emit OperatorChangeCommitted(operator_);

        for (uint256 i = 0; i < supportedTokens_.length; i++) {
            _setSupportedToken(supportedTokens_[i], true);
        }
    }

    /// @dev What "FreezeRadar never holds your funds" means in code: the
    ///      automation key can never be the owner or a place money goes to.
    function _requireNotOperator(address operator_, address wallet) private pure {
        if (operator_ == wallet) revert OperatorCannotHoldFunds();
    }

    function _requireOperatorHoldsNothing(address operator_) private view {
        _requireNotOperator(operator_, owner);
        _requireNotOperator(operator_, treasury);
        _requireNotOperator(operator_, backupWallet);
        if (allowedDestination[operator_]) revert OperatorCannotHoldFunds();
    }

    // ---------------------------------------------------------------------
    // Owner exit across many vaults in one transaction
    // ---------------------------------------------------------------------

    struct Withdrawal {
        uint256 index;
        /// @dev address(0) for the native coin.
        address token;
        address to;
        /// @dev 0 takes everything the vault has of it.
        uint256 amount;
    }

    /// @notice Takes money out of any number of vaults with one signature,
    ///         deploying the ones that do not exist yet. Used to return a payment
    ///         to its sender, and to leave with everything at once.
    /// @dev All or nothing: if one token refuses (its issuer froze that vault),
    ///      leave that entry out. The other vaults are not affected by it.
    function withdrawFromVaults(Withdrawal[] calldata withdrawals) external onlyOwner {
        for (uint256 i = 0; i < withdrawals.length; i++) {
            Withdrawal calldata w = withdrawals[i];
            IQuantaVault vault = IQuantaVault(factory.deployVault(address(this), w.index));
            bool native = w.token == address(0);
            uint256 amount = w.amount;
            if (amount == 0) amount = native ? address(vault).balance : IERC20(w.token).balanceOf(address(vault));
            if (amount == 0) revert NothingToWithdraw(w.index, w.token);
            if (native) vault.ownerWithdrawNative(w.to, amount);
            else vault.ownerWithdraw(w.token, w.to, amount);
        }
    }

    // ---------------------------------------------------------------------
    // Destination allowlist: additions are timelocked, removal is instant
    // ---------------------------------------------------------------------

    function proposeDestination(address destination) external onlyOwner {
        if (destination == address(0)) revert ZeroAddress();
        if (allowedDestination[destination]) revert DestinationAlreadyAllowed();
        _requireNotOperator(operator, destination);
        uint64 executableAt = uint64(block.timestamp) + DESTINATION_TIMELOCK;
        pendingDestination[destination] = PendingDestination(executableAt, true);
        emit DestinationProposed(destination, executableAt);
    }

    function commitDestination(address destination) external onlyOwner {
        PendingDestination memory p = pendingDestination[destination];
        if (!p.exists) revert NoPendingChange();
        if (block.timestamp < p.executableAt) revert TimelockNotElapsed(p.executableAt);
        _requireNotOperator(operator, destination);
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
        _requireNotOperator(operator, treasury_);
        _requireNotOperator(operator, backupWallet_);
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
    ///      {QuantaVault-executeRecovery} independently re-checks the
    ///      snapshot against the live `backupWallet` at execution time, so
    ///      correctness never depends on the off-chain watcher noticing.
    function commitDestinations() external onlyOwner {
        PendingTreasuryBackup memory p = pendingTreasuryBackup;
        if (!p.exists) revert NoPendingChange();
        if (block.timestamp < p.executableAt) revert TimelockNotElapsed(p.executableAt);
        _requireNotOperator(operator, p.treasury); // the operator may have changed since
        _requireNotOperator(operator, p.backupWallet);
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
        _requireOperatorHoldsNothing(operator_);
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
        _requireOperatorHoldsNothing(p.operator); // the wallets may have changed since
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
    // via ownerWithdraw; a delay here would be theatre, not safety. It is
    // two-step because a typo is not an attack: with one step, a wrong
    // address would permanently give away every vault under this policy.
    // Enterprise customers should make `owner` a Safe multisig.
    // ---------------------------------------------------------------------

    /// @notice Starts a transfer. Pass `address(0)` to cancel a pending one.

    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        _requireNotOperator(operator, msg.sender);
        emit OwnerTransferred(owner, msg.sender);
        owner = msg.sender;
        delete pendingOwner;
    }

    // ---------------------------------------------------------------------
    // Supported token registry — allowlist, never auto-discovered
    // ---------------------------------------------------------------------

    function setSupportedToken(address token, bool supported) external onlyOwner {
        _setSupportedToken(token, supported);
    }

    function _setSupportedToken(address token, bool supported) private {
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

    /// @notice True if `to` may receive a sweep or swap payout: the treasury,
    ///         or an address the owner explicitly allowlisted. Does not cover
    ///         sibling vaults — see {isSiblingVault}.
    /// @dev The backup wallet is deliberately NOT included. It is reached only
    ///      through recovery, with its 48h in which the owner can cancel. If
    ///      the operator could sweep to it directly, a stolen operator key plus
    ///      a stolen backup key would empty every vault at once.
    function isAllowedDestination(address to) public view returns (bool) {
        if (to == treasury) return true;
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

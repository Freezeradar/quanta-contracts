// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {IQuantaVault} from "./interfaces/IQuantaVault.sol";
import {IQuantaVaultFactory} from "./interfaces/IQuantaVaultFactory.sol";

/// @title QuantaPolicy
/// @notice The rules of one customer on one chain: who may move money and where
///         it may go. Vaults keep no settings and ask this contract every time.
/// @dev Created and initialized in one transaction by {QuantaVaultFactory}. Not
///      upgradeable. Adding a destination or changing the operator takes 24
///      hours, because that is how a thief would redirect money. Removing a
///      destination or revoking the operator works at once.
///
///      The owner is not limited by any of this ({QuantaVault-ownerWithdraw}).
///      Companies should use a Safe multisig as owner.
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

    /// @dev Runs once, for the implementation that all policies share. The
    ///      implementation itself is never initialized.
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
        // The backup is there for a lost owner key, so it must be another key.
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

    /// @dev The operator can never be the owner or a place money goes to.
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
    // Withdraw from many vaults at once
    // ---------------------------------------------------------------------

    struct Withdrawal {
        uint256 index;
        /// @dev address(0) for the native coin.
        address token;
        address to;
        /// @dev 0 takes everything the vault has of it.
        uint256 amount;
    }

    /// @notice Withdraws from any number of vaults in one transaction and
    ///         deploys the ones that do not exist yet.
    /// @dev All or nothing. If a token issuer has frozen one of the vaults,
    ///      leave that entry out.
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
    // Allowed destinations: adding takes 24 hours, removing is instant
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

    /// @notice Works at once, so a bad destination can be cut off immediately.
    function removeDestination(address destination) external onlyOwner {
        allowedDestination[destination] = false;
        delete pendingDestination[destination];
        emit DestinationRemoved(destination);
    }

    // ---------------------------------------------------------------------
    // Treasury and backup wallet: same 24 hours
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

    /// @dev A pending recovery to the old backup wallet stops working after
    ///      this: {QuantaVault-executeRecovery} compares the two.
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
    // Operator: changing takes 24 hours, revoking is instant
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

    /// @notice Stops all automation at once. Also drops a pending change.
    function revokeOperator() external onlyOwner {
        emit OperatorRevoked(operator);
        operator = address(0);
        delete pendingOperatorChange;
    }

    // ---------------------------------------------------------------------
    // Ownership: two steps, so a mistyped address cannot lose the vaults. No
    // waiting time, because the owner can withdraw everything anyway.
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
    // Tokens the operator may collect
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
    // Checks used by the vaults
    // ---------------------------------------------------------------------

    /// @notice True for the treasury and for addresses the owner has allowed.
    /// @dev The backup wallet is not included. It is only paid through
    ///      recovery, where the owner has 48 hours to cancel. Otherwise a stolen
    ///      operator key and a stolen backup key could empty every vault.
    function isAllowedDestination(address to) public view returns (bool) {
        if (to == treasury) return true;
        return allowedDestination[to];
    }

    /// @notice True if `to` is the vault with this `index` under this policy.
    ///         This is how money moves into a new weekly vault without waiting
    ///         24 hours for a new destination.
    function isSiblingVault(address to, uint256 index) external view returns (bool) {
        return factory.computeVaultAddress(address(this), index) == to;
    }
}

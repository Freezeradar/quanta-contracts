// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "openzeppelin-contracts/utils/Address.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/utils/ReentrancyGuard.sol";
import {IQuantaPolicy} from "./interfaces/IQuantaPolicy.sol";
import {IGPv2Settlement} from "./interfaces/IGPv2Settlement.sol";
import {GPv2Order} from "./libraries/GPv2Order.sol";
import {VaultClone} from "./libraries/VaultClone.sol";

/// @title QuantaVault
/// @notice Holds the money of one deposit, weekly or monthly address. It has no
///         settings of its own; who may do what is decided by {QuantaPolicy}.
/// @dev Runs behind a minimal proxy ({VaultClone}) that carries `policy` and
///      `vaultIndex` in its code. No initializer, no admin, no upgrade.
///
///      Two rules must always hold:
///      1. The operator can only send money where the owner has allowed it.
///      2. The owner can always withdraw everything. Only the issuer of a token
///         can prevent that, inside its own contract.
contract QuantaVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice CoW Protocol, same address on every chain it supports. On other
    ///         chains there is no code here and {authorizeSwap} reverts.
    address public constant GPV2_SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
    address public constant GPV2_VAULT_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;

    uint32 public constant MAX_ORDER_TTL = 30 minutes;
    uint64 public constant RECOVERY_TIMELOCK = 48 hours;

    /// @dev Used to refuse calls that do not come through a proxy.
    address private immutable IMPLEMENTATION = address(this);

    struct PendingRecovery {
        address destination;
        uint64 executableAt;
        bool exists;
    }

    /// @dev By token; address(0) is the native coin.
    mapping(address token => PendingRecovery) public pendingRecovery;

    /// @dev CoW orders signed by this vault, by order UID.
    mapping(bytes orderUid => bool authorized) public authorizedOrder;

    event Swept(address indexed token, address indexed to, uint256 amount, uint256 siblingIndex);
    event NativeSwept(address indexed to, uint256 amount, uint256 siblingIndex);
    event OwnerWithdrawal(address indexed token, address indexed to, uint256 amount);
    event NativeOwnerWithdrawal(address indexed to, uint256 amount);
    event OwnerExecuted(address indexed target, uint256 value, bytes data);
    event RecoveryProposed(address indexed token, address indexed destination, uint64 executableAt);
    event RecoveryCanceled(address indexed token);
    event RecoveryExecuted(address indexed token, address indexed destination, uint256 amount);
    event SwapAuthorized(
        bytes orderUid,
        address indexed sellToken,
        address indexed buyToken,
        uint256 sellAmount,
        uint256 minBuyAmount,
        address indexed receiver,
        uint32 validTo
    );
    event SwapApprovalRevoked(address indexed token);

    error NotOperator();
    error NotOwner();
    error NotOwnerOrOperator();
    error DestinationNotAllowed(address to);
    error TokenNotSupported(address token);
    error ZeroBalance();
    error NativeTransferFailed(address to);
    error NoPendingRecovery();
    error RecoveryTimelockNotElapsed(uint64 executableAt);
    error RecoveryDestinationChanged();
    error SwapDisabled();
    error OrderTtlTooLong();
    error OrderAlreadyExpired();
    error ZeroAmount();
    error ZeroAddress();
    error TokenTransferFailed(address token, address to);
    error NotRecoveryProposer();
    error RecoveryAlreadyPending(uint64 executableAt);
    error NotAVault();

    modifier onlyOperator() {
        if (msg.sender != policy().operator()) revert NotOperator();
        _;
    }

    /// @dev The policy counts as the owner. It only calls a vault from
    ///      {QuantaPolicy-withdrawFromVaults}, which is for the owner alone.
    modifier onlyOwner() {
        IQuantaPolicy policy_ = policy();
        if (msg.sender != policy_.owner() && msg.sender != address(policy_)) revert NotOwner();
        _;
    }

    function policy() public view returns (IQuantaPolicy) {
        (address policy_,) = _args();
        return IQuantaPolicy(policy_);
    }

    function vaultIndex() public view returns (uint256 index) {
        (, index) = _args();
    }

    function _args() private view returns (address, uint256) {
        if (address(this) == IMPLEMENTATION) revert NotAVault();
        return VaultClone.args();
    }

    // There is no receive function: the proxy itself accepts coins.

    // ---------------------------------------------------------------------
    // Sweep: the operator collects the full balance. It may only go to the
    // treasury, an allowed address or another vault of the same policy.
    // ---------------------------------------------------------------------

    function sweep(address token, address to, uint256 siblingIndex) external nonReentrant onlyOperator {
        _checkDestination(to, siblingIndex);
        if (!policy().supportedToken(token)) revert TokenNotSupported(token);

        uint256 amount = IERC20(token).balanceOf(address(this));
        if (amount == 0) revert ZeroBalance();

        _transferToken(token, to, amount);
        emit Swept(token, to, amount, siblingIndex);
    }

    function sweepNative(address to, uint256 siblingIndex) external nonReentrant onlyOperator {
        _checkDestination(to, siblingIndex);

        uint256 amount = address(this).balance;
        if (amount == 0) revert ZeroBalance();

        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed(to);
        emit NativeSwept(to, amount, siblingIndex);
    }

    function _checkDestination(address to, uint256 siblingIndex) internal view {
        if (policy().isAllowedDestination(to)) return;
        if (policy().isSiblingVault(to, siblingIndex)) return;
        revert DestinationNotAllowed(to);
    }

    /// @dev Every token transfer goes through here. It checks the balance and
    ///      not the return value: USDT on TRON
    ///      (TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t) returns false on success, and
    ///      some older tokens return nothing. With SafeERC20 that USDT could
    ///      never leave the vault.
    function _transferToken(address token, address to, uint256 amount) private {
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        Address.functionCall(token, abi.encodeCall(IERC20.transfer, (to, amount)));
        if (IERC20(token).balanceOf(address(this)) + amount > balanceBefore) revert TokenTransferFailed(token, to);
    }

    // ---------------------------------------------------------------------
    // Owner withdrawal: to any address, at any time. Whoever has the owner key
    // has the money, so companies should use a Safe multisig as owner.
    // ---------------------------------------------------------------------

    function ownerWithdraw(address token, address to, uint256 amount) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        _transferToken(token, to, amount);
        emit OwnerWithdrawal(token, to, amount);
    }

    function ownerWithdrawNative(address to, uint256 amount) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed(to);
        emit NativeOwnerWithdrawal(to, amount);
    }

    /// @notice Lets the owner make any call from this vault, for example to
    ///         move an NFT, claim an airdrop or handle an unusual token.
    function ownerExecute(address target, uint256 value, bytes calldata data)
        external
        nonReentrant
        onlyOwner
        returns (bytes memory result)
    {
        result = data.length == 0 ? _sendValue(target, value) : Address.functionCallWithValue(target, data, value);
        emit OwnerExecuted(target, value, data);
    }

    function _sendValue(address to, uint256 value) private returns (bytes memory) {
        (bool ok,) = to.call{value: value}("");
        if (!ok) revert NativeTransferFailed(to);
        return "";
    }

    // ---------------------------------------------------------------------
    // Recovery, for a lost owner key: the operator or the backup wallet starts
    // it, the owner has 48 hours to cancel, and the money can only go to the
    // backup wallet. The destination is stored at the start and compared again
    // at the end, so changing the backup wallet stops a running recovery.
    // ---------------------------------------------------------------------

    /// @notice The backup wallet can start this without the operator, so it also
    ///         works when FreezeRadar is gone.
    /// @dev A running recovery cannot be started again for the same wallet.
    ///      Otherwise a stolen operator key could restart the 48 hours forever.
    function proposeRecovery(address token) external {
        address destination = policy().backupWallet();
        if (msg.sender != policy().operator() && msg.sender != destination) revert NotRecoveryProposer();
        PendingRecovery memory p = pendingRecovery[token];
        if (p.exists && p.destination == destination) revert RecoveryAlreadyPending(p.executableAt);
        uint64 executableAt = uint64(block.timestamp) + RECOVERY_TIMELOCK;
        pendingRecovery[token] = PendingRecovery(destination, executableAt, true);
        emit RecoveryProposed(token, destination, executableAt);
    }

    function cancelRecovery(address token) external onlyOwner {
        if (!pendingRecovery[token].exists) revert NoPendingRecovery();
        delete pendingRecovery[token];
        emit RecoveryCanceled(token);
    }

    function executeRecovery(address token) external nonReentrant {
        PendingRecovery memory p = pendingRecovery[token];
        if (!p.exists) revert NoPendingRecovery();
        if (block.timestamp < p.executableAt) revert RecoveryTimelockNotElapsed(p.executableAt);
        if (p.destination != policy().backupWallet()) revert RecoveryDestinationChanged();

        delete pendingRecovery[token];

        uint256 amount;
        if (token == address(0)) {
            amount = address(this).balance;
            if (amount == 0) revert ZeroBalance();
            (bool ok,) = p.destination.call{value: amount}("");
            if (!ok) revert NativeTransferFailed(p.destination);
        } else {
            amount = IERC20(token).balanceOf(address(this));
            if (amount == 0) revert ZeroBalance();
            _transferToken(token, p.destination, amount);
        }

        emit RecoveryExecuted(token, p.destination, amount);
    }

    // ---------------------------------------------------------------------
    // Swaps through CoW Protocol. Off unless the owner enables them. Both
    // tokens must be supported, the receiver must be an allowed destination,
    // the order expires within 30 minutes and cannot be filled in parts.
    // ---------------------------------------------------------------------

    struct SwapConstraints {
        address sellToken;
        address buyToken;
        uint256 sellAmount;
        uint256 minBuyAmount;
        address receiver;
        uint32 validTo;
    }

    function authorizeSwap(SwapConstraints calldata c)
        external
        nonReentrant
        onlyOperator
        returns (bytes memory orderUid)
    {
        if (!policy().swapEnabled()) revert SwapDisabled();
        if (!policy().supportedToken(c.sellToken)) revert TokenNotSupported(c.sellToken);
        if (!policy().supportedToken(c.buyToken)) revert TokenNotSupported(c.buyToken);
        if (!policy().isAllowedDestination(c.receiver)) revert DestinationNotAllowed(c.receiver);
        if (c.sellAmount == 0 || c.minBuyAmount == 0) revert ZeroAmount();
        if (c.validTo <= block.timestamp) revert OrderAlreadyExpired();
        if (c.validTo > block.timestamp + MAX_ORDER_TTL) revert OrderTtlTooLong();

        GPv2Order.Data memory order = GPv2Order.Data({
            sellToken: IERC20(c.sellToken),
            buyToken: IERC20(c.buyToken),
            receiver: c.receiver,
            sellAmount: c.sellAmount,
            buyAmount: c.minBuyAmount,
            validTo: c.validTo,
            appData: bytes32(0),
            feeAmount: 0,
            kind: GPv2Order.KIND_SELL,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });

        bytes32 domainSeparator = IGPv2Settlement(GPV2_SETTLEMENT).domainSeparator();
        bytes32 orderDigest = GPv2Order.hash(order, domainSeparator);
        orderUid = GPv2Order.packOrderUidParams(orderDigest, address(this), c.validTo);

        // Replaces what is left of an earlier approval.
        IERC20(c.sellToken).forceApprove(GPV2_VAULT_RELAYER, 0);
        IERC20(c.sellToken).forceApprove(GPV2_VAULT_RELAYER, c.sellAmount);

        authorizedOrder[orderUid] = true;
        emit SwapAuthorized(orderUid, c.sellToken, c.buyToken, c.sellAmount, c.minBuyAmount, c.receiver, c.validTo);

        IGPv2Settlement(GPV2_SETTLEMENT).setPreSignature(orderUid, true);
    }

    /// @notice Removes the approval of the CoW relayer for `token`.
    function revokeSwapApproval(address token) external {
        if (msg.sender != policy().owner() && msg.sender != policy().operator()) revert NotOwnerOrOperator();
        IERC20(token).forceApprove(GPV2_VAULT_RELAYER, 0);
        emit SwapApprovalRevoked(token);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/utils/ReentrancyGuard.sol";
import {IZeroRiskPolicy} from "./interfaces/IZeroRiskPolicy.sol";
import {IGPv2Settlement} from "./interfaces/IGPv2Settlement.sol";
import {GPv2Order} from "./libraries/GPv2Order.sol";

/// @title ZeroRiskVault
/// @notice One instance per deposit/weekly/monthly address, deployed lazily
///         via CREATE2 by {ZeroRiskVaultFactory}. Holds no local
///         configuration of its own — every authorization decision defers to
///         {IZeroRiskPolicy}, so a vault's behavior is entirely determined by
///         its policy and can be reasoned about (and audited) once.
/// @dev Immutable, non-upgradeable. `policy` and `vaultIndex` are set once in
///      the constructor as real Solidity `immutable`s — this is a plain
///      CREATE2-deployed contract, not a delegatecall proxy. That costs a
///      little more deploy gas than an EIP-1167 clone, but removes an entire
///      class of delegatecall/storage-collision bugs from the audit surface,
///      which matters far more than the gas given deploys are lazy
///      (one-time, on first sweep) rather than per-address.
///
///      Security invariant this contract exists to prove: no function here
///      lets the operator move funds to a destination the policy owner did
///      not authorize. `ownerWithdraw*` is the sole, deliberate exception —
///      see its NatSpec.
contract ZeroRiskVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice CoW Protocol GPv2Settlement — identical address on every EVM
    ///         network CoW is deployed to (deterministic CREATE2 by CoW
    ///         themselves). No-op on chains without CoW: a high-level call to
    ///         an address with no code reverts, so {authorizeSwap} simply
    ///         fails closed there rather than misbehaving.
    address public constant GPV2_SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
    address public constant GPV2_VAULT_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;

    uint32 public constant MAX_ORDER_TTL = 30 minutes;
    uint64 public constant RECOVERY_TIMELOCK = 48 hours;

    IZeroRiskPolicy public immutable policy;
    uint256 public immutable vaultIndex;

    struct PendingRecovery {
        address destination;
        uint64 executableAt;
        bool exists;
    }

    /// @dev Keyed by token address; `address(0)` represents the native asset.
    mapping(address token => PendingRecovery) public pendingRecovery;

    /// @dev Local record of swap terms this vault has presigned, keyed by
    ///      the CoW order UID we ourselves derived from those terms.
    mapping(bytes orderUid => bool authorized) public authorizedOrder;

    event Swept(address indexed token, address indexed to, uint256 amount, uint256 siblingIndex);
    event NativeSwept(address indexed to, uint256 amount, uint256 siblingIndex);
    event OwnerWithdrawal(address indexed token, address indexed to, uint256 amount);
    event NativeOwnerWithdrawal(address indexed to, uint256 amount);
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

    modifier onlyOperator() {
        if (msg.sender != policy.operator()) revert NotOperator();
        _;
    }

    modifier onlyOwner() {
        if (msg.sender != policy.owner()) revert NotOwner();
        _;
    }

    constructor(IZeroRiskPolicy policy_, uint256 vaultIndex_) {
        policy = policy_;
        vaultIndex = vaultIndex_;
    }

    receive() external payable {}

    // ---------------------------------------------------------------------
    // Sweep — operator-triggered, full balance, destination is never a
    // free parameter: it must be the treasury, the backup wallet, an
    // explicitly allowlisted address, or a sibling vault under this same
    // policy.
    // ---------------------------------------------------------------------

    function sweep(address token, address to, uint256 siblingIndex) external nonReentrant onlyOperator {
        _checkDestination(to, siblingIndex);
        if (!policy.supportedToken(token)) revert TokenNotSupported(token);

        uint256 amount = IERC20(token).balanceOf(address(this));
        if (amount == 0) revert ZeroBalance();

        IERC20(token).safeTransfer(to, amount);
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
        if (policy.isAllowedDestination(to)) return;
        if (policy.isSiblingVault(to, siblingIndex)) return;
        revert DestinationNotAllowed(to);
    }

    // ---------------------------------------------------------------------
    // Owner withdrawal — deliberately unrestricted destination. This is the
    // customer's own money and their own key; the policy owner is the
    // ultimate authority the whole system defers to. A compromised owner key
    // can call this and no on-chain mechanism here can or should stop it —
    // see the plan's threat model for why enterprise tenants should make
    // `owner` a Safe multisig rather than an EOA.
    // ---------------------------------------------------------------------

    function ownerWithdraw(address token, address to, uint256 amount) external nonReentrant onlyOwner {
        if (amount == 0) revert ZeroAmount();
        IERC20(token).safeTransfer(to, amount);
        emit OwnerWithdrawal(token, to, amount);
    }

    function ownerWithdrawNative(address to, uint256 amount) external nonReentrant onlyOwner {
        if (amount == 0) revert ZeroAmount();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed(to);
        emit NativeOwnerWithdrawal(to, amount);
    }

    // ---------------------------------------------------------------------
    // Recovery — operator proposes, owner can veto, destination is
    // snapshotted at proposal time AND re-checked at execution time. Either
    // protection alone leaves a boundary case open: a snapshot alone would
    // execute to a backup wallet the owner has since deliberately changed
    // away from (if the vault forgot to re-check); a live-read alone is
    // vulnerable to the backup changing in the window between proposal and
    // execution without the change being intentional for this recovery.
    // Both together close both cases.
    // ---------------------------------------------------------------------

    function proposeRecovery(address token) external onlyOperator {
        address destination = policy.backupWallet();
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
        if (p.destination != policy.backupWallet()) revert RecoveryDestinationChanged();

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
            IERC20(token).safeTransfer(p.destination, amount);
        }

        emit RecoveryExecuted(token, p.destination, amount);
    }

    // ---------------------------------------------------------------------
    // CoW Protocol swap authorization — same-chain only, feature-flagged per
    // policy, and constrained so that even a fully compromised operator
    // cannot turn a swap into an arbitrary withdrawal: sell/buy token must
    // both be on the supported registry, the receiver must be an address the
    // policy already allows, the order must expire quickly, and partial
    // fills are rejected outright. See the plan's CoW security design
    // section for the full threat rationale.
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
        if (!policy.swapEnabled()) revert SwapDisabled();
        if (!policy.supportedToken(c.sellToken)) revert TokenNotSupported(c.sellToken);
        if (!policy.supportedToken(c.buyToken)) revert TokenNotSupported(c.buyToken);
        if (!policy.isAllowedDestination(c.receiver)) revert DestinationNotAllowed(c.receiver);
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

        // Reset-then-set: never leave a stale non-zero approval sitting on
        // the relayer between orders.
        IERC20(c.sellToken).forceApprove(GPV2_VAULT_RELAYER, 0);
        IERC20(c.sellToken).forceApprove(GPV2_VAULT_RELAYER, c.sellAmount);

        authorizedOrder[orderUid] = true;
        emit SwapAuthorized(orderUid, c.sellToken, c.buyToken, c.sellAmount, c.minBuyAmount, c.receiver, c.validTo);

        IGPv2Settlement(GPV2_SETTLEMENT).setPreSignature(orderUid, true);
    }

    /// @notice Zeroes any lingering relayer approval for `token`. Callable by
    ///         owner or operator — cleanup is not a privileged action, unlike
    ///         granting the approval in the first place.
    function revokeSwapApproval(address token) external {
        if (msg.sender != policy.owner() && msg.sender != policy.operator()) revert NotOwnerOrOperator();
        IERC20(token).forceApprove(GPV2_VAULT_RELAYER, 0);
        emit SwapApprovalRevoked(token);
    }
}

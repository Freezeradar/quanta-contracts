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
/// @notice One instance per deposit/weekly/monthly address, deployed lazily
///         via CREATE2 by {QuantaVaultFactory}. Holds no configuration of
///         its own: every authorization decision defers to
///         {IQuantaPolicy}, so a vault's behavior is entirely determined by
///         its policy and can be reasoned about (and audited) once.
/// @dev Non-upgradeable. This code runs behind a minimal proxy ({VaultClone})
///      whose `policy` and `vaultIndex` are part of the proxy's own code: there
///      is no initializer, no admin and no way to point it elsewhere.
///
///      Two invariants this contract exists to prove:
///      1. The operator can never move funds to a destination the policy owner
///         did not authorize.
///      2. The owner can always take everything out. No timelock, no flag, no
///         pause and nothing FreezeRadar thinks about where the money came from
///         is ever consulted by an owner function. The only party that can stop
///         an owner is the issuer of a token, inside that token's own contract.
contract QuantaVault is ReentrancyGuard {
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

    /// @dev The implementation itself. Calls that do not come through a proxy
    ///      have no policy to answer to, so they are refused.
    address private immutable IMPLEMENTATION = address(this);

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

    /// @dev The policy itself counts as the owner: it only ever calls here from
    ///      {QuantaPolicy-withdrawFromVaults}, which only the owner can call.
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

    // Coins are accepted by the proxy itself, before any of this code runs.

    // ---------------------------------------------------------------------
    // Sweep — operator-triggered, full balance, destination is never a
    // free parameter: it must be the treasury, an
    // explicitly allowlisted address, or a sibling vault under this same
    // policy.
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

    /// @dev Every token exit goes through here. It deliberately does NOT look
    ///      at `transfer`'s return value: TRON mainnet USDT
    ///      (TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t) declares `returns (bool)`
    ///      but returns FALSE on success, so SafeERC20.safeTransfer reverts
    ///      on it and would lock that balance in this immutable contract
    ///      forever. Older tokens return nothing at all. What all of them
    ///      agree on is the balance, so that is what is checked: this vault
    ///      must be down by at least `amount`, or the call reverts.
    function _transferToken(address token, address to, uint256 amount) private {
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        Address.functionCall(token, abi.encodeCall(IERC20.transfer, (to, amount)));
        if (IERC20(token).balanceOf(address(this)) + amount > balanceBefore) revert TokenTransferFailed(token, to);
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

    /// @notice Any call the owner wants this vault to make. The way out for
    ///         whatever the two functions above cannot move: an NFT, a token
    ///         with unusual rules, an airdrop that has to be claimed.
    /// @dev Gives the owner no power over funds they did not already have, and
    ///      gives nobody else anything.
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
    // Recovery — operator or backup wallet proposes, owner can veto,
    // destination is
    // snapshotted at proposal time AND re-checked at execution time. Either
    // protection alone leaves a boundary case open: a snapshot alone would
    // execute to a backup wallet the owner has since deliberately changed
    // away from (if the vault forgot to re-check); a live-read alone is
    // vulnerable to the backup changing in the window between proposal and
    // execution without the change being intentional for this recovery.
    // Both together close both cases.
    // ---------------------------------------------------------------------

    /// @notice The backup wallet may propose too, not only the operator: if
    ///         the owner key is lost AND FreezeRadar is gone (or revoked),
    ///         nobody else is left who could start a recovery. It grants the
    ///         backup wallet nothing it is not already the fixed destination
    ///         of, and the owner still has the full timelock to veto.
    /// @dev A pending proposal cannot be re-proposed to the same destination.
    ///      Otherwise a compromised operator could restart the 48h clock
    ///      forever and hold the funds of a customer who lost the owner key.
    ///      A proposal made stale by a backup change can be replaced.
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
        if (msg.sender != policy().owner() && msg.sender != policy().operator()) revert NotOwnerOrOperator();
        IERC20(token).forceApprove(GPV2_VAULT_RELAYER, 0);
        emit SwapApprovalRevoked(token);
    }
}

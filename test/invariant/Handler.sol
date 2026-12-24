// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuantaPolicy} from "../../src/QuantaPolicy.sol";
import {QuantaVault} from "../../src/QuantaVault.sol";
import {QuantaVaultFactory} from "../../src/QuantaVaultFactory.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @notice Drives randomized sequences of operator/owner actions against a
///         fixed policy + vault tree. `policy.operator()` is set to this
///         contract's own address, so calls this contract makes into a vault
///         are authorized exactly as a real operator's would be -- no
///         vm.prank needed, which keeps msg.sender identical to what the
///         real system would see.
///
///         Every successful token/native transfer out of ANY vault is
///         recorded. The invariant test asserts every recorded recipient is
///         one of the destinations this contract considers legitimate --
///         never `badDestination`.
contract Handler is Test {
    QuantaPolicy public policy;
    QuantaVaultFactory public factory;
    MockERC20 public token;
    address public treasury;
    address public backup;
    bool public sweptToBackup;
    address public owner;
    address public badDestination;

    address[] public vaults; // index 0..N-1, deployed up front

    address[] public tokenRecipients;
    mapping(address => bool) internal _seenTokenRecipient;
    address[] public nativeRecipients;
    mapping(address => bool) internal _seenNativeRecipient;

    /// @dev Destinations the owner has explicitly allowlisted mid-run via
    ///      the real propose/commit timelock flow, tracked so the invariant
    ///      can recognize them as legitimate.
    address[] public ownerAllowlisted;

    uint256 public operatorRevokedCount;
    uint256 public recoveryExecutedCount;

    constructor(
        QuantaPolicy policy_,
        QuantaVaultFactory factory_,
        MockERC20 token_,
        address treasury_,
        address backup_,
        address owner_,
        address badDestination_,
        uint256 vaultCount
    ) {
        policy = policy_;
        factory = factory_;
        token = token_;
        treasury = treasury_;
        backup = backup_;
        owner = owner_;
        badDestination = badDestination_;

        for (uint256 i = 0; i < vaultCount; i++) {
            vaults.push(factory.deployVault(address(policy), i));
        }
    }

    function _pickVault(uint256 seed) internal view returns (address) {
        return vaults[seed % vaults.length];
    }

    /// @dev destChoice space: [0, vaults.length) = sibling vaults,
    ///      vaults.length = treasury, vaults.length+1 = backup,
    ///      vaults.length+2 = badDestination (should always be rejected).
    function _pickDestination(uint256 seed) internal view returns (address to, uint256 siblingIndex, bool isSibling) {
        uint256 space = vaults.length + 3;
        uint256 choice = seed % space;
        if (choice < vaults.length) {
            return (vaults[choice], choice, true);
        } else if (choice == vaults.length) {
            return (treasury, 0, false);
        } else if (choice == vaults.length + 1) {
            return (backup, 0, false);
        } else {
            return (badDestination, 0, false);
        }
    }

    function sweepToken(uint256 vaultSeed, uint256 destSeed, uint256 mintAmount) external {
        address vault = _pickVault(vaultSeed);
        mintAmount = bound(mintAmount, 1, 1_000_000e6);
        token.mint(vault, mintAmount);

        (address to, uint256 siblingIndex,) = _pickDestination(destSeed);

        try QuantaVault(payable(vault)).sweep(address(token), to, siblingIndex) {
            if (to == backup) sweptToBackup = true;
            _recordToken(to);
        } catch {}
    }

    function sweepNative(uint256 vaultSeed, uint256 destSeed, uint256 amount) external {
        address vault = _pickVault(vaultSeed);
        amount = bound(amount, 1, 100 ether);
        vm.deal(vault, vault.balance + amount);

        (address to, uint256 siblingIndex,) = _pickDestination(destSeed);

        try QuantaVault(payable(vault)).sweepNative(to, siblingIndex) {
            if (to == backup) sweptToBackup = true;
            _recordNative(to);
        } catch {}
    }

    function proposeAndExecuteRecovery(uint256 vaultSeed, uint256 mintAmount) external {
        address vault = _pickVault(vaultSeed);
        mintAmount = bound(mintAmount, 1, 1_000_000e6);
        token.mint(vault, mintAmount);

        try QuantaVault(payable(vault)).proposeRecovery(address(token)) {
            vm.warp(block.timestamp + QuantaVault(payable(vault)).RECOVERY_TIMELOCK());
            try QuantaVault(payable(vault)).executeRecovery(address(token)) {
                recoveryExecutedCount++;
                _recordToken(backup);
            } catch {}
        } catch {}
    }

    /// @notice Models the owner legitimately widening the allowlist through
    ///         the real timelocked flow -- exercised so the invariant suite
    ///         also covers explicitly-allowlisted third-party destinations,
    ///         not just treasury/backup/siblings.
    function ownerAllowlistBadDestination() external {
        vm.startPrank(owner);
        if (!policy.isAllowedDestination(badDestination)) {
            try policy.proposeDestination(badDestination) {
                vm.warp(block.timestamp + policy.DESTINATION_TIMELOCK());
                policy.commitDestination(badDestination);
                ownerAllowlisted.push(badDestination);
            } catch {}
        }
        vm.stopPrank();
    }

    function revokeOperator() external {
        vm.prank(owner);
        policy.revokeOperator();
        operatorRevokedCount++;
    }

    function _recordToken(address to) internal {
        if (!_seenTokenRecipient[to]) {
            _seenTokenRecipient[to] = true;
            tokenRecipients.push(to);
        }
    }

    function _recordNative(address to) internal {
        if (!_seenNativeRecipient[to]) {
            _seenNativeRecipient[to] = true;
            nativeRecipients.push(to);
        }
    }

    function tokenRecipientsLength() external view returns (uint256) {
        return tokenRecipients.length;
    }

    function nativeRecipientsLength() external view returns (uint256) {
        return nativeRecipients.length;
    }

    function isLegitDestination(address to) public view returns (bool) {
        if (to == treasury || to == backup) return true;
        for (uint256 i = 0; i < vaults.length; i++) {
            if (vaults[i] == to) return true;
        }
        for (uint256 i = 0; i < ownerAllowlisted.length; i++) {
            if (ownerAllowlisted[i] == to) return true;
        }
        return false;
    }
}

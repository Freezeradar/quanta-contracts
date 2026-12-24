// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuantaPolicy} from "../../src/QuantaPolicy.sol";
import {QuantaVaultFactory} from "../../src/QuantaVaultFactory.sol";
import {QuantaVault} from "../../src/QuantaVault.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {Handler} from "./Handler.sol";

/// @notice Core security invariant, fuzzed over long randomized call
///         sequences: no operator-triggered fund movement (sweep, native
///         sweep, or recovery execution), across any vault in the tree,
///         ever reaches a destination the policy did not authorize.
contract QuantaInvariantTest is Test {
    QuantaVaultFactory internal factory;
    QuantaPolicy internal policy;
    MockERC20 internal token;
    Handler internal handler;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal backup = makeAddr("backup");
    address internal badDestination = makeAddr("badDestination");

    uint256 internal constant VAULT_COUNT = 5;

    function setUp() public {
        factory = new QuantaVaultFactory(0xff);
        // temporary operator, rotated to the handler right after deployment
        // via the real timelocked flow
        policy = QuantaPolicy(
            factory.createPolicy(
                QuantaVaultFactory.PolicyConfig(
                    owner, treasury, backup, makeAddr("firstOperator"), new address[](0), 0
                )
            )
        );
        token = new MockERC20("Test USD", "tUSD");

        vm.prank(owner);
        policy.setSupportedToken(address(token), true);

        handler = new Handler(policy, factory, token, treasury, backup, owner, badDestination, VAULT_COUNT);

        vm.startPrank(owner);
        policy.proposeOperator(address(handler));
        vm.warp(block.timestamp + policy.OPERATOR_TIMELOCK());
        policy.commitOperator();
        vm.stopPrank();

        targetContract(address(handler));
    }

    /// @notice The headline property: every address that ever received
    ///         tokens via an operator-triggered vault action was, at the
    ///         time of that transfer, a legitimate destination under the
    ///         policy that governs the sending vault.
    function invariant_operatorSweeps_neverReachIllegitimateDestination() public view {
        uint256 n = handler.tokenRecipientsLength();
        for (uint256 i = 0; i < n; i++) {
            address recipient = handler.tokenRecipients(i);
            assertTrue(handler.isLegitDestination(recipient), "token sweep reached a destination outside the allowlist");
        }
    }

    function invariant_nativeSweeps_neverReachIllegitimateDestination() public view {
        uint256 n = handler.nativeRecipientsLength();
        for (uint256 i = 0; i < n; i++) {
            address recipient = handler.nativeRecipients(i);
            assertTrue(
                handler.isLegitDestination(recipient), "native sweep reached a destination outside the allowlist"
            );
        }
    }

    /// @notice badDestination must never appear as a recipient unless the
    ///         owner explicitly allowlisted it through the real flow --
    ///         this is the same property as above stated as a direct
    ///         negative check on the one address the handler treats as the
    ///         attacker's target.
    function invariant_badDestination_neverReceivesUnlessExplicitlyAllowlisted() public view {
        if (handler.isLegitDestination(badDestination)) return; // legitimately allowlisted mid-run
        uint256 n = handler.tokenRecipientsLength();
        for (uint256 i = 0; i < n; i++) {
            assertNotEq(handler.tokenRecipients(i), badDestination);
        }
    }

    /// @notice Once revoked, the operator role never comes back to life on
    ///         its own -- policy.operator() reads address(0) forever unless
    ///         the owner explicitly rotates it back in via the timelocked
    ///         flow, which this handler never does after revocation.
    function invariant_operatorRevocation_isSticky() public view {
        if (handler.operatorRevokedCount() > 0) {
            assertEq(policy.operator(), address(0));
        }
    }

    /// @notice Nothing the operator, a revocation, a pending recovery or an
    ///         allowlist change did may ever trap funds: from any reachable
    ///         state the owner can still empty every vault.
    function invariant_ownerCanAlwaysEmptyEveryVault() public {
        address safe = makeAddr("ownerSafe");
        for (uint256 i = 0; i < VAULT_COUNT; i++) {
            QuantaVault vault = QuantaVault(payable(handler.vaults(i)));
            uint256 tokens = token.balanceOf(address(vault));
            uint256 native = address(vault).balance;
            vm.startPrank(owner);
            if (tokens > 0) vault.ownerWithdraw(address(token), safe, tokens);
            if (native > 0) vault.ownerWithdrawNative(safe, native);
            vm.stopPrank();
            assertEq(token.balanceOf(address(vault)), 0);
            assertEq(address(vault).balance, 0);
        }
    }

    function invariant_backupIsReachedOnlyThroughRecovery() public view {
        assertFalse(handler.sweptToBackup());
    }

    /// @dev Guards the suite itself: without it, a handler whose calls all
    ///      revert would make every invariant above pass vacuously.
    function test_handler_actuallyMovesFunds() public {
        handler.sweepToken(0, VAULT_COUNT, 1e6);
        handler.sweepNative(0, VAULT_COUNT, 1 ether);
        handler.proposeAndExecuteRecovery(1, 1e6);
        assertEq(token.balanceOf(treasury), 1e6);
        assertEq(treasury.balance, 1 ether);
        assertEq(token.balanceOf(backup), 1e6);
    }
}

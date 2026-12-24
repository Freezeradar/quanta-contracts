// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuantaPolicy} from "../../src/QuantaPolicy.sol";
import {QuantaVaultFactory} from "../../src/QuantaVaultFactory.sol";
import {QuantaVault} from "../../src/QuantaVault.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {Handler} from "./Handler.sol";

/// @notice Whatever the operator does, money only goes where the owner allowed it.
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
        // replaced by the handler below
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

    /// @notice Every address the operator paid was allowed at that time.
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

    /// @notice The attacker's address never receives anything.
    function invariant_badDestination_neverReceivesUnlessExplicitlyAllowlisted() public view {
        if (handler.isLegitDestination(badDestination)) return; // allowed by the owner during the run
        uint256 n = handler.tokenRecipientsLength();
        for (uint256 i = 0; i < n; i++) {
            assertNotEq(handler.tokenRecipients(i), badDestination);
        }
    }

    /// @notice A revoked operator stays revoked.
    function invariant_operatorRevocation_isSticky() public view {
        if (handler.operatorRevokedCount() > 0) {
            assertEq(policy.operator(), address(0));
        }
    }

    /// @notice Whatever happened before, the owner can empty every vault.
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

    /// @dev Makes sure the handler really moves money.
    function test_handler_actuallyMovesFunds() public {
        handler.sweepToken(0, VAULT_COUNT, 1e6);
        handler.sweepNative(0, VAULT_COUNT, 1 ether);
        handler.proposeAndExecuteRecovery(1, 1e6);
        assertEq(token.balanceOf(treasury), 1e6);
        assertEq(treasury.balance, 1 ether);
        assertEq(token.balanceOf(backup), 1e6);
    }
}

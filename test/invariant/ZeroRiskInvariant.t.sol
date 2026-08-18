// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {ZeroRiskPolicy} from "../../src/ZeroRiskPolicy.sol";
import {ZeroRiskVaultFactory} from "../../src/ZeroRiskVaultFactory.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {Handler} from "./Handler.sol";

/// @notice Core security invariant, fuzzed over long randomized call
///         sequences: no operator-triggered fund movement (sweep, native
///         sweep, or recovery execution), across any vault in the tree,
///         ever reaches a destination the policy did not authorize.
contract ZeroRiskInvariantTest is Test {
    ZeroRiskVaultFactory internal factory;
    ZeroRiskPolicy internal policy;
    MockERC20 internal token;
    Handler internal handler;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal backup = makeAddr("backup");
    address internal badDestination = makeAddr("badDestination");

    uint256 internal constant VAULT_COUNT = 5;

    function setUp() public {
        factory = new ZeroRiskVaultFactory(0xff);
        // temporary operator = owner, rotated to the handler right after
        // deployment via the real timelocked flow
        policy = new ZeroRiskPolicy(owner, treasury, backup, owner, factory);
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
}

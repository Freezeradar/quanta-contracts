// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {QuantaBase} from "./QuantaBase.t.sol";
import {QuantaPolicy} from "../src/QuantaPolicy.sol";

contract QuantaPolicyTest is QuantaBase {
    address internal newDestination = makeAddr("newDestination");
    address internal newOperator = makeAddr("newOperator");

    // -- destination allowlist: add is timelocked, remove is instant --

    function test_proposeDestination_notImmediatelyAllowed() public {
        vm.prank(owner);
        policy.proposeDestination(newDestination);
        assertFalse(policy.isAllowedDestination(newDestination));
    }

    function test_commitDestination_revertsBeforeTimelock() public {
        vm.prank(owner);
        policy.proposeDestination(newDestination);

        vm.warp(block.timestamp + 23 hours);
        vm.prank(owner);
        vm.expectRevert();
        policy.commitDestination(newDestination);
    }

    function test_commitDestination_succeedsAfterTimelock() public {
        vm.prank(owner);
        policy.proposeDestination(newDestination);

        vm.warp(block.timestamp + policy.DESTINATION_TIMELOCK());
        vm.prank(owner);
        policy.commitDestination(newDestination);

        assertTrue(policy.isAllowedDestination(newDestination));
    }

    function test_cancelPendingDestination_blocksLaterCommit() public {
        vm.startPrank(owner);
        policy.proposeDestination(newDestination);
        policy.cancelPendingDestination(newDestination);
        vm.warp(block.timestamp + policy.DESTINATION_TIMELOCK());
        vm.expectRevert();
        policy.commitDestination(newDestination);
        vm.stopPrank();
    }

    function test_removeDestination_isInstantNoTimelock() public {
        vm.startPrank(owner);
        policy.proposeDestination(newDestination);
        vm.warp(block.timestamp + policy.DESTINATION_TIMELOCK());
        policy.commitDestination(newDestination);
        assertTrue(policy.isAllowedDestination(newDestination));

        policy.removeDestination(newDestination);
        vm.stopPrank();
        assertFalse(policy.isAllowedDestination(newDestination));
    }

    function test_onlyOwner_canManageDestinations() public {
        vm.prank(attacker);
        vm.expectRevert();
        policy.proposeDestination(newDestination);

        vm.prank(attacker);
        vm.expectRevert();
        policy.removeDestination(treasury);
    }

    // -- treasury/backup pair --

    function test_onlyTreasury_isImplicitlyAllowedDestination() public view {
        assertTrue(policy.isAllowedDestination(treasury));
        assertFalse(policy.isAllowedDestination(backup));
    }

    function test_commitDestinations_updatesBothAtomically() public {
        address newTreasury = makeAddr("newTreasury");
        address newBackup = makeAddr("newBackup");

        vm.startPrank(owner);
        policy.proposeDestinations(newTreasury, newBackup);
        vm.warp(block.timestamp + policy.DESTINATION_TIMELOCK());
        policy.commitDestinations();
        vm.stopPrank();

        assertEq(policy.treasury(), newTreasury);
        assertEq(policy.backupWallet(), newBackup);
    }

    function test_hasPendingDestinationChange_reflectsState() public {
        assertFalse(policy.hasPendingDestinationChange());
        vm.prank(owner);
        policy.proposeDestinations(makeAddr("t2"), makeAddr("b2"));
        assertTrue(policy.hasPendingDestinationChange());
    }

    // -- operator: rotation timelocked, revocation instant --

    function test_revokeOperator_isImmediate() public {
        vm.prank(owner);
        policy.revokeOperator();
        assertEq(policy.operator(), address(0));
    }

    function test_revokeOperator_cannotBeCalledByOperatorItself() public {
        vm.prank(operator);
        vm.expectRevert();
        policy.revokeOperator();
    }

    function test_commitOperator_revertsBeforeTimelock() public {
        vm.prank(owner);
        policy.proposeOperator(newOperator);

        vm.warp(block.timestamp + policy.OPERATOR_TIMELOCK() - 1);
        vm.prank(owner);
        vm.expectRevert();
        policy.commitOperator();
    }

    function test_commitOperator_succeedsAfterTimelock() public {
        vm.prank(owner);
        policy.proposeOperator(newOperator);
        vm.warp(block.timestamp + policy.OPERATOR_TIMELOCK());
        vm.prank(owner);
        policy.commitOperator();
        assertEq(policy.operator(), newOperator);
    }

    function test_revokeOperator_clearsAnyPendingRotation() public {
        vm.startPrank(owner);
        policy.proposeOperator(newOperator);
        policy.revokeOperator();
        vm.warp(block.timestamp + policy.OPERATOR_TIMELOCK());
        vm.expectRevert();
        policy.commitOperator();
        vm.stopPrank();
    }

    // -- sibling vault check --

    function test_isSiblingVault_matchesFactoryPrediction() public view {
        address predicted = factory.computeVaultAddress(address(policy), 7);
        assertTrue(policy.isSiblingVault(predicted, 7));
        assertFalse(policy.isSiblingVault(predicted, 8));
    }

    function test_isSiblingVault_doesNotMatchDifferentPolicy() public {
        QuantaPolicy otherPolicy = _createPolicy(owner, treasury, backup, operator, "other");
        address predictedUnderOther = factory.computeVaultAddress(address(otherPolicy), 7);
        assertFalse(policy.isSiblingVault(predictedUnderOther, 7));
    }

    // -- two-step ownership --

    function test_transferOwnership_isTwoStep() public {
        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        policy.transferOwnership(newOwner);
        assertEq(policy.owner(), owner, "a typo must not give the policy away");

        vm.prank(attacker);
        vm.expectRevert(QuantaPolicy.NotPendingOwner.selector);
        policy.acceptOwnership();

        vm.prank(newOwner);
        policy.acceptOwnership();
        assertEq(policy.owner(), newOwner);
        assertEq(policy.pendingOwner(), address(0));
    }

    function test_transferOwnership_canBeCanceled() public {
        address newOwner = makeAddr("newOwner");
        vm.startPrank(owner);
        policy.transferOwnership(newOwner);
        policy.transferOwnership(address(0));
        vm.stopPrank();
        vm.prank(newOwner);
        vm.expectRevert(QuantaPolicy.NotPendingOwner.selector);
        policy.acceptOwnership();
    }
}

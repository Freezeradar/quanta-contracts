// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ZeroRiskBase} from "./ZeroRiskBase.t.sol";
import {ZeroRiskVault} from "../src/ZeroRiskVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {NoReturnERC20} from "./mocks/NoReturnERC20.sol";
import {FeeOnTransferERC20} from "./mocks/FeeOnTransferERC20.sol";
import {ReentrantERC20} from "./mocks/ReentrantERC20.sol";
import {RejectingReceiver} from "./mocks/RejectingReceiver.sol";
import {MockMultisig} from "./mocks/MockMultisig.sol";

contract ZeroRiskVaultTest is ZeroRiskBase {
    ZeroRiskVault internal deposit;
    address internal external_ = makeAddr("external");

    function setUp() public override {
        super.setUp();
        deposit = _deployVault(0);
    }

    // -- sweep: destination must always be allowed --

    function test_sweep_toTreasury_succeeds() public {
        token.mint(address(deposit), 1_000e6);
        vm.prank(operator);
        deposit.sweep(address(token), treasury, 0);
        assertEq(token.balanceOf(treasury), 1_000e6);
        assertEq(token.balanceOf(address(deposit)), 0);
    }

    function test_sweep_toArbitraryAddress_reverts() public {
        token.mint(address(deposit), 1_000e6);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.DestinationNotAllowed.selector, external_));
        deposit.sweep(address(token), external_, 0);
    }

    function test_sweep_toSiblingVault_succeedsWithoutExplicitAllowlisting() public {
        token.mint(address(deposit), 500e6);
        address weekly = _vaultAddress(1);

        vm.prank(operator);
        deposit.sweep(address(token), weekly, 1);
        assertEq(token.balanceOf(weekly), 500e6);
    }

    function test_sweep_toSiblingVault_wrongIndexReverts() public {
        token.mint(address(deposit), 500e6);
        address weekly = _vaultAddress(1);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.DestinationNotAllowed.selector, weekly));
        deposit.sweep(address(token), weekly, 2); // wrong index for this address
    }

    function test_sweep_unsupportedToken_reverts() public {
        MockERC20 rogue = new MockERC20("Rogue", "RG");
        rogue.mint(address(deposit), 1e18);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.TokenNotSupported.selector, address(rogue)));
        deposit.sweep(address(rogue), treasury, 0);
    }

    function test_sweep_onlyOperator() public {
        token.mint(address(deposit), 1e6);
        vm.prank(attacker);
        vm.expectRevert(ZeroRiskVault.NotOperator.selector);
        deposit.sweep(address(token), treasury, 0);
    }

    function test_sweep_afterRevocation_reverts() public {
        token.mint(address(deposit), 1e6);
        vm.prank(owner);
        policy.revokeOperator();

        vm.prank(operator);
        vm.expectRevert(ZeroRiskVault.NotOperator.selector);
        deposit.sweep(address(token), treasury, 0);
    }

    function test_sweep_zeroBalance_reverts() public {
        vm.prank(operator);
        vm.expectRevert(ZeroRiskVault.ZeroBalance.selector);
        deposit.sweep(address(token), treasury, 0);
    }

    function test_sweep_noReturnValueToken_succeedsViaSafeERC20() public {
        NoReturnERC20 usdtLike = new NoReturnERC20();
        vm.prank(owner);
        policy.setSupportedToken(address(usdtLike), true);
        usdtLike.mint(address(deposit), 1_000e6);

        vm.prank(operator);
        deposit.sweep(address(usdtLike), treasury, 0);
        assertEq(usdtLike.balanceOf(treasury), 1_000e6);
    }

    function test_sweep_feeOnTransferToken_movesActualBalanceNotAssumedAmount() public {
        FeeOnTransferERC20 fot = new FeeOnTransferERC20();
        vm.prank(owner);
        policy.setSupportedToken(address(fot), true);
        fot.mint(address(deposit), 1_000e18); // no fee on mint

        vm.prank(operator);
        deposit.sweep(address(fot), treasury, 0);

        // vault held exactly 1000e18 before sweep (mint has no fee); the
        // *outgoing* transfer takes a 5% fee, so treasury receives less.
        assertEq(fot.balanceOf(treasury), 950e18);
        assertEq(fot.balanceOf(address(deposit)), 0);
    }

    function test_sweep_reentrantToken_blockedByGuard() public {
        ReentrantERC20 evilToken = new ReentrantERC20();
        vm.prank(owner);
        policy.setSupportedToken(address(evilToken), true);
        evilToken.mint(address(deposit), 1_000e18);

        evilToken.arm(address(deposit), treasury, 0);

        vm.prank(operator);
        vm.expectRevert();
        deposit.sweep(address(evilToken), treasury, 0);
    }

    // -- native asset --

    function test_sweepNative_toTreasury() public {
        vm.deal(address(deposit), 1 ether);
        vm.prank(operator);
        deposit.sweepNative(treasury, 0);
        assertEq(treasury.balance, 1 ether);
    }

    function test_sweepNative_rejectingDestination_reverts() public {
        RejectingReceiver rejecter = new RejectingReceiver();
        vm.prank(owner);
        policy.proposeDestination(address(rejecter));
        vm.warp(block.timestamp + policy.DESTINATION_TIMELOCK());
        vm.prank(owner);
        policy.commitDestination(address(rejecter));

        vm.deal(address(deposit), 1 ether);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.NativeTransferFailed.selector, address(rejecter)));
        deposit.sweepNative(address(rejecter), 0);

        // funds are NOT lost -- they simply stay in the vault
        assertEq(address(deposit).balance, 1 ether);
    }

    // -- owner withdrawal: deliberately unrestricted destination --

    function test_ownerWithdraw_toArbitraryAddress_succeeds() public {
        token.mint(address(deposit), 1_000e6);
        vm.prank(owner);
        deposit.ownerWithdraw(address(token), external_, 400e6);
        assertEq(token.balanceOf(external_), 400e6);
        assertEq(token.balanceOf(address(deposit)), 600e6);
    }

    function test_ownerWithdraw_onlyOwner() public {
        token.mint(address(deposit), 1e6);
        vm.prank(attacker);
        vm.expectRevert(ZeroRiskVault.NotOwner.selector);
        deposit.ownerWithdraw(address(token), attacker, 1e6);
    }

    function test_ownerWithdraw_worksEvenWhileOperatorRevoked() public {
        token.mint(address(deposit), 1e6);
        vm.prank(owner);
        policy.revokeOperator();

        vm.prank(owner);
        deposit.ownerWithdraw(address(token), external_, 1e6);
        assertEq(token.balanceOf(external_), 1e6);
    }

    function test_ownerAsMultisig_canWithdraw() public {
        MockMultisig safe = new MockMultisig(owner);
        vm.prank(owner);
        policy.transferOwnership(address(safe));

        token.mint(address(deposit), 1e6);

        vm.prank(owner);
        safe.execute(address(deposit), abi.encodeCall(ZeroRiskVault.ownerWithdraw, (address(token), external_, 1e6)));
        assertEq(token.balanceOf(external_), 1e6);
    }

    // -- recovery: propose -> timelock -> execute, snapshot + live re-check --

    function test_recovery_fullLifecycle() public {
        token.mint(address(deposit), 1_000e6);

        vm.prank(operator);
        deposit.proposeRecovery(address(token));

        vm.warp(block.timestamp + deposit.RECOVERY_TIMELOCK() - 1);
        vm.expectRevert();
        deposit.executeRecovery(address(token));

        vm.warp(block.timestamp + 1);
        deposit.executeRecovery(address(token)); // callable by anyone
        assertEq(token.balanceOf(backup), 1_000e6);
    }

    function test_recovery_ownerCanVeto() public {
        token.mint(address(deposit), 1_000e6);
        vm.prank(operator);
        deposit.proposeRecovery(address(token));

        vm.prank(owner);
        deposit.cancelRecovery(address(token));

        vm.warp(block.timestamp + deposit.RECOVERY_TIMELOCK());
        vm.expectRevert(ZeroRiskVault.NoPendingRecovery.selector);
        deposit.executeRecovery(address(token));
    }

    function test_recovery_backupChangedAfterProposal_blocksStaleExecution() public {
        token.mint(address(deposit), 1_000e6);
        vm.prank(operator);
        deposit.proposeRecovery(address(token)); // snapshots current backup

        address newBackup = makeAddr("newBackup");
        vm.startPrank(owner);
        policy.proposeDestinations(treasury, newBackup);
        vm.warp(block.timestamp + policy.DESTINATION_TIMELOCK());
        policy.commitDestinations();
        vm.stopPrank();

        vm.warp(block.timestamp + deposit.RECOVERY_TIMELOCK());
        vm.expectRevert(ZeroRiskVault.RecoveryDestinationChanged.selector);
        deposit.executeRecovery(address(token));

        // old backup received nothing, new backup wasn't targeted either --
        // the stale recovery must be re-proposed against the live backup.
        assertEq(token.balanceOf(backup), 0);
        assertEq(token.balanceOf(newBackup), 0);

        vm.prank(operator);
        deposit.proposeRecovery(address(token));
        vm.warp(block.timestamp + deposit.RECOVERY_TIMELOCK());
        deposit.executeRecovery(address(token));
        assertEq(token.balanceOf(newBackup), 1_000e6);
    }

    function test_recovery_survivesOperatorRevocationMidFlight() public {
        token.mint(address(deposit), 1_000e6);
        vm.prank(operator);
        deposit.proposeRecovery(address(token));

        vm.prank(owner);
        policy.revokeOperator();

        vm.warp(block.timestamp + deposit.RECOVERY_TIMELOCK());
        deposit.executeRecovery(address(token)); // still executable -- destination was already safe
        assertEq(token.balanceOf(backup), 1_000e6);
    }

    function test_recovery_native() public {
        vm.deal(address(deposit), 2 ether);
        vm.prank(operator);
        deposit.proposeRecovery(address(0));
        vm.warp(block.timestamp + deposit.RECOVERY_TIMELOCK());
        deposit.executeRecovery(address(0));
        assertEq(backup.balance, 2 ether);
    }

    function test_proposeRecovery_onlyOperator() public {
        vm.prank(attacker);
        vm.expectRevert(ZeroRiskVault.NotOperator.selector);
        deposit.proposeRecovery(address(token));
    }
}

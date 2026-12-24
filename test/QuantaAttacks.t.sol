// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {QuantaBase} from "./QuantaBase.t.sol";
import {QuantaPolicy} from "../src/QuantaPolicy.sol";
import {QuantaVault} from "../src/QuantaVault.sol";
import {QuantaVaultFactory} from "../src/QuantaVaultFactory.sol";
import {Clones} from "openzeppelin-contracts/proxy/Clones.sol";

/// @dev Says yes to everything its author wants.
contract EvilPolicy {
    address public owner;
    address public operator;

    constructor() {
        owner = msg.sender;
        operator = msg.sender;
    }

    function isAllowedDestination(address) external pure returns (bool) {
        return true;
    }

    function supportedToken(address) external pure returns (bool) {
        return true;
    }
}

/// @dev Re-enters the vault through every owner path while it is being paid.
contract ReentrantOwner {
    QuantaPolicy public policy;
    bool public reentered;

    function set(QuantaPolicy policy_) external {
        policy = policy_;
    }

    function run(QuantaPolicy.Withdrawal[] calldata list) external {
        policy.withdrawFromVaults(list);
    }

    receive() external payable {
        QuantaVault vault = QuantaVault(payable(msg.sender));
        try vault.ownerWithdrawNative(address(this), 1) {
            reentered = true;
        } catch {}
        try vault.ownerExecute(address(this), 1, "") {
            reentered = true;
        } catch {}
    }
}

/// @notice Attempts to break in, written from the attacker's side. Each test is
///         one way to steal, take over, redirect or block; all must fail.
contract QuantaAttacksTest is QuantaBase {
    function _config(address owner_, address treasury_, address backup_, address operator_)
        internal
        pure
        returns (QuantaVaultFactory.PolicyConfig memory)
    {
        return QuantaVaultFactory.PolicyConfig(owner_, treasury_, backup_, operator_, new address[](0), 0);
    }

    // 1. Taking over the shared code behind every customer
    function test_attack_takeOverTheImplementations() public {
        QuantaPolicy implementation = QuantaPolicy(factory.policyImplementation());
        vm.startPrank(attacker);
        vm.expectRevert(QuantaPolicy.NotFactory.selector);
        implementation.initialize(attacker, attacker, attacker, attacker, new address[](0));

        QuantaVault vaultImplementation = QuantaVault(payable(factory.vaultImplementation()));
        vm.expectRevert(QuantaVault.NotAVault.selector);
        vaultImplementation.ownerExecute(attacker, 0, "");
        vm.expectRevert(QuantaVault.NotAVault.selector);
        vaultImplementation.sweepNative(attacker, 0);
        vm.expectRevert(QuantaVault.NotAVault.selector);
        vaultImplementation.policy();
        vm.stopPrank();
    }

    // 2. Initializing a customer's policy a second time
    function test_attack_reinitializeAPolicy() public {
        vm.prank(attacker);
        vm.expectRevert(QuantaPolicy.NotFactory.selector);
        policy.initialize(attacker, attacker, attacker, attacker, new address[](0));
        // Not even through the factory: the same settings return the same policy.
        vm.prank(address(factory));
        vm.expectRevert(QuantaPolicy.AlreadyInitialized.selector);
        policy.initialize(attacker, treasury, backup, operator, new address[](0));
        assertEq(policy.owner(), owner);
    }

    // 3. Front-running the creation of a policy
    function test_attack_frontRunPolicyCreation() public {
        QuantaVaultFactory.PolicyConfig memory config =
            _config(makeAddr("newOwner"), treasury, makeAddr("newBackup"), operator);
        address expected = factory.computePolicyAddress(config);
        vm.prank(attacker);
        address created = factory.createPolicy(config);
        assertEq(created, expected);
        assertEq(QuantaPolicy(created).owner(), config.owner);
        assertEq(factory.createPolicy(config), expected, "the customer's own call still works");
    }

    function testFuzz_policyAddress_dependsOnEverySetting(uint8 field, address other) public view {
        QuantaVaultFactory.PolicyConfig memory a = _config(owner, treasury, backup, operator);
        QuantaVaultFactory.PolicyConfig memory b = _config(owner, treasury, backup, operator);
        vm.assume(other != owner && other != treasury && other != backup && other != operator);
        field = field % 5;
        if (field == 0) b.owner = other;
        if (field == 1) b.treasury = other;
        if (field == 2) b.backupWallet = other;
        if (field == 3) b.operator = other;
        if (field == 4) b.supportedTokens = new address[](1);
        assertNotEq(factory.computePolicyAddress(a), factory.computePolicyAddress(b));
    }

    // 4. A policy that only looks like ours
    function test_attack_fakePolicyGetsNoVaults() public {
        vm.startPrank(attacker);
        address fake = address(new EvilPolicy());
        vm.expectRevert(abi.encodeWithSelector(QuantaVaultFactory.UnknownPolicy.selector, fake));
        factory.computeVaultAddress(fake, 0);
        vm.expectRevert(abi.encodeWithSelector(QuantaVaultFactory.UnknownPolicy.selector, fake));
        factory.deployVault(fake, 0);

        // Our own code, but cloned past the factory and never initialized.
        address stray = Clones.clone(factory.policyImplementation());
        assertFalse(factory.isPolicy(stray));
        vm.expectRevert(QuantaPolicy.NotFactory.selector);
        QuantaPolicy(stray).initialize(attacker, attacker, attacker, attacker, new address[](0));
        vm.stopPrank();
    }

    // 5. FreezeRadar, or whoever holds its key, making itself the owner
    function test_attack_operatorAsOwnerTreasuryOrBackup() public {
        bytes4 denied = QuantaPolicy.OperatorCannotHoldFunds.selector;
        vm.expectRevert(denied);
        factory.createPolicy(_config(operator, treasury, backup, operator));
        vm.expectRevert(denied);
        factory.createPolicy(_config(owner, operator, backup, operator));
        vm.expectRevert(denied);
        factory.createPolicy(_config(owner, treasury, operator, operator));

        vm.startPrank(owner);
        vm.expectRevert(denied);
        policy.proposeDestinations(operator, backup);
        vm.expectRevert(denied);
        policy.proposeDestination(operator);
        vm.expectRevert(denied);
        policy.proposeOperator(treasury);
        policy.transferOwnership(operator);
        vm.stopPrank();
        vm.prank(operator);
        vm.expectRevert(denied);
        policy.acceptOwnership();
    }

    /// @dev Two harmless changes in flight at once must not add up to it.
    function test_attack_operatorSneaksInThroughTwoPendingChanges() public {
        address next = makeAddr("next");
        vm.startPrank(owner);
        policy.proposeOperator(next);
        policy.proposeDestinations(next, backup);
        policy.proposeDestination(next);
        vm.warp(block.timestamp + 24 hours);
        policy.commitOperator();
        vm.expectRevert(QuantaPolicy.OperatorCannotHoldFunds.selector);
        policy.commitDestinations();
        vm.expectRevert(QuantaPolicy.OperatorCannotHoldFunds.selector);
        policy.commitDestination(next);
        vm.stopPrank();
    }

    // 6. A backup that is the owner key again
    function test_attack_uselessBackup() public {
        vm.expectRevert(QuantaPolicy.BackupIsOwner.selector);
        factory.createPolicy(_config(owner, treasury, owner, operator));
    }

    // 7. Everything a stolen operator key can call
    function testFuzz_attack_stolenOperatorKey(address to, uint256 sibling) public {
        vm.assume(to != treasury && to != address(0));
        QuantaVault vault = _deployVault(0);
        vm.assume(!policy.isSiblingVault(to, sibling));
        token.mint(address(vault), 1_000e6);
        vm.deal(address(vault), 1 ether);

        vm.startPrank(operator);
        vm.expectRevert();
        vault.sweep(address(token), to, sibling);
        vm.expectRevert();
        vault.sweepNative(to, sibling);
        vm.expectRevert(QuantaVault.NotOwner.selector);
        vault.ownerWithdraw(address(token), to, 1);
        vm.expectRevert(QuantaVault.NotOwner.selector);
        vault.ownerWithdrawNative(to, 1);
        vm.expectRevert(QuantaVault.NotOwner.selector);
        vault.ownerExecute(address(token), 0, abi.encodeCall(token.transfer, (to, 1)));
        vm.expectRevert(QuantaVault.NotOwner.selector);
        vault.cancelRecovery(address(token));
        QuantaPolicy.Withdrawal[] memory list = new QuantaPolicy.Withdrawal[](1);
        list[0] = QuantaPolicy.Withdrawal(0, address(token), to, 0);
        vm.expectRevert(QuantaPolicy.NotOwner.selector);
        policy.withdrawFromVaults(list);
        vm.expectRevert(QuantaPolicy.NotOwner.selector);
        policy.proposeDestinations(to, to);
        vm.expectRevert(QuantaPolicy.NotOwner.selector);
        policy.setSupportedToken(to, true);
        vm.expectRevert(QuantaPolicy.NotOwner.selector);
        policy.transferOwnership(to);
        vm.stopPrank();
        assertEq(token.balanceOf(address(vault)), 1_000e6);
        assertEq(address(vault).balance, 1 ether);
    }

    // 8. One customer reaching into another customer's vaults
    function test_attack_anotherCustomersVault() public {
        QuantaVault victim = _deployVault(0);
        token.mint(address(victim), 1_000e6);
        QuantaPolicy mine = _createPolicy(attacker, makeAddr("t"), makeAddr("b"), operator, 0);

        vm.startPrank(attacker);
        vm.expectRevert(QuantaVault.NotOwner.selector);
        victim.ownerWithdraw(address(token), attacker, 1);
        // My policy only ever reaches vaults derived from my policy.
        QuantaPolicy.Withdrawal[] memory list = new QuantaPolicy.Withdrawal[](1);
        list[0] = QuantaPolicy.Withdrawal(0, address(token), attacker, 1_000e6);
        vm.expectRevert();
        mine.withdrawFromVaults(list);
        vm.stopPrank();

        // And the shared operator key cannot carry money between customers.
        address mineVault = factory.computeVaultAddress(address(mine), 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(QuantaVault.DestinationNotAllowed.selector, mineVault));
        victim.sweep(address(token), mineVault, 0);
    }

    // 9. Calling back in while being paid
    function test_attack_reentrancy() public {
        ReentrantOwner evil = new ReentrantOwner();
        QuantaPolicy p = _createPolicy(address(evil), treasury, backup, operator, 0);
        evil.set(p);
        address vault = factory.computeVaultAddress(address(p), 0);
        vm.deal(vault, 10 ether);
        QuantaPolicy.Withdrawal[] memory list = new QuantaPolicy.Withdrawal[](1);
        list[0] = QuantaPolicy.Withdrawal(0, address(0), address(evil), 1 ether);
        evil.run(list);
        assertFalse(evil.reentered());
        assertEq(vault.balance, 9 ether);
    }

    // 10. Using someone else's vault as a tool: calls that carry no authority
    function test_attack_strangerPokesEveryFunction() public {
        QuantaVault vault = _deployVault(0);
        token.mint(address(vault), 5e6);
        vm.startPrank(attacker);
        vm.expectRevert(QuantaVault.NotOperator.selector);
        vault.sweep(address(token), attacker, 0);
        vm.expectRevert(QuantaVault.NotRecoveryProposer.selector);
        vault.proposeRecovery(address(token));
        vm.expectRevert(QuantaVault.NoPendingRecovery.selector);
        vault.executeRecovery(address(token));
        vm.expectRevert(QuantaVault.NotOwnerOrOperator.selector);
        vault.revokeSwapApproval(address(token));
        vm.expectRevert(QuantaVault.NotOwner.selector);
        vault.ownerExecute(address(token), 0, "");
        vm.stopPrank();
    }

    // 11. Holding the funds of someone who lost the owner key hostage
    function test_attack_operatorStallsARecovery() public {
        QuantaVault vault = _deployVault(0);
        token.mint(address(vault), 5e6);
        vm.prank(backup);
        vault.proposeRecovery(address(token));
        vm.warp(block.timestamp + 47 hours);
        vm.prank(operator);
        vm.expectRevert();
        vault.proposeRecovery(address(token)); // cannot restart the clock
        vm.warp(block.timestamp + 1 hours);
        vault.executeRecovery(address(token));
        assertEq(token.balanceOf(backup), 5e6);
    }

    // 12. The vault address before and after deployment, with odd indices
    function testFuzz_vaultAddress_isExactlyWhatWasPromised(uint256 index) public {
        address promised = factory.computeVaultAddress(address(policy), index);
        assertFalse(factory.isDeployed(address(policy), index));
        vm.prank(attacker);
        QuantaVault vault = QuantaVault(payable(factory.deployVault(address(policy), index)));
        assertEq(address(vault), promised);
        assertEq(vault.vaultIndex(), index);
        assertEq(address(vault.policy()), address(policy));
        assertTrue(factory.isDeployed(address(policy), index));
        assertEq(address(vault).code.length, 0x73);
    }

    /// @dev What the redesign was for: a vault must be cheap to deploy.
    function test_vaultDeployment_isCheap() public {
        uint256 before = gasleft();
        factory.deployVault(address(policy), 0);
        assertLt(before - gasleft(), 90_000);
    }
}

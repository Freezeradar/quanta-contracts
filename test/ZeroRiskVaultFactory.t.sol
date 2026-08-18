// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ZeroRiskBase} from "./ZeroRiskBase.t.sol";
import {ZeroRiskVault} from "../src/ZeroRiskVault.sol";
import {ZeroRiskVaultFactory} from "../src/ZeroRiskVaultFactory.sol";
import {ZeroRiskPolicy} from "../src/ZeroRiskPolicy.sol";

contract ZeroRiskVaultFactoryTest is ZeroRiskBase {
    function test_computeVaultAddress_matchesActualDeployment() public {
        address predicted = factory.computeVaultAddress(address(policy), 3);
        address deployed = factory.deployVault(address(policy), 3);
        assertEq(deployed, predicted);
        assertEq(deployed.code.length > 0, true);
    }

    function test_deployVault_isPermissionless() public {
        vm.prank(attacker);
        address deployed = factory.deployVault(address(policy), 5);
        // deployed by an unrelated caller, but ownership still flows through
        // the SAME policy -- the attacker gains nothing by paying this gas.
        assertEq(address(ZeroRiskVault(payable(deployed)).policy()), address(policy));
    }

    function test_deployVault_idempotent_doesNotRedeploy() public {
        address first = factory.deployVault(address(policy), 1);
        address second = factory.deployVault(address(policy), 1);
        assertEq(first, second);
        assertTrue(factory.isDeployed(address(policy), 1));
    }

    function test_isDeployed_falseBeforeDeployment() public view {
        assertFalse(factory.isDeployed(address(policy), 99));
    }

    /// @notice The core takeover-resistance property: an attacker cannot
    ///         make the customer's future deposit address resolve to a vault
    ///         governed by an attacker-controlled policy. Deploying with a
    ///         different policy produces a DIFFERENT address entirely --
    ///         there is no "claim this address first" attack because the
    ///         address itself is a function of the real policy.
    function test_attackerCannotHijackCustomerAddress() public {
        address customerFutureAddress = factory.computeVaultAddress(address(policy), 0);

        ZeroRiskPolicy attackerPolicy = new ZeroRiskPolicy(attacker, attacker, attacker, attacker, factory);

        vm.prank(attacker);
        address attackerVault = factory.deployVault(address(attackerPolicy), 0);

        assertNotEq(attackerVault, customerFutureAddress);

        // the customer's real address is still untouched and still resolves
        // under the customer's own policy when eventually deployed.
        address realVault = factory.deployVault(address(policy), 0);
        assertEq(realVault, customerFutureAddress);
        assertEq(address(ZeroRiskVault(payable(realVault)).policy()), address(policy));
    }

    function test_deployVault_hasNoInitializerFrontRunWindow() public {
        // There is no separate "initialize" step: policy and index are
        // constructor arguments baked into immutables at CREATE2 deploy
        // time. Calling deployVault a second time with a *different* policy
        // for the *same* index is simply a different address -- it cannot
        // land on top of an existing vault.
        address v1 = factory.deployVault(address(policy), 0);
        ZeroRiskPolicy policy2 = new ZeroRiskPolicy(owner, treasury, backup, operator, factory);
        address v2 = factory.deployVault(address(policy2), 0);
        assertNotEq(v1, v2);
        assertEq(address(ZeroRiskVault(payable(v1)).policy()), address(policy));
        assertEq(address(ZeroRiskVault(payable(v2)).policy()), address(policy2));
    }

    function test_constructor_rejectsZeroPrefix() public {
        vm.expectRevert(ZeroRiskVaultFactory.ZeroPrefix.selector);
        new ZeroRiskVaultFactory(0x00);
    }

    function testFuzz_computeVaultAddress_isDeterministicAcrossIndices(uint256 indexA, uint256 indexB) public view {
        vm.assume(indexA != indexB);
        address a = factory.computeVaultAddress(address(policy), indexA);
        address b = factory.computeVaultAddress(address(policy), indexB);
        assertNotEq(a, b);
    }
}

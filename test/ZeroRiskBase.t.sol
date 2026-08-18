// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {ZeroRiskPolicy} from "../src/ZeroRiskPolicy.sol";
import {ZeroRiskVault} from "../src/ZeroRiskVault.sol";
import {ZeroRiskVaultFactory} from "../src/ZeroRiskVaultFactory.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @notice Shared fixture: a factory, a policy, and one deployed vault under
///         it, with a supported test token. Every test file builds on this
///         rather than re-deriving the same wiring.
contract ZeroRiskBase is Test {
    ZeroRiskVaultFactory internal factory;
    ZeroRiskPolicy internal policy;
    MockERC20 internal token;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal backup = makeAddr("backup");
    address internal operator = makeAddr("operator");
    address internal attacker = makeAddr("attacker");

    function setUp() public virtual {
        factory = new ZeroRiskVaultFactory(0xff);
        policy = new ZeroRiskPolicy(owner, treasury, backup, operator, factory);
        token = new MockERC20("Test USD", "tUSD");

        vm.prank(owner);
        policy.setSupportedToken(address(token), true);
    }

    function _deployVault(uint256 index) internal returns (ZeroRiskVault) {
        address predicted = factory.computeVaultAddress(address(policy), index);
        address deployed = factory.deployVault(address(policy), index);
        assertEq(deployed, predicted, "predicted address mismatch");
        return ZeroRiskVault(payable(deployed));
    }

    function _vaultAddress(uint256 index) internal view returns (address payable) {
        return payable(factory.computeVaultAddress(address(policy), index));
    }
}

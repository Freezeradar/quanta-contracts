// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {QuantaPolicy} from "../src/QuantaPolicy.sol";
import {QuantaVault} from "../src/QuantaVault.sol";
import {QuantaVaultFactory} from "../src/QuantaVaultFactory.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @notice Shared fixture: a factory, a policy, and one deployed vault under
///         it, with a supported test token. Every test file builds on this
///         rather than re-deriving the same wiring.
contract QuantaBase is Test {
    QuantaVaultFactory internal factory;
    QuantaPolicy internal policy;
    MockERC20 internal token;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal backup = makeAddr("backup");
    address internal operator = makeAddr("operator");
    address internal attacker = makeAddr("attacker");

    function setUp() public virtual {
        factory = new QuantaVaultFactory(0xff);
        policy = _createPolicy(owner, treasury, backup, operator, 0);
        token = new MockERC20("Test USD", "tUSD");

        vm.prank(owner);
        policy.setSupportedToken(address(token), true);
    }

    function _createPolicy(address owner_, address treasury_, address backup_, address operator_, bytes32 salt)
        internal
        returns (QuantaPolicy)
    {
        return QuantaPolicy(
            factory.createPolicy(
                QuantaVaultFactory.PolicyConfig(owner_, treasury_, backup_, operator_, new address[](0), salt)
            )
        );
    }

    function _deployVault(uint256 index) internal returns (QuantaVault) {
        address predicted = factory.computeVaultAddress(address(policy), index);
        address deployed = factory.deployVault(address(policy), index);
        assertEq(deployed, predicted, "predicted address mismatch");
        return QuantaVault(payable(deployed));
    }

    function _vaultAddress(uint256 index) internal view returns (address payable) {
        return payable(factory.computeVaultAddress(address(policy), index));
    }
}

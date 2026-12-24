// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {QuantaVaultFactory} from "../src/QuantaVaultFactory.sol";

/// @notice Deploys QuantaVaultFactory to an EVM chain (Sepolia, and later
///         Ethereum mainnet). One factory per chain; policies and vaults are
///         deployed separately, per tenant, by the backend at onboarding.
/// @dev CREATE2_PREFIX must be 0xff for every EVM deployment -- see the
///      prefix note in QuantaVaultFactory.sol. Do not reuse this script
///      for TRON; see script/tron/deploy-factory.mjs instead, since Foundry
///      cannot broadcast to the TVM.
///
/// Usage:
///   forge script script/DeployFactory.s.sol:DeployFactory \
///     --rpc-url sepolia --private-key $DEPLOYER_KEY \
///     --broadcast --verify -vvvv
contract DeployFactory is Script {
    function run() external returns (QuantaVaultFactory factory) {
        vm.startBroadcast();
        factory = new QuantaVaultFactory(0xff);
        vm.stopBroadcast();

        console.log("QuantaVaultFactory deployed at:", address(factory));
        console.log("CREATE2_PREFIX:", uint8(factory.CREATE2_PREFIX()));
    }
}

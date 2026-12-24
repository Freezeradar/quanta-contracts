// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {QuantaVaultFactory} from "../src/QuantaVaultFactory.sol";

/// @notice Deploys the factory to an EVM chain. For TRON use
///         script/tron/deploy-factory.mjs.
///
///   forge script script/DeployFactory.s.sol:DeployFactory \
///     --rpc-url sepolia --private-key $DEPLOYER_KEY --broadcast --verify
contract DeployFactory is Script {
    function run() external returns (QuantaVaultFactory factory) {
        vm.startBroadcast();
        factory = new QuantaVaultFactory(0xff);
        vm.stopBroadcast();

        console.log("QuantaVaultFactory deployed at:", address(factory));
        console.log("CREATE2_PREFIX:", uint8(factory.CREATE2_PREFIX()));
    }
}

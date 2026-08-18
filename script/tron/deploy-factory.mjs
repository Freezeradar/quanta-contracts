#!/usr/bin/env node
// Deploys ZeroRiskVaultFactory to TRON (Nile testnet, later mainnet).
//
// Foundry cannot broadcast to the TVM, so TRON deployment goes through
// TronWeb directly against the SAME compiled artifact `forge build`
// produces -- run `forge build` first. TVM is largely EVM-opcode
// compatible for a contract this simple (no exotic EVM opcodes, standard
// CREATE2/DELEGATECALL usage), but this has NOT been independently verified
// against TRON's own solc build. Treat the resulting deployment as a
// candidate to verify thoroughly on Nile -- confirm computeVaultAddress
// predictions match real deployed addresses (see the Phase 1 completion
// test) -- before ever pointing this at TRON mainnet.
//
// Usage:
//   TRON_PRIVATE_KEY=... TRON_RPC=https://nile.trongrid.io \
//     node script/tron/deploy-factory.mjs

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { TronWeb } from "tronweb";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const artifactPath = path.join(__dirname, "../../out/ZeroRiskVaultFactory.sol/ZeroRiskVaultFactory.json");
const artifact = JSON.parse(readFileSync(artifactPath, "utf8"));

const privateKey = process.env.TRON_PRIVATE_KEY;
const rpc = process.env.TRON_RPC || "https://nile.trongrid.io";
if (!privateKey) {
	console.error("Missing TRON_PRIVATE_KEY");
	process.exit(1);
}

const tronWeb = new TronWeb({ fullHost: rpc, privateKey });

// CREATE2_PREFIX = 0x41 for TRON -- see the prefix note in
// ZeroRiskVaultFactory.sol. This is NOT the same value used on EVM chains.
const CREATE2_PREFIX_TRON = "0x41";

async function main() {
	console.log(`Deploying ZeroRiskVaultFactory to ${rpc} with CREATE2_PREFIX=${CREATE2_PREFIX_TRON}...`);
	const contract = await tronWeb.contract().new({
		abi: artifact.abi,
		bytecode: artifact.bytecode.object,
		parameters: [CREATE2_PREFIX_TRON],
		feeLimit: 1_500_000_000,
		callValue: 0,
	});
	console.log("Deployed at (base58):", tronWeb.address.fromHex(contract.address));
	console.log("Deployed at (hex):", contract.address);
}

main().catch((err) => {
	console.error(err);
	process.exit(1);
});

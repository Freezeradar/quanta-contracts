#!/usr/bin/env node
// Deploys the factory to TRON. Foundry cannot send TRON transactions, so this
// uses TronWeb with the output of `forge build`.
//
// The code is compiled with the normal Solidity compiler and not with TRON's
// own build of it. Test on Nile before using it on mainnet.
//
//   TRON_PRIVATE_KEY=... TRON_RPC=https://nile.trongrid.io \
//     node script/tron/deploy-factory.mjs
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { TronWeb } from "tronweb";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const artifactPath = path.join(__dirname, "../../out/QuantaVaultFactory.sol/QuantaVaultFactory.json");
const artifact = JSON.parse(readFileSync(artifactPath, "utf8"));

const privateKey = process.env.TRON_PRIVATE_KEY;
const rpc = process.env.TRON_RPC || "https://nile.trongrid.io";
if (!privateKey) {
	console.error("Missing TRON_PRIVATE_KEY");
	process.exit(1);
}

const tronWeb = new TronWeb({ fullHost: rpc, privateKey });

// 0x41 on TRON, 0xff on EVM chains.
const CREATE2_PREFIX_TRON = "0x41";

async function main() {
	console.log(`Deploying QuantaVaultFactory to ${rpc} with CREATE2_PREFIX=${CREATE2_PREFIX_TRON}...`);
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

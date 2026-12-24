#!/usr/bin/env node
// quantactl: withdraw from Quanta vaults without FreezeRadar.
//
// It talks to the contracts through any public RPC endpoint and uses only your
// own keys. The full guide is in ../RECOVERY.md.
//
//   quantactl derive     --chain <ethereum|tron> --rpc <url> --factory <addr> --policy <addr> --from <n> --to <n>
//   quantactl scan       --chain <ethereum|tron> --rpc <url> --factory <addr> --policy <addr> --from <n> --to <n> --tokens <addr,addr,...>
//   quantactl deploy     --chain <ethereum|tron> --rpc <url> --factory <addr> --policy <addr> --index <n>
//   quantactl withdraw   --chain <ethereum|tron> --rpc <url> --vault <addr> --token <addr|native> --to <addr> --amount <raw|max>
//   quantactl drain-all  --chain <ethereum|tron> --rpc <url> --factory <addr> --policy <addr> --from <n> --to <n> --tokens <addr,addr,...> --to-address <addr>
//
// Keys come from the environment, so they do not end up in your shell history:
//   QUANTA_SENDER_KEY  pays the gas for deploying, any funded key works
//   QUANTA_OWNER_KEY   the owner key of your policy, signs withdrawals
//
// If the owner is a Safe multisig, send the same calls from the Safe instead.

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FACTORY_ABI = JSON.parse(readFileSync(path.join(__dirname, "abi-factory.json"), "utf8"));
const VAULT_ABI = JSON.parse(readFileSync(path.join(__dirname, "abi-vault.json"), "utf8"));

const ERC20_ABI = [
	{ type: "function", name: "balanceOf", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] },
	{ type: "function", name: "symbol", stateMutability: "view", inputs: [], outputs: [{ type: "string" }] },
	{ type: "function", name: "decimals", stateMutability: "view", inputs: [], outputs: [{ type: "uint8" }] },
];

function parseArgs(argv) {
	const args = { _: [] };
	for (let i = 0; i < argv.length; i++) {
		const token = argv[i];
		if (token.startsWith("--")) {
			const key = token.slice(2);
			const next = argv[i + 1];
			if (next === undefined || next.startsWith("--")) {
				args[key] = true;
			} else {
				args[key] = next;
				i++;
			}
		} else {
			args._.push(token);
		}
	}
	return args;
}

function requireArg(args, name) {
	if (!args[name]) {
		console.error(`Missing required --${name}`);
		process.exit(1);
	}
	return args[name];
}

function requireEnv(name) {
	const value = process.env[name];
	if (!value) {
		console.error(`Missing required environment variable ${name}`);
		process.exit(1);
	}
	return value;
}

function indexRange(args) {
	const from = BigInt(requireArg(args, "from"));
	const to = BigInt(requireArg(args, "to"));
	if (to < from) {
		console.error("--to must be >= --from");
		process.exit(1);
	}
	const indices = [];
	for (let i = from; i <= to; i++) indices.push(i);
	return indices;
}

// drain-all continues after an error, for example a frozen vault, and lists at
// the end what could not be withdrawn.
function stepRunner() {
	const failed = [];
	return {
		async step(label, fn) {
			try {
				await fn(label);
			} catch (error) {
				console.error(`${label} FAILED: ${error.shortMessage ?? error.message}`);
				failed.push(label);
			}
		},
		finish() {
			if (failed.length > 0) throw new Error(`NOT everything was recovered. Failed: ${failed.join("; ")}`);
			console.log("Done: every balance found in this range was withdrawn.");
		},
	};
}

// ---------------------------------------------------------------------
// EVM chains
// ---------------------------------------------------------------------

async function evmClient(rpcUrl) {
	const { createPublicClient, http } = await import("viem");
	return createPublicClient({ transport: http(rpcUrl) });
}

async function evmWalletClient(rpcUrl, privateKeyHex) {
	const { createWalletClient, http } = await import("viem");
	const { privateKeyToAccount } = await import("viem/accounts");
	const account = privateKeyToAccount(privateKeyHex.startsWith("0x") ? privateKeyHex : `0x${privateKeyHex}`);
	return {
		account,
		wallet: createWalletClient({ account, transport: http(rpcUrl) }),
	};
}

// Waits for the receipt and throws if the transaction failed.
async function evmSend(client, { account, wallet }, label, call) {
	const hash = await wallet.writeContract({ ...call, account, chain: null });
	console.log(`${label} tx: ${hash}`);
	const receipt = await client.waitForTransactionReceipt({ hash });
	if (receipt.status !== "success") throw new Error(`${label} REVERTED on-chain: ${hash}`);
	console.log(`${label} confirmed`);
}

async function evmComputeVaultAddress(client, factory, policy, index) {
	return client.readContract({
		address: factory,
		abi: FACTORY_ABI,
		functionName: "computeVaultAddress",
		args: [policy, index],
	});
}

async function evmIsDeployed(client, factory, policy, index) {
	return client.readContract({
		address: factory,
		abi: FACTORY_ABI,
		functionName: "isDeployed",
		args: [policy, index],
	});
}

async function evmDerive(args) {
	const client = await evmClient(requireArg(args, "rpc"));
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	for (const index of indexRange(args)) {
		const address = await evmComputeVaultAddress(client, factory, policy, index);
		console.log(`${index}\t${address}`);
	}
}

async function evmScan(args) {
	const client = await evmClient(requireArg(args, "rpc"));
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	const tokens = (args.tokens || "").split(",").filter(Boolean);
	const report = [];

	for (const index of indexRange(args)) {
		const address = await evmComputeVaultAddress(client, factory, policy, index);
		const deployed = await evmIsDeployed(client, factory, policy, index);
		const nativeBalance = await client.getBalance({ address });
		const balances = { native: nativeBalance.toString() };
		for (const token of tokens) {
			try {
				balances[token] = (
					await client.readContract({ address: token, abi: ERC20_ABI, functionName: "balanceOf", args: [address] })
				).toString();
			} catch {
				balances[token] = "error";
			}
		}
		report.push({ index: index.toString(), address, deployed, balances });
	}

	console.log(JSON.stringify(report, null, 2));
}

async function evmDeploy(args) {
	const rpc = requireArg(args, "rpc");
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	const index = BigInt(requireArg(args, "index"));
	const key = requireEnv("QUANTA_SENDER_KEY");

	const client = await evmClient(rpc);
	const sender = await evmWalletClient(rpc, key);
	console.log(`Deploying vault index ${index} under policy ${policy} from ${sender.account.address}...`);
	await evmSend(client, sender, "deploy", {
		address: factory,
		abi: FACTORY_ABI,
		functionName: "deployVault",
		args: [policy, index],
	});
}

// A call to an address without code succeeds and does nothing.
async function assertEvmContract(client, vault) {
	const code = await client.getCode({ address: vault });
	if (!code || code === "0x") throw new Error(`${vault} is not deployed yet, run "deploy" for its index first`);
}

async function evmWithdraw(args) {
	const rpc = requireArg(args, "rpc");
	const vault = requireArg(args, "vault");
	const token = requireArg(args, "token");
	const to = requireArg(args, "to");
	const amountArg = requireArg(args, "amount");
	const key = requireEnv("QUANTA_OWNER_KEY");

	const client = await evmClient(rpc);
	const owner = await evmWalletClient(rpc, key);
	await assertEvmContract(client, vault);

	if (token === "native") {
		const amount = amountArg === "max" ? await client.getBalance({ address: vault }) : BigInt(amountArg);
		console.log(`Withdrawing ${amount} wei native from ${vault} to ${to} (signer ${owner.account.address})...`);
		await evmSend(client, owner, "withdraw", {
			address: vault,
			abi: VAULT_ABI,
			functionName: "ownerWithdrawNative",
			args: [to, amount],
		});
	} else {
		const amount =
			amountArg === "max"
				? await client.readContract({ address: token, abi: ERC20_ABI, functionName: "balanceOf", args: [vault] })
				: BigInt(amountArg);
		console.log(`Withdrawing ${amount} of ${token} from ${vault} to ${to} (signer ${owner.account.address})...`);
		await evmSend(client, owner, "withdraw", {
			address: vault,
			abi: VAULT_ABI,
			functionName: "ownerWithdraw",
			args: [token, to, amount],
		});
	}
}

async function evmDrainAll(args) {
	const rpc = requireArg(args, "rpc");
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	const tokens = (args.tokens || "").split(",").filter(Boolean);
	const destination = requireArg(args, "to-address");
	const senderKey = requireEnv("QUANTA_SENDER_KEY");
	const ownerKey = requireEnv("QUANTA_OWNER_KEY");

	const client = await evmClient(rpc);
	const sender = await evmWalletClient(rpc, senderKey);
	const owner = await evmWalletClient(rpc, ownerKey);

	const run = stepRunner();
	for (const index of indexRange(args)) await run.step(`[${index}]`, async () => {
		const address = await evmComputeVaultAddress(client, factory, policy, index);
		let deployed = await evmIsDeployed(client, factory, policy, index);
		const nativeBalance = await client.getBalance({ address });

		// If a balance cannot be read, report this vault as failed, not as empty.
		const tokenBalances = {};
		for (const token of tokens) {
			tokenBalances[token] = await client.readContract({
				address: token,
				abi: ERC20_ABI,
				functionName: "balanceOf",
				args: [address],
			});
		}
		const hasAnyFunds = nativeBalance > 0n || Object.values(tokenBalances).some((b) => b > 0n);
		if (!hasAnyFunds) {
			console.log(`[${index}] ${address}: empty`);
			return;
		}

		if (!deployed) {
			console.log(`[${index}] ${address}: not deployed yet, deploying...`);
			// Must be confirmed first, or the gas estimate for the withdrawal is wrong.
			await evmSend(client, sender, `[${index}] deploy`, {
				address: factory,
				abi: FACTORY_ABI,
				functionName: "deployVault",
				args: [policy, index],
			});
			deployed = true;
		}

		if (nativeBalance > 0n) {
			await run.step(`[${index}] withdraw ${nativeBalance} wei`, (label) => evmSend(client, owner, label, {
				address,
				abi: VAULT_ABI,
				functionName: "ownerWithdrawNative",
				args: [destination, nativeBalance],
			}));
		}
		for (const [token, balance] of Object.entries(tokenBalances)) {
			if (balance > 0n) {
				await run.step(`[${index}] withdraw ${balance} of ${token}`, (label) => evmSend(client, owner, label, {
					address,
					abi: VAULT_ABI,
					functionName: "ownerWithdraw",
					args: [token, destination, balance],
				}));
			}
		}
	});
	run.finish();
}

// ---------------------------------------------------------------------
// TRON
// ---------------------------------------------------------------------

// TRON's zero address. Read-only calls need some sender address, even without a
// key.
const TRON_ZERO_ADDRESS = "T9yD14Nj9j7xAB4dbGeiX9h8unkKHxuWwb";

// Upper limit only, unused energy is not charged. Deploying a vault takes about
// 7 TRX with the current factory and about 164 TRX with the first version.
const TRON_FEE_LIMIT = 300_000_000; // 300 TRX

async function tronClient(rpcUrl, privateKeyHex) {
	const { TronWeb } = await import("tronweb");
	const tronWeb = new TronWeb({
		fullHost: rpcUrl,
		privateKey: privateKeyHex ? privateKeyHex.replace(/^0x/, "") : undefined,
	});
	if (!privateKeyHex) tronWeb.setAddress(TRON_ZERO_ADDRESS);
	return tronWeb;
}

function tronAbiFunction(abi, name) {
	return abi.find((f) => f.type === "function" && f.name === name);
}

// TronWeb returns a single value inside an array.
function unwrapSingle(result) {
	return Array.isArray(result) ? result[0] : result;
}

async function waitForTronConfirmation(tronWeb, txID, { timeoutMs = 60000, intervalMs = 3000 } = {}) {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		const info = await tronWeb.trx.getTransactionInfo(txID);
		if (info && info.receipt) return info;
		await new Promise((resolve) => setTimeout(resolve, intervalMs));
	}
	throw new Error(`Timed out waiting for confirmation of ${txID}`);
}

// Waits for the receipt and throws if the contract call failed.
async function tronSend(tronWeb, label, method) {
	const tx = await method.send({ feeLimit: TRON_FEE_LIMIT });
	console.log(`${label} tx: ${tx}`);
	const info = await waitForTronConfirmation(tronWeb, tx);
	if (info.receipt.result !== "SUCCESS") {
		throw new Error(`${label} FAILED on-chain (${info.receipt.result ?? "no result"}): ${tx}`);
	}
	console.log(`${label} confirmed`);
}

async function tronDerive(args) {
	const tronWeb = await tronClient(requireArg(args, "rpc"));
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	const contract = await tronWeb.contract(FACTORY_ABI, factory);
	for (const index of indexRange(args)) {
		const address = unwrapSingle(await contract.computeVaultAddress(policy, index).call());
		console.log(`${index}\t${tronWeb.address.fromHex(address)}`);
	}
}

async function tronScan(args) {
	const tronWeb = await tronClient(requireArg(args, "rpc"));
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	const tokens = (args.tokens || "").split(",").filter(Boolean);
	const factoryContract = await tronWeb.contract(FACTORY_ABI, factory);
	const report = [];

	for (const index of indexRange(args)) {
		const addressHex = unwrapSingle(await factoryContract.computeVaultAddress(policy, index).call());
		const address = tronWeb.address.fromHex(addressHex);
		const deployed = unwrapSingle(await factoryContract.isDeployed(policy, index).call());
		const nativeBalance = await tronWeb.trx.getBalance(address);
		const balances = { native: String(nativeBalance) };
		for (const token of tokens) {
			try {
				const tokenContract = await tronWeb.contract(ERC20_ABI, token);
				balances[token] = String(await tokenContract.balanceOf(address).call());
			} catch {
				balances[token] = "error";
			}
		}
		report.push({ index: index.toString(), address, deployed, balances });
	}

	console.log(JSON.stringify(report, null, 2));
}

async function tronDeploy(args) {
	const rpc = requireArg(args, "rpc");
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	const index = requireArg(args, "index");
	const key = requireEnv("QUANTA_SENDER_KEY");

	const tronWeb = await tronClient(rpc, key);
	const contract = await tronWeb.contract(FACTORY_ABI, factory);
	console.log(`Deploying vault index ${index} under policy ${policy} on TRON...`);
	await tronSend(tronWeb, "deploy", contract.deployVault(policy, index));
}

async function tronWithdraw(args) {
	const rpc = requireArg(args, "rpc");
	const vault = requireArg(args, "vault");
	const token = requireArg(args, "token");
	const to = requireArg(args, "to");
	const amountArg = requireArg(args, "amount");
	const key = requireEnv("QUANTA_OWNER_KEY");

	const tronWeb = await tronClient(rpc, key);
	const vaultContract = await tronWeb.contract(VAULT_ABI, vault);

	if (token === "native") {
		const amount = amountArg === "max" ? await tronWeb.trx.getBalance(vault) : amountArg;
		console.log(`Withdrawing ${amount} sun native from ${vault} to ${to}...`);
		await tronSend(tronWeb, "withdraw", vaultContract.ownerWithdrawNative(to, amount));
	} else {
		const tokenContract = await tronWeb.contract(ERC20_ABI, token);
		const amount = amountArg === "max" ? await tokenContract.balanceOf(vault).call() : amountArg;
		console.log(`Withdrawing ${amount} of ${token} from ${vault} to ${to}...`);
		await tronSend(tronWeb, "withdraw", vaultContract.ownerWithdraw(token, to, amount));
	}
}

async function tronDrainAll(args) {
	const rpc = requireArg(args, "rpc");
	const factory = requireArg(args, "factory");
	const policy = requireArg(args, "policy");
	const tokens = (args.tokens || "").split(",").filter(Boolean);
	const destination = requireArg(args, "to-address");
	const senderKey = requireEnv("QUANTA_SENDER_KEY");
	const ownerKey = requireEnv("QUANTA_OWNER_KEY");

	const senderTron = await tronClient(rpc, senderKey);
	const ownerTron = await tronClient(rpc, ownerKey);
	const factoryContract = await senderTron.contract(FACTORY_ABI, factory);

	const run = stepRunner();
	for (const index of indexRange(args)) await run.step(`[${index}]`, async () => {
		const addressHex = unwrapSingle(await factoryContract.computeVaultAddress(policy, index).call());
		const address = senderTron.address.fromHex(addressHex);
		let deployed = unwrapSingle(await factoryContract.isDeployed(policy, index).call());
		const nativeBalance = BigInt(await senderTron.trx.getBalance(address));

		// If a balance cannot be read, report this vault as failed, not as empty.
		const tokenBalances = {};
		for (const token of tokens) {
			const tokenContract = await senderTron.contract(ERC20_ABI, token);
			tokenBalances[token] = BigInt(unwrapSingle(await tokenContract.balanceOf(address).call()));
		}
		const hasAnyFunds = nativeBalance > 0n || Object.values(tokenBalances).some((b) => b > 0n);
		if (!hasAnyFunds) {
			console.log(`[${index}] ${address}: empty`);
			return;
		}

		if (!deployed) {
			console.log(`[${index}] ${address}: not deployed yet, deploying...`);
			await tronSend(senderTron, `[${index}] deploy`, factoryContract.deployVault(policy, index));
			deployed = true;
		}

		const vaultContract = await ownerTron.contract(VAULT_ABI, address);
		if (nativeBalance > 0n) {
			await run.step(`[${index}] withdraw ${nativeBalance} sun`, (label) => tronSend(ownerTron, label, vaultContract.ownerWithdrawNative(destination, nativeBalance.toString())));
		}
		for (const [token, balance] of Object.entries(tokenBalances)) {
			if (balance > 0n) {
				await run.step(`[${index}] withdraw ${balance} of ${token}`, (label) => tronSend(ownerTron, label, vaultContract.ownerWithdraw(token, destination, balance.toString())));
			}
		}
	});
	run.finish();
}

// ---------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------

const HANDLERS = {
	ethereum: { derive: evmDerive, scan: evmScan, deploy: evmDeploy, withdraw: evmWithdraw, "drain-all": evmDrainAll },
	tron: { derive: tronDerive, scan: tronScan, deploy: tronDeploy, withdraw: tronWithdraw, "drain-all": tronDrainAll },
};

async function main() {
	const [command, ...rest] = process.argv.slice(2);
	const args = parseArgs(rest);

	if (!command || command === "--help" || command === "-h") {
		console.log(readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1, 18).join("\n"));
		process.exit(command ? 0 : 1);
	}

	const chain = requireArg(args, "chain");
	const chainHandlers = HANDLERS[chain];
	if (!chainHandlers) {
		console.error(`Unknown --chain "${chain}". Supported: ${Object.keys(HANDLERS).join(", ")}`);
		process.exit(1);
	}
	const handler = chainHandlers[command];
	if (!handler) {
		console.error(`Unknown command "${command}". Supported: ${Object.keys(chainHandlers).join(", ")}`);
		process.exit(1);
	}

	await handler(args);
}

main().catch((err) => {
	console.error(err);
	process.exit(1);
});

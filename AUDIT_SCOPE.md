# Audit scope

Notes for auditors. The contracts have not been audited yet, and mainnet
deployment waits for the audit.

## Overview

Quanta gives businesses one deposit address per customer or payment. Money is
collected from there into weekly and monthly vaults and then into a treasury
wallet. A backend sends the collection transactions with an operator key. The
contracts limit what that key can do.

The most important rule:

> Whoever controls FreezeRadar's servers and operator key cannot send a
> customer's money to an address the customer has not allowed.

- **Chains:** Ethereum and TRON first, then BNB Chain and Polygon.
- **Tokens:** USDT and USDC. USDT on TRON returns `false` on success. Both tokens
  have 18 decimals on BNB Chain.
- **Size:** about 630 lines of Solidity without comments and blank lines.
- **Compiler:** 0.8.24, `via_ir`, 200 optimizer runs.

## In scope

| File | Content |
|---|---|
| `src/QuantaPolicy.sol` | Roles, allowed destinations and tokens, waiting times, `withdrawFromVaults` |
| `src/QuantaVault.sol` | Collection, owner withdrawal, `ownerExecute`, recovery, swap approval |
| `src/QuantaVaultFactory.sol` | Creation of policies and vaults with CREATE2 |
| `src/libraries/VaultClone.sol` | Init code of a vault |
| `src/libraries/GPv2Order.sol` | CoW order UID |
| `src/interfaces/*` | Interfaces |

Not in scope: the backend, and `cli/quantactl.mjs`, which only calls public
functions. Please report any contract behaviour that is only safe while the
backend behaves correctly.

## Design

- **No upgrades and no admin.** Policies and vaults are minimal proxies to two
  implementations that the factory creates in its constructor. A new version is a
  new factory.
- **One policy per customer and chain.** Vaults have no settings of their own and
  ask the policy on every call.
- **Vault data is part of the code.** `(policy, index)` sits at the end of the
  proxy, so there is no initializer. A policy is initialized in the transaction
  that creates it, and its address depends on every setting.
- **Vaults are deployed late.** An address can receive money before it has code.
- **Waiting times.** New destinations, treasury or backup wallet and a new
  operator take 24 hours. Removing a destination or the operator is immediate.

## Intended behaviour

Please check that these hold, and that nothing else gives the same power:

- **The owner is not restricted.** `ownerWithdraw`, `ownerWithdrawNative`,
  `ownerExecute` and `withdrawFromVaults` can send money anywhere. A stolen owner
  key means stolen money, so we recommend a Safe multisig.
- **Anyone can call `deployVault` and `createPolicy`.** Customers need this if
  FreezeRadar is gone. The address fixes the result, so there should be nothing
  to gain by calling first.
- **Anyone can call `executeRecovery` after 48 hours.** The money can only go to
  the backup wallet that was set when the recovery started, and only if it is
  still the current one.
- **Token transfers check the balance and not the return value**, because of USDT
  on TRON.
- **The operator cannot send to the backup wallet.** Otherwise a stolen operator
  key and a stolen backup key together would avoid the 48 hours.

## Please look closely at

- `VaultClone.sol`: the jump target, the offset of the arguments, and the six
  extra bytes that accept coins without calling the implementation.
- The CREATE2 prefix, `0xff` on EVM chains and `0x41` on TRON.
- TRON itself. The code is compiled with the normal Solidity compiler and not
  with TRON's own build. The two builds (`0.8.24` and `tv_0.8.24`) have the same
  function selectors but different bytecode. All 109 tests also pass with the
  contracts from TRON's build. That ran on an EVM and not on a TRON node.
- `ownerExecute`, which lets a vault call any contract.
- Reentrancy between collection, withdrawal and recovery of the same vault.
- `authorizeSwap`: can a stolen operator key send money elsewhere through a swap?
  Swaps are switched off and not used by the backend yet. They have not been
  tested against the real CoW contract.

## Known limits

- `authorizeSwap` takes the minimum price from the operator. A stolen operator key
  could sell at a very bad price. Swaps should stay off until the policy can set a
  lowest price.
- A recovery does not expire. After 48 hours it can be executed at any time until
  the owner cancels it.
- A token issuer can freeze a vault in its own token. The contracts cannot do
  anything about that.

## Tests

109 tests, run with `forge test`:

| Suite | Tests | Content |
|---|---|---|
| `QuantaPolicyTest` | 18 | Roles and waiting times |
| `QuantaVaultTest` | 28 | Collection, withdrawal, recovery, reentrancy |
| `QuantaVaultFactoryTest` | 8 | Addresses and deployment |
| `QuantaSwapTest` | 11 | Limits of `authorizeSwap` |
| `TronUsdtTest` | 7 | Real code of USDT on TRON, with fee, blacklist and pause |
| `QuantaAttacksTest` | 15 | One attack per test |
| `QuantaNeverLockedTest` | 15 | The owner can always withdraw |
| `QuantaInvariantTest` | 7 | Random calls, six invariants |

## Static analysis

Slither ran on commit `8efae2e` on 2026-12-25 (`slither . --filter-paths
"lib/|test/|script/" --exclude-informational --exclude-optimization`). It
reported 23 results. We found no bug among them, but please check our reading:

| Detector | Where | Our reading |
|---|---|---|
| `arbitrary-send-eth` | `_sendValue` | Only reached through `ownerExecute`. The owner may send anywhere |
| `reentrancy-balance` | `withdrawFromVaults` | Owner only. Every amount goes where the owner chose, and the vault functions are `nonReentrant` |
| `incorrect-equality` | `amount == 0` | Refuses empty transfers |
| `unused-return` | `_transferToken` | Intended, the balance is checked instead (USDT on TRON) |
| `missing-zero-check` | `transferOwnership`, `sweepNative` | Zero cancels a pending transfer. `sweepNative` checks the destination list, which cannot hold zero |
| `calls-loop`, `reentrancy-events`, `timestamp` | several | Intended |

## Test networks

All addresses and test transactions are in
[`deployments/manifest.json`](./deployments/manifest.json).

- **Sepolia:** the current version is deployed at
  `0x27d0a2bb4Cf3aab2D0102f14844A9d89F1b9C28c`. The source of the
  factory, policy and vault is verified on Sourcify.
- **Nile (TRON):** only the first version is deployed. The current version still
  has to be deployed there.

Deploying a vault costs about 397,000 gas on Sepolia and about 72,000 energy on
TRON.

## Changes since the first version

- The first version used SafeERC20. USDT on TRON returns `false` on success, so it
  could never leave a vault, not even with `ownerWithdraw`. This was reproduced on
  Nile (`447d93ab5dbb802d59a3f0fc1172c4b945d6bb284f5d5612f524e16c5e3827ff`,
  `a3a8ca82f92072768cc9a80cd8f721fbc0ea9b7566b3335382be5deea72244e1`) and is fixed
  (`b0907f288858750f20c688de6880ffa7d0fa25390e73e1dc6f2dcc7f0db4f905`).
- Policies and vaults are minimal proxies, created only by the factory.
- New for the owner: `withdrawFromVaults`, `ownerExecute` and changing several
  destinations at once.
- The backup wallet can start a recovery itself, and a running recovery cannot be
  restarted.
- The operator can no longer send to the backup wallet and can never be the
  owner, treasury or backup wallet.
- Ownership transfer takes two steps.
- Vaults accept coins from senders that forward only 2300 gas.

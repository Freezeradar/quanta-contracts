# Quanta contracts

Smart contracts behind Quanta, the deposit vault service of FreezeRadar Tools.
Every payment gets its own address, money is collected into the customer's
treasury wallet, and the customer keeps the only key that can withdraw freely.

FreezeRadar runs the collection with an operator key. That key can only send
money to addresses the customer has allowed. If our servers were hacked or shut
down, the money would still belong to the customer. [RECOVERY.md](./RECOVERY.md)
explains how to withdraw without us.

> The contracts have not been audited yet and are only deployed on test networks.

## Contracts

| Contract | What it does |
|---|---|
| [`QuantaPolicy`](./src/QuantaPolicy.sol) | The rules of one customer: owner, operator, treasury, backup wallet, allowed destinations and tokens |
| [`QuantaVault`](./src/QuantaVault.sol) | Holds the money of one deposit, weekly or monthly address |
| [`QuantaVaultFactory`](./src/QuantaVaultFactory.sol) | Creates policies and vaults and computes their addresses, one per chain |

The contracts cannot be upgraded and have no admin key.

## Who can do what

| | |
|---|---|
| **Owner** (customer) | Withdraws anything to any address, at any time. Changes the rules. |
| **Operator** (FreezeRadar) | Collects into the treasury, an allowed address or another vault of the same customer. Cannot withdraw. |
| **Backup wallet** (customer) | Can start a recovery if the owner key is lost. It takes 48 hours and the owner can cancel it. |
| **Anyone** | Can deploy a vault or policy and execute a finished recovery. This gives them no rights. |

New destinations and a new operator take 24 hours to become active. Removing
them works at once. Companies should use a Safe multisig as owner, because
whoever has the owner key has the money.

How often money is collected, and how much may stay in a vault, is decided by the
service and not by the contracts.

## Development

You need [Foundry](https://book.getfoundry.sh/).

```bash
forge install
forge build
forge test
```

A good place to start reading is `test/QuantaAttacks.t.sol`, with one attack per
test, and `test/invariant/`, which makes random calls and checks that money never
reaches an address the owner did not allow.

Deployment: [`script/DeployFactory.s.sol`](./script/DeployFactory.s.sol) for EVM
chains, [`script/tron/deploy-factory.mjs`](./script/tron/deploy-factory.mjs) for
TRON. Addresses are in
[`deployments/manifest.json`](./deployments/manifest.json).

## Former name

Until December 2026 the product was called Zero Risk. The first version is
listed on the test network explorers as `ZeroRiskVault`, `ZeroRiskPolicy` and
`ZeroRiskVaultFactory`.

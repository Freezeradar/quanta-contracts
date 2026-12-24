# Quanta contracts

Open-source, immutable custody contracts behind FreezeRadar's Quanta
managed deposit vault service. Published here so anyone — a customer, an
auditor, or an unrelated third party — can independently verify exactly what
FreezeRadar can and cannot do with funds these contracts hold.

**The core guarantee, in one sentence:** a compromise of FreezeRadar's
infrastructure alone can never move your funds to a destination you did not
authorize. See [`RECOVERY.md`](./RECOVERY.md) for how to get your funds out
without any involvement from FreezeRadar at all, and the security section
below for exactly which rules are enforced on-chain versus off-chain.

The product was called Zero Risk until 2026-12-24. The first version, verified on
the test network explorers before that, is listed there as `ZeroRiskVault`,
`ZeroRiskPolicy` and `ZeroRiskVaultFactory`.

## Contracts

| Contract | Purpose |
|---|---|
| [`QuantaPolicy`](./src/QuantaPolicy.sol) | Per-tenant custody rules: owner, treasury, backup wallet, operator, destination allowlist, supported tokens. Every authorization decision a vault makes defers to its policy. |
| [`QuantaVault`](./src/QuantaVault.sol) | One instance per deposit/weekly/monthly address, deployed lazily via CREATE2. Holds funds; sweeps, owner withdrawals, guardian recovery, and CoW swap authorization all live here. |
| [`QuantaVaultFactory`](./src/QuantaVaultFactory.sol) | One per chain. Computes deterministic vault addresses and deploys them permissionlessly — required so the independent recovery path works even with FreezeRadar completely offline. |

All three are **immutable and non-upgradeable**. There is no admin key that
can change their logic after deployment — see
[`QuantaVault.sol`](./src/QuantaVault.sol)'s Upgradeability note.

## Security model

- **On-chain, enforced even against a fully compromised operator key:**
  operator identity, the destination allowlist (24h timelock to add, instant
  to remove), guardian recovery targeting only the pre-set backup wallet,
  the supported-token allowlist, and CoW swap constraints.
- **Off-chain, owner-configurable, violating it costs money but not funds:**
  consolidation scheduling, per-vault balance caps, swap preferences.
- **`owner` is the one deliberately unrestricted authority** —
  `ownerWithdraw`/`ownerWithdrawNative` can send anywhere, no timelock. This
  is your key, not FreezeRadar's. Enterprise tenants should make `owner` a
  Safe multisig rather than a single EOA — see `QuantaVault.sol`'s owner
  withdrawal NatSpec for why.

Full threat model, phased rollout plan, and rationale for every design
decision live in FreezeRadar's internal Quanta implementation plan; this
repository is the audited, publicly-verifiable subset of that plan that
actually touches funds.

## Development

This project uses [Foundry](https://book.getfoundry.sh/).

```bash
forge install   # if lib/ isn't already populated
forge build
forge test -vv  # includes the invariant/fuzz suite under test/invariant/
```

The invariant suite (`test/invariant/`) is the load-bearing test: it fuzzes
long randomized sequences of operator/owner actions across a tree of vaults
and asserts that no operator-triggered transfer ever reaches a destination
outside the policy's allowlist. If you're reviewing this repo for the first
time, start there.

## Deployment status

See [`deployments/manifest.json`](./deployments/manifest.json) for the
canonical list of deployed addresses per network, verification status, and
what's still blocking each one (audit, canary rollout, etc. — nothing here
goes to mainnet without both). EVM deployment goes through
[`script/DeployFactory.s.sol`](./script/DeployFactory.s.sol); TRON deployment
goes through [`script/tron/deploy-factory.mjs`](./script/tron/deploy-factory.mjs)
since Foundry cannot broadcast to the TVM.

## Independent recovery

[`RECOVERY.md`](./RECOVERY.md) and the [`cli/`](./cli) tool let you recover
funds directly from these contracts without any FreezeRadar service being
available. Read it now, not only when you need it.

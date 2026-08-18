# Recovering your funds without FreezeRadar

This document exists for one reason: **you should never have to trust that
FreezeRadar will always be there.** If FreezeRadar's servers are offline,
compromised, shut down permanently, or you simply cancelled the service, your
funds are still yours and still reachable. This page tells you exactly how,
using nothing but a block explorer or a small open-source script — no
FreezeRadar account, API key, or support ticket required.

Read this once when you set Zero Risk up, not just in an emergency. If it
only makes sense to you *after* something has gone wrong, it has failed at
its job.

## Why this is possible at all

Every Zero Risk deposit, weekly, and monthly address is a smart contract
("vault") deployed by an immutable, open-source factory contract. Two
properties make independent recovery possible:

1. **`owner` — your key — can always withdraw anything, to anywhere, with no
   FreezeRadar involvement, no timelock, and no permission from us.**
   FreezeRadar's automation key ("operator") can only move funds to
   destinations *you* pre-approved; it can never touch `ownerWithdraw`.
2. **Vault addresses are computed, not assigned.** Every vault address is a
   deterministic function of `(factory address, your policy address, an
   index number)`. You can recompute every address you were ever given
   without asking anyone, and the factory will deploy any of them for
   anyone who asks — deployment costs a little gas but grants no special
   access, so there is nothing to "unlock."

Contract source, deployed addresses, and verification links: see
[`deployments/manifest.json`](./deployments/manifest.json) and the
[Proof of Control](#proof-of-control) section of your dashboard while it's
still available to you.

## What you need

- **Your `owner` private key** (or your Safe/multisig signers, if you used
  the enterprise setup — see [Owner is a Safe](#owner-is-a-safe-multisig)
  below). This is the key that controls your policy. If you never held this
  key yourself, stop here and contact whoever does — FreezeRadar never has
  it.
- **Your policy contract address**, shown in your dashboard's Proof of
  Control page, or in any past `ZeroRiskPolicy` deployment transaction you
  or FreezeRadar sent from your account.
- **The factory contract address** for the chain you're recovering funds
  from — a fixed, published address per chain and per contract version, in
  [`deployments/manifest.json`](./deployments/manifest.json).
- **An RPC endpoint** for that chain. Any public one works
  (e.g. a public Ethereum or TRON node) — you do not need FreezeRadar's.
- **A destination address you control** — ideally your existing backup
  wallet, though it does not have to be.

None of this requires FreezeRadar to be reachable.

## Option A — the `zeroriskctl` script (recommended for many addresses)

`zeroriskctl` is a small, self-contained CLI in [`cli/`](./cli) that talks
directly to the contracts. It has no dependency on any FreezeRadar service —
read the ~500 lines of [`cli/zeroriskctl.mjs`](./cli/zeroriskctl.mjs)
yourself before trusting it with real funds; that is the point of it being
short and unobfuscated.

```bash
cd cli
npm install
```

Private keys are read from environment variables, never from command
arguments, so they never end up in your shell history:

```bash
export ZERORISK_OWNER_KEY=0x...      # your policy's owner key
export ZERORISK_SENDER_KEY=0x...     # pays gas to deploy any undeployed vault
                                      # (any funded key works -- deployment is
                                      # permissionless and grants no access)
```

**1. See what you have.** `scan` checks a range of vault indices for balances
— including vaults that were never deployed, since they can still hold
funds sent to their computed address:

```bash
node zeroriskctl.mjs scan \
  --chain ethereum \
  --rpc https://ethereum-rpc.publicnode.com \
  --factory 0xFACTORY... \
  --policy 0xYOURPOLICY... \
  --from 0 --to 999 \
  --tokens 0xdAC17F958D2ee523a2206206994597C13D831ec7
```

(`--tokens` accepts a comma-separated list of ERC-20/TRC-20 contract
addresses; native balance is always checked.)

**2. Drain everything to one address.** `drain-all` deploys any undeployed
vault that holds funds, then withdraws every balance found in the range to
`--to-address`:

```bash
node zeroriskctl.mjs drain-all \
  --chain ethereum \
  --rpc https://ethereum-rpc.publicnode.com \
  --factory 0xFACTORY... \
  --policy 0xYOURPOLICY... \
  --from 0 --to 999 \
  --tokens 0xdAC17F958D2ee523a2206206994597C13D831ec7 \
  --to-address 0xYOUR_DESTINATION...
```

For TRON, use `--chain tron` and a TRON RPC/API endpoint instead — the same
two commands work identically; TronWeb handles the TVM-specific transaction
format.

**Who pays gas, and how much?** You do, from `ZERORISK_SENDER_KEY` (deploys)
and `ZERORISK_OWNER_KEY` (withdrawals) — FreezeRadar is not involved in this
flow at all. Budget roughly one deploy transaction plus one-to-two withdrawal
transactions *per non-empty vault*. On Ethereum at typical gas prices that's
a few dollars per vault; on TRON, budget for TRX to cover energy if you have
none staked/delegated. Scan first so you know how many vaults actually need
draining before you commit gas.

## Option B — a block explorer, by hand (works for a handful of addresses)

If you don't want to run a script, or only have a few vaults to recover, you
can do this entirely through Etherscan / BscScan / Tronscan's "Write
Contract" and "Read Contract" tabs, connecting your wallet (MetaMask,
TronLink, etc.) directly.

1. Open the **factory contract** on the relevant explorer (address in
   [`deployments/manifest.json`](./deployments/manifest.json)) and go to
   **Contract → Read Contract**.
2. Call `computeVaultAddress(policy, index)` with your policy address and
   an index (0, 1, 2, ... — deposit addresses are usually the low indices;
   check your dashboard export or past transaction history if you're unsure
   which indices were ever assigned to you).
3. For each resulting address, check its balance (native, and any token via
   that token contract's `balanceOf`).
4. If a vault with a balance shows **no contract code** on the explorer, go
   back to the factory's **Write Contract** tab, connect your wallet, and
   call `deployVault(policy, index)` — anyone can call this, it costs gas
   and grants no special access.
5. Open the **vault address itself** on the explorer, go to **Write
   Contract**, connect the wallet holding your `owner` key, and call:
   - `ownerWithdraw(token, to, amount)` for an ERC-20/TRC-20 balance, or
   - `ownerWithdrawNative(to, amount)` for the native asset.

Repeat per vault. This is the same sequence `zeroriskctl` automates.

## Guardian recovery (if you don't have your owner key, only your backup wallet)

If you've lost the `owner` key entirely but your **backup wallet** is safe,
you don't need FreezeRadar to still be running to use it — but you do need
someone (originally FreezeRadar's operator key, but *anyone* could
technically call this, since a delayed guardian recovery to your own fixed
backup wallet is not a privileged action) to call `proposeRecovery(token)` on
each vault, wait 48 hours, then `executeRecovery(token)`. If FreezeRadar is
gone, you will need someone else with basic tooling to submit these two
transactions on your behalf — they cannot redirect funds anywhere but your
backup wallet, which was fixed in your policy before they lost access. If
your circumstance requires this and you have no technical contact, this is
the one recovery path that genuinely needs outside help; everything else in
this document does not.

## Owner is a Safe multisig

If you set your policy's `owner` to a Safe (the enterprise-recommended
setup), `ownerWithdraw` / `ownerWithdrawNative` must be called as a Safe
transaction, signed by the required threshold of your own signers, using
Safe's own UI or CLI (`app.safe.global` or the `safe-cli`) pointed at your
Safe address — not `zeroriskctl`, which only submits directly from a single
EOA key. The target contract, function, and arguments are identical to
Option A/B above; only the signing step differs. This is the entire reason
Safe-as-owner is recommended: recovery still requires your own threshold of
signers, with no FreezeRadar involvement at any step.

## Verifying you can trust this document

- The contracts are immutable — nothing here can be changed by FreezeRadar
  after deployment. Read [`src/ZeroRiskVault.sol`](./src/ZeroRiskVault.sol)
  and confirm `ownerWithdraw` has no destination restriction yourself.
- [`deployments/manifest.json`](./deployments/manifest.json) lists the exact
  deployed address, bytecode hash, and block-explorer verification link for
  every chain and version — cross-check any address before you send a
  transaction to it.
- This repository is public. Fork it, read it, and run
  `forge test -vv` yourself; the invariant suite under `test/invariant/`
  exists specifically to prove no operator-triggered action can ever reach a
  destination you didn't authorize.

If anything in your dashboard, an email, or any other channel claiming to be
FreezeRadar ever asks you to do something *other* than what's described here
to "recover" or "unlock" your funds — including sending funds to a new
address, sharing your `owner` key, or approving an unfamiliar transaction —
treat it as a scam and use the steps above instead.

# Recovering your funds without FreezeRadar

This document exists for one reason: **you should never have to trust that
FreezeRadar will always be there.** If FreezeRadar's servers are offline,
compromised, shut down permanently, or you simply cancelled the service, your
funds are still yours and still reachable. This page tells you exactly how,
using nothing but a block explorer or a small open-source script — no
FreezeRadar account, API key, or support ticket required.

Read this once when you set Quanta up, not just in an emergency. If it
only makes sense to you *after* something has gone wrong, it has failed at
its job.

## Why this is possible at all

Every Quanta deposit, weekly, and monthly address is a smart contract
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
  Control page, or in any past `QuantaPolicy` deployment transaction you
  or FreezeRadar sent from your account.
- **The factory contract address** for the chain you're recovering funds
  from — a fixed, published address per chain and per contract version, in
  [`deployments/manifest.json`](./deployments/manifest.json).
- **An RPC endpoint** for that chain. Any public one works
  (e.g. a public Ethereum or TRON node) — you do not need FreezeRadar's.
- **A destination address you control** — ideally your existing backup
  wallet, though it does not have to be.

None of this requires FreezeRadar to be reachable.

## Option A — the `quantactl` script (recommended for many addresses)

`quantactl` is a small, self-contained CLI in [`cli/`](./cli) that talks
directly to the contracts. It has no dependency on any FreezeRadar service —
read the short source of [`cli/quantactl.mjs`](./cli/quantactl.mjs)
yourself before trusting it with real funds; that is the point of it being
short and unobfuscated.

```bash
cd cli
npm install
```

Private keys are read from environment variables, never from command
arguments, so they never end up in your shell history:

```bash
export QUANTA_OWNER_KEY=0x...      # your policy's owner key
export QUANTA_SENDER_KEY=0x...     # pays gas to deploy any undeployed vault
                                      # (any funded key works -- deployment is
                                      # permissionless and grants no access)
```

**1. See what you have.** `scan` checks a range of vault indices for balances
— including vaults that were never deployed, since they can still hold
funds sent to their computed address:

```bash
node quantactl.mjs scan \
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
node quantactl.mjs drain-all \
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

**Who pays gas, and how much?** You do, from `QUANTA_SENDER_KEY` (deploys)
and `QUANTA_OWNER_KEY` (withdrawals) — FreezeRadar is not involved in this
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

Repeat per vault. This is the same sequence `quantactl` automates.

**Many vaults at once.** With the current contract version your **policy
contract** can do all of this in one transaction: `withdrawFromVaults`, with one
entry `(index, token, to, amount)` per withdrawal and the zero address as the
token for the native asset. It also deploys vaults that have no code yet. Either
every entry succeeds or none does.

## Send a payment back to its sender

If somebody paid you with money you do not want, use the same call:
`withdrawFromVaults` with the index of that vault, the token, the **sender's
address** and the exact amount. Your owner key is enough, whatever FreezeRadar
says about the payment.

- Exchanges often pay from shared wallets. Ask the payer for a refund address
  before you send to one.
- If the sender is on a sanctions list, sending money to them can itself be
  illegal. Ask a lawyer first.

## Something else landed in a vault

`ownerExecute(target, value, data)` on the vault makes any call in the vault's
name, for example to move an NFT or a token with unusual rules. Only the owner
key can use it.

## When the token issuer has frozen a vault

Tether and Circle can freeze an address in their own token. Nobody, including
you and FreezeRadar, can then move that token until they lift it. Your key still
controls the vault, everything else in it, and every other vault.

## Check a deposit address before you give it out

If an attacker controlled FreezeRadar's servers, the contracts would still
keep existing vaults safe, but new "deposit addresses" could be the attacker's
own. So do not trust the API for this. Keep the factory and policy addresses
from your setup in your own configuration, and compute each address from the
`index` the API returns:

```bash
node quantactl.mjs derive \
  --chain ethereum \
  --rpc https://ethereum-rpc.publicnode.com \
  --factory 0xFACTORY... \
  --policy 0xYOURPOLICY... \
  --from 42 --to 42
```

If the result differs from the address you were given, do not use it.

## Guardian recovery (if you don't have your owner key, only your backup wallet)

If you've lost the `owner` key entirely but your **backup wallet** is safe,
you can recover on your own, even if FreezeRadar no longer exists. The backup
wallet itself may start a recovery. On each vault (a block explorer's "Write
Contract" tab is enough; run `deployVault` on the factory first if the vault
has no code yet):

1. Connect the **backup wallet** and call `proposeRecovery(token)`, with the
   zero address for the native asset.
2. Wait 48 hours. The owner, if anyone still holds that key, can veto with
   `cancelRecovery(token)` during this time.
3. Call `executeRecovery(token)` from any wallet. The full balance goes to
   your backup wallet and cannot go anywhere else.

FreezeRadar's operator key can start step 1 for you too, but nobody can
restart the 48-hour clock of a proposal that is already pending.

## Owner is a Safe multisig

If you set your policy's `owner` to a Safe (the enterprise-recommended
setup), `ownerWithdraw` / `ownerWithdrawNative` must be called as a Safe
transaction, signed by the required threshold of your own signers, using
Safe's own UI or CLI (`app.safe.global` or the `safe-cli`) pointed at your
Safe address — not `quantactl`, which only submits directly from a single
EOA key. The target contract, function, and arguments are identical to
Option A/B above; only the signing step differs. This is the entire reason
Safe-as-owner is recommended: recovery still requires your own threshold of
signers, with no FreezeRadar involvement at any step.

## Verifying you can trust this document

- The contracts are immutable — nothing here can be changed by FreezeRadar
  after deployment. Read [`src/QuantaVault.sol`](./src/QuantaVault.sol)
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

# Withdraw without FreezeRadar

You can get your money out of Quanta even if FreezeRadar is offline, hacked or
closed. You need your owner key and any public node, but no account and no
support ticket. Please read this once when you set Quanta up.

It works for two reasons:

1. Your **owner key** can withdraw everything to any address, at any time. Our
   operator key cannot do that.
2. Vault addresses are **computed** from the factory address, your policy
   address and a number, the index. You can compute all of them yourself, and
   anyone may deploy a vault that has no code yet.

## What you need

- **Your owner key.** FreezeRadar never has it. If your owner is a Safe, see
  [below](#if-the-owner-is-a-safe).
- **Your policy address**, from the panel or your recovery kit.
- **The factory address** of the chain, from
  [`deployments/manifest.json`](./deployments/manifest.json).
- **An RPC endpoint** of that chain. Any public one works.
- **An address to send the money to.**

## With the script

[`quantactl`](./cli/quantactl.mjs) talks directly to the contracts. It is one
file, so you can read it before you use it.

```bash
cd cli
npm install

export QUANTA_OWNER_KEY=0x...    # owner key of your policy
export QUANTA_SENDER_KEY=0x...   # pays for deploying vaults, any funded key
```

Look at your balances first. This also finds money in vaults that have not been
deployed:

```bash
node quantactl.mjs scan \
  --chain ethereum \
  --rpc https://ethereum-rpc.publicnode.com \
  --factory 0xFACTORY... \
  --policy 0xYOURPOLICY... \
  --from 0 --to 999 \
  --tokens 0xdAC17F958D2ee523a2206206994597C13D831ec7
```

`--tokens` takes one or more token addresses, separated by commas. The native
coin is always included.

Then withdraw everything to one address:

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

For TRON use `--chain tron` and a TRON endpoint.

You pay the network fees: one transaction for every vault that has to be
deployed and one for every balance. Both keys need some of the native coin.

## With a block explorer

For a few vaults you can use the "Read Contract" and "Write Contract" tabs of
Etherscan or Tronscan.

1. On the **factory**, call `computeVaultAddress(policy, index)` for index 0, 1,
   2 and so on, and check the balance of each address.
2. If a vault with money has no contract code yet, call
   `deployVault(policy, index)` on the factory. Any wallet can do this.
3. On the **vault**, connect your owner wallet and call
   `ownerWithdraw(token, to, amount)` or, for the native coin,
   `ownerWithdrawNative(to, amount)`.

To empty many vaults in one transaction, call `withdrawFromVaults` on your
**policy**. Each entry is `(index, token, to, amount)`, with the zero address as
token for the native coin. It deploys missing vaults as well. If one entry fails,
none of them is executed. Vaults of the first two contract versions do not have
this function.

## Send a payment back

Use the same `withdrawFromVaults` call with the index of the vault, the token,
the sender's address and the amount.

- Exchanges often pay from shared wallets. Ask the payer for a refund address.
- If the sender is on a sanctions list, paying them back may be illegal. Ask a
  lawyer first.

## Something unusual arrived

`ownerExecute(target, value, data)` lets the owner make any call from a vault,
for example to move an NFT.

## The token issuer froze a vault

Tether and Circle can freeze an address in their own token. Nobody can move that
token until they lift the freeze, neither you nor FreezeRadar. Everything else in
the vault, and all other vaults, can still be withdrawn.

## Check an address before you give it out

If our servers were hacked, they could show you deposit addresses that belong to
the attacker. To be safe, keep the factory and policy address in your own
configuration and compute each address from the index in the API response:

```bash
node quantactl.mjs derive \
  --chain ethereum \
  --rpc https://ethereum-rpc.publicnode.com \
  --factory 0xFACTORY... \
  --policy 0xYOURPOLICY... \
  --from 42 --to 42
```

If the result is different, do not use the address.

## If you lost the owner key

Your backup wallet can start a recovery. Do this for each vault and token, for
example on a block explorer. If the vault has no code yet, call `deployVault` on
the factory first.

1. Connect the **backup wallet** and call `proposeRecovery(token)`. Use the zero
   address for the native coin.
2. Wait 48 hours. During this time the owner key can stop it with
   `cancelRecovery(token)`.
3. Call `executeRecovery(token)` from any wallet. The full balance goes to the
   backup wallet.

## If the owner is a Safe

Send the same calls as a Safe transaction, in the Safe app or with `safe-cli`.
`quantactl` only works with a single key.

## Stay safe

Nobody needs your owner key to help you, and you never have to send money
anywhere to "unlock" it. If someone asks for either, it is a scam, even if the
message says it comes from FreezeRadar.

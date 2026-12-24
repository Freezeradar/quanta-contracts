# External Security Audit — Scope and Briefing

This document exists to get an independent auditor productive on day one,
without a scoping call. It is written for the auditor, not for internal use —
if you're an audit firm evaluating this engagement, start here.

## 1. What this is

Three immutable Solidity contracts implementing non-custodial deposit
consolidation for a crypto-custody product (FreezeRadar's "Quanta").
Customers (exchanges, businesses receiving many crypto payments) get
per-customer deposit addresses; funds accumulate and periodically sweep up a
configurable hierarchy (deposit → weekly → monthly → treasury) under a
policy the customer controls. These contracts are the entire trust boundary:
if they're correct, a compromise of the SaaS backend around them cannot
result in stolen funds.

**Target chains:** Ethereum and TRON first, then BNB Chain and Polygon, with the
same source. About 630 lines of Solidity without comments and blank lines.
**Tokens:** USDT and USDC. TRON's USDT returns `false` on success, and USDT and
USDC have 18 decimals on BNB Chain, so both deserve attention.

**This audit is the last blocking item before mainnet deployment.** No
audit has started yet. The current version runs on Sepolia (§8) and still has to be
deployed on Nile.

## 2. Core invariant (the one sentence that must hold)

> A compromise of FreezeRadar's infrastructure alone can never move a
> customer's funds to a destination the customer did not authorize.

Every other design decision in this repo exists to make that sentence true.
Where a design decision creates an *explicit, deliberate* exception (see §6),
it is documented as such, not hidden.

## 3. In scope

| File | Purpose |
|---|---|
| `src/QuantaPolicy.sol` | Per-tenant custody policy: owner/treasury/backup/operator, destination allowlist, supported-token registry, timelocked destination/operator changes, `withdrawFromVaults` (owner empties many vaults in one transaction) |
| `src/QuantaVault.sol` | Per-address vault: sweep (operator-only, destination-restricted), owner withdrawal and `ownerExecute` (unrestricted, see §6), guardian recovery (snapshot + 48h timelock), CoW swap authorization |
| `src/QuantaVaultFactory.sol` | Deterministic (CREATE2) creation of policies and vaults, both permissionless, one factory per chain |
| `src/libraries/VaultClone.sol` | Init code of a vault: a minimal proxy with `(policy, index)` in its own code, and six extra bytes that accept a plain coin transfer |
| `src/libraries/GPv2Order.sol` | Order-UID derivation used by `QuantaVault.authorizeSwap` |
| `src/interfaces/*` | Thin interfaces; relevant for reviewing external-call assumptions |

**Explicitly out of scope** (reviewed only if the auditor flags a concern that
crosses the boundary):
- `cli/quantactl.mjs` — the independent-recovery CLI. Operational tooling
  around the contracts, not part of the custody guarantee itself (it can only
  ever call functions the contracts already expose to anyone). A lighter
  read-through is welcome but not expected as full scope.
- FreezeRadar's own backend (a separate private repo) — by design, it holds
  no privileged position the contracts don't already defend against. If the
  auditor finds a contract behavior that *relies on* backend correctness for
  safety (as opposed to defense-in-depth), that is itself a finding.
- CoW Protocol swap **execution** — `authorizeSwap`/`revokeSwapApproval` are
  implemented and unit-tested (see §5) but not yet wired into the live
  backend (feature-flagged, disabled). The on-chain constraint logic is
  in scope; the fact that nothing calls it in production yet is not a gap.

## 4. Architecture, in brief

- **Immutable, non-upgradeable.** No admin key. Policies and vaults are clones
  (EIP-1167 style) of one implementation that the factory creates in its own
  constructor and can never change. A vault's `(policy, index)` is part of its
  code, so it has no initializer. A policy is initialized in the transaction that
  creates it, and its address depends on every setting. A new version means a new `VaultFactory`
  deployment and voluntary migration, not an upgrade of live vaults.
- **One `QuantaPolicy` per tenant per chain.** Holds all authorization
  state; vaults hold none of their own and always defer to it.
- **One `QuantaVaultFactory` per chain**, immutable, holding only the
  CREATE2 prefix constant it needs (`0xff` on EVM chains, `0x41` on TRON).
- **Vaults are deployed lazily.** `computeVaultAddress(policy, index)` is a
  pure function of `(factory, policy, index)` — usable before deployment.
  `deployVault` is deliberately **permissionless**: anyone can deploy any
  vault whose address was already determined, which is what makes the
  independent-exit path (§7) possible without needing anyone's permission.
- **Asymmetric timelocks by design:** adding a destination or rotating the
  operator is timelocked 24h (that's how an attacker would try to redirect
  future sweeps); removing a destination or revoking the operator is
  instant, no timelock (in an incident, delay is the danger, not the
  safeguard).

## 5. Existing automated test coverage

109 Foundry tests, all passing as of 2026-12-22:

| Suite | Count | Covers |
|---|---|---|
| `QuantaPolicyTest` | 18 | Destination/operator timelock lifecycle, owner-only gating, revocation |
| `QuantaVaultTest` | 28 | Sweep (token + native), owner withdrawal, guardian recovery (propose/cancel/execute/timelock/destination-change-mid-flight), reentrancy |
| `QuantaVaultFactoryTest` | 8 | CREATE2 address determinism, lazy deploy, permissionless deploy, idempotent re-deploy |
| `QuantaSwapTest` | 11 | `authorizeSwap` constraint enforcement: receiver, token registry, TTL/slippage bounds, no partial fills |
| `TronUsdtTest` | 7 | Every token exit against the real bytecode of TRON mainnet USDT, which returns `false` on success; also its transfer fee, blacklist and pause |
| `QuantaAttacksTest` | 15 | Implementation takeover, re-initialization, front-run creation, fake policy, stolen operator key (fuzzed), foreign vaults, reentrancy, a stranger calling everything |
| `QuantaNeverLockedTest` | 15 | The owner's exit in every bad state: undeployed vault, operator gone, recovery pending, frozen vault, multisig owner, unsupported token, NFT, 50 vaults in one transaction, refund to sender |
| `QuantaInvariantTest` | 6 fuzzed invariants via `Handler.sol`, 1 guard test | See below |

Fuzzed invariants (`test/invariant/QuantaInvariant.t.sol`):

- `invariant_operatorSweeps_neverReachIllegitimateDestination`
- `invariant_nativeSweeps_neverReachIllegitimateDestination`
- `invariant_badDestination_neverReceivesUnlessExplicitlyAllowlisted`
- `invariant_operatorRevocation_isSticky`
- `invariant_ownerCanAlwaysEmptyEveryVault`
- `invariant_backupIsReachedOnlyThroughRecovery`

Malicious/edge-case ERC20 mocks already exercised against the sweep paths
(`test/mocks/`): fee-on-transfer, no-return-value, reentrant, and a
rejecting-receiver for native transfers.

**None of this is a substitute for the audit** — it's the starting point so
the auditor isn't re-deriving basic correctness from zero.

## 6. Known, deliberate design decisions — please confirm, don't be surprised

These are intentional trade-offs already made and reasoned about. The audit
should independently verify each holds as claimed, not treat any of them as
an oversight:

- **`ownerWithdraw`, `ownerWithdrawNative`, `ownerExecute` and the policy's
  `withdrawFromVaults` have no destination restriction at all.** This is deliberate: `owner` is the customer's own key and the
  system's ultimate authority. A compromised owner key can move funds
  anywhere, and no timelock in this contract set defends against that —
  mitigated at the product level by recommending a Safe multisig as `owner`
  for enterprise customers, not by contract logic. Please confirm no other
  function accidentally provides an equivalent unrestricted path.
- **`executeRecovery` is permissionless** (anyone can call it once the
  timelock has elapsed and the snapshot destination still matches). This is
  safe only because the destination is fixed at proposal time
  (`policy.backupWallet()`, re-checked live at execution) — please confirm
  there's no way to manipulate *which* recovery gets executed or its
  destination.
- **`deployVault` is permissionless.** Safe only because the deployed
  bytecode + resulting address are a pure function of `(policy, index)` —
  confirm there's no front-running/takeover vector (e.g., no initializer
  that a griefer could call first).
- **Guardian recovery snapshots the destination AND re-checks it live at
  execution** (both, not either/or) — see the design comment in
  `QuantaVault.sol`. Confirm the reasoning: a snapshot alone would execute
  to a backup the owner has since deliberately changed away from; a live
  check alone is vulnerable to the backup changing mid-flight without that
  being intended for this specific recovery.

## 7. Independent-exit path (why `deployVault` must stay permissionless)

If FreezeRadar disappears entirely, a customer must be able to recover funds
with nothing but their own `owner` key and a public RPC endpoint — see
[`RECOVERY.md`](./RECOVERY.md) and `cli/quantactl.mjs`. This has been
exercised live end-to-end on both testnets, including the hardest case: a
vault that was never deployed but already holds funds. The auditor should
treat "does this path work with FreezeRadar's servers fully off" as a
first-class question, not an edge case.

## 8. Live testnet status (context, not a substitute for audit)

Both networks have a live, verified deployment with a full test history
recorded (tx hashes, before/after balances) in
[`deployments/manifest.json`](./deployments/manifest.json):

- **Sepolia** (chainId 11155111), current version: factory
  `0x27d0a2bb4Cf3aab2D0102f14844A9d89F1b9C28c`, not verified on Etherscan yet.
  Collection, refund to sender, owner exit and a second vault were run there. The
  history below belongs to the first version, factory
  `0x7743268cBc1E159844eE6EEffC7080e0048EC59a`.
- **Nile** (TRON testnet): the current version is only simulated so far. First
  version: factory `TGKAtkBczajDSAYgixD3rT9AzC1Quj8356`.
  **Tronscan source verification is still outstanding** — the verification
  UI wasn't reachable from the environment this was deployed from; needs
  manual submission via `nile.tronscan.org`. Low risk (bytecode hash is
  already recorded and source is public here) but should be closed out
  before or during the audit, not after.

Confirmed live on both networks: CREATE2 address-derivation cross-checks
(the `0xff` vs `0x41` prefix distinction — see §9), full deposit → weekly →
monthly → treasury sweep chains (native asset and an ERC20/TRC20 test
token), guardian recovery guard behavior (timelock rejection, owner-only
cancel), and the independent `quantactl` exit path including
auto-deploying an undeployed-but-funded vault.

## 9. Specific things worth the auditor's particular attention

- **CREATE2 prefix correctness across EVM (`0xff`) and TRON (`0x41`).**
  Already cross-verified live on both networks in this pass, but this is
  exactly the class of subtle, chain-specific bug an independent
  re-derivation is best positioned to catch.
- **Whether TRON's own Solidity/TVM compilation is truly bytecode- or
  behaviorally-equivalent** to what `forge build` produces. This has been
  *assumed*, not independently confirmed against TRON's own solc build —
  flagged explicitly in the deployment manifest as an open question. If the
  auditor's toolchain can check this directly, that closes a real gap.
- **`authorizeSwap`'s constraint set** (`QuantaSwap.t.sol`) — specifically
  whether a fully compromised operator key could still turn a CoW swap into
  an arbitrary-destination withdrawal by any combination of parameters.
- **Reentrancy across every token-moving path**, in combination with the
  malicious-token mocks already in the suite — confirm nothing was missed,
  especially interactions between `sweep`/`ownerWithdraw`/recovery on the
  same vault.
- **The clone init code** in `VaultClone.sol`. It is hand-assembled: the
  standard minimal proxy, moved by six bytes that stop on empty calldata, plus
  `(policy, index)` at the end, read back with `extcodecopy`. Confirm the jump
  target, the argument offset and that no calldata reaches the implementation
  with other arguments. Confirm that the salt and init code give an attacker no
  way to put different code at a customer's address.
- **`ownerExecute`** makes the vault call any contract. Confirm that only the
  owner, directly or through `withdrawFromVaults`, can get there.
- **Deployment cost**: about 72k energy per vault on TRON (7-10 TRX, before
  about 165) and 397,306 gas measured on Sepolia (before 12.9 million).

## 10. Static analysis

Not yet run. A Slither pass was attempted from the environment this
document was prepared in and could not complete (the `slither-analyzer`
pip install hung indefinitely — a local network/sandbox limitation of
that environment, not a finding about the contracts). Running it is
still recommended, either from an unrestricted machine before engaging
an auditor, or as part of the audit firm's own process (most firms run
it as a standard first step regardless). See
`docs/quanta-feature-completion.md` §6 in the main FreezeRadar repo
for current status.

## 11. Known residual risks

- **`authorizeSwap` takes `minBuyAmount` from the operator.** The receiver is
  restricted, the price is not: a compromised operator could authorize a sale
  at a very bad price. Swaps are off by default and unused; do not enable them
  before the policy can enforce a price floor.
- A recovery proposal does not expire. Once the 48h have passed it can be
  executed at any later time, until the owner cancels it.

## 12. Changes since the testnet deployments in §8

- Token exits no longer trust `transfer`'s return value; they check that the
  vault's balance fell. With SafeERC20, real TRON USDT could never leave a
  vault, not even through `ownerWithdraw`. Reproduced on Nile against the old
  vault (sweep `447d93ab5dbb802d59a3f0fc1172c4b945d6bb284f5d5612f524e16c5e3827ff`
  and `ownerWithdraw` `a3a8ca82f92072768cc9a80cd8f721fbc0ea9b7566b3335382be5deea72244e1`
  both revert) and fixed there with the new vault
  (sweep `b0907f288858750f20c688de6880ffa7d0fa25390e73e1dc6f2dcc7f0db4f905`).
- `proposeRecovery` accepts the backup wallet as well as the operator, and a
  pending proposal's clock cannot be restarted.
- Policy ownership transfer is two-step (`transferOwnership`, `acceptOwnership`).
- `ownerWithdraw*` rejects the zero address.
- `isAllowedDestination` no longer includes the backup wallet. Before, the
  operator could sweep straight to it, so a stolen operator key together with
  a stolen backup key skipped the 48h recovery timelock.
- Vaults and policies are clones; the factory creates policies
  (`createPolicy`, `computePolicyAddress`, `isPolicy`) and refuses vaults for a
  policy it did not create.
- New for the owner: `withdrawFromVaults`, `ownerExecute`,
  `proposeDestinations` / `commitDestinations` / `cancelPendingDestinations`.
- The operator can never be the owner, treasury or backup wallet, also not
  through two pending changes.
- Vaults accept coins from senders that forward only 2300 gas.

## 13. References

- Public repo: `github.com/Freezeradar/quanta-contracts`
- [`RECOVERY.md`](./RECOVERY.md) — the independent exit-path walkthrough,
  written for a customer, useful context for the auditor too
- [`deployments/manifest.json`](./deployments/manifest.json) — full
  deployment, verification, and live-test transaction history
- `test/invariant/` — fuzzed invariant suite and its `Handler.sol`

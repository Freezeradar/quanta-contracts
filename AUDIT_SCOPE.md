# External Security Audit — Scope and Briefing

This document exists to get an independent auditor productive on day one,
without a scoping call. It is written for the auditor, not for internal use —
if you're an audit firm evaluating this engagement, start here.

## 1. What this is

Three immutable Solidity contracts implementing non-custodial deposit
consolidation for a crypto-custody product (FreezeRadar's "Zero Risk").
Customers (exchanges, businesses receiving many crypto payments) get
per-customer deposit addresses; funds accumulate and periodically sweep up a
configurable hierarchy (deposit → weekly → monthly → treasury) under a
policy the customer controls. These contracts are the entire trust boundary:
if they're correct, a compromise of the SaaS backend around them cannot
result in stolen funds.

**This audit is the last blocking item before mainnet deployment.** No
contract code has changed since the commit these contracts were deployed to
testnet from — an audit finding that requires a change is a real, first-time
change to this codebase, not a fix to something already touched since audit
began.

## 2. Core invariant (the one sentence that must hold)

> A compromise of FreezeRadar's infrastructure alone can never move a
> customer's funds to a destination the customer did not authorize.

Every other design decision in this repo exists to make that sentence true.
Where a design decision creates an *explicit, deliberate* exception (see §6),
it is documented as such, not hidden.

## 3. In scope

| File | Purpose |
|---|---|
| `src/ZeroRiskPolicy.sol` | Per-tenant custody policy: owner/treasury/backup/operator, destination allowlist, supported-token registry, timelocked destination/operator changes |
| `src/ZeroRiskVault.sol` | Per-address vault: sweep (operator-only, destination-restricted), owner withdrawal (unrestricted, see §6), guardian recovery (snapshot + 48h timelock), CoW swap authorization |
| `src/ZeroRiskVaultFactory.sol` | Deterministic (CREATE2) vault deployment, permissionless `deployVault`, one factory per chain |
| `src/libraries/GPv2Order.sol` | Order-UID derivation used by `ZeroRiskVault.authorizeSwap` |
| `src/interfaces/*` | Thin interfaces; relevant for reviewing external-call assumptions |

**Explicitly out of scope** (reviewed only if the auditor flags a concern that
crosses the boundary):
- `cli/zeroriskctl.mjs` — the independent-recovery CLI. Operational tooling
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

- **Immutable, non-upgradeable.** No admin key, no proxy pattern with a
  swappable implementation. A new version means a new `VaultFactory`
  deployment and voluntary migration, not an upgrade of live vaults.
- **One `ZeroRiskPolicy` per tenant per chain.** Holds all authorization
  state; vaults hold none of their own and always defer to it.
- **One `ZeroRiskVaultFactory` per chain**, immutable, holding only the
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

62 Foundry tests, all passing as of this writing:

| Suite | Count | Covers |
|---|---|---|
| `ZeroRiskPolicyTest` | 16 | Destination/operator timelock lifecycle, owner-only gating, revocation |
| `ZeroRiskVaultTest` | 23 | Sweep (token + native), owner withdrawal, guardian recovery (propose/cancel/execute/timelock/destination-change-mid-flight), reentrancy |
| `ZeroRiskVaultFactoryTest` | 8 | CREATE2 address determinism, lazy deploy, permissionless deploy, idempotent re-deploy |
| `ZeroRiskSwapTest` | 11 | `authorizeSwap` constraint enforcement — receiver must be allowlisted, tokens must be on the supported registry, TTL/slippage bounds, no partial fills |
| `ZeroRiskInvariantTest` | 4 fuzzed invariants via `Handler.sol` | See below |

Fuzzed invariants (`test/invariant/ZeroRiskInvariant.t.sol`):

- `invariant_operatorSweeps_neverReachIllegitimateDestination`
- `invariant_nativeSweeps_neverReachIllegitimateDestination`
- `invariant_badDestination_neverReceivesUnlessExplicitlyAllowlisted`
- `invariant_operatorRevocation_isSticky`

Malicious/edge-case ERC20 mocks already exercised against the sweep paths
(`test/mocks/`): fee-on-transfer, no-return-value, reentrant, and a
rejecting-receiver for native transfers.

**None of this is a substitute for the audit** — it's the starting point so
the auditor isn't re-deriving basic correctness from zero.

## 6. Known, deliberate design decisions — please confirm, don't be surprised

These are intentional trade-offs already made and reasoned about. The audit
should independently verify each holds as claimed, not treat any of them as
an oversight:

- **`ownerWithdraw`/`ownerWithdrawNative` have no destination restriction at
  all.** This is deliberate: `owner` is the customer's own key and the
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
  `ZeroRiskVault.sol`. Confirm the reasoning: a snapshot alone would execute
  to a backup the owner has since deliberately changed away from; a live
  check alone is vulnerable to the backup changing mid-flight without that
  being intended for this specific recovery.

## 7. Independent-exit path (why `deployVault` must stay permissionless)

If FreezeRadar disappears entirely, a customer must be able to recover funds
with nothing but their own `owner` key and a public RPC endpoint — see
[`RECOVERY.md`](./RECOVERY.md) and `cli/zeroriskctl.mjs`. This has been
exercised live end-to-end on both testnets, including the hardest case: a
vault that was never deployed but already holds funds. The auditor should
treat "does this path work with FreezeRadar's servers fully off" as a
first-class question, not an edge case.

## 8. Live testnet status (context, not a substitute for audit)

Both networks have a live, verified deployment with a full test history
recorded (tx hashes, before/after balances) in
[`deployments/manifest.json`](./deployments/manifest.json):

- **Sepolia** (chainId 11155111): factory
  `0x7743268cBc1E159844eE6EEffC7080e0048EC59a`, Etherscan-verified.
- **Nile** (TRON testnet): factory `TGKAtkBczajDSAYgixD3rT9AzC1Quj8356`.
  **Tronscan source verification is still outstanding** — the verification
  UI wasn't reachable from the environment this was deployed from; needs
  manual submission via `nile.tronscan.org`. Low risk (bytecode hash is
  already recorded and source is public here) but should be closed out
  before or during the audit, not after.

Confirmed live on both networks: CREATE2 address-derivation cross-checks
(the `0xff` vs `0x41` prefix distinction — see §9), full deposit → weekly →
monthly → treasury sweep chains (native asset and an ERC20/TRC20 test
token), guardian recovery guard behavior (timelock rejection, owner-only
cancel), and the independent `zeroriskctl` exit path including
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
- **`authorizeSwap`'s constraint set** (`ZeroRiskSwap.t.sol`) — specifically
  whether a fully compromised operator key could still turn a CoW swap into
  an arbitrary-destination withdrawal by any combination of parameters.
- **Reentrancy across every token-moving path**, in combination with the
  malicious-token mocks already in the suite — confirm nothing was missed,
  especially interactions between `sweep`/`ownerWithdraw`/recovery on the
  same vault.
- **The minimal-proxy / immutable-args deploy mechanism** in
  `ZeroRiskVaultFactory` — this is hand-rolled (a standard EIP-1167 clone
  can't carry the immutable `policy`/`index` args this design needs).
  Confirm the salt/init-code derivation gives no attacker a way to deploy
  different bytecode at a customer's expected address.

## 10. Static analysis

Not yet run. A Slither pass was attempted from the environment this
document was prepared in and could not complete (the `slither-analyzer`
pip install hung indefinitely — a local network/sandbox limitation of
that environment, not a finding about the contracts). Running it is
still recommended, either from an unrestricted machine before engaging
an auditor, or as part of the audit firm's own process (most firms run
it as a standard first step regardless). See
`docs/zero-risk-feature-completion.md` §6 in the main FreezeRadar repo
for current status.

## 11. References

- Public repo: `github.com/Freezeradar/zero-risk-contracts`
- [`RECOVERY.md`](./RECOVERY.md) — the independent exit-path walkthrough,
  written for a customer, useful context for the auditor too
- [`deployments/manifest.json`](./deployments/manifest.json) — full
  deployment, verification, and live-test transaction history
- `test/invariant/` — fuzzed invariant suite and its `Handler.sol`

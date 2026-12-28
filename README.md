# TimeLockMerkleDropH05 (TLMD05)

Hour 05 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
"Hour 05 — The Derangement Pact: Nobody Draws Their Own Name".

One standalone contract, `src/TimeLockMerkleDropH05.sol`, for a contracts-only launch on Sepolia
(chain id 11155111). It is a non-token, time-locked Merkle claim vault: during one fixed 24 hour window,
whoever holds a leaf of the hour's Merkle tree and a proof for it can record a claim under an index. A
claim moves no value. It sets one bit in a packed bitmap, stores who claimed, which leaf and when, and
emits `DropClaimed`.

There is no token, no supply, no fee, no pause, no proxy and no upgrade path. Every parameter is a
compile-time constant. The one privileged action is a sweep of native ETH after the window has closed.

## Deployment parameters

The constructor takes **no arguments**, reads no chain state and calls no other contract, so it cannot
revert on `block.timestamp` or on anything else about the chain it lands on. It can be deployed before,
during or after the window. Everything below is baked into the bytecode.

| Constant | Value | Meaning |
| --- | --- | --- |
| `DROP_HOUR` | `5` | Hour of the series, first topic of every `DropClaimed` |
| `UNLOCK_AT` | `1798668000` (2026-12-30T22:00:00Z) | First second a claim is accepted |
| `EXPIRES_AT` | `1798754400` (2026-12-31T22:00:00Z) | First second a claim is refused again and the sweep opens |
| `MERKLE_ROOT` | `0x4126935badce0a784f04cd2a52070af5867710b98f1c608be0638bd2559db1e4` | Root of the hour's Merkle tree |
| `OWNER` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` | The only account that may sweep after expiry |
| `symbol()` | `"TLMD05"` | Label only |
| `totalSupply()` | `0` | Always |

`EXPIRES_AT - UNLOCK_AT` is exactly 86,400 seconds. The window is the half-open interval
`[UNLOCK_AT, EXPIRES_AT)`.

Launch manifest values, for the step that writes it: contract name `TimeLockMerkleDropH05`
(21 characters), constructor arguments: none. Runtime code is 2,589 bytes and contains no
`DELEGATECALL`, `CALLCODE` or `SELFDESTRUCT`. The contract links no library: every library function it
uses is internal and inlined.

## Interface

| Function | Who | Behaviour |
| --- | --- | --- |
| `claim(uint256 index, bytes32 leaf, bytes32[] proof)` | anyone | Records a claim, see below |
| `sweepAfterExpiry(address payable to)` | `OWNER` | Sends the whole ETH balance to `to` (not zero, not the contract itself) once `block.timestamp >= EXPIRES_AT` |
| `receive()` | anyone | Accepts ETH, emits `EthReceived(from, amount)` |
| `isWindowOpen()` | view | `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT` |
| `isClaimed(uint256 index)` | view | Whether the index has a claim |
| `claimRecord(uint256 index)` | view | `(address claimant, bytes32 leaf, uint64 claimedAt)`, all zero while unclaimed |
| `verifyLeaf(bytes32 leaf, bytes32[] proof)` | pure | `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`, ignores time and claims. True for `(MERKLE_ROOT, [])`, which `claim` refuses |
| `symbol()`, `totalSupply()` | pure | `"TLMD05"`, `0` |
| `owner()`, `OWNER()` | pure | The sweep owner |
| `DROP_HOUR()`, `UNLOCK_AT()`, `EXPIRES_AT()`, `MERKLE_ROOT()` | pure | The constants |

### claim

Checks run in this order, and the first that fails decides the error:

1. `block.timestamp < UNLOCK_AT` reverts `NotYetUnlocked()`
2. `block.timestamp >= EXPIRES_AT` reverts `DropExpired()`
3. the index already has a claim: reverts `AlreadyClaimed()`
4. `proof` is empty, or `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false: reverts `InvalidProof()`

An empty proof is always refused. With no siblings `MerkleProof.verify` only compares `leaf` with the
root, and `MERKLE_ROOT` is public, so `claim(i, MERKLE_ROOT, [])` would otherwise let an account that
holds no leaf record a claim under any index. Every real leaf of a tree with two or more leaves has a
proof of at least one sibling, so no participant is affected. A tree with a **single leaf** has that
leaf as its root and no proof but the empty one: nothing could be claimed from it (see Assumptions).

Then the index's bit is set in the bitmap (256 indexes per storage slot, OpenZeppelin `BitMaps`), the
record `(msg.sender, leaf, uint64(block.timestamp))` is stored, and this is emitted:

```solidity
event DropClaimed(
    uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
);
```

`claim` is not payable, makes no external call and transfers nothing. A failed attempt changes nothing,
so a wrong proof does not use up an index.

### sweepAfterExpiry

Checks, in order: caller is not `OWNER` reverts `NotOwner()`; `block.timestamp < EXPIRES_AT` reverts
`NotYetExpired()`; `to` is the zero address reverts `ZeroAddress()`; `to` is the contract itself reverts
`SweepToSelf()` (it would pay its own `receive()`, log a sweep and move nothing); the balance is zero
reverts `NothingToSweep()`. Then the whole balance goes to `to`, `SweptAfterExpiry(to, amount)` is
emitted, and a recipient that refuses the ETH reverts the call with `SweepFailed()`, leaving the balance
in place for another recipient. The function is `nonReentrant` (OpenZeppelin `ReentrancyGuard`) and can be called
again whenever a balance has built up.

## Privileges and trust

- `OWNER` can do exactly one thing: after expiry, move the contract's native ETH to an address it
  chooses. It cannot pause, change the root or the times, claim on anyone's behalf, alter or delete a
  claim record, or touch the ETH before expiry.
- `OWNER` is a constant. It cannot be transferred or renounced. If that wallet is lost, ETH held by the
  contract stays there for good; claims are unaffected.
- Nobody else has any power, including the account or factory that deploys the contract.
- ETH sent to the contract is **not** paid to claimants. It is locked until `EXPIRES_AT` and then
  belongs to whoever `OWNER` sweeps it to. Sending ETH is optional and the drop works with none.

## What the contract does not check

The claim interface is fixed by the brief: a raw `leaf`, an `index` beside it, any caller. The contract
therefore proves one thing, that `leaf` is a node of the tree below `MERKLE_ROOT`, and nothing about how
that leaf was built. The format of this hour's leaves is the requester's and is not in this repository.
What follows is by design, is pinned down by tests named `test_property_*`, and matters to whoever reads
the claims:

- **A leaf is not tied to an index.** A valid leaf and proof can be recorded under any free index, and
  the same leaf can be recorded under many indexes. Uniqueness is per index only.
- **A leaf is not tied to a caller.** `claimant` is whoever sent the transaction. A claim sitting in the
  public mempool shows its leaf and proof, and anyone can copy them into a transaction of their own,
  for the same index (taking it first) or for another.
- **Any node below the root proves as a leaf.** This is how `MerkleProof.verify` works with a
  caller-supplied 32-byte leaf: an inner node verifies with a shorter proof. Only the root itself is shut
  out, because `claim` refuses an empty proof, so nothing can be claimed with no knowledge of the tree.
  That protection ends with the first real claim: its calldata publishes the claimant's leaf and proof,
  the sibling leaf (`proof[0]`, whose own proof is the claimant's leaf followed by the rest) and every
  inner node on the path, and each of those is then a valid `(leaf, proof)` for any free index.
- **Indexes are unbounded.** Any `uint256` is accepted, so the set of claimed indexes cannot be
  enumerated on chain. Read `DropClaimed` events.

None of this puts value at risk, because a claim moves none. It does mean that **a `DropClaimed` event
or a claim record is not, on its own, evidence that the claimant was entitled to anything**. It shows
that the sender knew a node of the tree and a proof for it, which after the first claim anyone can.

Closing this on chain means recomputing the leaf from `(index, msg.sender)` inside `claim` and comparing
it with `leaf` before the Merkle check. That keeps the brief's signature, errors and event, but it needs
the exact format this hour's leaves were hashed with (or a root re-issued in a known format), which only
the requester has. It is listed under Open items as the requester's decision. Allowing each leaf to be
claimed only once is deliberately **not** done: a displaced participant can today still record their leaf
under another free index, and with one claim per leaf a copier who recorded a pending leaf first would
lock its holder out for good.

## Operational responsibilities

For the operator of the drop (the requester):

1. **Keep the leaf set.** Hold the list of this hour's leaves, each with the index and the participant
   it belongs to, and hand each participant their `(index, leaf, proof)` no later than `UNLOCK_AT`.
   Build proofs with sorted-pair keccak256 (OpenZeppelin `MerkleProof`, the `merkle-tree` JS library's
   default). Every proof handed out must hold at least one sibling: `claim` refuses an empty proof, so
   the tree behind `MERKLE_ROOT` must have two leaves or more.
2. **Validate every claim off chain before acting on it.** For each `DropClaimed`, accept it only if
   `leaf` is one of the published leaves (not an inner node, not the root), `index` is the index that
   leaf was issued for and, where the leaf format commits to an address, `claimant` is that address.
   Ignore everything else. If two events carry the same leaf, the rule for which one counts is the
   operator's to set and publish.
3. **Do not treat an occupied index as a participant's claim.** Because of the points above, once one
   real claim (or any leaf and proof) is public, anyone can occupy any free index during the window,
   including an index issued to someone else, before that participant claims. A participant who finds
   their index taken can still record their leaf under another free index. The contract cannot tell the
   two apart and has no way to free an index. The off-chain record in step 1 is the source of truth; the
   chain is a timestamped log.
4. **Mind the clock.** The window is 24 hours and cannot be extended, reopened or paused. A claim must be
   in a block whose timestamp is at least `UNLOCK_AT` and below `EXPIRES_AT`. Block timestamps are set
   by validators and can sit a few seconds off wall-clock time, so claims in the last seconds may miss.
5. **Sweep, if there is anything to sweep.** After `EXPIRES_AT`, `OWNER` calls
   `sweepAfterExpiry(to)` with a recipient that accepts ETH. There is nothing else to do after launch.

### After launch

No setting has to be configured: the contract has no setter and nothing it depends on.

## Assumptions

- **Owner.** The brief asks for an owner-only sweep and for zero constructor arguments. The launch
  deploys through a factory, so `msg.sender` at deployment is not the owner. The owner is therefore the
  launch's owner address, written into the contract as the constant `OWNER`. Changing the owner means
  changing that constant before launch.
- **Compiler.** The source uses `pragma solidity ^0.8.24` and nothing newer than 0.8.24. `foundry.toml`
  pins `solc = "0.8.26"`, because the launch's own deployment checks are written for exactly 0.8.26 and
  are compiled in this project with the one pinned compiler. The first submission's suite also passed
  when built with 0.8.24 (`FOUNDRY_SOLC_VERSION=0.8.24 forge test`). The revision that added the
  empty-proof and sweep-to-self checks was run with the pinned 0.8.26 only: no 0.8.24 compiler was at
  hand for it, and what it added (a length check and one custom error) is plain 0.8.24 Solidity. The
  launched bytecode is the 0.8.26 build.
- **EVM version** is `cancun`, which Sepolia runs. `bytecode_hash = "none"`, as the launch requires for
  reproducible bytecode. Optimizer on, 200 runs.
- **Accepting ETH.** The brief speaks of an "optional native ETH balance" to sweep, so the contract has
  a `receive()` that accepts plain transfers and logs them. `claim` itself is not payable.
- **The tree has at least two leaves.** The brief words the proof check as "revert InvalidProof if
  MerkleProof.verify fails". `claim` also reverts `InvalidProof` for an empty proof, because the only
  input an empty proof can verify is the public root itself. The cost is that a one-leaf tree (root equal
  to its leaf) cannot be claimed from. A Secret Santa in which nobody draws their own name has at least
  two participants, so this is assumed to hold for Hour 05, but the leaf set is not in this repository
  and the requester should confirm it (Open items). `verifyLeaf` stays exactly as the brief words it.
- **Sweeping an empty contract reverts** (`NothingToSweep`) rather than succeeding with a zero amount.
  Sweeping to the contract itself reverts (`SweepToSelf`): no ETH would leave.
- **Timestamps are stored as `uint64`.** Inside the window `block.timestamp` is below `EXPIRES_AT`, so
  the cast cannot truncate.
- **Check order in `claim`** is time, then duplicate, then proof, as the brief lists them.
- **`symbol()` and `totalSupply()` exist as labels only.** There is no `name()`, `decimals()`,
  `balanceOf()` or transfer: this is not an ERC-20.

## Build and test

```sh
forge build
forge test
forge fmt --check
```

Dependencies are vendored under `lib/` as ordinary files (see `lib/README.md` for versions and hashes),
so the build needs no network. No test reads the environment, the filesystem or the network.

### What the tests cover

`test/TimeLockMerkleDropH05.t.sol`: two instances. `drop` is the contract as launched, with the
production root; its leaves are not in the repository, so it carries the constants, the refusals and the
sweep. `seeded` is the same runtime code with only the root swapped for a four-leaf tree built in the
test, and every claim that has to succeed is made there with a real leaf and its two-sibling proof.

- constants equal the brief's values, written out a second time in the test; the window is 86,400 s
- the constructor deploys at any timestamp (fuzzed over the full `uint256` range and at each boundary)
- `claim` reverts `NotYetUnlocked` at `UNLOCK_AT - 1`, succeeds at `UNLOCK_AT` and at `EXPIRES_AT - 1`
  with the exact event and record, reverts `DropExpired` at `EXPIRES_AT`; each of these also fuzzed over
  its whole range of timestamps, indexes and callers
- the public root with an empty proof records nothing on the contract as launched, at both ends of the
  window and fuzzed over timestamps, indexes and callers; the index it aimed at stays free for a leaf
  holder; no leaf, real ones included, is accepted without a proof; a one-leaf tree cannot be claimed from
- duplicate claims revert `AlreadyClaimed` and leave the first record untouched (unit and fuzz)
- the order of checks: time before duplicate before proof
- the bitmap: one claim sets one bit, neighbouring indexes and words stay free, the packed storage word
  holds exactly the expected bits
- invalid proofs revert `InvalidProof` (unit and fuzz over random leaves and proofs)
- `sweepAfterExpiry` gating: reverts before expiry even for the owner, succeeds exactly at `EXPIRES_AT`,
  reverts for every non-owner at any time (fuzz), zero recipient, the contract itself as recipient (unit
  and fuzz, balance untouched and still sweepable), empty balance, repeat sweeps
- a recipient that refuses ETH fails only that sweep; the owner as a contract that re-enters the sweep is
  stopped by the reentrancy guard and is paid exactly once
- `receive()` accepts and logs ETH; unknown selectors, `claim` with value and calls with data revert

`test/TimeLockMerkleDropH05.Merkle.t.sol`: real multi-leaf proofs. The production leaves are not in the
repository, so the fixture deploys the contract and swaps, in its runtime code, the production root for
the root of a tree built in the test. One test confirms that nothing but the root changed. Covered:
every leaf of a tree with its own proof, another leaf's proof, tampered, truncated and extended proofs,
the time boundaries again with real proofs, fuzzed trees of 2 to 33 leaves (each ending with the tree's
own root and no proof being refused), and the `test_property_*` tests for the section above.

`test/TimeLockMerkleDropH05.invariant.t.sol`: a handler makes random claims (valid, invalid, and the
root or a real leaf with no proof), deposits, owner, non-owner and to-self sweeps and forward time
steps. Invariants: the ETH balance always equals deposits minus sweeps; no sweep before expiry, by a
non-owner or into the contract itself; no claim outside the window, twice on an index, with a bad proof
or with an empty one; a stored claim record never changes.

The suite was run with the verifier's fuzz seed
(`FOUNDRY_FUZZ_SEED=0x576e1d48491b3264dc1d4fea2613c01561b1c0fc20837f8fe98ae87244699e30`).

## Open items

- **Independent review.** Passing tests are not an audit. The contract holds no user funds by design, but
  an independent adversarial review before launch is still the network's process, and the section "What
  the contract does not check" is the place to start.
- **Static analysis.** Slither was not available here and was not run. The code avoids the patterns the
  verifier rejects: no `selfdestruct`, no token transfers, no upgrade or initializer, no assembly shifts,
  no `abi.encodePacked`.
- **Deployment and explorer verification** are the launch's steps. This repository contains no deploy
  script, signs nothing and broadcasts nothing.
- **The production leaf set** was not provided, so no test claims with a real leaf of the production
  tree. The operator should check one real `(leaf, proof)` with `verifyLeaf` as soon as the contract is
  live, which works before the window opens.
- **For the requester to confirm before launch: the Hour 05 tree has two leaves or more.** With a single
  leaf, `MERKLE_ROOT` would be that leaf and `claim` would refuse it (see Assumptions). If the tree does
  have one leaf, the root has to be re-issued over a tree of at least two.
- **For the requester to decide: binding a leaf to its index and claimant.** As launched, a proven leaf
  is tied to neither, and after the first public claim anyone can occupy free indexes ("What the contract
  does not check"). The on-chain fix needs the leaf format (for example
  `keccak256(bytes.concat(keccak256(abi.encode(index, claimant))))`) or a root re-issued in one. Without
  it the risk stays with the off-chain validation in "Operational responsibilities"; no value is at risk
  either way.

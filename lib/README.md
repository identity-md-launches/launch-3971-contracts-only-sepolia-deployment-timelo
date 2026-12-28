# Vendored dependencies

Copies of upstream files, committed as ordinary files (no git submodules), so the project builds with
no network. No token of any file was changed. One file, `MerkleProof.sol`, differs from upstream in
whitespace only: this project's `forge fmt` (line length 120) re-wrapped lines in it. See below.

| Directory | Upstream | Version | Commit |
| --- | --- | --- | --- |
| `forge-std/` | https://github.com/foundry-rs/forge-std | v1.18.0 | `429be6ed31a005436cf769b5919680a53d3cefac` |
| `openzeppelin-contracts/` | https://github.com/OpenZeppelin/openzeppelin-contracts | v5.7.0 | `cab19933c33c2ad1d4c7a84864a3601dddfd16f3` |

`forge-std/` holds upstream's `src/` directory, its two licence files and `package.json`. It is used by
the tests only.

`openzeppelin-contracts/` holds only the five files the contract compiles, at their upstream paths, and
the upstream `LICENSE`:

| File | sha256 |
| --- | --- |
| `contracts/utils/ReentrancyGuard.sol` | `94e409e8f6e3184236651a6cc2b1a6a3ea0f0a25eb85b71e524ad5791bb2fbc8` |
| `contracts/utils/StorageSlot.sol` | `75704538dcb223239280c6726d9a31cf769a7816718517c997fc7d63bdb70778` |
| `contracts/utils/cryptography/Hashes.sol` | `ecdbce11c5ecdf32b306e26b8ab1b878327c08154b4ccd04518b6b64b298cf31` |
| `contracts/utils/cryptography/MerkleProof.sol` | `a3cac5b69852f74c32bc8d970a1db2184045cbd3213b204b33477576fb5f0b99` (as committed, see below) |
| `contracts/utils/structs/BitMaps.sol` | `0ac1ed148c044a674dcf0a1b2a271239af70a92cc40bad303318fed5c0fe71f6` |

To check a file against upstream, compare it with the same path at the tag above. Four of the five are
byte-identical to upstream and hash to the values in the table.

`MerkleProof.sol` is not byte-identical. Upstream's file at v5.7.0 is 24,621 bytes with sha256
`fd5635e85da7518bf1a153eaa99d3fad8bb6700f9d5d9cb70ddde75935cb122c`; the committed file is 24,527 bytes
with the sha256 in the table. The committed bytes are exactly what `forge fmt` (Foundry 1.9.0, this
project's `foundry.toml`) writes when given the upstream file: it re-wraps the signatures of
`multiProofVerify`, `processMultiProof` and their calldata variants and the `bytes32 b = proofFlags[i]`
statements. The contract calls none of those functions (it uses `verifyCalldata` through `verify`), and
whitespace does not reach the bytecode. The file is kept in its formatted form because the delivery
step formats the tree, so upstream's bytes would not survive it. To verify it:

```sh
curl -sSLo upstream.sol \
  https://raw.githubusercontent.com/OpenZeppelin/openzeppelin-contracts/v5.7.0/contracts/utils/cryptography/MerkleProof.sol
sha256sum upstream.sol   # fd5635e8...122c
diff <(tr -d ' \n\t' < upstream.sol) \
     <(tr -d ' \n\t' < lib/openzeppelin-contracts/contracts/utils/cryptography/MerkleProof.sol)   # no output
```

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {BitMaps} from "@openzeppelin/contracts/utils/structs/BitMaps.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH05 (TLMD05)
/// @notice Hour 05 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 05 — The Derangement Pact: Nobody Draws Their Own Name".
///
/// A non-token, time-locked Merkle claim vault. During one fixed 24 hour window anyone holding a leaf and a
/// Merkle proof for it against `MERKLE_ROOT` can record a claim under an index. A claim moves no value: it
/// sets one bit in a packed bitmap, stores who claimed, which leaf and when, and emits `DropClaimed`.
///
/// There is no token, no supply, no fee, no pause and no upgrade path. Every parameter is a compile-time
/// constant and the constructor takes no arguments and reads no chain state. The single privileged action is
/// `sweepAfterExpiry`, which lets the fixed `OWNER` move whatever native ETH the contract holds once the
/// window has closed.
///
/// @dev The contract checks what the Merkle root can prove: that `leaf` is a node of the tree below the root,
/// shown with a proof of at least one sibling. It does not know how a leaf was built, so it does not bind a
/// leaf to an index or to a claimant. See the README ("What the contract does not check") for what follows
/// from that and what the operator must do off chain.
contract TimeLockMerkleDropH05 is ReentrancyGuard {
    using BitMaps for BitMaps.BitMap;

    /// @notice Which hour of the 24 hour series this drop is.
    uint8 public constant DROP_HOUR = 5;

    /// @notice First second at which a claim is accepted: 2026-12-30T22:00:00Z.
    uint256 public constant UNLOCK_AT = 1_798_668_000;

    /// @notice First second at which a claim is refused again and the sweep opens: 2026-12-31T22:00:00Z.
    /// @dev Exactly `UNLOCK_AT + 86_400`: the window is the half-open interval [UNLOCK_AT, EXPIRES_AT).
    uint256 public constant EXPIRES_AT = 1_798_754_400;

    /// @notice Root of the Merkle tree of this hour's leaves (sorted-pair keccak256, as OpenZeppelin builds it).
    bytes32 public constant MERKLE_ROOT = 0x4126935badce0a784f04cd2a52070af5867710b98f1c608be0638bd2559db1e4;

    /// @notice The only account that may call `sweepAfterExpiry`. Fixed for the life of the contract.
    /// @dev The launch's owner. It is a constant, not `msg.sender`, because the contract is deployed by a
    /// factory and takes no constructor arguments.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev What a claim stores: two storage slots per claimed index.
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    /// @dev One bit per index, 256 indexes per storage slot.
    BitMaps.BitMap private _claimed;

    mapping(uint256 index => ClaimRecord) private _records;

    /// @notice A claim was recorded.
    /// @param dropHour Always `DROP_HOUR`.
    /// @param index The index the claim was recorded under.
    /// @param claimant The account that sent the claim.
    /// @param leaf The leaf that was proven.
    /// @param claimedAt The block timestamp of the claim.
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH arrived through a plain transfer.
    event EthReceived(address indexed from, uint256 amount);

    /// @notice The owner swept the contract's whole native ETH balance after expiry.
    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @notice The claim window has not opened: `block.timestamp < UNLOCK_AT`.
    error NotYetUnlocked();
    /// @notice The claim window has closed: `block.timestamp >= EXPIRES_AT`.
    error DropExpired();
    /// @notice This index already has a claim recorded.
    error AlreadyClaimed();
    /// @notice The proof is empty or does not connect the leaf to `MERKLE_ROOT`.
    error InvalidProof();
    /// @notice The caller is not `OWNER`.
    error NotOwner();
    /// @notice The sweep is closed: `block.timestamp < EXPIRES_AT`.
    error NotYetExpired();
    /// @notice The sweep recipient is the zero address.
    error ZeroAddress();
    /// @notice The sweep recipient is this contract, which would move nothing.
    error SweepToSelf();
    /// @notice The contract holds no native ETH.
    error NothingToSweep();
    /// @notice The recipient refused the native ETH.
    error SweepFailed();

    /// @notice Accepts optional native ETH. It is not paid to claimants: it stays here until the window has
    /// closed, and then only `OWNER` can move it, with `sweepAfterExpiry`.
    receive() external payable {
        emit EthReceived(msg.sender, msg.value);
    }

    /// @notice Records a claim for `index` if `leaf` is proven against `MERKLE_ROOT` inside the window.
    /// @dev Checks run in this order: not yet unlocked, expired, already claimed, invalid proof. The caller
    /// is recorded as the claimant. Makes no external call and moves no value.
    ///
    /// An empty proof is an invalid proof. `MerkleProof.verify` with no siblings only compares `leaf` with
    /// the root, and the root is a public constant, so accepting it would let an account that holds no leaf
    /// record a claim under any index. A tree with a single leaf (whose root is that leaf) can therefore not
    /// be claimed from: this hour's tree must have at least two leaves.
    /// @param index The index to record the claim under. Each index can be claimed once.
    /// @param leaf The leaf to prove.
    /// @param proof Sibling hashes from the leaf up to the root. At least one.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (_claimed.get(index)) revert AlreadyClaimed();
        if (proof.length == 0 || !MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        // Inside the window the timestamp is below EXPIRES_AT, so it always fits in 64 bits.
        uint64 claimedAt = uint64(block.timestamp);
        _claimed.set(index);
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Sends the contract's whole native ETH balance to `to`. Only `OWNER`, and only once the window
    /// has closed (`block.timestamp >= EXPIRES_AT`). Can be called again whenever a balance has built up.
    /// @param to Where the ETH goes. Not the zero address and not this contract.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotYetExpired();
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert SweepToSelf();

        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToSweep();

        emit SweptAfterExpiry(to, amount);

        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert SweepFailed();
    }

    /// @notice The account that may sweep after expiry. Same as `OWNER`.
    function owner() external pure returns (address) {
        return OWNER;
    }

    /// @notice The drop's short label. This is not a token: there is nothing to hold or transfer.
    function symbol() external pure returns (string memory) {
        return "TLMD05";
    }

    /// @notice Always zero: the drop mints and holds no token.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice Whether a claim would pass the time checks in the current block.
    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has a claim recorded.
    function isClaimed(uint256 index) external view returns (bool) {
        return _claimed.get(index);
    }

    /// @notice What was recorded for `index`. All zero while the index is unclaimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Whether `proof` connects `leaf` to `MERKLE_ROOT`. Does not look at time or at claims.
    /// @dev Exactly `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`, so it answers true for the root itself
    /// with an empty proof. `claim` is stricter: it refuses every empty proof.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }
}

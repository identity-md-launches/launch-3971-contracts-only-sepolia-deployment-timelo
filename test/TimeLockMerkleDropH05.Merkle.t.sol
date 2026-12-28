// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @notice Claims through real multi-leaf Merkle proofs. The contract's runtime code is used unchanged except
/// for the root constant, which the fixture swaps for the root of a tree built here (see DropFixture).
contract TimeLockMerkleDropH05MerkleTest is DropFixture {
    uint256 internal constant LEAVES = 5;

    TimeLockMerkleDropH05 internal drop;
    bytes32[] internal leaves;
    address[] internal accounts;
    bytes32 internal root;

    function setUp() public {
        for (uint256 i; i < LEAVES; ++i) {
            accounts.push(address(uint160(0xA11CE000 + i)));
            leaves.push(_leaf(i, accounts[i]));
        }
        root = _root(leaves);
        drop = _deployWithRoot(root);
    }

    function test_fixture_changesOnlyTheRoot() public {
        TimeLockMerkleDropH05 pristine = new TimeLockMerkleDropH05();
        assertEq(pristine.MERKLE_ROOT(), BRIEF_MERKLE_ROOT);
        assertEq(drop.MERKLE_ROOT(), root);
        assertEq(address(drop).code.length, address(pristine).code.length);

        // Every byte outside the swapped 32-byte words is identical.
        bytes memory a = address(pristine).code;
        bytes memory b = address(drop).code;
        uint256 differing;
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) ++differing;
        }
        assertGt(differing, 0);
        assertLe(differing, 32 * 4, "more than the root constant changed");

        assertEq(drop.DROP_HOUR(), BRIEF_DROP_HOUR);
        assertEq(drop.UNLOCK_AT(), BRIEF_UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), BRIEF_EXPIRES_AT);
        assertEq(drop.owner(), LAUNCH_OWNER);
        assertEq(drop.symbol(), "TLMD05");
        assertEq(drop.totalSupply(), 0);
    }

    function test_verifyLeaf_acceptsEveryLeafWithItsProof() public view {
        for (uint256 i; i < LEAVES; ++i) {
            bytes32[] memory proof = _proof(leaves, i);
            assertGt(proof.length, 0);
            assertTrue(drop.verifyLeaf(leaves[i], proof), "own proof");
        }
    }

    function test_verifyLeaf_rejectsWrongLeafWrongProofAndTamperedProof() public view {
        bytes32[] memory proof0 = _proof(leaves, 0);
        assertFalse(drop.verifyLeaf(leaves[1], proof0), "another leaf's proof");
        assertFalse(drop.verifyLeaf(_leaf(0, address(0xBAD)), proof0), "a leaf that is not in the tree");
        assertFalse(drop.verifyLeaf(leaves[0], _noProof()), "no proof");

        bytes32[] memory tampered = _proof(leaves, 0);
        tampered[tampered.length - 1] ^= bytes32(uint256(1));
        assertFalse(drop.verifyLeaf(leaves[0], tampered), "one flipped bit");

        bytes32[] memory truncated = new bytes32[](proof0.length - 1);
        for (uint256 i; i < truncated.length; ++i) {
            truncated[i] = proof0[i];
        }
        assertFalse(drop.verifyLeaf(leaves[0], truncated), "truncated proof");

        bytes32[] memory extended = new bytes32[](proof0.length + 1);
        for (uint256 i; i < proof0.length; ++i) {
            extended[i] = proof0[i];
        }
        assertFalse(drop.verifyLeaf(leaves[0], extended), "extended proof");
    }

    function test_claim_everyLeafAcrossTheWindow() public {
        for (uint256 i; i < LEAVES; ++i) {
            // Spread the claims from the first second of the window to the last.
            uint256 when = BRIEF_UNLOCK_AT + (i * (86_400 - 1)) / (LEAVES - 1);
            vm.warp(when);

            vm.expectEmit(true, true, true, true, address(drop));
            emit TimeLockMerkleDropH05.DropClaimed(5, i, accounts[i], leaves[i], uint64(when));
            vm.prank(accounts[i]);
            drop.claim(i, leaves[i], _proof(leaves, i));

            assertTrue(drop.isClaimed(i));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(i);
            assertEq(claimant, accounts[i]);
            assertEq(leaf, leaves[i]);
            assertEq(uint256(claimedAt), when);
        }
        // The last one landed on EXPIRES_AT - 1.
        (,, uint64 last) = drop.claimRecord(LEAVES - 1);
        assertEq(uint256(last), BRIEF_EXPIRES_AT - 1);
        assertFalse(drop.isClaimed(LEAVES));
    }

    function test_claim_boundariesWithRealProofs() public {
        bytes32[] memory proof = _proof(leaves, 2);

        vm.warp(BRIEF_UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(2, leaves[2], proof);

        vm.warp(BRIEF_UNLOCK_AT);
        drop.claim(2, leaves[2], proof);

        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(2, leaves[2], proof);

        vm.warp(BRIEF_EXPIRES_AT - 1);
        drop.claim(3, leaves[3], _proof(leaves, 3));

        vm.warp(BRIEF_EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(4, leaves[4], _proof(leaves, 4));
        assertFalse(drop.isClaimed(4));
    }

    function test_claim_invalidProofsRevert() public {
        vm.warp(BRIEF_UNLOCK_AT);

        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(1, leaves[1], _proof(leaves, 0));

        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(1, _leaf(1, address(0xBAD)), _proof(leaves, 1));

        bytes32[] memory tampered = _proof(leaves, 1);
        tampered[0] = ~tampered[0];
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(1, leaves[1], tampered);

        // A proof for the production root does not open this tree, and the other way round.
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(1, BRIEF_MERKLE_ROOT, _noProof());

        // This tree's own root with no proof, and a real leaf with no proof.
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(1, root, _noProof());
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(1, leaves[1], _noProof());

        assertFalse(drop.isClaimed(1));
    }

    /// A failed attempt leaves the index free for the right proof.
    function test_claim_failedAttemptDoesNotBurnTheIndex() public {
        vm.warp(BRIEF_UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(0, leaves[0], _proof(leaves, 1));

        drop.claim(0, leaves[0], _proof(leaves, 0));
        assertTrue(drop.isClaimed(0));
    }

    // ---------------------------------------------------------------- what the contract does not check
    // These pin down, as tests, the properties the README lists under "What the contract does not check".
    // They follow from the claim interface the brief fixes: a raw leaf, an index beside it, any caller.

    /// The index is not part of what is proven: a valid leaf can be recorded under any free index.
    function test_property_leafIsNotBoundToAnIndex() public {
        vm.warp(BRIEF_UNLOCK_AT);
        bytes32[] memory proof = _proof(leaves, 0);
        drop.claim(0, leaves[0], proof);
        drop.claim(999, leaves[0], proof);
        assertTrue(drop.isClaimed(999));
        (, bytes32 leaf,) = drop.claimRecord(999);
        assertEq(leaf, leaves[0]);
    }

    /// The caller is not part of what is proven: whoever sends a valid leaf first is the recorded claimant.
    function test_property_leafIsNotBoundToACaller() public {
        vm.warp(BRIEF_UNLOCK_AT);
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        drop.claim(0, leaves[0], _proof(leaves, 0));
        (address claimant,,) = drop.claimRecord(0);
        assertEq(claimant, stranger);

        vm.prank(accounts[0]);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(0, leaves[0], _proof(leaves, 0));
    }

    /// Any node below the root proves as a "leaf": an inner node with a shorter proof. The root itself, whose
    /// only proof is the empty one, verifies in verifyLeaf but is refused by claim.
    function test_property_innerNodesProveAsLeaves_theRootDoesNot() public {
        vm.warp(BRIEF_UNLOCK_AT);

        bytes32 inner = _hashPair(leaves[0], leaves[1]);
        bytes32[] memory full = _proof(leaves, 0);
        bytes32[] memory shorter = new bytes32[](full.length - 1);
        for (uint256 i; i < shorter.length; ++i) {
            shorter[i] = full[i + 1];
        }
        assertTrue(drop.verifyLeaf(inner, shorter));
        drop.claim(100, inner, shorter);
        assertTrue(drop.isClaimed(100));

        assertTrue(drop.verifyLeaf(root, _noProof()));
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(101, root, _noProof());
        assertFalse(drop.isClaimed(101));
    }

    // ---------------------------------------------------------------- fuzz: trees of any shape

    /// From two leaves up: a tree of one leaf has no claimable leaf (see the single-leaf test in
    /// TimeLockMerkleDropH05.t.sol).
    function testFuzz_claim_everyLeafOfARandomTree(uint256 seed, uint8 size, uint256 timestamp) public {
        uint256 count = bound(size, 2, 33);
        timestamp = bound(timestamp, BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT - 1);

        bytes32[] memory tree = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            tree[i] = keccak256(abi.encode(seed, i));
        }
        TimeLockMerkleDropH05 fuzzed = _deployWithRoot(_root(tree));
        vm.warp(timestamp);

        for (uint256 i; i < count; ++i) {
            bytes32[] memory proof = _proof(tree, i);
            assertGt(proof.length, 0);
            assertTrue(fuzzed.verifyLeaf(tree[i], proof));
            address claimant = address(uint160(uint256(keccak256(abi.encode(seed, "claimant", i)))));
            vm.prank(claimant);
            fuzzed.claim(i, tree[i], proof);

            (address recorded, bytes32 leaf, uint64 claimedAt) = fuzzed.claimRecord(i);
            assertEq(recorded, claimant);
            assertEq(leaf, tree[i]);
            assertEq(uint256(claimedAt), timestamp);

            vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
            fuzzed.claim(i, tree[i], proof);
        }
        assertFalse(fuzzed.isClaimed(count));

        // The tree's root, which everyone can read, opens nothing.
        bytes32 fuzzedRoot = fuzzed.MERKLE_ROOT();
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fuzzed.claim(count, fuzzedRoot, _noProof());
        assertFalse(fuzzed.isClaimed(count));
    }

    function testFuzz_claim_rejectsALeafOutsideTheTree(uint256 seed, uint8 size, uint8 position, bytes32 outsider)
        public
    {
        uint256 count = bound(size, 2, 33);
        uint256 at = bound(position, 0, count - 1);

        bytes32[] memory tree = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            tree[i] = keccak256(abi.encode(seed, i));
        }
        vm.assume(outsider != tree[at]);
        TimeLockMerkleDropH05 fuzzed = _deployWithRoot(_root(tree));
        vm.warp(BRIEF_UNLOCK_AT);

        bytes32[] memory proof = _proof(tree, at);
        assertFalse(fuzzed.verifyLeaf(outsider, proof));
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fuzzed.claim(at, outsider, proof);
        assertFalse(fuzzed.isClaimed(at));
    }

    function testFuzz_claim_rejectsATamperedProof(uint256 seed, uint8 size, uint8 position, uint8 element, uint8 bit)
        public
    {
        uint256 count = bound(size, 2, 33);
        uint256 at = bound(position, 0, count - 1);

        bytes32[] memory tree = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            tree[i] = keccak256(abi.encode(seed, i));
        }
        TimeLockMerkleDropH05 fuzzed = _deployWithRoot(_root(tree));
        vm.warp(BRIEF_UNLOCK_AT);

        bytes32[] memory proof = _proof(tree, at);
        proof[bound(element, 0, proof.length - 1)] ^= bytes32(uint256(1) << bit);

        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        fuzzed.claim(at, tree[at], proof);
        assertFalse(fuzzed.isClaimed(at));
    }
}

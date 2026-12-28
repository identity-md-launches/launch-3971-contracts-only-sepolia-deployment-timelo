// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Refuses every plain ETH transfer.
contract RejectingRecipient {
    receive() external payable {
        revert("no thanks");
    }
}

/// @dev Stands in for the owner as a contract that calls back into the sweep while it is being paid.
contract ReentrantOwner {
    TimeLockMerkleDropH05 public drop;
    bool public swallow;
    uint256 public callbacks;
    bool public reentrySucceeded;
    bytes4 public reentryError;

    function arm(TimeLockMerkleDropH05 drop_, bool swallow_) external {
        drop = drop_;
        swallow = swallow_;
    }

    function sweep() external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        ++callbacks;
        if (swallow) {
            try drop.sweepAfterExpiry(payable(address(this))) {
                reentrySucceeded = true;
            } catch (bytes memory reason) {
                reentryError = bytes4(reason);
            }
        } else {
            drop.sweepAfterExpiry(payable(address(this)));
        }
    }
}

/// @notice The contract exactly as it will be launched, with the production root. The leaves behind that
/// root are not in this repository, so claims here use the one proof anyone can build for any root: the root
/// itself as the leaf, with an empty proof (see the README). Proofs through a real tree are in
/// TimeLockMerkleDropH05.Merkle.t.sol.
contract TimeLockMerkleDropH05Test is DropFixture {
    TimeLockMerkleDropH05 internal drop;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address payable internal sink = payable(makeAddr("sink"));

    function setUp() public {
        drop = new TimeLockMerkleDropH05();
    }

    function _claim(address who, uint256 index) internal {
        vm.prank(who);
        drop.claim(index, BRIEF_MERKLE_ROOT, _noProof());
    }

    // ---------------------------------------------------------------- deployment and constants

    function test_constants_matchTheBrief() public view {
        assertEq(drop.DROP_HOUR(), BRIEF_DROP_HOUR, "DROP_HOUR");
        assertEq(drop.UNLOCK_AT(), BRIEF_UNLOCK_AT, "UNLOCK_AT");
        assertEq(drop.EXPIRES_AT(), BRIEF_EXPIRES_AT, "EXPIRES_AT");
        assertEq(drop.MERKLE_ROOT(), BRIEF_MERKLE_ROOT, "MERKLE_ROOT");
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86_400, "window is exactly 24 hours");
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 24 hours);
    }

    function test_symbolAndTotalSupply() public view {
        assertEq(drop.symbol(), "TLMD05");
        assertEq(drop.totalSupply(), 0);
    }

    function test_owner_isTheLaunchOwner_notTheDeployer() public view {
        assertEq(drop.owner(), LAUNCH_OWNER);
        assertEq(drop.OWNER(), LAUNCH_OWNER);
        assertTrue(drop.owner() != address(this), "the deployer must not own the contract");
        assertTrue(drop.owner() != tx.origin, "tx.origin must not own the contract");
    }

    function test_freshDeployment_holdsNothingAndHasNoClaims() public view {
        assertEq(address(drop).balance, 0);
        assertFalse(drop.isClaimed(0));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(0);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function test_runtimeCode_fitsEip170() public view {
        assertGt(address(drop).code.length, 0);
        assertLe(address(drop).code.length, 24_576);
    }

    /// The constructor reads nothing from the chain: it deploys before, inside and after the window.
    function testFuzz_constructor_neverRevertsOnTimestamp(uint256 timestamp, address deployer) public {
        vm.assume(deployer != address(0));
        vm.warp(timestamp);
        vm.prank(deployer);
        TimeLockMerkleDropH05 fresh = new TimeLockMerkleDropH05();
        assertEq(fresh.owner(), LAUNCH_OWNER);
        assertEq(fresh.MERKLE_ROOT(), BRIEF_MERKLE_ROOT);
        assertEq(fresh.isWindowOpen(), timestamp >= BRIEF_UNLOCK_AT && timestamp < BRIEF_EXPIRES_AT);
    }

    function test_constructor_atTheBoundaries() public {
        uint256[6] memory times = [
            uint256(0), BRIEF_UNLOCK_AT - 1, BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT - 1, BRIEF_EXPIRES_AT, type(uint256).max
        ];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            TimeLockMerkleDropH05 fresh = new TimeLockMerkleDropH05();
            assertEq(fresh.totalSupply(), 0);
        }
    }

    // ---------------------------------------------------------------- isWindowOpen

    function test_isWindowOpen_boundaries() public {
        vm.warp(BRIEF_UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen(), "closed one second before unlock");
        vm.warp(BRIEF_UNLOCK_AT);
        assertTrue(drop.isWindowOpen(), "open at unlock");
        vm.warp(BRIEF_EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen(), "open one second before expiry");
        vm.warp(BRIEF_EXPIRES_AT);
        assertFalse(drop.isWindowOpen(), "closed at expiry");
    }

    function testFuzz_isWindowOpen(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(drop.isWindowOpen(), timestamp >= BRIEF_UNLOCK_AT && timestamp < BRIEF_EXPIRES_AT);
    }

    // ---------------------------------------------------------------- claim: time lock

    function test_claim_revertsOneSecondBeforeUnlock() public {
        vm.warp(BRIEF_UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        _claim(alice, 0);
        assertFalse(drop.isClaimed(0));
    }

    function test_claim_succeedsAtUnlock() public {
        vm.warp(BRIEF_UNLOCK_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH05.DropClaimed(5, 7, alice, BRIEF_MERKLE_ROOT, uint64(BRIEF_UNLOCK_AT));
        _claim(alice, 7);

        assertTrue(drop.isClaimed(7));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(7);
        assertEq(claimant, alice);
        assertEq(leaf, BRIEF_MERKLE_ROOT);
        assertEq(claimedAt, uint64(BRIEF_UNLOCK_AT));
    }

    function test_claim_succeedsOneSecondBeforeExpiry() public {
        vm.warp(BRIEF_EXPIRES_AT - 1);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH05.DropClaimed(5, 8, bob, BRIEF_MERKLE_ROOT, uint64(BRIEF_EXPIRES_AT - 1));
        _claim(bob, 8);

        assertTrue(drop.isClaimed(8));
        (address claimant,, uint64 claimedAt) = drop.claimRecord(8);
        assertEq(claimant, bob);
        assertEq(claimedAt, uint64(BRIEF_EXPIRES_AT - 1));
    }

    function test_claim_revertsAtExpiry() public {
        vm.warp(BRIEF_EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        _claim(alice, 0);
        assertFalse(drop.isClaimed(0));
    }

    function test_claim_revertsLongAfterExpiry() public {
        vm.warp(BRIEF_EXPIRES_AT + 365 days);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        _claim(alice, 0);
    }

    function testFuzz_claim_revertsBeforeUnlock(uint256 timestamp, uint256 index, address caller) public {
        timestamp = bound(timestamp, 0, BRIEF_UNLOCK_AT - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        _claim(caller, index);
        assertFalse(drop.isClaimed(index));
    }

    function testFuzz_claim_revertsAtOrAfterExpiry(uint256 timestamp, uint256 index, address caller) public {
        timestamp = bound(timestamp, BRIEF_EXPIRES_AT, type(uint256).max);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        _claim(caller, index);
        assertFalse(drop.isClaimed(index));
    }

    function testFuzz_claim_succeedsAnywhereInsideTheWindow(uint256 timestamp, uint256 index, address caller) public {
        timestamp = bound(timestamp, BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT - 1);
        vm.warp(timestamp);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH05.DropClaimed(5, index, caller, BRIEF_MERKLE_ROOT, uint64(timestamp));
        _claim(caller, index);

        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, caller);
        assertEq(leaf, BRIEF_MERKLE_ROOT);
        assertEq(uint256(claimedAt), timestamp);
    }

    /// The time checks come first: outside the window the answer is about time whatever else is wrong.
    function test_claim_timeChecksComeBeforeProofAndDuplicateChecks() public {
        bytes32[] memory junk = new bytes32[](1);
        junk[0] = keccak256("junk");

        vm.warp(BRIEF_UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetUnlocked.selector);
        drop.claim(1, keccak256("not a leaf"), junk);

        vm.warp(BRIEF_UNLOCK_AT);
        _claim(alice, 1);

        vm.warp(BRIEF_EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        _claim(alice, 1);
        vm.expectRevert(TimeLockMerkleDropH05.DropExpired.selector);
        drop.claim(2, keccak256("not a leaf"), junk);
    }

    // ---------------------------------------------------------------- claim: duplicates and the bitmap

    function test_claim_duplicateReverts() public {
        vm.warp(BRIEF_UNLOCK_AT);
        _claim(alice, 3);

        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        _claim(alice, 3);

        vm.warp(BRIEF_EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        _claim(bob, 3);

        // The first claim is what stays on record.
        (address claimant,, uint64 claimedAt) = drop.claimRecord(3);
        assertEq(claimant, alice);
        assertEq(claimedAt, uint64(BRIEF_UNLOCK_AT));
    }

    /// A claimed index answers AlreadyClaimed even when the second attempt's proof is wrong.
    function test_claim_duplicateCheckComesBeforeProofCheck() public {
        vm.warp(BRIEF_UNLOCK_AT);
        _claim(alice, 3);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(3, keccak256("not a leaf"), _noProof());
    }

    function testFuzz_claim_duplicateReverts(uint256 index, uint256 first, uint256 second, address a, address b)
        public
    {
        first = bound(first, BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT - 1);
        second = bound(second, first, BRIEF_EXPIRES_AT - 1);

        vm.warp(first);
        _claim(a, index);
        vm.warp(second);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        _claim(b, index);

        (address claimant,, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, a);
        assertEq(uint256(claimedAt), first);
    }

    /// Claiming one index sets exactly one bit: its neighbours in the same word and in the next word stay free.
    function testFuzz_bitmap_claimSetsOnlyItsOwnBit(uint256 index, uint8 otherBit) public {
        vm.warp(BRIEF_UNLOCK_AT);
        _claim(alice, index);

        uint256 sameWord = (index & ~uint256(0xff)) | otherBit;
        if (sameWord != index) {
            assertFalse(drop.isClaimed(sameWord), "another bit of the same word was set");
        }
        unchecked {
            assertFalse(drop.isClaimed(index + 256), "the next word was touched");
            assertFalse(drop.isClaimed(index - 256), "the previous word was touched");
        }
        assertTrue(drop.isClaimed(index));
    }

    function test_bitmap_packsManyIndexesAndKeepsThemApart() public {
        vm.warp(BRIEF_UNLOCK_AT);
        uint256[7] memory indexes = [uint256(0), 1, 255, 256, 257, 511, type(uint256).max];
        for (uint256 i; i < indexes.length; ++i) {
            assertFalse(drop.isClaimed(indexes[i]));
            _claim(address(uint160(0x1000 + i)), indexes[i]);
        }
        for (uint256 i; i < indexes.length; ++i) {
            assertTrue(drop.isClaimed(indexes[i]));
            (address claimant,,) = drop.claimRecord(indexes[i]);
            assertEq(claimant, address(uint160(0x1000 + i)));
        }
        assertFalse(drop.isClaimed(2));
        assertFalse(drop.isClaimed(254));
        assertFalse(drop.isClaimed(258));
        assertFalse(drop.isClaimed(512));
        // Slot 0 of the bitmap mapping holds indexes 0..255: bits 0, 1 and 255 are set, nothing else.
        bytes32 word0 = vm.load(address(drop), keccak256(abi.encode(uint256(0), uint256(0))));
        assertEq(uint256(word0), (1 << 255) | 3, "indexes 0, 1 and 255 share one packed word");
    }

    // ---------------------------------------------------------------- claim: proofs against the real root

    function test_claim_invalidProofReverts() public {
        vm.warp(BRIEF_UNLOCK_AT);
        bytes32[] memory proof = new bytes32[](2);
        proof[0] = keccak256("a");
        proof[1] = keccak256("b");

        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(0, keccak256("leaf"), proof);
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(0, keccak256("leaf"), _noProof());
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(0, bytes32(0), _noProof());
        // The right "leaf" with a proof that leads somewhere else.
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(0, BRIEF_MERKLE_ROOT, proof);

        assertFalse(drop.isClaimed(0));
    }

    function testFuzz_claim_invalidProofReverts(uint256 index, bytes32 leaf, bytes32[] memory proof) public {
        vm.assume(proof.length > 0 || leaf != BRIEF_MERKLE_ROOT);
        vm.assume(proof.length <= 64);
        vm.warp(BRIEF_UNLOCK_AT);

        assertFalse(drop.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH05.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
    }

    function test_verifyLeaf_ignoresTimeAndClaims() public {
        bytes32[] memory junk = new bytes32[](1);
        junk[0] = keccak256("junk");

        vm.warp(0);
        assertTrue(drop.verifyLeaf(BRIEF_MERKLE_ROOT, _noProof()));
        assertFalse(drop.verifyLeaf(BRIEF_MERKLE_ROOT, junk));
        assertFalse(drop.verifyLeaf(keccak256("leaf"), _noProof()));

        vm.warp(BRIEF_UNLOCK_AT);
        _claim(alice, 0);
        assertTrue(drop.verifyLeaf(BRIEF_MERKLE_ROOT, _noProof()));

        vm.warp(BRIEF_EXPIRES_AT + 1);
        assertTrue(drop.verifyLeaf(BRIEF_MERKLE_ROOT, _noProof()));
    }

    function test_claim_takesNoEth() public {
        vm.warp(BRIEF_UNLOCK_AT);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1}(
            abi.encodeCall(TimeLockMerkleDropH05.claim, (0, BRIEF_MERKLE_ROOT, _noProof()))
        );
        assertFalse(ok, "claim is not payable");
        assertFalse(drop.isClaimed(0));
    }

    // ---------------------------------------------------------------- ETH in

    function test_receive_acceptsEthAtAnyTimeAndLogsIt() public {
        vm.deal(alice, 3 ether);
        uint256[3] memory times = [BRIEF_UNLOCK_AT - 1, BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.expectEmit(true, false, false, true, address(drop));
            emit TimeLockMerkleDropH05.EthReceived(alice, 1 ether);
            vm.prank(alice);
            (bool ok,) = address(drop).call{value: 1 ether}("");
            assertTrue(ok);
        }
        assertEq(address(drop).balance, 3 ether);
    }

    function test_unknownCallsRevert() public {
        (bool ok,) = address(drop).call(abi.encodeWithSignature("pause()"));
        assertFalse(ok);
        (ok,) = address(drop).call(abi.encodeWithSignature("transferOwnership(address)", alice));
        assertFalse(ok);
        (ok,) = address(drop).call(abi.encodeWithSignature("mint(address,uint256)", alice, 1));
        assertFalse(ok);
        vm.deal(address(this), 1 ether);
        (ok,) = address(drop).call{value: 1}(hex"deadbeef");
        assertFalse(ok);
    }

    // ---------------------------------------------------------------- sweepAfterExpiry

    function test_sweep_revertsBeforeExpiry_evenForTheOwner() public {
        vm.deal(address(drop), 1 ether);

        uint256[3] memory times = [BRIEF_UNLOCK_AT - 1, BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT - 1];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.prank(LAUNCH_OWNER);
            vm.expectRevert(TimeLockMerkleDropH05.NotYetExpired.selector);
            drop.sweepAfterExpiry(sink);
        }
        assertEq(address(drop).balance, 1 ether);
        assertEq(sink.balance, 0);
    }

    function test_sweep_succeedsExactlyAtExpiry() public {
        vm.deal(address(drop), 1.5 ether);
        vm.warp(BRIEF_EXPIRES_AT);

        vm.expectEmit(true, false, false, true, address(drop));
        emit TimeLockMerkleDropH05.SweptAfterExpiry(sink, 1.5 ether);
        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);

        assertEq(address(drop).balance, 0);
        assertEq(sink.balance, 1.5 ether);
    }

    function test_sweep_revertsForNonOwner_beforeAndAfterExpiry() public {
        vm.deal(address(drop), 1 ether);

        vm.warp(BRIEF_EXPIRES_AT - 1);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
        drop.sweepAfterExpiry(payable(alice));

        vm.warp(BRIEF_EXPIRES_AT);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
        drop.sweepAfterExpiry(payable(alice));

        // The deployer (this test contract) has no power either.
        vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
        drop.sweepAfterExpiry(sink);

        assertEq(address(drop).balance, 1 ether);
    }

    function testFuzz_sweep_revertsForNonOwner(address caller, uint256 timestamp, address payable to) public {
        vm.assume(caller != LAUNCH_OWNER);
        vm.deal(address(drop), 1 ether);
        vm.warp(timestamp);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
        drop.sweepAfterExpiry(to);
        assertEq(address(drop).balance, 1 ether);
    }

    function testFuzz_sweep_revertsBeforeExpiry(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, 0, BRIEF_EXPIRES_AT - 1);
        vm.deal(address(drop), amount);
        vm.warp(timestamp);
        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.NotYetExpired.selector);
        drop.sweepAfterExpiry(sink);
        assertEq(address(drop).balance, amount);
    }

    function testFuzz_sweep_movesTheWholeBalanceAfterExpiry(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, BRIEF_EXPIRES_AT, type(uint256).max);
        amount = uint96(bound(amount, 1, type(uint96).max));
        vm.deal(address(drop), amount);
        vm.warp(timestamp);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);

        assertEq(address(drop).balance, 0);
        assertEq(sink.balance, amount);
    }

    function test_sweep_revertsOnZeroRecipient() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.ZeroAddress.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweep_revertsWhenEmpty() public {
        vm.warp(BRIEF_EXPIRES_AT);
        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.NothingToSweep.selector);
        drop.sweepAfterExpiry(sink);
    }

    function test_sweep_canRunAgainWhenMoreEthArrives() public {
        vm.warp(BRIEF_EXPIRES_AT);
        vm.deal(address(drop), 1 ether);
        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);

        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.NothingToSweep.selector);
        drop.sweepAfterExpiry(sink);

        vm.deal(alice, 2 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 2 ether}("");
        assertTrue(ok);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);
        assertEq(sink.balance, 3 ether);
        assertEq(address(drop).balance, 0);
    }

    /// A recipient that refuses ETH fails that sweep only: the balance stays and can go somewhere else.
    function test_sweep_rejectingRecipientRevertsAndFundsStayRecoverable() public {
        RejectingRecipient rejecting = new RejectingRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);

        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(rejecting)));
        assertEq(address(drop).balance, 1 ether);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);
        assertEq(sink.balance, 1 ether);
    }

    /// The owner as a contract that calls the sweep again while being paid: the inner call is refused by the
    /// reentrancy guard, the outer sweep pays exactly once.
    function test_sweep_reentrantCallIsRefused() public {
        ReentrantOwner attacker = _ownerAsReentrantContract(true);
        vm.deal(address(drop), 4 ether);
        vm.warp(BRIEF_EXPIRES_AT);

        attacker.sweep();

        assertEq(attacker.callbacks(), 1, "paid exactly once");
        assertFalse(attacker.reentrySucceeded(), "the reentrant sweep went through");
        assertEq(attacker.reentryError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(address(attacker).balance, 4 ether);
        assertEq(address(drop).balance, 0);
    }

    /// Same attack without swallowing the inner revert: the whole sweep fails and nothing moves.
    function test_sweep_reentrantRevertBubblesAsSweepFailed() public {
        ReentrantOwner attacker = _ownerAsReentrantContract(false);
        vm.deal(address(drop), 4 ether);
        vm.warp(BRIEF_EXPIRES_AT);

        vm.expectRevert(TimeLockMerkleDropH05.SweepFailed.selector);
        attacker.sweep();

        assertEq(address(attacker).balance, 0);
        assertEq(address(drop).balance, 4 ether);
    }

    /// A sweep does not disturb claims, and claims stay closed after it.
    function test_sweep_leavesClaimRecordsUntouched() public {
        vm.warp(BRIEF_UNLOCK_AT);
        _claim(alice, 11);
        vm.deal(address(drop), 1 ether);

        vm.warp(BRIEF_EXPIRES_AT);
        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);

        assertTrue(drop.isClaimed(11));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(11);
        assertEq(claimant, alice);
        assertEq(leaf, BRIEF_MERKLE_ROOT);
        assertEq(claimedAt, uint64(BRIEF_UNLOCK_AT));
    }

    function _ownerAsReentrantContract(bool swallow) internal returns (ReentrantOwner attacker) {
        vm.etch(LAUNCH_OWNER, address(new ReentrantOwner()).code);
        attacker = ReentrantOwner(payable(LAUNCH_OWNER));
        attacker.arm(drop, swallow);
    }
}

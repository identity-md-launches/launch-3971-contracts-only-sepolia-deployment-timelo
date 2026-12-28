// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {BounceAndReenterOwner, BouncingRecipient, RefusingRecipient} from "./utils/SweepRecipients.sol";

/// @dev Deploys the drop the way a launch factory does: CREATE2, from a contract, no value.
contract Create2Factory {
    function deploy(bytes32 salt) external returns (TimeLockMerkleDropH05) {
        return new TimeLockMerkleDropH05{salt: salt}();
    }

    function deployWithValue(bytes memory code) external payable returns (address created) {
        assembly ("memory-safe") {
            created := create(callvalue(), add(code, 32), mload(code))
        }
    }
}

/// @notice The external interface as the brief spells it, malformed and unexpected calls, that a failed call
/// leaves nothing behind, and recipients that misbehave. Signatures are written out as text here: a renamed
/// function, a reordered event or a dropped `indexed` in the contract cannot agree with itself.
contract TimeLockMerkleDropH05AdversarialTest is DropFixture {
    // A four leaf tree computed outside Solidity with `cast keccak`, so that neither the fixture's tree
    // builder nor the contract is the judge of its own hashing. Leaf n is keccak256("derangement-n").
    bytes32 internal constant V_LEAF0 = 0xe22ebcd4505aa42949351ab37e2aa131ff56d9e02b8342687ae90875ded3acc3;
    bytes32 internal constant V_LEAF1 = 0x7ddcbbb00633c33014cd50c3e0fee6b71e2addbe9f4bbd7651e148af7e61c366;
    bytes32 internal constant V_LEAF2 = 0x9490faa36174c2757ceac669af8443bf0fc7156d0268e0d863854745fbe7d3df;
    bytes32 internal constant V_LEAF3 = 0xea9f30a1b9ecdb3a8f9bdbfc2ddf0a179532942368ed522de021937f7fd698df;
    bytes32 internal constant V_NODE01 = 0x87b2beaa1e3af021f26b61a52de178e1d01ad66ee5774ca56adde329d1b1c93c;
    bytes32 internal constant V_NODE23 = 0x4fae3eb4b18be2ac9fc3df790d0ec457048301f92270e46bd8f0fd0b20524862;
    bytes32 internal constant V_ROOT = 0x8ee38849ccc48609a302d6e683a7559d2f70ded5baf3598ae90b13734c03acd7;

    string internal constant CLAIM = "claim(uint256,bytes32,bytes32[])";
    string internal constant SWEEP = "sweepAfterExpiry(address)";

    TimeLockMerkleDropH05 internal drop;
    address internal alice = makeAddr("alice");
    address payable internal sink = payable(makeAddr("sink"));

    function setUp() public {
        drop = _deployWithRoot(V_ROOT);
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        proof[0] = a;
        proof[1] = b;
    }

    function _call(address from, bytes memory data) internal returns (bool ok, bytes memory out) {
        vm.prank(from);
        (ok, out) = address(drop).call(data);
    }

    function _assertRevertsWith(address from, bytes memory data, string memory error_) internal {
        (bool ok, bytes memory out) = _call(from, data);
        assertFalse(ok, error_);
        assertEq(out, abi.encodeWithSignature(error_), error_);
    }

    // ---------------------------------------------------------------- the interface in the brief

    function test_vector_everyLeafOfAnIndependentlyComputedTree() public {
        vm.warp(BRIEF_UNLOCK_AT);
        bytes32[4] memory leaf = [V_LEAF0, V_LEAF1, V_LEAF2, V_LEAF3];
        bytes32[4] memory sibling = [V_LEAF1, V_LEAF0, V_LEAF3, V_LEAF2];
        bytes32[4] memory uncle = [V_NODE23, V_NODE23, V_NODE01, V_NODE01];
        for (uint256 i; i < 4; ++i) {
            assertTrue(drop.verifyLeaf(leaf[i], _pair(sibling[i], uncle[i])));
            assertFalse(drop.verifyLeaf(leaf[i], _pair(uncle[i], sibling[i])), "proof in the wrong order");
            assertFalse(drop.verifyLeaf(leaf[i], _pair(sibling[(i + 2) % 4], uncle[i])), "another leaf's sibling");
            drop.claim(i, leaf[i], _pair(sibling[i], uncle[i]));
        }
    }

    /// One claim emits one log, and it is the brief's event down to the topics.
    function test_claim_emitsExactlyTheBriefsEvent() public {
        vm.warp(BRIEF_UNLOCK_AT + 12_345);
        vm.recordLogs();
        (bool ok, bytes memory out) =
            _call(alice, abi.encodeWithSignature(CLAIM, uint256(300), V_LEAF2, _pair(V_LEAF3, V_NODE01)));
        assertTrue(ok);
        assertEq(out.length, 0, "claim returns nothing");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one log");
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4, "three indexed fields");
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(uint256(logs[0].topics[1]), 5, "dropHour");
        assertEq(uint256(logs[0].topics[2]), 300, "index");
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(alice))), "claimant");
        assertEq(logs[0].data, abi.encode(V_LEAF2, uint64(BRIEF_UNLOCK_AT + 12_345)));
    }

    function test_views_answerUnderTheBriefsSignatures() public {
        vm.warp(BRIEF_UNLOCK_AT);
        _call(alice, abi.encodeWithSignature(CLAIM, uint256(9), V_LEAF0, _pair(V_LEAF1, V_NODE23)));

        _assertView(abi.encodeWithSignature("symbol()"), abi.encode("TLMD05"));
        _assertView(abi.encodeWithSignature("totalSupply()"), abi.encode(uint256(0)));
        _assertView(abi.encodeWithSignature("isWindowOpen()"), abi.encode(true));
        _assertView(abi.encodeWithSignature("isClaimed(uint256)", 9), abi.encode(true));
        _assertView(abi.encodeWithSignature("isClaimed(uint256)", 10), abi.encode(false));
        _assertView(
            abi.encodeWithSignature("claimRecord(uint256)", 9), abi.encode(alice, V_LEAF0, uint64(BRIEF_UNLOCK_AT))
        );
        _assertView(abi.encodeWithSignature("claimRecord(uint256)", 10), abi.encode(address(0), bytes32(0), uint64(0)));
        _assertView(
            abi.encodeWithSignature("verifyLeaf(bytes32,bytes32[])", V_LEAF0, _pair(V_LEAF1, V_NODE23)),
            abi.encode(true)
        );
        _assertView(abi.encodeWithSignature("DROP_HOUR()"), abi.encode(uint256(5)));
        _assertView(abi.encodeWithSignature("UNLOCK_AT()"), abi.encode(uint256(1798668000)));
        _assertView(abi.encodeWithSignature("EXPIRES_AT()"), abi.encode(uint256(1798754400)));
        _assertView(abi.encodeWithSignature("MERKLE_ROOT()"), abi.encode(V_ROOT));
    }

    /// Static calls: a view that wrote anything would fail here.
    function _assertView(bytes memory data, bytes memory expected) internal view {
        (bool ok, bytes memory out) = address(drop).staticcall(data);
        assertTrue(ok);
        assertEq(out, expected);
    }

    function test_errors_haveTheBriefsNames() public {
        bytes memory good = abi.encodeWithSignature(CLAIM, uint256(0), V_LEAF0, _pair(V_LEAF1, V_NODE23));
        bytes memory bad = abi.encodeWithSignature(CLAIM, uint256(0), V_LEAF0, _pair(V_LEAF1, V_NODE01));

        vm.warp(BRIEF_UNLOCK_AT - 1);
        _assertRevertsWith(alice, good, "NotYetUnlocked()");
        vm.warp(BRIEF_UNLOCK_AT);
        _assertRevertsWith(alice, bad, "InvalidProof()");
        (bool ok,) = _call(alice, good);
        assertTrue(ok);
        _assertRevertsWith(alice, good, "AlreadyClaimed()");
        vm.warp(BRIEF_EXPIRES_AT);
        _assertRevertsWith(alice, good, "DropExpired()");
    }

    /// The public root with an empty proof, on the contract exactly as launched. The same input is what
    /// verifyLeaf, being MerkleProof.verify and nothing else, answers true for.
    function test_claim_thePublicRootOpensNothing() public {
        drop = new TimeLockMerkleDropH05();
        bytes memory data = abi.encodeWithSignature(CLAIM, uint256(0), BRIEF_MERKLE_ROOT, _noProof());
        assertTrue(drop.verifyLeaf(BRIEF_MERKLE_ROOT, _noProof()));

        vm.warp(BRIEF_UNLOCK_AT - 1);
        _assertRevertsWith(alice, data, "NotYetUnlocked()");
        vm.warp(BRIEF_UNLOCK_AT);
        _assertRevertsWith(alice, data, "InvalidProof()");
        _assertRevertsWith(LAUNCH_OWNER, data, "InvalidProof()");
        vm.warp(BRIEF_EXPIRES_AT);
        _assertRevertsWith(alice, data, "DropExpired()");
        assertFalse(drop.isClaimed(0));
    }

    // ---------------------------------------------------------------- deployment

    function test_deploy_throughAFactoryGivesTheFactoryNothing() public {
        vm.warp(BRIEF_EXPIRES_AT + 1);
        Create2Factory factory = new Create2Factory();
        vm.prank(alice);
        TimeLockMerkleDropH05 launched = factory.deploy(keccak256("salt"));
        assertEq(launched.owner(), LAUNCH_OWNER);
        assertEq(launched.MERKLE_ROOT(), BRIEF_MERKLE_ROOT);

        vm.deal(address(launched), 1 ether);
        address[2] memory involved = [address(factory), alice];
        for (uint256 i; i < involved.length; ++i) {
            vm.prank(involved[i]);
            vm.expectRevert(TimeLockMerkleDropH05.NotOwner.selector);
            launched.sweepAfterExpiry(sink);
        }
        vm.prank(LAUNCH_OWNER);
        launched.sweepAfterExpiry(sink);
        assertEq(sink.balance, 1 ether);
    }

    function test_deploy_codeDoesNotDependOnWhenItIsDeployed() public {
        vm.warp(0);
        bytes32 before = address(new TimeLockMerkleDropH05()).codehash;
        vm.warp(BRIEF_UNLOCK_AT);
        assertEq(address(new TimeLockMerkleDropH05()).codehash, before);
        vm.warp(type(uint256).max);
        assertEq(address(new TimeLockMerkleDropH05()).codehash, before);
    }

    function test_deploy_takesNoArgumentsAndNoValue() public {
        Create2Factory factory = new Create2Factory();
        bytes memory code = type(TimeLockMerkleDropH05).creationCode;
        assertTrue(factory.deployWithValue(code) != address(0), "deploys with bare creation code");
        vm.deal(address(this), 1);
        assertEq(factory.deployWithValue{value: 1}(code), address(0), "the constructor is not payable");
    }

    // ---------------------------------------------------------------- calls it should not understand

    /// No pause, mint, transfer, upgrade, initializer or other admin entry point, for anyone, owner included.
    function test_surface_noTokenPauseProxyOrAdminFunctions() public {
        string[18] memory absent = [
            "pause()",
            "unpause()",
            "mint(address,uint256)",
            "burn(uint256)",
            "transfer(address,uint256)",
            "transferFrom(address,address,uint256)",
            "approve(address,uint256)",
            "upgradeTo(address)",
            "upgradeToAndCall(address,bytes)",
            "initialize()",
            "initialize(address)",
            "transferOwnership(address)",
            "renounceOwnership()",
            "setMerkleRoot(bytes32)",
            "setOwner(address)",
            "withdraw()",
            "sweep(address)",
            "execute(address,uint256,bytes)"
        ];
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        for (uint256 i; i < absent.length; ++i) {
            bytes memory data = abi.encodePacked(
                bytes4(keccak256(bytes(absent[i]))), abi.encode(LAUNCH_OWNER, uint256(1), uint256(96), uint256(0))
            );
            (bool ok,) = _call(LAUNCH_OWNER, data);
            assertFalse(ok, absent[i]);
        }
        assertEq(address(drop).balance, 1 ether);
    }

    /// ETH is only accepted with empty calldata: any other unknown call, short or long, reverts.
    function testFuzz_surface_unknownCalldataReverts(bytes memory data, uint96 value) public {
        vm.assume(data.length > 0);
        if (data.length >= 4) {
            string[14] memory known = [
                CLAIM,
                SWEEP,
                "owner()",
                "OWNER()",
                "symbol()",
                "totalSupply()",
                "isWindowOpen()",
                "isClaimed(uint256)",
                "claimRecord(uint256)",
                "verifyLeaf(bytes32,bytes32[])",
                "DROP_HOUR()",
                "UNLOCK_AT()",
                "EXPIRES_AT()",
                "MERKLE_ROOT()"
            ];
            for (uint256 i; i < known.length; ++i) {
                vm.assume(bytes4(data) != bytes4(keccak256(bytes(known[i]))));
            }
        }
        vm.deal(alice, value);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: value}(data);
        assertFalse(ok);
        assertEq(address(drop).balance, 0);
    }

    function test_surface_sweepAndViewsRefuseValue() public {
        vm.warp(BRIEF_EXPIRES_AT);
        vm.deal(address(drop), 1 ether);
        vm.deal(LAUNCH_OWNER, 1 ether);
        vm.startPrank(LAUNCH_OWNER);
        (bool ok,) = address(drop).call{value: 1}(abi.encodeWithSignature(SWEEP, sink));
        assertFalse(ok);
        (ok,) = address(drop).call{value: 1}(abi.encodeWithSignature("symbol()"));
        assertFalse(ok);
        vm.stopPrank();
        assertEq(address(drop).balance, 1 ether);
    }

    /// Calldata that lies about itself: cut short, a proof length nobody sent, an address with dirty bits.
    function test_malformedCalldataReverts() public {
        vm.warp(BRIEF_UNLOCK_AT);
        bytes memory good = abi.encodeWithSignature(CLAIM, uint256(0), V_LEAF0, _pair(V_LEAF1, V_NODE23));
        // selector, index, leaf, offset, length, two proof words
        assertEq(good.length, 4 + 6 * 32);

        uint256[6] memory cuts = [uint256(4), 36, 68, 100, 132, good.length - 1];
        for (uint256 i; i < cuts.length; ++i) {
            bytes memory cut = new bytes(cuts[i]);
            for (uint256 j; j < cut.length; ++j) {
                cut[j] = good[j];
            }
            (bool cutOk,) = _call(alice, cut);
            assertFalse(cutOk, "truncated");
        }

        bytes memory selector = abi.encodeWithSignature(CLAIM);
        uint256[3] memory lengths = [uint256(3), type(uint64).max, type(uint256).max];
        for (uint256 i; i < lengths.length; ++i) {
            (bool lengthOk,) = _call(
                alice,
                bytes.concat(
                    selector, abi.encode(uint256(0), V_LEAF0, uint256(96), lengths[i]), abi.encode(V_LEAF1, V_NODE23)
                )
            );
            assertFalse(lengthOk, "proof longer than the calldata");
        }
        (bool ok,) = _call(alice, bytes.concat(selector, abi.encode(uint256(0), V_LEAF0, type(uint256).max)));
        assertFalse(ok, "proof offset out of range");
        assertFalse(drop.isClaimed(0));

        vm.warp(BRIEF_EXPIRES_AT);
        vm.deal(address(drop), 1 ether);
        bytes memory dirty = bytes.concat(
            abi.encodeWithSignature(SWEEP), bytes32(uint256(uint160(address(sink))) | (uint256(1) << 160))
        );
        (ok,) = _call(LAUNCH_OWNER, dirty);
        assertFalse(ok, "recipient with dirty upper bits");
        assertEq(address(drop).balance, 1 ether);
    }

    // ---------------------------------------------------------------- what a call writes

    /// A claim touches three slots and no more: the bitmap word, claimant with time, and the leaf.
    function testFuzz_claim_writesThreeSlotsAndOneBit(uint256 index) public {
        vm.warp(BRIEF_UNLOCK_AT);
        vm.record();
        vm.prank(alice);
        drop.claim(index, V_LEAF0, _pair(V_LEAF1, V_NODE23));
        (, bytes32[] memory writes) = vm.accesses(address(drop));
        assertEq(writes.length, 3, "slots written");

        bytes32 word = keccak256(abi.encode(index >> 8, uint256(0)));
        assertEq(uint256(vm.load(address(drop), word)), uint256(1) << (index & 0xff), "exactly one bit");
    }

    /// One storage word holds 256 indexes, every one of them claimable once.
    function test_bitmap_aWholeWordFillsUpBitByBit() public {
        vm.warp(BRIEF_UNLOCK_AT);
        bytes32 word = keccak256(abi.encode(uint256(7), uint256(0)));
        bytes32[] memory proof = _pair(V_LEAF1, V_NODE23);
        uint256 expected;
        for (uint256 bit; bit < 256; ++bit) {
            uint256 index = 7 * 256 + bit;
            assertFalse(drop.isClaimed(index));
            drop.claim(index, V_LEAF0, proof);
            expected |= uint256(1) << bit;
            assertEq(uint256(vm.load(address(drop), word)), expected);
        }
        assertEq(expected, type(uint256).max);
        assertFalse(drop.isClaimed(7 * 256 - 1));
        assertFalse(drop.isClaimed(8 * 256));
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(7 * 256 + 255, V_LEAF0, proof);
    }

    /// Every way a claim can fail emits nothing and leaves an existing record and a free index as they were.
    function test_claim_everyFailureLeavesNoTrace() public {
        bytes32[] memory proof = _pair(V_LEAF1, V_NODE23);
        vm.warp(BRIEF_UNLOCK_AT);
        vm.prank(alice);
        drop.claim(1, V_LEAF0, proof);

        vm.recordLogs();
        vm.warp(BRIEF_UNLOCK_AT - 1);
        _assertRevertsWith(sink, abi.encodeWithSignature(CLAIM, 2, V_LEAF0, proof), "NotYetUnlocked()");
        vm.warp(BRIEF_UNLOCK_AT + 1);
        _assertRevertsWith(sink, abi.encodeWithSignature(CLAIM, 1, V_LEAF0, proof), "AlreadyClaimed()");
        _assertRevertsWith(sink, abi.encodeWithSignature(CLAIM, 2, V_LEAF1, proof), "InvalidProof()");
        vm.warp(BRIEF_EXPIRES_AT);
        _assertRevertsWith(sink, abi.encodeWithSignature(CLAIM, 2, V_LEAF0, proof), "DropExpired()");
        assertEq(vm.getRecordedLogs().length, 0, "a failed claim logged something");

        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(1);
        assertEq(claimant, alice);
        assertEq(leaf, V_LEAF0);
        assertEq(uint256(claimedAt), BRIEF_UNLOCK_AT);
        (claimant, leaf, claimedAt) = drop.claimRecord(2);
        assertFalse(drop.isClaimed(2));
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(uint256(claimedAt), 0);
    }

    /// Claims neither need ETH in the contract nor touch what is there, and the owner has no special claim.
    function testFuzz_claim_neverMovesEth(uint96 held, uint256 index, bool asOwner) public {
        vm.deal(address(drop), held);
        vm.warp(BRIEF_EXPIRES_AT - 1);
        address who = asOwner ? LAUNCH_OWNER : alice;
        vm.deal(who, 0);
        vm.prank(who);
        drop.claim(index, V_LEAF3, _pair(V_LEAF2, V_NODE01));
        assertEq(address(drop).balance, held);
        assertEq(who.balance, 0);

        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH05.AlreadyClaimed.selector);
        drop.claim(index, V_LEAF3, _pair(V_LEAF2, V_NODE01));
    }

    // ---------------------------------------------------------------- sweep: order of checks and odd recipients

    function test_sweep_checksCallerThenTimeThenRecipientThenBalance() public {
        bytes memory toZero = abi.encodeWithSignature(SWEEP, address(0));
        bytes memory toSelf = abi.encodeWithSignature(SWEEP, address(drop));
        vm.warp(BRIEF_EXPIRES_AT - 1);
        _assertRevertsWith(alice, toZero, "NotOwner()");
        _assertRevertsWith(LAUNCH_OWNER, toZero, "NotYetExpired()");
        vm.warp(BRIEF_EXPIRES_AT);
        _assertRevertsWith(alice, toZero, "NotOwner()");
        _assertRevertsWith(LAUNCH_OWNER, toZero, "ZeroAddress()");
        _assertRevertsWith(LAUNCH_OWNER, toSelf, "SweepToSelf()");
        _assertRevertsWith(LAUNCH_OWNER, abi.encodeWithSignature(SWEEP, sink), "NothingToSweep()");
    }

    /// One wei, and everything there is.
    function test_sweep_extremeAmounts() public {
        vm.warp(BRIEF_EXPIRES_AT);
        uint256[2] memory amounts = [uint256(1), type(uint256).max];
        for (uint256 i; i < amounts.length; ++i) {
            vm.deal(sink, 0);
            vm.deal(address(drop), amounts[i]);
            vm.prank(LAUNCH_OWNER);
            drop.sweepAfterExpiry(sink);
            assertEq(sink.balance, amounts[i]);
            assertEq(address(drop).balance, 0);
        }
    }

    function test_sweep_recipientThatSendsHalfBack_canBeSweptAgain() public {
        BouncingRecipient bouncing = new BouncingRecipient();
        vm.deal(address(drop), 4 ether);
        vm.warp(BRIEF_EXPIRES_AT);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(payable(address(bouncing)));
        assertEq(address(bouncing).balance, 2 ether);
        assertEq(address(drop).balance, 2 ether);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);
        assertEq(sink.balance, 2 ether);
        assertEq(address(drop).balance, 0);
    }

    /// Reentry that would pass every other check: the owner calls, after expiry, with a balance to sweep.
    /// The guard refuses it, and it is free again for the next sweep.
    function test_sweep_guardIsWhatStopsAReentrantOwnerWithABalance() public {
        BounceAndReenterOwner owner = _armOwner();
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(payable(LAUNCH_OWNER));
        assertEq(owner.reentriesThatSucceeded(), 0);
        assertEq(owner.reentryError(), abi.encodePacked(ReentrancyGuard.ReentrancyGuardReentrantCall.selector));
        assertEq(address(drop).balance, 1, "the wei sent back");
        assertEq(LAUNCH_OWNER.balance, 1 ether - 1);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);
        assertEq(sink.balance, 1);
    }

    /// A failed sweep moves nothing, releases the guard and can be repeated elsewhere at once.
    function test_sweep_refusedPaymentLeavesNoTrace() public {
        RefusingRecipient refusing = new RefusingRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        for (uint256 i; i < 3; ++i) {
            _assertRevertsWith(LAUNCH_OWNER, abi.encodeWithSignature(SWEEP, address(refusing)), "SweepFailed()");
        }
        assertEq(address(drop).balance, 1 ether);
        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);
        assertEq(sink.balance, 1 ether);
    }

    /// Naming the drop itself as recipient is refused, logs no sweep, and the ETH is still there for a proper one.
    function test_sweep_toTheDropItselfNeverStrandsTheEth() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        vm.recordLogs();
        _assertRevertsWith(LAUNCH_OWNER, abi.encodeWithSignature(SWEEP, address(drop)), "SweepToSelf()");
        assertEq(vm.getRecordedLogs().length, 0, "a refused sweep logged something");
        assertEq(address(drop).balance, 1 ether);

        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(sink);
        assertEq(sink.balance, 1 ether);
    }

    function _armOwner() internal returns (BounceAndReenterOwner owner) {
        vm.etch(LAUNCH_OWNER, address(new BounceAndReenterOwner()).code);
        owner = BounceAndReenterOwner(payable(LAUNCH_OWNER));
        owner.arm(drop);
        vm.deal(LAUNCH_OWNER, 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Drives the drop with random claims, deposits, sweeps and time steps, and keeps its own books.
contract DropHandler is DropFixture {
    TimeLockMerkleDropH05 public immutable drop;
    address payable public immutable sink;

    bytes32[] internal leaves;
    bytes32 internal root;

    uint256 public deposited;
    uint256 public swept;
    uint256 public claims;
    bool public claimedOutsideWindow;
    bool public sweptBeforeExpiry;
    bool public sweptByStranger;
    bool public invalidProofAccepted;
    bool public emptyProofAccepted;
    bool public duplicateAccepted;
    bool public sweptToSelf;

    uint256[] internal claimedIndexes;
    mapping(uint256 index => address) public expectedClaimant;
    mapping(uint256 index => bytes32) public expectedLeaf;
    mapping(uint256 index => uint256) public expectedAt;

    constructor(TimeLockMerkleDropH05 drop_, bytes32[] memory leaves_, address payable sink_) {
        drop = drop_;
        leaves = leaves_;
        root = _root(leaves_);
        sink = sink_;
    }

    function claimedIndexCount() external view returns (uint256) {
        return claimedIndexes.length;
    }

    function claimedIndexAt(uint256 i) external view returns (uint256) {
        return claimedIndexes[i];
    }

    /// Time only moves forward, in steps of up to six hours, from two hours before the window.
    function advanceTime(uint256 step) external {
        vm.warp(block.timestamp + bound(step, 0, 6 hours));
    }

    function jumpToBoundary(uint8 which) external {
        uint256[4] memory boundaries = [BRIEF_UNLOCK_AT - 1, BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT - 1, BRIEF_EXPIRES_AT];
        uint256 target = boundaries[which % 4];
        if (target > block.timestamp) vm.warp(target);
    }

    function claimValid(uint256 index, uint8 position, address caller) external {
        index = bound(index, 0, 600);
        uint256 at = position % leaves.length;
        bool wasClaimed = drop.isClaimed(index);
        bool open = block.timestamp >= BRIEF_UNLOCK_AT && block.timestamp < BRIEF_EXPIRES_AT;

        vm.prank(caller);
        try drop.claim(index, leaves[at], _proof(leaves, at)) {
            if (!open) claimedOutsideWindow = true;
            if (wasClaimed) duplicateAccepted = true;
            ++claims;
            claimedIndexes.push(index);
            expectedClaimant[index] = caller;
            expectedLeaf[index] = leaves[at];
            expectedAt[index] = block.timestamp;
        } catch {}
    }

    function claimInvalid(uint256 index, bytes32 leaf, uint8 position, address caller) external {
        index = bound(index, 0, 600);
        uint256 at = position % leaves.length;
        if (leaf == leaves[at]) return;
        vm.prank(caller);
        try drop.claim(index, leaf, _proof(leaves, at)) {
            invalidProofAccepted = true;
        } catch {}
    }

    /// The root, or a real leaf, with no proof at all.
    function claimWithoutProof(uint256 index, uint8 position, bool useRoot, address caller) external {
        index = bound(index, 0, 600);
        bytes32 leaf = useRoot ? root : leaves[position % leaves.length];
        vm.prank(caller);
        try drop.claim(index, leaf, _noProof()) {
            emptyProofAccepted = true;
        } catch {}
    }

    function deposit(uint96 amount) external {
        amount = uint96(bound(amount, 0, 10 ether));
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        if (ok) deposited += amount;
    }

    function sweepAsOwner() external {
        uint256 balance = address(drop).balance;
        vm.prank(LAUNCH_OWNER);
        try drop.sweepAfterExpiry(sink) {
            if (block.timestamp < BRIEF_EXPIRES_AT) sweptBeforeExpiry = true;
            swept += balance;
        } catch {}
    }

    function sweepToSelfAsOwner() external {
        vm.prank(LAUNCH_OWNER);
        try drop.sweepAfterExpiry(payable(address(drop))) {
            sweptToSelf = true;
        } catch {}
    }

    function sweepAsStranger(address caller) external {
        if (caller == LAUNCH_OWNER) return;
        uint256 balance = address(drop).balance;
        vm.prank(caller);
        try drop.sweepAfterExpiry(payable(caller)) {
            sweptByStranger = true;
            swept += balance;
        } catch {}
    }
}

contract TimeLockMerkleDropH05InvariantTest is DropFixture {
    TimeLockMerkleDropH05 internal drop;
    DropHandler internal handler;
    address payable internal sink = payable(makeAddr("sink"));

    function setUp() public {
        bytes32[] memory leaves = new bytes32[](8);
        for (uint256 i; i < leaves.length; ++i) {
            leaves[i] = _leaf(i, address(uint160(0xB0B000 + i)));
        }
        drop = _deployWithRoot(_root(leaves));
        handler = new DropHandler(drop, leaves, sink);

        vm.warp(BRIEF_UNLOCK_AT - 2 hours);
        targetContract(address(handler));
        bytes4[] memory actions = new bytes4[](9);
        actions[0] = DropHandler.advanceTime.selector;
        actions[1] = DropHandler.jumpToBoundary.selector;
        actions[2] = DropHandler.claimValid.selector;
        actions[3] = DropHandler.claimInvalid.selector;
        actions[4] = DropHandler.deposit.selector;
        actions[5] = DropHandler.sweepAsOwner.selector;
        actions[6] = DropHandler.sweepAsStranger.selector;
        actions[7] = DropHandler.claimWithoutProof.selector;
        actions[8] = DropHandler.sweepToSelfAsOwner.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
    }

    /// ETH only leaves through an owner sweep after expiry, and the books always balance.
    function invariant_ethIsConserved() public view {
        assertEq(address(drop).balance, handler.deposited() - handler.swept());
        assertEq(sink.balance, handler.swept());
        assertFalse(handler.sweptBeforeExpiry(), "swept before expiry");
        assertFalse(handler.sweptByStranger(), "swept by a non-owner");
        assertFalse(handler.sweptToSelf(), "swept into the contract itself");
        if (block.timestamp < BRIEF_EXPIRES_AT) {
            assertEq(handler.swept(), 0);
        }
    }

    /// No claim lands outside the window, twice on one index, or with a proof that does not verify.
    function invariant_claimsOnlyInsideTheWindowOnceWithAValidProof() public view {
        assertFalse(handler.claimedOutsideWindow(), "claimed outside the window");
        assertFalse(handler.duplicateAccepted(), "claimed an index twice");
        assertFalse(handler.invalidProofAccepted(), "accepted an invalid proof");
        assertFalse(handler.emptyProofAccepted(), "accepted an empty proof");
        if (block.timestamp < BRIEF_UNLOCK_AT) {
            assertEq(handler.claims(), 0);
        }
    }

    /// What a claim wrote stays exactly as written, whatever happens afterwards.
    function invariant_claimRecordsNeverChange() public view {
        uint256 count = handler.claimedIndexCount();
        assertEq(count, handler.claims());
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.claimedIndexAt(i);
            assertTrue(drop.isClaimed(index));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(claimant, handler.expectedClaimant(index));
            assertEq(leaf, handler.expectedLeaf(index));
            assertEq(uint256(claimedAt), handler.expectedAt(index));
            assertGe(uint256(claimedAt), BRIEF_UNLOCK_AT);
            assertLt(uint256(claimedAt), BRIEF_EXPIRES_AT);
        }
    }

    function invariant_constantsAndViewsNeverChange() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD05");
        assertEq(drop.owner(), LAUNCH_OWNER);
        assertEq(drop.isWindowOpen(), block.timestamp >= BRIEF_UNLOCK_AT && block.timestamp < BRIEF_EXPIRES_AT);
    }
}

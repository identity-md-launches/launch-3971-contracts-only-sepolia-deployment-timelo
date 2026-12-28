// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {BounceAndReenterOwner, BouncingRecipient, RefusingRecipient} from "./utils/SweepRecipients.sol";

/// @dev Plays random sequences against the drop and, before each call, works out from its own books what the
/// brief says must happen: success, or which error. Any other outcome is written to `violation`. It is stored
/// rather than asserted here because the runner is configured to tolerate reverts inside a handler.
contract ModelHandler is DropFixture {
    struct Claim {
        address claimant;
        bytes32 leaf;
        uint256 at;
    }

    TimeLockMerkleDropH05 public immutable drop;
    address payable public immutable sink;
    address payable public immutable refusing;
    address payable public immutable bouncing;

    bytes32[] internal leaves;
    uint256[] internal pool; // the only indexes used: few, so they collide, and on the edges of bitmap words

    mapping(uint256 index => Claim) internal model;
    uint256 public ethIn;
    uint256 public ethOut;
    uint256 public ethOutBeforeExpiry;
    uint256 public successfulClaims;
    uint256 public claimsAtClose;
    bool public closed;

    string public violation;
    mapping(bytes4 outcome => uint256) public claimOutcomes; // bytes4(0) counts successes
    mapping(bytes4 outcome => uint256) public sweepOutcomes;

    constructor(TimeLockMerkleDropH05 drop_, bytes32[] memory leaves_, address payable sink_) {
        drop = drop_;
        leaves = leaves_;
        sink = sink_;
        refusing = payable(address(new RefusingRecipient()));
        bouncing = payable(address(new BouncingRecipient()));
        uint256 max = type(uint256).max;
        pool = [uint256(0), 1, 2, 127, 254, 255, 256, 257, 511, 512, 1 << 128, max - 256, max - 255, max - 1, max];
    }

    // ---------------------------------------------------------------- actions

    /// Forward only, up to four hours. A step that would cross a boundary often stops on one side of it.
    function warp(uint256 step, uint8 snap) external {
        uint256 target = block.timestamp + bound(step, 0, 4 hours);
        uint256[2] memory edges = [BRIEF_UNLOCK_AT, BRIEF_EXPIRES_AT];
        for (uint256 i; i < edges.length; ++i) {
            if (block.timestamp < edges[i] && target >= edges[i]) {
                if (snap % 3 == 0) target = edges[i] - 1;
                if (snap % 3 == 1) target = edges[i];
                break;
            }
        }
        vm.warp(target);
        if (target >= BRIEF_EXPIRES_AT && !closed) {
            closed = true;
            claimsAtClose = successfulClaims;
        }
    }

    function claim(uint256 indexSeed, uint256 leafSeed, uint256 kind, uint256 actorSeed) external {
        uint256 index = pool[indexSeed % pool.length];
        uint256 at = leafSeed % leaves.length;
        bytes32 leaf = leaves[at];
        bytes32[] memory proof = _proof(leaves, at);
        kind = kind % 6;
        bool provable = kind < 3;
        if (kind == 3) leaf = leaves[(at + 1) % leaves.length]; // another leaf of the tree
        if (kind == 4) proof[leafSeed % proof.length] ^= bytes32(uint256(1) << (actorSeed % 256)); // one bit
        if (kind == 5) proof = _noProof();

        bytes4 expected;
        if (block.timestamp < BRIEF_UNLOCK_AT) expected = bytes4(keccak256("NotYetUnlocked()"));
        else if (block.timestamp >= BRIEF_EXPIRES_AT) expected = bytes4(keccak256("DropExpired()"));
        else if (model[index].at != 0) expected = bytes4(keccak256("AlreadyClaimed()"));
        else if (!provable) expected = bytes4(keccak256("InvalidProof()"));

        address actor = _actor(actorSeed);
        uint256 balance = address(drop).balance;
        vm.prank(actor);
        (bool ok, bytes memory out) =
            address(drop).call(abi.encodeCall(TimeLockMerkleDropH05.claim, (index, leaf, proof)));

        _checkOutcome("claim", ok, out, expected);
        if (address(drop).balance != balance) violation = "claim moved ETH";
        ++claimOutcomes[expected];
        if (ok) {
            model[index] = Claim(actor, leaf, block.timestamp);
            ++successfulClaims;
        }
    }

    function deposit(uint256 amount, uint256 actorSeed) external {
        amount = bound(amount, 0, 100 ether);
        address actor = _actor(actorSeed);
        vm.deal(actor, actor.balance + amount);
        vm.prank(actor);
        (bool ok,) = address(drop).call{value: amount}("");
        if (!ok) violation = "a plain transfer was refused";
        else ethIn += amount;
    }

    /// ETH that arrives without a call, as a block reward or a forced transfer does.
    function forceEth(uint256 amount) external {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(drop), address(drop).balance + amount);
        ethIn += amount;
    }

    function sweep(uint256 actorSeed, uint256 toSeed) external {
        address actor = actorSeed % 3 == 0 ? _actor(actorSeed / 3) : LAUNCH_OWNER;
        address payable[6] memory recipients =
            [sink, refusing, bouncing, payable(LAUNCH_OWNER), payable(address(0)), payable(address(drop))];
        address payable to = recipients[toSeed % recipients.length];

        uint256 balance = address(drop).balance;
        bytes4 expected;
        if (actor != LAUNCH_OWNER) expected = bytes4(keccak256("NotOwner()"));
        else if (block.timestamp < BRIEF_EXPIRES_AT) expected = bytes4(keccak256("NotYetExpired()"));
        else if (to == address(0)) expected = bytes4(keccak256("ZeroAddress()"));
        else if (balance == 0) expected = bytes4(keccak256("NothingToSweep()"));
        else if (to == refusing) expected = bytes4(keccak256("SweepFailed()"));

        uint256 recipientBefore = to.balance;
        vm.prank(actor);
        (bool ok, bytes memory out) = address(drop).call(abi.encodeCall(TimeLockMerkleDropH05.sweepAfterExpiry, (to)));

        if (to == address(drop)) {
            // The brief does not say what sweeping to the drop itself answers, only the ETH matters here.
            if (address(drop).balance != balance) violation = "a sweep to the drop itself lost ETH";
            return;
        }
        _checkOutcome("sweep", ok, out, expected);
        ++sweepOutcomes[expected];

        uint256 left = address(drop).balance;
        uint256 kept; // what the recipient sent back during the sweep
        if (to == bouncing) kept = balance / 2;
        if (to == LAUNCH_OWNER) kept = 1;
        if (left != (ok ? kept : balance)) violation = "a sweep left the wrong balance";
        if (to.balance - recipientBefore != balance - left) violation = "the recipient got the wrong amount";
        ethOut += balance - left;
        if (block.timestamp < BRIEF_EXPIRES_AT) ethOutBeforeExpiry += balance - left;
    }

    // ---------------------------------------------------------------- books

    function poolSize() external view returns (uint256) {
        return pool.length;
    }

    function expectedAt(uint256 i) external view returns (uint256 index, Claim memory expected) {
        index = pool[i];
        expected = model[index];
    }

    /// The owner is one of the actors: it claims and deposits like anyone else.
    function _actor(uint256 seed) internal pure returns (address) {
        return seed % 5 == 0 ? LAUNCH_OWNER : address(uint160(0xACC0000 + seed % 5));
    }

    function _checkOutcome(string memory what, bool ok, bytes memory out, bytes4 expected) internal {
        if (expected == bytes4(0)) {
            if (!ok) violation = string.concat(what, " reverted where it must succeed: ", vm.toString(out));
        } else if (ok) {
            violation = string.concat(what, " succeeded where it must revert with ", vm.toString(bytes32(expected)));
        } else if (keccak256(out) != keccak256(abi.encodePacked(expected))) {
            violation = string.concat(what, " reverted with the wrong error: ", vm.toString(out));
        }
    }
}

/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH05ModelInvariantTest is DropFixture {
    TimeLockMerkleDropH05 internal drop;
    ModelHandler internal handler;
    address payable internal sink = payable(makeAddr("sink"));

    function setUp() public {
        bytes32[] memory leaves = new bytes32[](7);
        for (uint256 i; i < leaves.length; ++i) {
            leaves[i] = _leaf(i, address(uint160(0xB0B000 + i)));
        }
        drop = _deployWithRoot(_root(leaves));
        handler = new ModelHandler(drop, leaves, sink);

        // The owner is a contract that tries to sweep twice whenever it is paid.
        vm.etch(LAUNCH_OWNER, address(new BounceAndReenterOwner()).code);
        BounceAndReenterOwner(payable(LAUNCH_OWNER)).arm(drop);

        vm.warp(BRIEF_UNLOCK_AT - 2 hours);
        targetContract(address(handler));
        bytes4[] memory actions = new bytes4[](7);
        actions[0] = ModelHandler.warp.selector;
        actions[1] = ModelHandler.claim.selector;
        actions[2] = ModelHandler.claim.selector;
        actions[3] = ModelHandler.claim.selector;
        actions[4] = ModelHandler.deposit.selector;
        actions[5] = ModelHandler.forceEth.selector;
        actions[6] = ModelHandler.sweep.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
    }

    /// Every call did exactly what the brief says, down to which error came back.
    function invariant_everyCallMatchesTheModel() public view {
        assertEq(handler.violation(), "");
        assertEq(BounceAndReenterOwner(payable(LAUNCH_OWNER)).reentriesThatSucceeded(), 0, "swept twice at once");
    }

    /// What the drop holds is what came in less what the owner swept, and nothing leaves before expiry.
    function invariant_everyWeiIsAccountedFor() public view {
        assertEq(address(drop).balance + handler.ethOut(), handler.ethIn());
        assertEq(handler.ethOutBeforeExpiry(), 0);
        assertEq(handler.refusing().balance, 0);
    }

    /// The bitmap and the records agree with each other and with the model, for claimed and free indexes.
    function invariant_storageMatchesTheModel() public view {
        uint256 claimed;
        for (uint256 i; i < handler.poolSize(); ++i) {
            (uint256 index, ModelHandler.Claim memory expected) = handler.expectedAt(i);
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(drop.isClaimed(index), expected.at != 0);
            assertEq(claimant, expected.claimant);
            assertEq(leaf, expected.leaf);
            assertEq(uint256(claimedAt), expected.at);
            if (expected.at != 0) {
                ++claimed;
                assertTrue(expected.at >= BRIEF_UNLOCK_AT && expected.at < BRIEF_EXPIRES_AT);
            }
        }
        assertEq(claimed, handler.successfulClaims(), "one claim per index, none lost");
    }

    /// Once the window has closed it never reopens and no claim is ever added.
    function invariant_aClosedWindowStaysClosed() public view {
        if (!handler.closed()) return;
        assertFalse(drop.isWindowOpen());
        assertEq(handler.successfulClaims(), handler.claimsAtClose());
    }

    /// The model is only worth something if sequences reach every outcome. This plays one long fixed sequence
    /// and requires each success and each error to have come up.
    function test_theModelReachesEveryOutcome() public {
        uint256 seed = uint256(keccak256("hour 05"));
        for (uint256 i; i < 1_500; ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 action = seed % 12;
            uint256 a = uint256(keccak256(abi.encode(seed, "a")));
            uint256 b = uint256(keccak256(abi.encode(seed, "b")));
            // Small steps, so that every phase lasts for a good part of the sequence.
            if (action == 0) handler.warp(a % 50 minutes, uint8(b));
            else if (action == 1) handler.deposit(a, b);
            else if (action == 2) handler.forceEth(a);
            else if (action < 7) handler.sweep(a, b);
            else handler.claim(a, b, a >> 128, b >> 128);
        }
        // Drained, then swept again.
        vm.warp(BRIEF_EXPIRES_AT + 30 days);
        handler.forceEth(1);
        handler.sweep(1, 0);
        handler.sweep(1, 0);

        string[4] memory claimErrors = ["NotYetUnlocked()", "DropExpired()", "AlreadyClaimed()", "InvalidProof()"];
        string[5] memory sweepErrors =
            ["NotOwner()", "NotYetExpired()", "ZeroAddress()", "NothingToSweep()", "SweepFailed()"];
        assertGt(handler.claimOutcomes(bytes4(0)), 0, "no claim succeeded");
        assertGt(handler.sweepOutcomes(bytes4(0)), 0, "no sweep succeeded");
        for (uint256 i; i < claimErrors.length; ++i) {
            assertGt(handler.claimOutcomes(bytes4(keccak256(bytes(claimErrors[i])))), 0, claimErrors[i]);
        }
        for (uint256 i; i < sweepErrors.length; ++i) {
            assertGt(handler.sweepOutcomes(bytes4(keccak256(bytes(sweepErrors[i])))), 0, sweepErrors[i]);
        }
        assertGt(BounceAndReenterOwner(payable(LAUNCH_OWNER)).payments(), 0, "the reentrant owner was never paid");

        invariant_everyCallMatchesTheModel();
        invariant_everyWeiIsAccountedFor();
        invariant_storageMatchesTheModel();
        invariant_aClosedWindowStaysClosed();
    }
}

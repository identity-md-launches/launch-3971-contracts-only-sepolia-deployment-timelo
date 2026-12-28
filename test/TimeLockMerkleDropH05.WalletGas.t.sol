// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH05} from "../src/TimeLockMerkleDropH05.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {GasHungryRecipient, BouncingRecipient} from "./utils/SweepRecipients.sol";
import {WalletGas} from "./utils/WalletGas.sol";

/// @notice What the contract does at the gas a wallet really sends. `sweepAfterExpiry` catches a failed call,
/// so it is the function at risk of succeeding with its work skipped; `claim` and plain transfers are checked
/// the same way because people send them too.
contract TimeLockMerkleDropH05WalletGasTest is DropFixture, WalletGas {
    uint256 internal constant LEAVES = 33;

    TimeLockMerkleDropH05 internal drop;
    bytes32[] internal leaves;
    address internal alice = makeAddr("alice");
    address payable internal sink = payable(makeAddr("sink"));

    function setUp() public {
        for (uint256 i; i < LEAVES; ++i) {
            leaves.push(_leaf(i, address(uint160(0xA11CE000 + i))));
        }
        drop = _deployWithRoot(_root(leaves));
    }

    function _sweep(address payable to) internal pure returns (bytes memory) {
        return abi.encodeCall(TimeLockMerkleDropH05.sweepAfterExpiry, (to));
    }

    function _claimData(uint256 index) internal view returns (bytes memory) {
        return abi.encodeCall(TimeLockMerkleDropH05.claim, (index, leaves[index], _proof(leaves, index)));
    }

    // ---------------------------------------------------------------- the lowest gas that does not revert

    function test_walletGas_sweepToAFreshAccount() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        assertSameAtWalletGas(LAUNCH_OWNER, address(drop), _sweep(sink));
    }

    function test_walletGas_sweepToTheOwner() public {
        vm.deal(address(drop), 1 ether);
        vm.deal(LAUNCH_OWNER, 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        assertSameAtWalletGas(LAUNCH_OWNER, address(drop), _sweep(payable(LAUNCH_OWNER)));
    }

    /// A recipient that needs far more than the 2,300 gas stipend is either paid or the sweep reverts.
    function test_walletGas_sweepToAContractThatNeedsGas() public {
        GasHungryRecipient hungry = new GasHungryRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        assertSameAtWalletGas(LAUNCH_OWNER, address(drop), _sweep(payable(address(hungry))));
    }

    function test_walletGas_sweepToARecipientThatSendsSomeBack() public {
        BouncingRecipient bouncing = new BouncingRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);
        assertSameAtWalletGas(LAUNCH_OWNER, address(drop), _sweep(payable(address(bouncing))));
    }

    function test_walletGas_claim_firstInAWordAndNextInTheSameWord() public {
        vm.warp(BRIEF_UNLOCK_AT);
        assertSameAtWalletGas(alice, address(drop), _claimData(0));

        vm.prank(alice);
        drop.claim(0, leaves[0], _proof(leaves, 0));
        assertSameAtWalletGas(alice, address(drop), _claimData(1));
    }

    function test_walletGas_plainTransfer() public {
        vm.deal(alice, 1 ether);
        assertSameAtWalletGas(alice, address(drop), 1 ether, "");
    }

    // ---------------------------------------------------------------- any gas at all: everything or nothing

    /// Whatever gas is sent, a sweep that succeeds has paid everything, and one that fails has moved nothing.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_sweep_atAnyGas_paysEverythingOrNothing(uint256 gas_, bool toContract) public {
        gas_ = bound(gas_, 0, 250_000);
        GasHungryRecipient hungry = new GasHungryRecipient();
        address payable to = toContract ? payable(address(hungry)) : sink;
        vm.deal(address(drop), 1 ether);
        vm.warp(BRIEF_EXPIRES_AT);

        vm.prank(LAUNCH_OWNER);
        (bool ok,) = address(drop).call{gas: gas_}(_sweep(to));

        assertEq(to.balance, ok ? 1 ether : 0, "recipient");
        assertEq(address(drop).balance, ok ? 0 : 1 ether, "drop");
        if (toContract) assertEq(hungry.count(), ok ? 1 : 0, "the recipient's own work");
    }

    /// Whatever gas is sent, a claim is recorded in full (bit, claimant, leaf, time) or not at all.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_claim_atAnyGas_recordsEverythingOrNothing(uint256 gas_, uint256 index) public {
        gas_ = bound(gas_, 0, 150_000);
        index = bound(index, 0, LEAVES - 1);
        vm.warp(BRIEF_UNLOCK_AT);

        bytes memory data = _claimData(index);
        vm.prank(alice);
        (bool ok,) = address(drop).call{gas: gas_}(data);

        assertEq(drop.isClaimed(index), ok);
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, ok ? alice : address(0));
        assertEq(leaf, ok ? leaves[index] : bytes32(0));
        assertEq(uint256(claimedAt), ok ? BRIEF_UNLOCK_AT : 0);
    }
}

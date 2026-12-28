// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH05} from "../../src/TimeLockMerkleDropH05.sol";

/// @notice Shared helpers: constants mirrored from the brief, a Merkle tree builder, and a way to run the
/// contract's real runtime code against a tree whose leaves the test knows.
abstract contract DropFixture is Test {
    // Written out again from the brief rather than read from the contract, so a wrong constant in the
    // contract fails a test instead of agreeing with itself.
    uint8 internal constant BRIEF_DROP_HOUR = 5;
    uint256 internal constant BRIEF_UNLOCK_AT = 1_798_668_000;
    uint256 internal constant BRIEF_EXPIRES_AT = 1_798_754_400;
    bytes32 internal constant BRIEF_MERKLE_ROOT = 0x4126935badce0a784f04cd2a52070af5867710b98f1c608be0638bd2559db1e4;
    address internal constant LAUNCH_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev The leaves behind the production root are the requester's and are not in this repository. To test
    /// real multi-leaf proofs anyway, this deploys the contract normally and then rewrites, in its runtime
    /// code, every copy of the production root with `root`. Nothing else changes: the code under test is
    /// the code that will be launched, with one 32-byte constant swapped. Storage written by the
    /// constructor is kept because the code is replaced in place.
    function _deployWithRoot(bytes32 root) internal returns (TimeLockMerkleDropH05 drop) {
        drop = new TimeLockMerkleDropH05();
        bytes memory code = address(drop).code;
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == BRIEF_MERKLE_ROOT) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), root)
                }
                ++replaced;
                i += 31;
            }
        }
        require(replaced > 0, "fixture: production root not found in runtime code");
        vm.etch(address(drop), code);
        require(drop.MERKLE_ROOT() == root, "fixture: root not replaced");
    }

    /// @dev A test leaf. The production leaf format is the requester's; any 32 bytes work for the contract.
    function _leaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    /// @dev Sorted-pair keccak256, the hash OpenZeppelin's MerkleProof uses for inner nodes.
    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// @dev Root of the tree over `leaves`. An unpaired node moves up a level unchanged.
    function _root(bytes32[] memory leaves) internal pure returns (bytes32) {
        bytes32[] memory level = leaves;
        while (level.length > 1) {
            level = _nextLevel(level);
        }
        return level[0];
    }

    /// @dev Proof for `leaves[position]` in the tree `_root` builds.
    function _proof(bytes32[] memory leaves, uint256 position) internal pure returns (bytes32[] memory proof) {
        bytes32[] memory level = leaves;
        bytes32[] memory buffer = new bytes32[](256);
        uint256 length;
        while (level.length > 1) {
            uint256 sibling = position ^ 1;
            if (sibling < level.length) {
                buffer[length++] = level[sibling];
            }
            level = _nextLevel(level);
            position /= 2;
        }
        proof = new bytes32[](length);
        for (uint256 i; i < length; ++i) {
            proof[i] = buffer[i];
        }
    }

    function _nextLevel(bytes32[] memory level) private pure returns (bytes32[] memory next) {
        next = new bytes32[]((level.length + 1) / 2);
        for (uint256 i; i < level.length; i += 2) {
            next[i / 2] = i + 1 < level.length ? _hashPair(level[i], level[i + 1]) : level[i];
        }
    }

    function _noProof() internal pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }
}

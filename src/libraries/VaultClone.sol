// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title VaultClone
/// @notice Init code of a vault: an EIP-1167 proxy with (policy, index) stored
///         at the end of its code. It needs no initializer.
/// @dev Six bytes in front of the standard proxy accept a plain coin transfer
///      without calling the implementation. Some exchanges pay with `transfer`,
///      which leaves only 2300 gas.
///
///        36       CALLDATASIZE
///        60 05    PUSH1 0x05
///        57       JUMPI          has calldata: continue with the proxy
///        00       STOP           no calldata: keep the coins
///        5b       JUMPDEST
///
///      The rest is the standard proxy with its jump target moved by six bytes
///      (0x2b to 0x31).
library VaultClone {
    /// @dev Where the arguments start in the deployed code: 6 + 45 bytes.
    uint256 internal constant ARGS_OFFSET = 0x33;

    function initCode(address implementation, address policy, uint256 index) internal pure returns (bytes memory) {
        return abi.encodePacked(
            // Returns the next 0x73 bytes: 0x33 of code, 0x40 of arguments.
            hex"6100733d81600a3d39f3",
            hex"36600557005b",
            hex"363d3d373d3d3d363d73",
            implementation,
            hex"5af43d82803e903d91603157fd5bf3",
            abi.encode(policy, index)
        );
    }

    /// @dev Only makes sense inside a clone.
    function args() internal view returns (address policy, uint256 index) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0x00, ARGS_OFFSET, 0x40)
            policy := mload(0x00)
            index := mload(0x20)
        }
    }
}

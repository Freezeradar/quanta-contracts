// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice The two functions of CoW Protocol's settlement contract used here.
interface IGPv2Settlement {
    /// @notice EIP-712 domain separator for orders.
    function domainSeparator() external view returns (bytes32);

    /// @notice Signs an order on behalf of `msg.sender`, the owner of the order.
    function setPreSignature(bytes calldata orderUid, bool signed) external;
}

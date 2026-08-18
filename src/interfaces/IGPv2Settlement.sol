// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Minimal interface onto CoW Protocol's GPv2Settlement contract —
///         only the two entry points Zero Risk vaults use. Same address on
///         every EVM network CoW is deployed to (deterministic CREATE2
///         deploy by CoW themselves): 0x9008D19f58AAbD9eD0D60971565AA8510560ab41.
interface IGPv2Settlement {
    /// @notice The live EIP-712 domain separator this deployment signs
    ///         orders against. Read directly from the contract rather than
    ///         reconstructed locally, so Zero Risk never carries its own
    ///         (possibly stale or wrong) copy of CoW's domain construction.
    function domainSeparator() external view returns (bytes32);

    /// @notice Marks `orderUid` as signed by `msg.sender` (the order's
    ///         `owner`). CoW's off-chain solver will only settle orders
    ///         whose UID it can verify was derived from real order data —
    ///         presigning an orderUid we computed ourselves from
    ///         `GPv2Order.hash` is what ties this authorization to those
    ///         exact terms, not to whatever the operator merely claims.
    function setPreSignature(bytes calldata orderUid, bool signed) external;
}

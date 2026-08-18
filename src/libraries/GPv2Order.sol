// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";

/// @title GPv2Order
/// @notice Reproduces CoW Protocol's order struct hash and order UID packing
///         (see cowprotocol/contracts `GPv2Order.sol`), so a Zero Risk vault
///         can independently derive the exact `orderUid` that corresponds to
///         a given set of order terms — instead of trusting an operator-
///         supplied UID that might not actually match what gets settled.
/// @dev DELIBERATE deviation from the upstream implementation: the upstream
///      library hand-writes the struct hash in assembly for gas savings by
///      temporarily overwriting the 32 bytes before `order` in memory with
///      TYPE_HASH. That trick is fragile to get bit-perfect from documentation
///      alone. `abi.encode` of the same fields in the same order produces an
///      IDENTICAL 384-byte ABI blob (every field here is a static, 32-byte-
///      word value type — no dynamic types to diverge on) at the cost of a
///      few hundred extra gas, which is irrelevant next to correctness in a
///      fund-authorizing hash. Constants are derived via `keccak256` of their
///      literal strings rather than pasted as opaque hex, so correctness is
///      checkable by reading the string, not by trusting a hex transcription.
///      MUST be cross-checked against a live GPv2Settlement domain separator
///      and a real signed order (forked-mainnet integration test) before this
///      is used for a production swap — tracked as a Phase 9 gate.
library GPv2Order {
    bytes32 internal constant TYPE_HASH = keccak256(
        "Order(address sellToken,address buyToken,address receiver,uint256 sellAmount,uint256 buyAmount,uint32 validTo,bytes32 appData,uint256 feeAmount,string kind,bool partiallyFillable,string sellTokenBalance,string buyTokenBalance)"
    );

    bytes32 internal constant KIND_SELL = keccak256("sell");
    bytes32 internal constant KIND_BUY = keccak256("buy");
    bytes32 internal constant BALANCE_ERC20 = keccak256("erc20");
    bytes32 internal constant BALANCE_EXTERNAL = keccak256("external");
    bytes32 internal constant BALANCE_INTERNAL = keccak256("internal");

    uint256 internal constant UID_LENGTH = 56;

    struct Data {
        IERC20 sellToken;
        IERC20 buyToken;
        address receiver;
        uint256 sellAmount;
        uint256 buyAmount;
        uint32 validTo;
        bytes32 appData;
        uint256 feeAmount;
        bytes32 kind;
        bool partiallyFillable;
        bytes32 sellTokenBalance;
        bytes32 buyTokenBalance;
    }

    function structHash(Data memory order) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                TYPE_HASH,
                order.sellToken,
                order.buyToken,
                order.receiver,
                order.sellAmount,
                order.buyAmount,
                order.validTo,
                order.appData,
                order.feeAmount,
                order.kind,
                order.partiallyFillable,
                order.sellTokenBalance,
                order.buyTokenBalance
            )
        );
    }

    /// @notice The EIP-712 signing digest for `order` under `domainSeparator`.
    function hash(Data memory order, bytes32 domainSeparator) internal pure returns (bytes32 orderDigest) {
        orderDigest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash(order)));
    }

    /// @notice Packs (orderDigest, owner, validTo) into CoW's 56-byte UID
    ///         format: 32 bytes digest ++ 20 bytes owner ++ 4 bytes validTo.
    function packOrderUidParams(bytes32 orderDigest, address owner, uint32 validTo)
        internal
        pure
        returns (bytes memory orderUid)
    {
        orderUid = new bytes(UID_LENGTH);
        assembly {
            mstore(add(orderUid, 56), validTo)
            mstore(add(orderUid, 52), owner)
            mstore(add(orderUid, 32), orderDigest)
        }
    }
}

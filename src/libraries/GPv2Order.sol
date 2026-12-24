// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";

/// @title GPv2Order
/// @notice Order hash and order UID of CoW Protocol, as in `GPv2Order.sol` of
///         cowprotocol/contracts. The vault computes the UID itself instead of
///         trusting one from the operator.
/// @dev Uses `abi.encode` instead of CoW's assembly. The result is the same,
///      because all fields are static 32-byte words. It still has to be tested
///      against the real settlement contract before swaps are switched on.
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

    /// @notice EIP-712 digest of `order`.
    function hash(Data memory order, bytes32 domainSeparator) internal pure returns (bytes32 orderDigest) {
        orderDigest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash(order)));
    }

    /// @notice Order UID: 32 bytes digest, 20 bytes owner, 4 bytes validTo.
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

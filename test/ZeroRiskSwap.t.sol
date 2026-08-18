// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ZeroRiskBase} from "./ZeroRiskBase.t.sol";
import {ZeroRiskVault} from "../src/ZeroRiskVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {GPv2Order} from "../src/libraries/GPv2Order.sol";

/// @notice authorizeSwap is only reachable end-to-end against a real (or
///         forked) GPv2Settlement deployment -- see the plan's Phase 9 gate.
///         These tests cover everything within Zero Risk's own control: the
///         constraint checks that must reject a bypass attempt before the
///         call ever reaches CoW's contracts.
contract ZeroRiskSwapTest is ZeroRiskBase {
    ZeroRiskVault internal vault;
    MockERC20 internal buyToken;

    function setUp() public override {
        super.setUp();
        vault = _deployVault(0);
        buyToken = new MockERC20("Buy Token", "BUY");

        vm.startPrank(owner);
        policy.setSwapEnabled(true);
        policy.setSupportedToken(address(buyToken), true);
        vm.stopPrank();
    }

    function _constraints(address receiver) internal view returns (ZeroRiskVault.SwapConstraints memory) {
        return ZeroRiskVault.SwapConstraints({
            sellToken: address(token),
            buyToken: address(buyToken),
            sellAmount: 100e6,
            minBuyAmount: 99e18,
            receiver: receiver,
            validTo: uint32(block.timestamp + 10 minutes)
        });
    }

    function test_authorizeSwap_disabledByDefault() public {
        // setUp() opts this contract's shared policy into swaps for the rest
        // of the suite -- explicitly turn it back off to exercise the
        // default-disabled path itself, rather than relying on a policy that
        // never called setSwapEnabled(true) at all.
        vm.prank(owner);
        policy.setSwapEnabled(false);

        ZeroRiskVault fresh = _deployVault(1);
        token.mint(address(fresh), 100e6);
        vm.prank(operator);
        vm.expectRevert(ZeroRiskVault.SwapDisabled.selector);
        fresh.authorizeSwap(_constraints(treasury));
    }

    function test_authorizeSwap_rejectsReceiverOutsideAllowlist() public {
        address rogueReceiver = makeAddr("rogueReceiver");
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.DestinationNotAllowed.selector, rogueReceiver));
        vault.authorizeSwap(_constraints(rogueReceiver));
    }

    function test_authorizeSwap_rejectsUnsupportedSellToken() public {
        MockERC20 rogue = new MockERC20("Rogue", "RG");
        ZeroRiskVault.SwapConstraints memory c = _constraints(treasury);
        c.sellToken = address(rogue);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.TokenNotSupported.selector, address(rogue)));
        vault.authorizeSwap(c);
    }

    function test_authorizeSwap_rejectsUnsupportedBuyToken() public {
        MockERC20 rogue = new MockERC20("Rogue", "RG");
        ZeroRiskVault.SwapConstraints memory c = _constraints(treasury);
        c.buyToken = address(rogue);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.TokenNotSupported.selector, address(rogue)));
        vault.authorizeSwap(c);
    }

    function test_authorizeSwap_rejectsExpiredOrder() public {
        ZeroRiskVault.SwapConstraints memory c = _constraints(treasury);
        c.validTo = uint32(block.timestamp);
        vm.warp(block.timestamp + 1);
        vm.prank(operator);
        vm.expectRevert(ZeroRiskVault.OrderAlreadyExpired.selector);
        vault.authorizeSwap(c);
    }

    function test_authorizeSwap_rejectsTtlTooLong() public {
        ZeroRiskVault.SwapConstraints memory c = _constraints(treasury);
        c.validTo = uint32(block.timestamp + vault.MAX_ORDER_TTL() + 1);
        vm.prank(operator);
        vm.expectRevert(ZeroRiskVault.OrderTtlTooLong.selector);
        vault.authorizeSwap(c);
    }

    function test_authorizeSwap_onlyOperator() public {
        vm.prank(attacker);
        vm.expectRevert(ZeroRiskVault.NotOperator.selector);
        vault.authorizeSwap(_constraints(treasury));
    }

    /// @dev Even a fully compromised operator cannot use authorizeSwap as a
    ///      withdrawal route to an address outside the policy's own
    ///      allowlist -- the receiver check runs before anything reaches
    ///      GPv2Settlement.
    function test_authorizeSwap_cannotBypassDestinationAllowlist_evenAsSoleAttackerLever() public {
        address attackerAddress = makeAddr("attackerReceiver");
        vm.prank(operator); // simulates a fully compromised operator key
        vm.expectRevert(abi.encodeWithSelector(ZeroRiskVault.DestinationNotAllowed.selector, attackerAddress));
        vault.authorizeSwap(_constraints(attackerAddress));
    }

    function test_revokeSwapApproval_callableByOwnerOrOperator() public {
        vm.prank(owner);
        vault.revokeSwapApproval(address(token));

        vm.prank(operator);
        vault.revokeSwapApproval(address(token));

        vm.prank(attacker);
        vm.expectRevert(ZeroRiskVault.NotOwnerOrOperator.selector);
        vault.revokeSwapApproval(address(token));
    }

    // -- GPv2Order library: internal correctness of the packing/hash shape --

    function test_GPv2Order_packOrderUidParams_layout() public pure {
        bytes32 digest = keccak256("test-digest");
        address owner_ = address(0x1234567890123456789012345678901234567890);
        uint32 validTo = 123456789;

        bytes memory uid = GPv2Order.packOrderUidParams(digest, owner_, validTo);
        assertEq(uid.length, 56);

        bytes32 decodedDigest;
        address decodedOwner;
        uint32 decodedValidTo;
        assembly {
            decodedDigest := mload(add(uid, 32))
            decodedOwner := shr(96, mload(add(uid, 64)))
            decodedValidTo := shr(224, mload(add(uid, 84)))
        }
        assertEq(decodedDigest, digest);
        assertEq(decodedOwner, owner_);
        assertEq(decodedValidTo, validTo);
    }

    function test_GPv2Order_hash_isDeterministic() public view {
        GPv2Order.Data memory order = GPv2Order.Data({
            sellToken: IERC20(address(token)),
            buyToken: IERC20(address(buyToken)),
            receiver: treasury,
            sellAmount: 100e6,
            buyAmount: 99e18,
            validTo: uint32(block.timestamp + 600),
            appData: bytes32(0),
            feeAmount: 0,
            kind: GPv2Order.KIND_SELL,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
        bytes32 domainSeparator = keccak256("fake-domain-separator");
        bytes32 h1 = GPv2Order.hash(order, domainSeparator);
        bytes32 h2 = GPv2Order.hash(order, domainSeparator);
        assertEq(h1, h2);

        order.sellAmount = 101e6;
        bytes32 h3 = GPv2Order.hash(order, domainSeparator);
        assertNotEq(h1, h3);
    }
}

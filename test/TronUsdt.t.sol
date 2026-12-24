// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {QuantaBase} from "./QuantaBase.t.sol";
import {QuantaVault} from "../src/QuantaVault.sol";

interface ITronUsdt {
    function balanceOf(address who) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function issue(uint256 amount) external;
    function setParams(uint256 basisPoints, uint256 maxFee) external;
    function addBlackList(address user) external;
    function pause() external;
}

/// @notice Runs the vault against the REAL bytecode of TRON mainnet USDT
///         (TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t, fetched with
///         `wallet/getcontract`), not a mock. That token declares
///         `transfer(...) returns (bool)` but returns FALSE on success, which
///         every "check the returned bool" helper (OZ SafeERC20 included)
///         treats as a failure -- and would lock the vault's USDT for good.
///         The fixture differs from mainnet only in the TVM-only opcodes
///         CALLTOKENVALUE (0xd2) and CALLTOKENID (0xd3) of the non-payable
///         guards, replaced by PUSH0: both are 0 in a plain call.
contract TronUsdtTest is QuantaBase {
    ITronUsdt internal usdt;
    QuantaVault internal vault;

    uint256 internal constant AMOUNT = 1_000e6;

    function setUp() public override {
        super.setUp();
        bytes memory code = vm.parseBytes(vm.readFile("test/fixtures/tron-usdt.creation.hex"));
        address deployed;
        assembly {
            deployed := create(0, add(code, 0x20), mload(code))
        }
        require(deployed != address(0), "TRON USDT did not deploy");
        usdt = ITronUsdt(deployed);
        usdt.issue(1_000_000e6);

        vm.prank(owner);
        policy.setSupportedToken(address(usdt), true);
        vault = _deployVault(0);
        usdt.transfer(address(vault), AMOUNT);
    }

    function test_realTronUsdt_returnsFalseOnSuccess() public {
        assertFalse(usdt.transfer(attacker, 1), "premise: returns false");
        assertEq(usdt.balanceOf(attacker), 1, "premise: but moved the funds");
    }

    function test_sweep_movesRealTronUsdt() public {
        vm.prank(operator);
        vault.sweep(address(usdt), treasury, 0);
        assertEq(usdt.balanceOf(treasury), AMOUNT);
        assertEq(usdt.balanceOf(address(vault)), 0);
    }

    function test_ownerWithdraw_movesRealTronUsdt() public {
        vm.prank(owner);
        vault.ownerWithdraw(address(usdt), owner, AMOUNT);
        assertEq(usdt.balanceOf(owner), AMOUNT);
    }

    function test_recovery_movesRealTronUsdt() public {
        vm.prank(operator);
        vault.proposeRecovery(address(usdt));
        vm.warp(block.timestamp + 48 hours);
        vault.executeRecovery(address(usdt));
        assertEq(usdt.balanceOf(backup), AMOUNT);
    }

    function test_sweep_withUsdtTransferFeeEnabled() public {
        usdt.setParams(10, 10); // 0.10%, Tether can switch this on at any time
        vm.prank(operator);
        vault.sweep(address(usdt), treasury, 0);
        assertEq(usdt.balanceOf(treasury), AMOUNT - AMOUNT / 1000);
        assertEq(usdt.balanceOf(address(vault)), 0);
    }

    function test_sweep_blacklistedVault_revertsAndKeepsFunds() public {
        usdt.addBlackList(address(vault));
        vm.prank(operator);
        vm.expectRevert();
        vault.sweep(address(usdt), treasury, 0);
        assertEq(usdt.balanceOf(address(vault)), AMOUNT);
    }

    function test_sweep_whileUsdtPaused_reverts() public {
        usdt.pause();
        vm.prank(operator);
        vm.expectRevert();
        vault.sweep(address(usdt), treasury, 0);
        assertEq(usdt.balanceOf(address(vault)), AMOUNT);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {QuantaBase} from "./QuantaBase.t.sol";
import {QuantaPolicy} from "../src/QuantaPolicy.sol";
import {QuantaVault} from "../src/QuantaVault.sol";
import {QuantaVaultFactory} from "../src/QuantaVaultFactory.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockMultisig} from "./mocks/MockMultisig.sol";
import {RejectingReceiver} from "./mocks/RejectingReceiver.sol";

interface IBlacklistToken {
    function balanceOf(address who) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function issue(uint256 amount) external;
    function addBlackList(address user) external;
    function removeBlackList(address user) external;
}

/// @dev Sends coins the way many exchange hot wallets do, with 2300 gas.
contract StipendPayer {
    constructor() payable {}

    function pay(address payable to, uint256 value) external {
        to.transfer(value);
    }
}

contract MockNft {
    mapping(uint256 => address) public ownerOf;

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }

    function transferFrom(address from, address to, uint256 id) external {
        require(msg.sender == from && ownerOf[id] == from, "not owner");
        ownerOf[id] = to;
    }
}

/// @notice The promise this file tests: nobody but the issuer of a token can
///         keep a customer from their money. Not FreezeRadar, not a third
///         party, not a mistake in what was sent.
contract QuantaNeverLockedTest is QuantaBase {
    address internal payer = makeAddr("payer");
    address internal elsewhere = makeAddr("elsewhere");

    function _one(uint256 index, address token_, address to, uint256 amount)
        internal
        pure
        returns (QuantaPolicy.Withdrawal[] memory list)
    {
        list = new QuantaPolicy.Withdrawal[](1);
        list[0] = QuantaPolicy.Withdrawal(index, token_, to, amount);
    }

    // -- paying money back -------------------------------------------------

    function test_refund_fromVaultThatWasNeverDeployed_oneSignature() public {
        token.mint(_vaultAddress(7), 500e6);
        assertEq(_vaultAddress(7).code.length, 0);

        vm.prank(owner);
        policy.withdrawFromVaults(_one(7, address(token), payer, 500e6));

        assertEq(token.balanceOf(payer), 500e6);
        assertEq(token.balanceOf(_vaultAddress(7)), 0);
    }

    function test_refund_onlyTheDirtyPart_leavesTheRest() public {
        token.mint(_vaultAddress(0), 1_500e6);
        vm.prank(owner);
        policy.withdrawFromVaults(_one(0, address(token), payer, 500e6));
        assertEq(token.balanceOf(payer), 500e6);
        assertEq(token.balanceOf(_vaultAddress(0)), 1_000e6);
    }

    function test_refund_worksAfterTheOperatorIsGone() public {
        token.mint(_vaultAddress(3), 9e6);
        vm.startPrank(owner);
        policy.revokeOperator();
        policy.withdrawFromVaults(_one(3, address(token), payer, 0));
        vm.stopPrank();
        assertEq(token.balanceOf(payer), 9e6);
    }

    function test_refund_worksWhileARecoveryIsPending() public {
        QuantaVault vault = _deployVault(0);
        token.mint(address(vault), 9e6);
        vm.prank(operator);
        vault.proposeRecovery(address(token));
        vm.prank(owner);
        policy.withdrawFromVaults(_one(0, address(token), payer, 0));
        assertEq(token.balanceOf(payer), 9e6);
    }

    // -- leaving with everything -------------------------------------------

    function test_exit_fiftyVaultsAndTwoAssets_oneTransaction() public {
        QuantaPolicy.Withdrawal[] memory list = new QuantaPolicy.Withdrawal[](100);
        for (uint256 i = 0; i < 50; i++) {
            token.mint(_vaultAddress(i), 10e6);
            vm.deal(_vaultAddress(i), 1 ether);
            list[2 * i] = QuantaPolicy.Withdrawal(i, address(token), elsewhere, 0);
            list[2 * i + 1] = QuantaPolicy.Withdrawal(i, address(0), elsewhere, 0);
        }
        vm.prank(owner);
        uint256 before = gasleft();
        policy.withdrawFromVaults(list);
        assertLt(before - gasleft(), 15_000_000, "must fit into one block");
        assertEq(token.balanceOf(elsewhere), 500e6);
        assertEq(elsewhere.balance, 50 ether);
    }

    function test_exit_onlyOwner() public {
        token.mint(_vaultAddress(0), 1e6);
        address[4] memory others = [operator, backup, treasury, attacker];
        for (uint256 i = 0; i < others.length; i++) {
            vm.prank(others[i]);
            vm.expectRevert(QuantaPolicy.NotOwner.selector);
            policy.withdrawFromVaults(_one(0, address(token), others[i], 0));
        }
    }

    function test_exit_emptyVault_saysWhichOne() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(QuantaPolicy.NothingToWithdraw.selector, 4, address(token)));
        policy.withdrawFromVaults(_one(4, address(token), elsewhere, 0));
    }

    function test_exit_ownerIsAMultisig() public {
        address signer = makeAddr("signer");
        MockMultisig safe = new MockMultisig(signer);
        QuantaPolicy p = _createPolicy(address(safe), treasury, backup, operator, 0);
        address vault = factory.computeVaultAddress(address(p), 0);
        token.mint(vault, 5e6);
        vm.prank(signer);
        safe.execute(
            address(p), abi.encodeCall(QuantaPolicy.withdrawFromVaults, (_one(0, address(token), elsewhere, 0)))
        );
        assertEq(token.balanceOf(elsewhere), 5e6);
    }

    // -- frozen by the issuer ----------------------------------------------

    /// @dev Runs on the real bytecode of TRON USDT.
    function test_frozenVault_ownerKeepsTheRight_andOtherVaultsAreFree() public {
        bytes memory code = vm.parseBytes(vm.readFile("test/fixtures/tron-usdt.creation.hex"));
        address deployed;
        assembly {
            deployed := create(0, add(code, 0x20), mload(code))
        }
        IBlacklistToken usdt = IBlacklistToken(deployed);
        usdt.issue(1_000e6);
        usdt.transfer(_vaultAddress(0), 100e6);
        usdt.transfer(_vaultAddress(1), 200e6);
        usdt.addBlackList(_vaultAddress(0));

        vm.startPrank(owner);
        vm.expectRevert(); // Tether's own contract says no, and only Tether can
        policy.withdrawFromVaults(_one(0, address(usdt), payer, 0));
        policy.withdrawFromVaults(_one(1, address(usdt), elsewhere, 0));
        vm.stopPrank();
        assertEq(usdt.balanceOf(elsewhere), 200e6);

        usdt.removeBlackList(_vaultAddress(0));
        vm.prank(owner);
        policy.withdrawFromVaults(_one(0, address(usdt), payer, 0));
        assertEq(usdt.balanceOf(payer), 100e6);
    }

    // -- things nobody planned for -----------------------------------------

    function test_unsupportedToken_canBeTakenOut() public {
        MockERC20 rogue = new MockERC20("Rogue", "RG");
        rogue.mint(_vaultAddress(0), 1e18);
        vm.prank(owner);
        policy.withdrawFromVaults(_one(0, address(rogue), elsewhere, 0));
        assertEq(rogue.balanceOf(elsewhere), 1e18);
    }

    function test_nft_canBeTakenOut() public {
        MockNft nft = new MockNft();
        QuantaVault vault = _deployVault(0);
        nft.mint(address(vault), 1);
        bytes memory call = abi.encodeCall(MockNft.transferFrom, (address(vault), elsewhere, 1));

        vm.prank(operator);
        vm.expectRevert(QuantaVault.NotOwner.selector);
        vault.ownerExecute(address(nft), 0, call);

        vm.prank(owner);
        vault.ownerExecute(address(nft), 0, call);
        assertEq(nft.ownerOf(1), elsewhere);
    }

    function test_ownerExecute_failsLoudly() public {
        QuantaVault vault = _deployVault(0);
        vm.deal(address(vault), 1 ether);
        RejectingReceiver rejecting = new RejectingReceiver();
        vm.startPrank(owner);
        vm.expectRevert();
        vault.ownerExecute(address(rejecting), 1 ether, "");
        vm.expectRevert(); // no code there: a silent success would hide a mistake
        vault.ownerExecute(elsewhere, 0, hex"12345678");
        vault.ownerExecute(elsewhere, 1 ether, "");
        vm.stopPrank();
        assertEq(elsewhere.balance, 1 ether);
    }

    /// @dev A treasury that refuses coins must not trap them.
    function test_treasuryThatRejectsCoins_ownerStillGetsThem() public {
        RejectingReceiver rejecting = new RejectingReceiver();
        QuantaPolicy p = _createPolicy(owner, address(rejecting), backup, operator, 0);
        QuantaVault vault = QuantaVault(payable(factory.deployVault(address(p), 0)));
        vm.deal(address(vault), 1 ether);
        vm.prank(operator);
        vm.expectRevert();
        vault.sweepNative(address(rejecting), 0);
        vm.prank(owner);
        vault.ownerWithdrawNative(elsewhere, 1 ether);
        assertEq(elsewhere.balance, 1 ether);
    }

    // -- paying in ---------------------------------------------------------

    function test_payIn_withOnly2300Gas_beforeAndAfterDeployment() public {
        StipendPayer hotWallet = new StipendPayer{value: 2 ether}();
        hotWallet.pay(_vaultAddress(0), 1 ether);
        _deployVault(0);
        hotWallet.pay(_vaultAddress(0), 1 ether);
        assertEq(_vaultAddress(0).balance, 2 ether);
    }

    /// @dev Money sent to a contract that has no way out is refused instead.
    function test_policyFactoryAndImplementations_refuseCoins() public {
        vm.deal(address(this), 1 ether);
        address[4] memory targets =
            [address(policy), address(factory), factory.policyImplementation(), factory.vaultImplementation()];
        for (uint256 i = 0; i < targets.length; i++) {
            (bool ok,) = targets[i].call{value: 1}("");
            assertFalse(ok);
        }
    }
}

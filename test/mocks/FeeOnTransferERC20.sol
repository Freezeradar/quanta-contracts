// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "openzeppelin-contracts/token/ERC20/ERC20.sol";

/// @notice Deducts `feeBps` from every transfer. The recipient receives less
///         than the sender sent — exercises that {ZeroRiskVault-sweep} moves
///         "whatever balance actually sits here" rather than assuming
///         amount-in equals amount-out.
contract FeeOnTransferERC20 is ERC20 {
    uint256 public feeBps = 500; // 5%

    constructor() ERC20("Fee On Transfer", "FOT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0) || feeBps == 0) {
            super._update(from, to, value);
            return;
        }
        uint256 fee = (value * feeBps) / 10_000;
        super._update(from, address(0xdead), fee);
        super._update(from, to, value - fee);
    }
}

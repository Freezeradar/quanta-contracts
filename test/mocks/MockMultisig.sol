// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Contract wallet, in place of a Safe.
/// @notice Minimal stand-in for a Safe (or any smart-contract wallet) acting
///         as `owner`/`operator`. Exercises that nothing in QuantaPolicy or
///         QuantaVault assumes those addresses are EOAs.
contract MockMultisig {
    address public controller;

    constructor(address controller_) {
        controller = controller_;
    }

    function execute(address target, bytes calldata data) external payable returns (bytes memory) {
        require(msg.sender == controller, "not controller");
        (bool ok, bytes memory ret) = target.call{value: msg.value}(data);
        require(ok, string(ret));
        return ret;
    }

    receive() external payable {}
}

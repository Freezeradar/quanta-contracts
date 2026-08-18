// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "openzeppelin-contracts/token/ERC20/ERC20.sol";

interface IReentryTarget {
    function sweep(address token, address to, uint256 siblingIndex) external;
}

/// @notice Attempts to re-enter the vault's `sweep` mid-transfer via a
///         transfer hook, the way a malicious or ERC-777-style token might.
///         Exercises {ZeroRiskVault}'s `nonReentrant` guard.
contract ReentrantERC20 is ERC20 {
    address public target;
    address public reentryTo;
    uint256 public reentrySiblingIndex;
    bool public armed;

    constructor() ERC20("Reentrant Token", "REENT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(address target_, address reentryTo_, uint256 siblingIndex_) external {
        target = target_;
        reentryTo = reentryTo_;
        reentrySiblingIndex = siblingIndex_;
        armed = true;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (armed && target != address(0)) {
            armed = false;
            IReentryTarget(target).sweep(address(this), reentryTo, reentrySiblingIndex);
        }
    }
}

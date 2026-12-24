// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Token whose `transfer` and `approve` return nothing, like USDT on Ethereum.
///         (no `bool`), which reverts on decode for any contract that
///         naively expects a return value. Exercises SafeERC20's handling
///         of missing-return-value tokens.
contract NoReturnERC20 {
    string public name = "No Return Token";
    string public symbol = "NRT";
    uint8 public decimals = 6;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
    }
}

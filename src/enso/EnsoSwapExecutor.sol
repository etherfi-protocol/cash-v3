// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Address } from "@openzeppelin/contracts/utils/Address.sol";

/// @notice Isolate the router's caller from the safe and its existing token approvals.
contract EnsoSwapExecutor {
    using SafeERC20 for IERC20;

    address public immutable module = msg.sender;
    address public immutable policy;
    bytes32 public immutable policyCodeHash;
    bytes32 transient private authorization;

    constructor(address routePolicy) {
        policy = routePolicy;
        policyCodeHash = routePolicy.codehash;
    }

    error Unauthorized();
    error IncorrectInputAmount();

    /// @dev The module binds exactly one safe call in this transaction, including route and balance baseline.
    function authorize(address safe, uint256 value, bytes32 callHash) external {
        if (msg.sender != module) revert Unauthorized();
        authorization = keccak256(abi.encode(safe, value, callHash));
    }

    function execute(address router, IERC20 input, uint256 amount, uint256 initial, bytes calldata route) external payable {
        if (authorization != keccak256(abi.encode(msg.sender, msg.value, keccak256(msg.data)))) revert Unauthorized();
        delete authorization;
        if (input.balanceOf(address(this)) != initial + amount) revert IncorrectInputAmount();
        input.forceApprove(router, amount);
        Address.functionCallWithValue(router, route, msg.value);
        input.forceApprove(router, 0);
    }
}

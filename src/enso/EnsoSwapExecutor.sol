// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Address } from "@openzeppelin/contracts/utils/Address.sol";

/// @notice Isolate the router's caller from the safe and its existing token approvals.
contract EnsoSwapExecutor {
    using SafeERC20 for IERC20;

    address public immutable module = msg.sender;

    error OnlyModule();

    function execute(address router, IERC20 input, uint256 amount, bytes calldata route) external payable {
        if (msg.sender != module) revert OnlyModule();
        input.forceApprove(router, amount);
        Address.functionCallWithValue(router, route, msg.value);
        input.forceApprove(router, 0);
    }
}

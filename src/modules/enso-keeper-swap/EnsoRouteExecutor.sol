// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Address } from "@openzeppelin/contracts/utils/Address.sol";

/**
 * @title EnsoRouteExecutor
 * @author ether.fi
 * @notice Calls the Enso Router on behalf of a safe, so the router never sees the safe or its approvals
 * @dev Holds no funds between swaps. The route must use this contract as both sender and receiver:
 *      the output is measured here and forwarded to the safe.
 */
contract EnsoRouteExecutor {
    using SafeERC20 for IERC20;

    /// @notice Module that deployed this contract and is the only caller of `authorize`
    address public immutable module = msg.sender;
    /// @notice Route policy the module consults before every swap
    address public immutable policy;
    /// @notice Code hash of `policy` at deployment
    bytes32 public immutable policyCodeHash;

    /// @dev Hash of the single `execute` call the module allowed in this transaction
    bytes32 private transient authorization;
    /// @notice Output forwarded to the safe by the latest `execute` in this transaction
    /// @dev Transient because the safe's batch call returns no data: the module reads this right after the
    ///      batch. `execute` always overwrites it and the batch reverts unless `execute` ran, so the module
    ///      never reads a value from an earlier swap.
    uint256 public transient amountOut;

    /// @notice The caller or the call does not match the module's authorization
    error Unauthorized();
    /// @notice The input balance is not the expected amount before or after the router call
    error IncorrectInputAmount();

    /**
     * @notice Deploys the executor for the calling module
     * @param _policy Route policy to pin
     */
    constructor(address _policy) {
        policy = _policy;
        policyCodeHash = _policy.codehash;
    }

    /**
     * @notice Allows one exact `execute` call from one safe in this transaction
     * @param safe Safe that will call `execute`
     * @param callHash keccak256 of the full `execute` calldata
     */
    function authorize(address safe, bytes32 callHash) external {
        if (msg.sender != module) {
            revert Unauthorized();
        }
        authorization = keccak256(abi.encode(safe, callHash));
    }

    /**
     * @notice Swaps `amount` of `input` through `router` and sends all `output` received to the caller
     * @dev The caller transfers `amount` here first. The router must pull exactly `amount`.
     * @param router Router to approve and call
     * @param input Token sold
     * @param amount Amount of `input` the caller sent for this swap
     * @param initial Input balance this contract held before the caller's transfer
     * @param output Token bought
     * @param route Calldata forwarded to `router`
     */
    function execute(address router, IERC20 input, uint256 amount, uint256 initial, IERC20 output, bytes calldata route) external {
        if (authorization != keccak256(abi.encode(msg.sender, keccak256(msg.data)))) {
            revert Unauthorized();
        }
        delete authorization;
        if (input.balanceOf(address(this)) != initial + amount) {
            revert IncorrectInputAmount();
        }

        uint256 outputBefore = output.balanceOf(address(this));
        input.forceApprove(router, amount);
        Address.functionCall(router, route);
        input.forceApprove(router, 0);
        if (input.balanceOf(address(this)) != initial) {
            revert IncorrectInputAmount();
        }

        uint256 received = output.balanceOf(address(this)) - outputBefore;
        output.safeTransfer(msg.sender, received);
        amountOut = received;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 * @notice Swap order a safe's owners sign. It names no route.
 * @param srcToken Token the safe sells
 * @param srcAmount Exact amount of `srcToken` sold
 * @param dstChainId Chain the output is delivered on. Must be this chain.
 * @param dstToken Token the safe buys
 * @param recipient Receiver of the output. Must be the safe.
 * @param minOut Smallest output the owners accept
 * @param deadline Last timestamp at which the order may execute
 */
struct SwapOrder {
    address srcToken;
    uint256 srcAmount;
    uint256 dstChainId;
    address dstToken;
    address recipient;
    uint256 minOut;
    uint256 deadline;
}

/**
 * @title ISwapRoutePolicy
 * @author ether.fi
 * @notice Validator that must approve the exact route a keeper supplies before a keeper swap runs
 * @dev The policy is the only check on the route calldata. It must decode the whole route, including
 *      nested commands and spenders, and reject anything it does not recognise.
 */
interface ISwapRoutePolicy {
    /**
     * @notice Whether keeper swaps may sell `token`
     * @dev Approve only tokens whose transfers move exactly the stated amount (no fee, rebase or rounding)
     * @param token Input token to test
     * @return True if the token may be used as a keeper swap input
     */
    function supportsInput(address token) external view returns (bool);

    /**
     * @notice Approves one exact route for one stored order
     * @dev Called by the module with a static call. To approve, return
     *      keccak256(abi.encode(block.chainid, msg.sender, safe, executor, router, order, swapData, keeperMinOut)).
     *      Any other return value, or a revert, rejects the route.
     * @param safe Safe whose order is executing
     * @param executor Contract that calls the router and must be the route's sender and receiver
     * @param router Router the route calldata is sent to
     * @param order Order the safe's owners signed
     * @param swapData Route calldata the keeper supplied
     * @param keeperMinOut Minimum output the keeper requires
     * @return The context hash above when the route is approved
     */
    function validate(address safe, address executor, address router, SwapOrder calldata order, bytes calldata swapData, uint256 keeperMinOut) external view returns (bytes32);
}

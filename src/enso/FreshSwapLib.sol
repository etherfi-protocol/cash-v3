// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { EnsoSwapModule } from "./EnsoSwapModule.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IEtherFiSafe } from "../interfaces/IEtherFiSafe.sol";
import { EnsoSwapExecutor } from "./EnsoSwapExecutor.sol";

/// @notice An independent validator must verify the entire route, including nested commands and spenders.
/// @dev Return the exact context hash only after validating every operation. Unknown commands must fail.
interface IFreshSwapPolicy {
    /// @dev Only approve audited exact-transfer tokens. Reject rounding, rebasing and transfer fees.
    function supportsInput(address token) external view returns (bool);

    function validate(address safe, address executor, EnsoSwapModule.StoredSwap calldata swap, uint256 freshMinOut) external view returns (bytes32);
}

/// @notice Linked to keep the upgrade within the EIP-170 runtime size limit.
library FreshSwapLib {
    using MessageHashUtils for bytes32;

    bytes32 private constant REQUEST_FRESH_SWAP_SIG = keccak256("EnsoSwapModule.requestFreshSwap");

    error MissingConfig();
    error UnverifiedRoute();
    error UnsupportedFreshInput();
    error InvalidSignatures();
    error InvalidNativeFee();
    error IncorrectInputAmount();
    error InsufficientOutputAmount();

    function deploy(address policy) external returns (EnsoSwapExecutor) {
        if (policy.code.length == 0) revert MissingConfig();
        return new EnsoSwapExecutor(policy);
    }

    function requireConfigured(EnsoSwapExecutor executor) public view returns (address policy) {
        if (address(executor).code.length == 0) revert MissingConfig();
        policy = executor.policy();
        if (policy.code.length == 0 || policy.codehash != executor.policyCodeHash()) revert MissingConfig();
    }

    function supportsInput(EnsoSwapExecutor executor, address token) public view returns (bool) {
        return IFreshSwapPolicy(requireConfigured(executor)).supportsInput(token);
    }

    function store(EnsoSwapModule.EnsoSwapModuleStorage storage $, address safe, EnsoSwapModule.Order calldata order, uint256 nativeFee, address[] calldata signers, bytes[] calldata signatures) external returns (bytes32 swapId) {
        if (!supportsInput($.executor, order.srcToken)) revert UnsupportedFreshInput();
        // A refunded native fee could inflate the measured native-token output.
        if (nativeFee != 0) revert InvalidNativeFee();
        uint256 nonce = IEtherFiSafe(safe).useNonce();
        address target = $.ensoRouter;
        bytes32 digest = _freshDigest(safe, order, nonce, target, nativeFee);
        if (!IEtherFiSafe(safe).checkSignatures(digest, signers, signatures)) revert InvalidSignatures();

        swapId = keccak256(abi.encode(block.chainid, address(this), safe, nonce, order));
        $.swaps[safe] = EnsoSwapModule.StoredSwap({ order: order, swapData: "", swapId: swapId, target: target, nativeFee: nativeFee, hasWithdrawalHold: true, mode: 1 });
    }

    function _freshDigest(address safe, EnsoSwapModule.Order calldata order, uint256 nonce, address target, uint256 nativeFee) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(REQUEST_FRESH_SWAP_SIG, block.chainid, address(this), nonce, safe, abi.encode(order), target, nativeFee)).toEthSignedMessageHash();
    }

    function dispatch(address safe, EnsoSwapExecutor executor, EnsoSwapModule.StoredSwap calldata swap, uint256 freshMinOut) external returns (uint256 amountOut) {
        IFreshSwapPolicy policy = IFreshSwapPolicy(requireConfigured(executor));
        if (!policy.supportsInput(swap.order.srcToken)) revert UnsupportedFreshInput();
        bytes32 expected = keccak256(abi.encode(block.chainid, address(this), safe, executor, swap, freshMinOut));
        // Keep policy reverts and malformed replies distinct from router or module failures in keeper logs.
        (bool valid, bytes memory reply) = address(policy).staticcall(abi.encodeCall(IFreshSwapPolicy.validate, (safe, address(executor), swap, freshMinOut)));
        if (!valid || reply.length != 32 || abi.decode(reply, (bytes32)) != expected) revert UnverifiedRoute();

        IERC20 input = IERC20(swap.order.srcToken);
        uint256 initial = input.balanceOf(address(executor));
        uint256 beforeOut = _balanceOf(swap.order.dstToken, safe);
        _executeBatch(safe, executor, swap, initial);
        if (input.balanceOf(address(executor)) != initial) revert IncorrectInputAmount();
        uint256 afterOut = _balanceOf(swap.order.dstToken, safe);
        if (afterOut < beforeOut) revert InsufficientOutputAmount();
        amountOut = afterOut - beforeOut;
        if (amountOut < swap.order.minOut || amountOut < freshMinOut) revert InsufficientOutputAmount();
    }

    /// @dev The safe's post-op health check must run after the output arrives.
    function _executeBatch(address safe, EnsoSwapExecutor executor, EnsoSwapModule.StoredSwap calldata swap, uint256 initial) private {
        address[] memory to = new address[](2);
        uint256[] memory values = new uint256[](2);
        bytes[] memory data = new bytes[](2);
        to[0] = swap.order.srcToken;
        data[0] = abi.encodeCall(IERC20.transfer, (address(executor), swap.order.srcAmount));
        to[1] = address(executor);
        data[1] = abi.encodeCall(EnsoSwapExecutor.execute, (swap.target, IERC20(to[0]), swap.order.srcAmount, initial, swap.swapData));
        executor.authorize(safe, 0, keccak256(data[1]));
        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);
    }

    function _balanceOf(address token, address account) private view returns (uint256) {
        if (token == 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE) return account.balance;
        return IERC20(token).balanceOf(account);
    }
}

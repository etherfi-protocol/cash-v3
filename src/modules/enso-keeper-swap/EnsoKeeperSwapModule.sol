// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { IBridgeModule } from "../../interfaces/IBridgeModule.sol";
import { WithdrawalRequest } from "../../interfaces/ICashModule.sol";
import { IEtherFiSafe } from "../../interfaces/IEtherFiSafe.sol";
import { UpgradeableProxy } from "../../utils/UpgradeableProxy.sol";
import { ModuleBase } from "../ModuleBase.sol";
import { ModuleCheckBalance } from "../ModuleCheckBalance.sol";
import { ModuleLendGatewaySandwich } from "../ModuleLendGatewaySandwich.sol";
import { EnsoRouteExecutor } from "./EnsoRouteExecutor.sol";
import { ISwapRoutePolicy, SwapOrder } from "./ISwapRoutePolicy.sol";

/**
 * @title EnsoKeeperSwapModule
 * @author ether.fi
 * @notice Same-chain swaps of held assets through Enso, where the route is chosen at execution time
 * @dev The safe's owners sign an order with no route. `requestSwap` stores it and places a CashModule
 *      withdrawal hold on the input. After the hold delay a keeper calls `executeSwap` with a route. The
 *      route policy must approve that exact route, and the executor (never the safe) calls the router.
 *      Every stored order has a hold, and each safe has at most one stored order.
 */
contract EnsoKeeperSwapModule is ModuleBase, ModuleCheckBalance, ModuleLendGatewaySandwich, UpgradeableProxy, IBridgeModule {
    using MessageHashUtils for bytes32;

    /**
     * @notice An order waiting for its hold delay
     * @param order Order the owners signed
     * @param swapId Identifier shared by the order's request, execute and cancel events
     * @param router Enso Router pinned when the order was requested
     */
    struct StoredSwap {
        SwapOrder order;
        bytes32 swapId;
        address router;
    }

    /// @custom:storage-location erc7201:etherfi.storage.EnsoKeeperSwapModule
    struct EnsoKeeperSwapModuleStorage {
        /// @notice Safe address to its single stored order
        mapping(address safe => StoredSwap swap) swaps;
        /// @notice Enso Router pinned into new orders
        address ensoRouter;
        /// @notice Contract that calls the router for every swap
        EnsoRouteExecutor executor;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.EnsoKeeperSwapModule")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant EnsoKeeperSwapModuleStorageLocation = 0x9e8835f8e6c52d2e7d0c6af5e8659968070be800d1cb792f5929470d7465b500;

    /// @notice Role allowed to supply routes and execute stored orders
    bytes32 public constant ENSO_SWAP_KEEPER_ROLE = keccak256("ENSO_SWAP_KEEPER_ROLE");

    /// @dev Prefixes of the digests the safe's owners sign
    bytes32 private constant REQUEST_SWAP_SIG = keccak256("EnsoKeeperSwapModule.requestSwap");
    bytes32 private constant CANCEL_SWAP_SIG = keccak256("EnsoKeeperSwapModule.cancelSwap");

    /**
     * @notice An order was stored and its hold placed
     * @param safe Safe that owns the order
     * @param swapId Identifier of the order
     * @param srcToken Token sold
     * @param srcAmount Amount sold
     * @param dstToken Token bought
     * @param minOut Smallest output the owners accept
     * @param deadline Last timestamp at which the order may execute
     */
    event SwapRequested(address indexed safe, bytes32 indexed swapId, address srcToken, uint256 srcAmount, address dstToken, uint256 minOut, uint256 deadline);
    /**
     * @notice An order was swapped
     * @param safe Safe that owns the order
     * @param swapId Identifier of the order
     * @param dstToken Token bought
     * @param amountOut Amount of `dstToken` the executor received and sent to the safe
     */
    event SwapExecuted(address indexed safe, bytes32 indexed swapId, address indexed dstToken, uint256 amountOut);
    /**
     * @notice An order was removed without swapping
     * @param safe Safe that owned the order
     * @param swapId Identifier of the order
     */
    event SwapCancelled(address indexed safe, bytes32 indexed swapId);
    /**
     * @notice The pinned Enso Router changed
     * @param oldEnsoRouter Previous router
     * @param newEnsoRouter New router
     */
    event EnsoRouterSet(address oldEnsoRouter, address newEnsoRouter);

    /// @notice The safe already has a stored order
    error OrderAlreadyActive();
    /// @notice The safe has no stored order
    error NoActiveOrder();
    /// @notice The signatures do not meet the safe's threshold for the digest
    error InvalidSignatures();
    /// @notice The order's deadline has passed
    error OrderExpired();
    /// @notice The order's deadline has not passed
    error OrderNotExpired();
    /// @notice The order's hold has not reached its finalize time
    error WithdrawalDelayNotElapsed();
    /// @notice The safe's pending CashModule withdrawal does not belong to this module
    error WithdrawalHoldMissing();
    /// @notice The order would expire before its hold delay ends
    error DeadlineBeforeWithdrawalDelay();
    /// @notice CashModule gives this module no hold delay
    error ZeroWithdrawalDelay();
    /// @notice The keeper supplied no route calldata
    error EmptySwapData();
    /// @notice The swap delivered less than the signed or the keeper's minimum
    error InsufficientOutputAmount();
    /// @notice The stored swap id is not the one the keeper expected
    error UnexpectedSwapId();
    /// @notice The caller does not hold `ENSO_SWAP_KEEPER_ROLE`
    error UnauthorizedKeeper();
    /// @notice The policy's code is not the code pinned when the executor was deployed
    error PolicyCodeChanged();
    /// @notice The policy does not allow the input token
    error UnsupportedInput();
    /// @notice The policy did not approve the route
    error UnverifiedRoute();

    /**
     * @notice Sets the implementation's immutables
     * @dev Every upgrade implementation must be constructed with the same data provider
     * @param _etherFiDataProvider ether.fi data provider, which also supplies the CashModule
     * @custom:oz-upgrades-unsafe-allow constructor
     */
    constructor(address _etherFiDataProvider) ModuleBase(_etherFiDataProvider) ModuleCheckBalance(_etherFiDataProvider) {
        _disableInitializers();
    }

    /**
     * @notice Initialises the proxy and deploys its executor
     * @dev Runs through the proxy, so the executor records the proxy as its module
     * @param _roleRegistry Role registry used for upgrade and pause control. Must be the data provider's registry.
     * @param _ensoRouter Enso Router pinned into new orders
     * @param _policy Route policy the executor pins. Must already have code.
     */
    function initialize(address _roleRegistry, address _ensoRouter, address _policy) external initializer {
        __UpgradeableProxy_init(_roleRegistry);

        if (_roleRegistry != address(etherFiDataProvider.roleRegistry()) || _ensoRouter == address(0) || _policy.code.length == 0) {
            revert InvalidInput();
        }
        EnsoKeeperSwapModuleStorage storage $ = _getEnsoKeeperSwapModuleStorage();
        $.ensoRouter = _ensoRouter;
        $.executor = new EnsoRouteExecutor(_policy);
    }

    // ---- Admin config ----

    /**
     * @notice Sets the Enso Router pinned into new orders. Stored orders keep their router.
     * @param _ensoRouter New router
     */
    function setEnsoRouter(address _ensoRouter) external {
        etherFiDataProvider.roleRegistry().onlyAdminTimelock(msg.sender);
        if (_ensoRouter == address(0)) {
            revert InvalidInput();
        }
        EnsoKeeperSwapModuleStorage storage $ = _getEnsoKeeperSwapModuleStorage();
        emit EnsoRouterSet($.ensoRouter, _ensoRouter);
        $.ensoRouter = _ensoRouter;
    }

    // ---- Views ----

    /**
     * @notice The stored order of a safe
     * @param safe Safe to read
     * @return The stored order, zeroed when the safe has none
     */
    function getSwap(address safe) external view returns (StoredSwap memory) {
        return _getEnsoKeeperSwapModuleStorage().swaps[safe];
    }

    /**
     * @notice The Enso Router pinned into new orders
     * @return The router address
     */
    function getEnsoRouter() external view returns (address) {
        return _getEnsoKeeperSwapModuleStorage().ensoRouter;
    }

    /**
     * @notice The contract that calls the router for every swap
     * @return The executor
     */
    function executor() external view returns (EnsoRouteExecutor) {
        return _getEnsoKeeperSwapModuleStorage().executor;
    }

    /**
     * @notice Whether `safe` may request a swap that sells `srcToken`
     * @param safe Safe that would sell
     * @param srcToken Token that would be sold
     * @return True if the token needs a hold for this safe and the policy allows it
     */
    function canRequestSwap(address safe, address srcToken) external view returns (bool) {
        if (srcToken == ETH || !_requiresSolvencyHold(safe, srcToken)) {
            return false;
        }
        return _pinnedPolicy(_getEnsoKeeperSwapModuleStorage().executor).supportsInput(srcToken);
    }

    // ---- Lifecycle ----

    /**
     * @notice Stores an order signed by the safe's owners and places a hold on its input
     * @param safe Safe that sells
     * @param order Order to store
     * @param signers Owners who signed the order
     * @param signatures Signatures of `signers` over the request digest
     */
    function requestSwap(address safe, SwapOrder calldata order, address[] calldata signers, bytes[] calldata signatures) external nonReentrant whenNotPaused onlyEtherFiSafe(safe) {
        EnsoKeeperSwapModuleStorage storage $ = _getEnsoKeeperSwapModuleStorage();
        if ($.swaps[safe].order.srcToken != address(0)) {
            revert OrderAlreadyActive();
        }
        _validateOrder(safe, order);
        if (!_pinnedPolicy($.executor).supportsInput(order.srcToken)) {
            revert UnsupportedInput();
        }

        address router = $.ensoRouter;
        _storeOrder(safe, order, router, _useSignedNonce(safe, order, router, signers, signatures));

        cashModule.requestWithdrawalByModule(safe, order.srcToken, order.srcAmount);
    }

    /**
     * @notice Swaps a stored order through the route the keeper supplies
     * @dev Quote the route with `executor()` as both sender and receiver
     * @param safe Safe whose order executes
     * @param expectedSwapId Swap id the route was quoted for
     * @param swapData Route calldata for the order's pinned router
     * @param keeperMinOut Minimum output the keeper requires, on top of the signed minimum
     * @return The amount of output token the executor received and sent to the safe
     */
    function executeSwap(address safe, bytes32 expectedSwapId, bytes calldata swapData, uint256 keeperMinOut) external nonReentrant whenNotPaused onlyEtherFiSafe(safe) returns (uint256) {
        if (!etherFiDataProvider.roleRegistry().hasRole(ENSO_SWAP_KEEPER_ROLE, msg.sender)) {
            revert UnauthorizedKeeper();
        }
        EnsoKeeperSwapModuleStorage storage $ = _getEnsoKeeperSwapModuleStorage();
        StoredSwap memory swap = $.swaps[safe];
        if (swap.order.srcToken == address(0)) {
            revert NoActiveOrder();
        }
        if (swap.swapId != expectedSwapId) {
            revert UnexpectedSwapId();
        }
        if (swapData.length == 0) {
            revert EmptySwapData();
        }
        if (keeperMinOut == 0) {
            revert InvalidInput();
        }
        if (block.timestamp > swap.order.deadline) {
            revert OrderExpired();
        }
        WithdrawalRequest memory hold = cashModule.getData(safe).pendingWithdrawalRequest;
        if (hold.recipient != address(this)) {
            revert WithdrawalHoldMissing();
        }
        if (block.timestamp < hold.finalizeTime) {
            revert WithdrawalDelayNotElapsed();
        }

        // Deleted first, so the cancel callback below finds nothing to clear.
        delete $.swaps[safe];
        cashModule.cancelWithdrawalByModule(safe);
        // Runs after the hold is released, so the reservation no longer hides the loose input.
        uint256 healthFactorBefore = _pullAndRequire(safe, swap.order.srcToken, swap.order.srcAmount);

        EnsoRouteExecutor swapExecutor = $.executor;
        _requireApprovedRoute(safe, swapExecutor, swap, swapData, keeperMinOut);
        uint256 amountOut = _swapThroughExecutor(safe, swapExecutor, swap, swapData);
        if (amountOut < swap.order.minOut || amountOut < keeperMinOut) {
            revert InsufficientOutputAmount();
        }

        _resupplyToGateway(safe, swap.order.dstToken, amountOut);
        _checkPendingWithdrawalBacked(safe);
        _ensureGatewayFloor(safe, healthFactorBefore);

        emit SwapExecuted(safe, swap.swapId, swap.order.dstToken, amountOut);
        return amountOut;
    }

    /**
     * @notice Cancels the stored order of `safe` with its owners' signatures
     * @param safe Safe whose order is cancelled
     * @param signers Owners who signed the cancel
     * @param signatures Signatures of `signers` over the cancel digest
     */
    function cancelSwap(address safe, address[] calldata signers, bytes[] calldata signatures) external nonReentrant onlyEtherFiSafe(safe) {
        if (_getEnsoKeeperSwapModuleStorage().swaps[safe].order.srcToken == address(0)) {
            revert NoActiveOrder();
        }
        uint256 nonce = IEtherFiSafe(safe).useNonce();
        bytes32 digest = keccak256(abi.encodePacked(CANCEL_SWAP_SIG, block.chainid, address(this), nonce, safe)).toEthSignedMessageHash();
        if (!IEtherFiSafe(safe).checkSignatures(digest, signers, signatures)) {
            revert InvalidSignatures();
        }
        _cancel(safe);
    }

    /**
     * @notice Cancels the stored order of `safe` once its deadline has passed. Anyone may call.
     * @param safe Safe whose order is cancelled
     */
    function cancelExpiredSwap(address safe) external nonReentrant onlyEtherFiSafe(safe) {
        SwapOrder storage order = _getEnsoKeeperSwapModuleStorage().swaps[safe].order;
        if (order.srcToken == address(0)) {
            revert NoActiveOrder();
        }
        if (block.timestamp <= order.deadline) {
            revert OrderNotExpired();
        }
        _cancel(safe);
    }

    /**
     * @notice Called by CashModule when it cancels this module's hold. Clears the stored order.
     * @param safe Safe whose hold was cancelled
     */
    function cancelBridgeByCashModule(address safe) external override {
        if (msg.sender != address(cashModule)) {
            revert Unauthorized();
        }
        if (_getEnsoKeeperSwapModuleStorage().swaps[safe].order.srcToken != address(0)) {
            _clear(safe);
        }
    }

    // ---- Internals ----

    /**
     * @notice Reverts unless `order` is a same-chain, safe-to-safe ERC-20 swap of a held input
     * @param safe Safe that sells
     * @param order Order to check
     */
    function _validateOrder(address safe, SwapOrder calldata order) internal view {
        if (order.srcToken == address(0) || order.srcAmount == 0 || order.dstToken == address(0) || order.minOut == 0) {
            revert InvalidInput();
        }
        if (order.dstChainId != block.chainid || order.recipient != safe || order.srcToken == order.dstToken || order.srcToken == ETH || order.dstToken == ETH) {
            revert InvalidInput();
        }
        if (!_requiresSolvencyHold(safe, order.srcToken)) {
            revert InvalidInput();
        }
        uint64 withdrawalDelay = cashModule.getWithdrawalDelayForModule(address(this));
        if (withdrawalDelay == 0) {
            revert ZeroWithdrawalDelay();
        }
        if (order.deadline <= block.timestamp + withdrawalDelay) {
            revert DeadlineBeforeWithdrawalDelay();
        }
    }

    /**
     * @notice Consumes a safe nonce and reverts unless the owners signed `order` with it
     * @param safe Safe that sells
     * @param order Order the owners signed
     * @param router Router the signature binds
     * @param signers Owners who signed the order
     * @param signatures Signatures of `signers` over the request digest
     * @return The consumed nonce
     */
    function _useSignedNonce(address safe, SwapOrder calldata order, address router, address[] calldata signers, bytes[] calldata signatures) internal returns (uint256) {
        uint256 nonce = IEtherFiSafe(safe).useNonce();
        bytes32 digest = keccak256(abi.encodePacked(REQUEST_SWAP_SIG, block.chainid, address(this), nonce, safe, abi.encode(order), router)).toEthSignedMessageHash();
        if (!IEtherFiSafe(safe).checkSignatures(digest, signers, signatures)) {
            revert InvalidSignatures();
        }
        return nonce;
    }

    /**
     * @notice Stores `order` for `safe` and emits `SwapRequested`
     * @param safe Safe that sells
     * @param order Order to store
     * @param router Router pinned for the order
     * @param nonce Safe nonce the order's signature consumed
     */
    function _storeOrder(address safe, SwapOrder calldata order, address router, uint256 nonce) internal {
        bytes32 swapId = keccak256(abi.encode(block.chainid, address(this), safe, nonce, order));
        _getEnsoKeeperSwapModuleStorage().swaps[safe] = StoredSwap({ order: order, swapId: swapId, router: router });
        emit SwapRequested(safe, swapId, order.srcToken, order.srcAmount, order.dstToken, order.minOut, order.deadline);
    }

    /**
     * @notice Returns the executor's policy, reverting if its code is not the pinned code
     * @param swapExecutor Executor whose policy is read
     * @return The route policy
     */
    function _pinnedPolicy(EnsoRouteExecutor swapExecutor) internal view returns (ISwapRoutePolicy) {
        address policy = swapExecutor.policy();
        if (policy.codehash != swapExecutor.policyCodeHash()) {
            revert PolicyCodeChanged();
        }
        return ISwapRoutePolicy(policy);
    }

    /**
     * @notice Reverts unless the policy allows the input and approves this exact route
     * @param safe Safe whose order executes
     * @param swapExecutor Executor that will call the router
     * @param swap Order being executed
     * @param swapData Route calldata the keeper supplied
     * @param keeperMinOut Minimum output the keeper requires
     */
    function _requireApprovedRoute(address safe, EnsoRouteExecutor swapExecutor, StoredSwap memory swap, bytes calldata swapData, uint256 keeperMinOut) internal view {
        ISwapRoutePolicy policy = _pinnedPolicy(swapExecutor);
        if (!policy.supportsInput(swap.order.srcToken)) {
            revert UnsupportedInput();
        }
        bytes32 expected = keccak256(abi.encode(block.chainid, address(this), safe, swapExecutor, swap.router, swap.order, swapData, keeperMinOut));
        // A low-level call, so a policy revert or malformed reply reads as a rejected route.
        (bool success, bytes memory reply) = address(policy).staticcall(abi.encodeCall(ISwapRoutePolicy.validate, (safe, address(swapExecutor), swap.router, swap.order, swapData, keeperMinOut)));
        if (!success || reply.length != 32 || abi.decode(reply, (bytes32)) != expected) {
            revert UnverifiedRoute();
        }
    }

    /**
     * @notice Has the safe send the input to the executor and call it, in one batch
     * @dev The output reaches the safe inside the batch, before the safe's post-batch checks
     * @param safe Safe whose order executes
     * @param swapExecutor Executor that calls the router
     * @param swap Order being executed
     * @param swapData Route calldata the keeper supplied
     * @return The amount of output token the executor received and sent to the safe
     */
    function _swapThroughExecutor(address safe, EnsoRouteExecutor swapExecutor, StoredSwap memory swap, bytes calldata swapData) internal returns (uint256) {
        IERC20 input = IERC20(swap.order.srcToken);
        address[] memory to = new address[](2);
        bytes[] memory data = new bytes[](2);
        to[0] = address(input);
        data[0] = abi.encodeCall(IERC20.transfer, (address(swapExecutor), swap.order.srcAmount));
        to[1] = address(swapExecutor);
        data[1] = abi.encodeCall(EnsoRouteExecutor.execute, (swap.router, input, swap.order.srcAmount, input.balanceOf(address(swapExecutor)), IERC20(swap.order.dstToken), swapData));

        swapExecutor.authorize(safe, keccak256(data[1]));
        IEtherFiSafe(safe).execTransactionFromModule(to, new uint256[](2), data);
        return swapExecutor.amountOut();
    }

    /**
     * @notice Removes the stored order of `safe` and releases its hold if CashModule still has it
     * @dev Reads the live request. CashModule calls `cancelBridgeByCashModule` when it cancels this
     *      module's hold, which clears the order. With no such hold the order is cleared here.
     * @param safe Safe whose order is removed
     */
    function _cancel(address safe) internal {
        if (cashModule.getData(safe).pendingWithdrawalRequest.recipient == address(this)) {
            cashModule.cancelWithdrawalByModule(safe);
        } else {
            _clear(safe);
        }
    }

    /**
     * @notice Deletes the stored order of `safe` and emits `SwapCancelled`
     * @param safe Safe whose order is deleted
     */
    function _clear(address safe) internal {
        EnsoKeeperSwapModuleStorage storage $ = _getEnsoKeeperSwapModuleStorage();
        emit SwapCancelled(safe, $.swaps[safe].swapId);
        delete $.swaps[safe];
    }

    /**
     * @notice Returns the module's namespaced storage
     * @return Storage pointer at the module's ERC-7201 slot
     */
    function _getEnsoKeeperSwapModuleStorage() internal pure returns (EnsoKeeperSwapModuleStorage storage) {
        EnsoKeeperSwapModuleStorage storage $;
        assembly {
            $.slot := EnsoKeeperSwapModuleStorageLocation
        }
        return $;
    }
}

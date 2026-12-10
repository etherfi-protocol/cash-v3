// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { IBridgeModule } from "../interfaces/IBridgeModule.sol";
import { WithdrawalRequest } from "../interfaces/ICashModule.sol";
import { IEtherFiSafe } from "../interfaces/IEtherFiSafe.sol";
import { ILendGateway } from "../interfaces/ILendGateway.sol";
import { IRoleRegistry } from "../interfaces/IRoleRegistry.sol";
import { ModuleBase } from "../modules/ModuleBase.sol";
import { ModuleCheckBalance } from "../modules/ModuleCheckBalance.sol";
import { ModuleLendGatewaySandwich } from "../modules/ModuleLendGatewaySandwich.sol";
import { UpgradeableProxy } from "../utils/UpgradeableProxy.sol";

interface ISafeModules {
    function isModuleEnabled(address module) external view returns (bool);
}

/**
 * @title EnsoLimitOrderModule
 * @author ether.fi
 * @notice Same-chain limit orders filled through the pinned Enso Router.
 *         1. The safe owners sign an Order and `placeOrder` stores it. Nothing moves; the input can stay in Aave.
 *         2. A keeper watching the price calls `triggerFill`. It carries no route. When the input is a
 *            spend asset or collateral this places the CashModule withdrawal hold, which pulls the input
 *            out of Aave.
 *         3. Once the hold matures a filler calls `fill` with Enso `router`-strategy calldata. The module
 *            releases the hold, swaps, requires the safe to receive at least `minOut`, re-supplies the
 *            output and takes the health-factor floor.
 * @dev A safe has a single CashModule withdrawal slot, so only one fill is in flight per safe and
 *      `triggerFill` never displaces another pending withdrawal. A triggered fill lives for `fillWindow`
 *      past its maturity; after that anyone can clear it and the order is open again. When CashModule
 *      cancels the hold itself (a user withdrawal, a card spend) only the fill is cleared, never the order.
 *
 *      The route calldata is supplied at fill time and is not signed by the user. The bound on it is the
 *      pinned router, an allowance of exactly `srcAmount` that is reset afterwards, and a `minOut` check
 *      on what the route delivers to this module. The route must name this module as the receiver; the
 *      module forwards the output to the safe, so tokens that reach the safe any other way during the
 *      route do not count. The filler keeps the choice of route and of timing inside the fill window.
 */
contract EnsoLimitOrderModule is ModuleBase, ModuleCheckBalance, ModuleLendGatewaySandwich, UpgradeableProxy, IBridgeModule {
    using MessageHashUtils for bytes32;
    using SafeERC20 for IERC20;

    /// @notice User-signed order. The output is always delivered to the safe.
    struct Order {
        address srcToken;
        uint256 srcAmount;
        address dstToken;
        uint256 minOut;
        /// @dev Earliest time the order can be triggered. Zero means immediately.
        uint256 startTime;
        uint256 deadline;
        /// @dev Lets the same terms be placed more than once.
        bytes32 salt;
    }

    enum Status {
        None,
        Open,
        FillTriggered,
        Filled,
        Cancelled,
        Expired
    }

    struct StoredOrder {
        Order order;
        address safe;
        Status status;
    }

    /// @notice The single fill in flight for a safe.
    struct Fill {
        bytes32 orderId;
        uint64 executableAt;
        uint64 expiresAt;
        bool hasWithdrawalHold;
    }

    /// @custom:storage-location erc7201:etherfi.storage.EnsoLimitOrderModule
    struct EnsoLimitOrderModuleStorage {
        mapping(bytes32 orderId => StoredOrder order) orders;
        mapping(address safe => Fill fill) fills;
        mapping(address safe => uint256 count) openOrders;
        address ensoRouter;
        /// @notice Seconds a triggered fill stays executable after its hold matures.
        uint64 fillWindow;
        uint64 maxOpenOrdersPerSafe;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.EnsoLimitOrderModule")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant EnsoLimitOrderModuleStorageLocation = 0x4e83bb412298a10d3f63bde829675305bb74ebdfa420060fb52aaa1038e85500;

    bytes32 public constant ENSO_LIMIT_ORDER_KEEPER_ROLE = keccak256("ENSO_LIMIT_ORDER_KEEPER_ROLE");
    bytes32 public constant ENSO_LIMIT_ORDER_FILLER_ROLE = keccak256("ENSO_LIMIT_ORDER_FILLER_ROLE");

    bytes32 private constant PLACE_ORDER_SIG = keccak256("EnsoLimitOrderModule.placeOrder");
    bytes32 private constant CANCEL_ORDER_SIG = keccak256("EnsoLimitOrderModule.cancelOrder");
    address private constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    event OrderPlaced(address indexed safe, bytes32 indexed orderId, Order order);
    event OrderCancelled(address indexed safe, bytes32 indexed orderId);
    event OrderExpired(address indexed safe, bytes32 indexed orderId);
    event OrderFilled(address indexed safe, bytes32 indexed orderId, uint256 amountOut);
    event FillTriggered(address indexed safe, bytes32 indexed orderId, uint256 executableAt, uint256 expiresAt);
    /// @notice The fill in flight did not execute. The order is open again unless a terminal event follows.
    event FillCleared(address indexed safe, bytes32 indexed orderId);
    event EnsoRouterSet(address oldEnsoRouter, address newEnsoRouter);
    event FillWindowSet(uint64 oldFillWindow, uint64 newFillWindow);
    event MaxOpenOrdersPerSafeSet(uint64 oldMax, uint64 newMax);

    error OrderAlreadyExists();
    error OrderNotFound();
    error OrderNotOpen();
    error OrderNotStarted();
    error OrderDeadlinePassed();
    error OrderNotExpired();
    error TooManyOpenOrders();
    error InvalidSignatures();
    error FillAlreadyInFlight();
    error NoFillInFlight();
    error FillNotExecutable();
    error FillWindowPassed();
    error FillNotExpired();
    /// @notice The safe already has a pending CashModule withdrawal, which a trigger must not displace.
    error WithdrawalSlotBusy();
    /// @notice The hold this fill placed is no longer the safe's pending withdrawal.
    error WithdrawalHoldMissing();
    /// @notice The input needed no hold at trigger time but needs one now.
    error WithdrawalHoldRequired();
    error ZeroWithdrawalDelay();
    /// @notice The safe has disabled this module or CashModule no longer lists it for holds.
    error ModuleNotEnabled();
    error EmptySwapData();
    error InsufficientOutputAmount();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _etherFiDataProvider) ModuleBase(_etherFiDataProvider) ModuleCheckBalance(_etherFiDataProvider) {
        _disableInitializers();
    }

    function initialize(address _roleRegistry, address _ensoRouter, uint64 _fillWindow, uint64 _maxOpenOrdersPerSafe) external initializer {
        __UpgradeableProxy_init(_roleRegistry);

        if (_ensoRouter == address(0) || _fillWindow == 0 || _maxOpenOrdersPerSafe == 0) revert InvalidInput();
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        $.ensoRouter = _ensoRouter;
        $.fillWindow = _fillWindow;
        $.maxOpenOrdersPerSafe = _maxOpenOrdersPerSafe;
    }

    // ---- Admin config ----

    function setEnsoRouter(address _ensoRouter) external {
        _onlyAdminTimelock();
        if (_ensoRouter == address(0)) revert InvalidInput();
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        emit EnsoRouterSet($.ensoRouter, _ensoRouter);
        $.ensoRouter = _ensoRouter;
    }

    function setFillWindow(uint64 _fillWindow) external {
        _onlyAdminTimelock();
        if (_fillWindow == 0) revert InvalidInput();
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        emit FillWindowSet($.fillWindow, _fillWindow);
        $.fillWindow = _fillWindow;
    }

    function setMaxOpenOrdersPerSafe(uint64 _maxOpenOrdersPerSafe) external {
        _onlyAdminTimelock();
        if (_maxOpenOrdersPerSafe == 0) revert InvalidInput();
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        emit MaxOpenOrdersPerSafeSet($.maxOpenOrdersPerSafe, _maxOpenOrdersPerSafe);
        $.maxOpenOrdersPerSafe = _maxOpenOrdersPerSafe;
    }

    // ---- Views ----

    /// @notice Returns tokens held by this module to a safe. The module holds none in normal operation.
    function recoverToSafe(address safe, address token, uint256 amount) external onlyEtherFiSafe(safe) {
        _onlyAdminTimelock();
        IERC20(token).safeTransfer(safe, amount);
    }

    function getOrderId(address safe, Order calldata order) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), safe, order));
    }

    function getOrder(bytes32 orderId) external view returns (StoredOrder memory) {
        return _getEnsoLimitOrderModuleStorage().orders[orderId];
    }

    function getStatus(bytes32 orderId) external view returns (Status) {
        return _getEnsoLimitOrderModuleStorage().orders[orderId].status;
    }

    function getFill(address safe) external view returns (Fill memory) {
        return _getEnsoLimitOrderModuleStorage().fills[safe];
    }

    function getOpenOrderCount(address safe) external view returns (uint256) {
        return _getEnsoLimitOrderModuleStorage().openOrders[safe];
    }

    function getEnsoRouter() external view returns (address) {
        return _getEnsoLimitOrderModuleStorage().ensoRouter;
    }

    function getFillWindow() external view returns (uint64) {
        return _getEnsoLimitOrderModuleStorage().fillWindow;
    }

    function getMaxOpenOrdersPerSafe() external view returns (uint64) {
        return _getEnsoLimitOrderModuleStorage().maxOpenOrdersPerSafe;
    }

    /**
     * @notice Advisory check for keepers: whether `triggerFill` is expected to pass right now.
     * @dev Does not price the swap and cannot see a route, so a true result is not a promise that the
     *      fill executes. Everything is checked again on trigger and on fill.
     */
    function canTrigger(address safe, bytes32 orderId) external view returns (bool) {
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        StoredOrder storage stored = $.orders[orderId];
        if (paused() || stored.safe != safe || stored.status != Status.Open) return false;
        if (block.timestamp < stored.order.startTime || block.timestamp > stored.order.deadline) return false;
        if ($.fills[safe].orderId != bytes32(0) || !ISafeModules(safe).isModuleEnabled(address(this))) return false;

        if (address(cashModule) == address(0)) return IERC20(stored.order.srcToken).balanceOf(safe) >= stored.order.srcAmount;
        if (!_canHold()) return false;
        if (_requiresSolvencyHold(safe, stored.order.srcToken)) {
            if (cashModule.getData(safe).pendingWithdrawalRequest.tokens.length != 0) return false;
            uint256 withdrawalDelay = cashModule.getWithdrawalDelayForModule(address(this));
            if (withdrawalDelay == 0 || block.timestamp + withdrawalDelay > stored.order.deadline) return false;
        }

        uint256 fundable = _getAvailableAmount(safe, stored.order.srcToken);
        if (_onGatewayEngine(safe)) {
            ILendGateway lendGateway = gateway();
            if (address(lendGateway) != address(0)) fundable += lendGateway.suppliedOf(safe, stored.order.srcToken);
        }
        return fundable >= stored.order.srcAmount;
    }

    // ---- User ----

    /**
     * @notice Stores an order signed by the safe's owners.
     * @dev The signature consumes the safe nonce, so it is used once. The order itself then lives until
     *      it is filled, cancelled or expired, independent of later nonces.
     */
    function placeOrder(address safe, Order calldata order, address[] calldata signers, bytes[] calldata signatures) external whenNotPaused nonReentrant onlyEtherFiSafe(safe) returns (bytes32) {
        if (order.srcToken == address(0) || order.dstToken == address(0) || order.srcToken == order.dstToken) revert InvalidInput();
        if (order.srcToken == NATIVE_TOKEN || order.dstToken == NATIVE_TOKEN) revert InvalidInput();
        if (order.srcAmount == 0 || order.minOut == 0) revert InvalidInput();
        if (order.deadline <= block.timestamp || order.deadline <= order.startTime) revert InvalidInput();

        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        bytes32 orderId = getOrderId(safe, order);
        if ($.orders[orderId].status != Status.None) revert OrderAlreadyExists();
        if ($.openOrders[safe] >= $.maxOpenOrdersPerSafe) revert TooManyOpenOrders();

        bytes32 digest = keccak256(abi.encodePacked(PLACE_ORDER_SIG, block.chainid, address(this), IEtherFiSafe(safe).useNonce(), safe, abi.encode(order))).toEthSignedMessageHash();
        if (!IEtherFiSafe(safe).checkSignatures(digest, signers, signatures)) revert InvalidSignatures();

        $.orders[orderId] = StoredOrder({ order: order, safe: safe, status: Status.Open });
        $.openOrders[safe]++;
        emit OrderPlaced(safe, orderId, order);
        return orderId;
    }

    /// @notice Cancels an order with the owners' signature over its id.
    /// @dev Needs no nonce: an order id closes once and can never be placed again. That keeps cancel
    ///      available while paused and after the safe has disabled this module.
    function cancelOrder(address safe, bytes32 orderId, address[] calldata signers, bytes[] calldata signatures) external nonReentrant onlyEtherFiSafe(safe) {
        _requireLive(safe, orderId);

        bytes32 digest = keccak256(abi.encodePacked(CANCEL_ORDER_SIG, block.chainid, address(this), safe, orderId)).toEthSignedMessageHash();
        if (!IEtherFiSafe(safe).checkSignatures(digest, signers, signatures)) revert InvalidSignatures();

        _close(safe, orderId, Status.Cancelled);
        emit OrderCancelled(safe, orderId);
    }

    // ---- Keeper ----

    /// @notice Starts a fill for an open order. Called when the keeper sees the price match.
    function triggerFill(address safe, bytes32 orderId) external whenNotPaused nonReentrant onlyEtherFiSafe(safe) onlyRole(ENSO_LIMIT_ORDER_KEEPER_ROLE) {
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        StoredOrder storage stored = $.orders[orderId];
        if (stored.safe != safe) revert OrderNotFound();
        if (stored.status != Status.Open) revert OrderNotOpen();
        if (block.timestamp < stored.order.startTime) revert OrderNotStarted();
        if ($.fills[safe].orderId != bytes32(0)) revert FillAlreadyInFlight();
        if (!ISafeModules(safe).isModuleEnabled(address(this))) revert ModuleNotEnabled();
        if (address(cashModule) != address(0) && !_canHold()) revert ModuleNotEnabled();

        bool hasWithdrawalHold = _requiresSolvencyHold(safe, stored.order.srcToken);
        uint256 executableAt = block.timestamp;
        if (hasWithdrawalHold) {
            if (cashModule.getData(safe).pendingWithdrawalRequest.tokens.length != 0) revert WithdrawalSlotBusy();
            uint64 withdrawalDelay = cashModule.getWithdrawalDelayForModule(address(this));
            if (withdrawalDelay == 0) revert ZeroWithdrawalDelay();
            executableAt += withdrawalDelay;
        }
        if (executableAt > stored.order.deadline) revert OrderDeadlinePassed();

        uint64 expiresAt = uint64(executableAt) + $.fillWindow;
        stored.status = Status.FillTriggered;
        $.fills[safe] = Fill({ orderId: orderId, executableAt: uint64(executableAt), expiresAt: expiresAt, hasWithdrawalHold: hasWithdrawalHold });
        emit FillTriggered(safe, orderId, executableAt, expiresAt);

        if (hasWithdrawalHold) cashModule.requestWithdrawalByModule(safe, stored.order.srcToken, stored.order.srcAmount);
    }

    // ---- Filler ----

    /**
     * @notice Executes the fill in flight for `safe` with Enso `router`-strategy calldata.
     * @dev A revert (for example an output below `minOut`) leaves the fill in flight, so it can be
     *      retried with another route until `expiresAt`.
     */
    function fill(address safe, bytes32 orderId, bytes calldata swapData) external whenNotPaused nonReentrant onlyEtherFiSafe(safe) onlyRole(ENSO_LIMIT_ORDER_FILLER_ROLE) {
        if (swapData.length == 0) revert EmptySwapData();
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        Fill memory current = $.fills[safe];
        if (current.orderId == bytes32(0) || current.orderId != orderId) revert NoFillInFlight();
        if (block.timestamp < current.executableAt) revert FillNotExecutable();
        if (block.timestamp > current.expiresAt) revert FillWindowPassed();

        Order memory order = $.orders[orderId].order;
        if (block.timestamp > order.deadline) revert OrderDeadlinePassed();

        if (current.hasWithdrawalHold) {
            WithdrawalRequest memory request = cashModule.getData(safe).pendingWithdrawalRequest;
            if (request.recipient != address(this)) revert WithdrawalHoldMissing();
            if (block.timestamp < request.finalizeTime) revert FillNotExecutable();
        } else if (_requiresSolvencyHold(safe, order.srcToken)) {
            revert WithdrawalHoldRequired();
        }

        // Cleared before the cancel below so the CashModule callback finds no fill and does nothing.
        delete $.fills[safe];
        $.orders[orderId].status = Status.Filled;
        $.openOrders[safe]--;

        uint256 healthFactorBefore;
        if (address(cashModule) != address(0)) {
            if (!_canHold()) revert ModuleNotEnabled();
            if (current.hasWithdrawalHold) cashModule.cancelWithdrawalByModule(safe);
            healthFactorBefore = _pullAndRequire(safe, order.srcToken, order.srcAmount);
        }

        uint256 amountOut = _swap(safe, $.ensoRouter, order, swapData);

        if (address(cashModule) != address(0)) _ensureGatewayFloor(safe, healthFactorBefore);
        emit OrderFilled(safe, orderId, amountOut);
    }

    /// @dev Approve the pinned router for exactly the input, forward the route, reset the approval, pass
    ///      what the route delivered to this module on to the safe, and require the safe to have
    ///      received at least `minOut`.
    function _swap(address safe, address ensoRouter, Order memory order, bytes calldata swapData) internal returns (uint256) {
        uint256 balanceBefore = IERC20(order.dstToken).balanceOf(address(this));

        address[] memory to = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory data = new bytes[](3);
        to[0] = order.srcToken;
        data[0] = abi.encodeCall(IERC20.approve, (ensoRouter, order.srcAmount));
        to[1] = ensoRouter;
        data[1] = swapData;
        to[2] = order.srcToken;
        data[2] = abi.encodeCall(IERC20.approve, (ensoRouter, 0));
        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);

        uint256 delivered = IERC20(order.dstToken).balanceOf(address(this)) - balanceBefore;
        uint256 safeBalanceBefore = IERC20(order.dstToken).balanceOf(safe);
        IERC20(order.dstToken).safeTransfer(safe, delivered);
        uint256 amountOut = IERC20(order.dstToken).balanceOf(safe) - safeBalanceBefore;
        if (amountOut < order.minOut) revert InsufficientOutputAmount();

        if (address(cashModule) != address(0)) _resupplyToGateway(safe, order.dstToken, amountOut);
        _checkPendingWithdrawalBacked(safe);
        return amountOut;
    }

    // ---- Anyone ----

    /// @notice Clears a fill whose window has passed and releases its hold. The order is open again.
    function clearExpiredFill(address safe) external nonReentrant onlyEtherFiSafe(safe) {
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        Fill memory current = $.fills[safe];
        if (current.orderId == bytes32(0)) revert NoFillInFlight();
        if (block.timestamp <= current.expiresAt) revert FillNotExpired();

        $.orders[current.orderId].status = Status.Open;
        _clearFill(safe);
    }

    /// @notice Releases a hold of this module that no fill owns, left when a clear could not cancel it.
    function releaseHold(address safe) external nonReentrant onlyEtherFiSafe(safe) {
        if (_getEnsoLimitOrderModuleStorage().fills[safe].hasWithdrawalHold) revert FillAlreadyInFlight();
        if (cashModule.getData(safe).pendingWithdrawalRequest.recipient != address(this)) revert WithdrawalHoldMissing();
        cashModule.cancelWithdrawalByModule(safe);
    }

    /// @notice Closes an order past its deadline, clearing its fill if one is in flight.
    function cancelExpiredOrder(address safe, bytes32 orderId) external nonReentrant onlyEtherFiSafe(safe) {
        _requireLive(safe, orderId);
        if (block.timestamp <= _getEnsoLimitOrderModuleStorage().orders[orderId].order.deadline) revert OrderNotExpired();

        _close(safe, orderId, Status.Expired);
        emit OrderExpired(safe, orderId);
    }

    /**
     * @notice Hook called by CashModule when it cancels this module's hold (a new withdrawal request or a
     *         card spend took the slot). Clears the fill and leaves the order open.
     * @dev A no-op when the module cleared the fill itself before asking CashModule to cancel.
     */
    function cancelBridgeByCashModule(address safe) external override {
        if (msg.sender != address(cashModule)) revert Unauthorized();
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        bytes32 orderId = $.fills[safe].orderId;
        if (orderId == bytes32(0) || !$.fills[safe].hasWithdrawalHold) return;

        delete $.fills[safe];
        $.orders[orderId].status = Status.Open;
        emit FillCleared(safe, orderId);
    }

    // ---- Internals ----

    /// @dev CashModule only keeps this module's holds exclusive to it while the module is listed there,
    ///      so nothing is triggered or filled once it is not.
    function _canHold() internal view returns (bool) {
        address[] memory listed = cashModule.getWhitelistedModulesCanRequestWithdraw();
        for (uint256 i = 0; i < listed.length; i++) {
            if (listed[i] == address(this)) return true;
        }
        return false;
    }

    function _requireLive(address safe, bytes32 orderId) internal view {
        StoredOrder storage stored = _getEnsoLimitOrderModuleStorage().orders[orderId];
        if (stored.safe != safe) revert OrderNotFound();
        if (stored.status != Status.Open && stored.status != Status.FillTriggered) revert OrderNotOpen();
    }

    /// @dev Moves a live order to a terminal status, clearing its fill first if it has one in flight.
    function _close(address safe, bytes32 orderId, Status status) internal {
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        $.orders[orderId].status = status;
        $.openOrders[safe]--;
        if ($.fills[safe].orderId == orderId) _clearFill(safe);
    }

    /// @dev Deletes the fill before releasing the hold so the CashModule callback does nothing. The
    ///      release is best-effort: a hold CashModule no longer lets this module cancel must not block
    ///      the user from cancelling or the fill from being cleared.
    function _clearFill(address safe) internal {
        EnsoLimitOrderModuleStorage storage $ = _getEnsoLimitOrderModuleStorage();
        Fill memory current = $.fills[safe];
        delete $.fills[safe];
        emit FillCleared(safe, current.orderId);

        if (!current.hasWithdrawalHold) return;
        if (cashModule.getData(safe).pendingWithdrawalRequest.recipient != address(this)) return;
        // CashModule refuses the cancel once it no longer lists this module; any other failure reverts.
        if (_canHold() && etherFiDataProvider.isWhitelistedModule(address(this))) cashModule.cancelWithdrawalByModule(safe);
    }

    function _onlyAdminTimelock() internal view {
        IRoleRegistry(etherFiDataProvider.roleRegistry()).onlyAdminTimelock(msg.sender);
    }

    function _getEnsoLimitOrderModuleStorage() internal pure returns (EnsoLimitOrderModuleStorage storage $) {
        assembly {
            $.slot := EnsoLimitOrderModuleStorageLocation
        }
    }
}

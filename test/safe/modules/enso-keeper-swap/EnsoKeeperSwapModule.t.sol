// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { UUPSProxy } from "../../../../src/UUPSProxy.sol";
import { IEtherFiSafe } from "../../../../src/interfaces/IEtherFiSafe.sol";
import { CashVerificationLib } from "../../../../src/libraries/CashVerificationLib.sol";
import { MockERC20 } from "../../../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../../../src/modules/ModuleBase.sol";
import { EnsoKeeperSwapModule } from "../../../../src/modules/enso-keeper-swap/EnsoKeeperSwapModule.sol";
import { EnsoRouteExecutor } from "../../../../src/modules/enso-keeper-swap/EnsoRouteExecutor.sol";
import { ISwapRoutePolicy, SwapOrder } from "../../../../src/modules/enso-keeper-swap/ISwapRoutePolicy.sol";
import { RoleRegistry } from "../../../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafeErrors } from "../../../../src/safe/EtherFiSafeErrors.sol";
import { UpgradeableProxy } from "../../../../src/utils/UpgradeableProxy.sol";
import { SafeTestSetup } from "../../SafeTestSetup.t.sol";

/// @dev Stand-in for the Enso Router: pulls the input from its caller and pays a fixed output.
contract EnsoRouterStub {
    address public lastCaller;
    uint256 public pulled;
    uint256 public callCount;

    function swapTo(address srcToken, uint256 srcAmount, address dstToken, address recipient, uint256 dstAmount) external {
        lastCaller = msg.sender;
        IERC20(srcToken).transferFrom(msg.sender, address(this), srcAmount);
        IERC20(dstToken).transfer(recipient, dstAmount);
        pulled = srcAmount;
        callCount++;
    }
}

/// @dev Test-only policy. It understands nothing but the router stub's single `swapTo` call.
contract StubSwapPolicy is ISwapRoutePolicy {
    address internal immutable router;
    address internal immutable allowedInput;

    constructor(address _router, address _allowedInput) {
        router = _router;
        allowedInput = _allowedInput;
    }

    function supportsInput(address token) external view returns (bool) {
        return token == allowedInput;
    }

    function validate(address safe, address executor, address target, SwapOrder calldata order, bytes calldata swapData, uint256 keeperMinOut) external view returns (bytes32) {
        if (target != router || swapData.length != 164 || bytes4(swapData[:4]) != EnsoRouterStub.swapTo.selector) {
            return 0;
        }
        (address input, uint256 amount, address output, address receiver,) = abi.decode(swapData[4:], (address, uint256, address, address, uint256));
        if (input != order.srcToken || amount != order.srcAmount || output != order.dstToken || receiver != executor) {
            return 0;
        }
        return keccak256(abi.encode(block.chainid, msg.sender, safe, executor, target, order, swapData, keeperMinOut));
    }
}

contract EnsoKeeperSwapModuleTest is SafeTestSetup {
    using MessageHashUtils for bytes32;

    EnsoKeeperSwapModule internal module;
    EnsoRouteExecutor internal executor;
    EnsoRouterStub internal ensoRouter;
    StubSwapPolicy internal policy;
    MockERC20 internal dst;
    address internal keeper = makeAddr("keeper");
    address internal moduleAdmin = makeAddr("moduleAdmin");

    uint256 internal constant SRC_AMOUNT = 1000e6;
    uint256 internal constant MIN_OUT = 990_000_000_000_000;

    function setUp() public override {
        super.setUp();

        ensoRouter = new EnsoRouterStub();
        policy = new StubSwapPolicy(address(ensoRouter), address(usdc));
        dst = new MockERC20("Output", "OUT", 18);
        dst.mint(address(ensoRouter), MIN_OUT * 4);

        module = _deployModule(address(policy));
        executor = module.executor();

        address[] memory mods = new address[](1);
        mods[0] = address(module);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;

        vm.startPrank(owner);
        dataProvider.configureModules(mods, shouldWhitelist);
        cashModule.configureModulesCanRequestWithdraw(mods, shouldWhitelist);
        roleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), moduleAdmin);
        roleRegistry.grantRole(module.ENSO_SWAP_KEEPER_ROLE(), keeper);
        vm.stopPrank();

        _configureModules(mods, shouldWhitelist, new bytes[](1));
        deal(address(usdc), address(safe), SRC_AMOUNT);
    }

    // ---- Setup ----

    function test_initialize_deploysExecutorForTheProxyAndPinsThePolicy() public view {
        assertEq(executor.module(), address(module));
        assertEq(executor.policy(), address(policy));
        assertEq(executor.policyCodeHash(), address(policy).codehash);
        assertEq(module.getEnsoRouter(), address(ensoRouter));
    }

    function test_initialize_revertsForPolicyWithoutCodeOrZeroRouter() public {
        address impl = address(new EnsoKeeperSwapModule(address(dataProvider)));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeCall(EnsoKeeperSwapModule.initialize, (address(roleRegistry), address(ensoRouter), keeper)));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeCall(EnsoKeeperSwapModule.initialize, (address(roleRegistry), address(0), address(policy))));
    }

    function test_setEnsoRouter_onlyAdminTimelockAndNonZero() public {
        address newRouter = makeAddr("newEnsoRouter");
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.setEnsoRouter(newRouter);

        vm.startPrank(moduleAdmin);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        module.setEnsoRouter(address(0));
        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.EnsoRouterSet(address(ensoRouter), newRouter);
        module.setEnsoRouter(newRouter);
        vm.stopPrank();
        assertEq(module.getEnsoRouter(), newRouter);
    }

    // ---- Request ----

    function test_requestSwap_storesOrderEmitsAndPlacesHold() public {
        SwapOrder memory order = _order();
        bytes32 id = _swapId(order, safe.nonce());
        (address[] memory signers, bytes[] memory signatures) = _signRequest(order);

        assertTrue(module.canRequestSwap(address(safe), address(usdc)));
        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.SwapRequested(address(safe), id, order.srcToken, order.srcAmount, order.dstToken, order.minOut, order.deadline);
        module.requestSwap(address(safe), order, signers, signatures);

        EnsoKeeperSwapModule.StoredSwap memory stored = module.getSwap(address(safe));
        assertEq(stored.swapId, id);
        assertEq(stored.router, address(ensoRouter));
        assertEq(abi.encode(stored.order), abi.encode(order));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));
        assertEq(cashModule.getPendingWithdrawalAmount(address(safe), address(usdc)), SRC_AMOUNT);
    }

    function test_requestSwap_oneActiveOrderPerSafe() public {
        SwapOrder memory order = _order();
        _request(order);
        (address[] memory signers, bytes[] memory signatures) = _signRequest(order);
        vm.expectRevert(EnsoKeeperSwapModule.OrderAlreadyActive.selector);
        module.requestSwap(address(safe), order, signers, signatures);
    }

    function test_requestSwap_rejectsOrdersOutsideTheSameChainSafeToSafeShape() public {
        address[] memory signers = new address[](0);
        bytes[] memory signatures = new bytes[](0);

        SwapOrder memory order = _order();
        order.dstChainId = block.chainid + 1;
        _expectRequestRevert(order, signers, signatures, ModuleBase.InvalidInput.selector);

        order = _order();
        order.recipient = keeper;
        _expectRequestRevert(order, signers, signatures, ModuleBase.InvalidInput.selector);

        order = _order();
        order.dstToken = order.srcToken;
        _expectRequestRevert(order, signers, signatures, ModuleBase.InvalidInput.selector);

        order = _order();
        order.dstToken = module.ETH();
        _expectRequestRevert(order, signers, signatures, ModuleBase.InvalidInput.selector);

        order = _order();
        order.srcToken = module.ETH();
        _expectRequestRevert(order, signers, signatures, ModuleBase.InvalidInput.selector);

        order = _order();
        order.minOut = 0;
        _expectRequestRevert(order, signers, signatures, ModuleBase.InvalidInput.selector);

        // An input that needs no solvency hold belongs to the legacy module.
        order = _order();
        order.srcToken = address(new MockERC20("Not held", "NH", 18));
        assertFalse(module.canRequestSwap(address(safe), order.srcToken));
        _expectRequestRevert(order, signers, signatures, ModuleBase.InvalidInput.selector);

        order = _order();
        (uint64 withdrawalDelay,,) = cashModule.getDelays();
        order.deadline = block.timestamp + withdrawalDelay;
        _expectRequestRevert(order, signers, signatures, EnsoKeeperSwapModule.DeadlineBeforeWithdrawalDelay.selector);
    }

    function test_requestSwap_unsupportedInputTakesNoNonceAndNoHold() public {
        EnsoKeeperSwapModule other = _deployModule(address(new StubSwapPolicy(address(ensoRouter), address(dst))));
        address[] memory mods = new address[](1);
        mods[0] = address(other);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;
        vm.startPrank(owner);
        dataProvider.configureModules(mods, shouldWhitelist);
        cashModule.configureModulesCanRequestWithdraw(mods, shouldWhitelist);
        vm.stopPrank();

        uint256 nonce = safe.nonce();
        assertFalse(other.canRequestSwap(address(safe), address(usdc)));
        vm.expectRevert(EnsoKeeperSwapModule.UnsupportedInput.selector);
        other.requestSwap(address(safe), _order(), new address[](0), new bytes[](0));
        assertEq(safe.nonce(), nonce);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_requestSwap_rejectsSignatureOverAnotherPrefixOrRouter() public {
        SwapOrder memory order = _order();
        (address[] memory signers, bytes[] memory signatures) = _twoSig(_requestDigest(keccak256("EnsoSwapModule.requestFreshSwap"), order, address(ensoRouter)));
        vm.expectRevert(EnsoKeeperSwapModule.InvalidSignatures.selector);
        module.requestSwap(address(safe), order, signers, signatures);

        (signers, signatures) = _twoSig(_requestDigest(keccak256("EnsoKeeperSwapModule.requestSwap"), order, keeper));
        vm.expectRevert(EnsoKeeperSwapModule.InvalidSignatures.selector);
        module.requestSwap(address(safe), order, signers, signatures);
    }

    // ---- Execute ----

    function test_executeSwap_onlyKeeperAfterDelayWithMatchingId() public {
        SwapOrder memory order = _order();
        bytes32 id = _request(order);
        uint256 paid = MIN_OUT + 5;
        bytes memory route = _route(SRC_AMOUNT, address(executor), paid);

        vm.expectRevert(EnsoKeeperSwapModule.UnauthorizedKeeper.selector);
        module.executeSwap(address(safe), id, route, MIN_OUT);

        vm.startPrank(keeper);
        vm.expectRevert(EnsoKeeperSwapModule.WithdrawalDelayNotElapsed.selector);
        module.executeSwap(address(safe), id, route, MIN_OUT);
        _warpPastDelay();
        vm.expectRevert(EnsoKeeperSwapModule.UnexpectedSwapId.selector);
        module.executeSwap(address(safe), bytes32(0), route, MIN_OUT);
        vm.expectRevert(EnsoKeeperSwapModule.EmptySwapData.selector);
        module.executeSwap(address(safe), id, "", MIN_OUT);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        module.executeSwap(address(safe), id, route, 0);
        vm.expectRevert(EnsoKeeperSwapModule.InsufficientOutputAmount.selector);
        module.executeSwap(address(safe), id, route, paid + 1);

        _expectSingleBatch(route);
        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.SwapExecuted(address(safe), id, address(dst), paid);
        assertEq(module.executeSwap(address(safe), id, route, paid), paid);

        vm.expectRevert(EnsoKeeperSwapModule.NoActiveOrder.selector);
        module.executeSwap(address(safe), id, route, paid);
        vm.stopPrank();

        assertEq(ensoRouter.lastCaller(), address(executor));
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
        assertEq(usdc.allowance(address(executor), address(ensoRouter)), 0);
        assertEq(usdc.balanceOf(address(executor)), 0);
        assertEq(dst.balanceOf(address(executor)), 0);
        assertEq(dst.balanceOf(address(safe)), paid);
        assertEq(usdc.balanceOf(address(safe)), 0);
        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_executeSwap_doesNotCountTokensSentStraightToTheSafe() public {
        SwapOrder memory order = _order();
        bytes32 id = _request(order);
        _warpPastDelay();
        // The stub policy rejects this route, so approve it by hand to reach the output measurement.
        bytes memory route = _route(SRC_AMOUNT, address(safe), MIN_OUT);
        _mockPolicyApproval(order, route, MIN_OUT);

        vm.prank(keeper);
        vm.expectRevert(EnsoKeeperSwapModule.InsufficientOutputAmount.selector);
        module.executeSwap(address(safe), id, route, MIN_OUT);
        assertEq(dst.balanceOf(address(safe)), 0);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(module.getSwap(address(safe)).swapId, id);
    }

    function test_executeSwap_leavesExistingExecutorBalancesAlone() public {
        SwapOrder memory order = _order();
        bytes32 id = _request(order);
        _warpPastDelay();
        dst.mint(address(executor), 7);
        deal(address(usdc), address(executor), 3);

        vm.prank(keeper);
        assertEq(module.executeSwap(address(safe), id, _route(SRC_AMOUNT, address(executor), MIN_OUT), MIN_OUT), MIN_OUT);
        assertEq(dst.balanceOf(address(safe)), MIN_OUT);
        assertEq(dst.balanceOf(address(executor)), 7);
        assertEq(usdc.balanceOf(address(executor)), 3);
    }

    function test_executeSwap_revertsWhenTheRouteLeavesInputOnTheExecutor() public {
        SwapOrder memory order = _order();
        bytes32 id = _request(order);
        _warpPastDelay();
        bytes memory route = _route(SRC_AMOUNT - 1, address(executor), MIN_OUT);
        _mockPolicyApproval(order, route, MIN_OUT);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(EtherFiSafeErrors.CallFailed.selector, 1));
        module.executeSwap(address(safe), id, route, MIN_OUT);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(module.getSwap(address(safe)).swapId, id);
    }

    function test_executeSwap_rejectsRoutesTheStubPolicyDoesNotRecognise() public {
        SwapOrder memory order = _order();
        bytes32 id = _request(order);
        _warpPastDelay();
        bytes memory route = _route(SRC_AMOUNT, address(executor), MIN_OUT);
        MockERC20 other = new MockERC20("Other", "OTHER", 18);

        vm.startPrank(keeper);
        _expectUnverified(id, bytes.concat(route, hex"00"));
        _expectUnverified(id, _route(SRC_AMOUNT - 1, address(executor), MIN_OUT));
        _expectUnverified(id, _route(SRC_AMOUNT, address(safe), MIN_OUT));
        _expectUnverified(id, abi.encodeCall(EnsoRouterStub.swapTo, (address(other), SRC_AMOUNT, address(dst), address(executor), MIN_OUT)));

        // An approved route that pays less than the signed minimum still fails.
        vm.expectRevert(EnsoKeeperSwapModule.InsufficientOutputAmount.selector);
        module.executeSwap(address(safe), id, _route(SRC_AMOUNT, address(executor), MIN_OUT - 1), MIN_OUT - 1);
        vm.stopPrank();

        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(ensoRouter.callCount(), 0);
        assertEq(module.getSwap(address(safe)).swapId, id);
    }

    function test_executeSwap_treatsPolicyRevertAndMalformedReplyAsRejection() public {
        bytes32 id = _request(_order());
        _warpPastDelay();
        bytes memory route = _route(SRC_AMOUNT, address(executor), MIN_OUT);
        bytes memory selector = abi.encodePacked(ISwapRoutePolicy.validate.selector);

        vm.startPrank(keeper);
        vm.mockCallRevert(address(policy), selector, "policy reverted");
        _expectUnverified(id, route);
        vm.clearMockedCalls();
        vm.mockCall(address(policy), selector, hex"01");
        _expectUnverified(id, route);
        vm.stopPrank();
        assertEq(module.getSwap(address(safe)).swapId, id);
        assertEq(ensoRouter.callCount(), 0);
    }

    function test_executeSwap_rechecksInputSupport() public {
        bytes32 id = _request(_order());
        _warpPastDelay();
        vm.mockCall(address(policy), abi.encodeCall(ISwapRoutePolicy.supportsInput, (address(usdc))), abi.encode(false));
        vm.prank(keeper);
        vm.expectRevert(EnsoKeeperSwapModule.UnsupportedInput.selector);
        module.executeSwap(address(safe), id, _route(SRC_AMOUNT, address(executor), MIN_OUT), MIN_OUT);
        assertEq(module.getSwap(address(safe)).swapId, id);
    }

    function test_executeSwap_failsClosedWhenThePolicyCodeChanges() public {
        bytes32 id = _request(_order());
        _warpPastDelay();
        vm.etch(address(policy), hex"00");

        vm.expectRevert(EnsoKeeperSwapModule.PolicyCodeChanged.selector);
        module.canRequestSwap(address(safe), address(usdc));
        vm.prank(keeper);
        vm.expectRevert(EnsoKeeperSwapModule.PolicyCodeChanged.selector);
        module.executeSwap(address(safe), id, _route(SRC_AMOUNT, address(executor), MIN_OUT), MIN_OUT);
        assertEq(module.getSwap(address(safe)).swapId, id);
        assertEq(ensoRouter.callCount(), 0);
    }

    function test_executeSwap_usesTheRouterPinnedAtRequest() public {
        bytes32 id = _request(_order());
        vm.prank(moduleAdmin);
        module.setEnsoRouter(makeAddr("newEnsoRouter"));
        _warpPastDelay();

        vm.prank(keeper);
        module.executeSwap(address(safe), id, _route(SRC_AMOUNT, address(executor), MIN_OUT), MIN_OUT);
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
    }

    // ---- Cancel ----

    function test_cancelSwap_needsOwnerSignaturesAndReleasesTheHold() public {
        bytes32 id = _request(_order());

        (address[] memory signers, bytes[] memory signatures) = _twoSig(keccak256("not the cancel digest"));
        vm.expectRevert(EnsoKeeperSwapModule.InvalidSignatures.selector);
        module.cancelSwap(address(safe), signers, signatures);

        (signers, signatures) = _signCancel();
        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.SwapCancelled(address(safe), id);
        module.cancelSwap(address(safe), signers, signatures);

        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));

        (signers, signatures) = _signCancel();
        vm.expectRevert(EnsoKeeperSwapModule.NoActiveOrder.selector);
        module.cancelSwap(address(safe), signers, signatures);
    }

    function test_cancelExpiredSwap_onlyAfterDeadlineAndReleasesTheHold() public {
        SwapOrder memory order = _order();
        bytes32 id = _request(order);
        vm.expectRevert(EnsoKeeperSwapModule.OrderNotExpired.selector);
        module.cancelExpiredSwap(address(safe));

        vm.warp(order.deadline + 1);
        vm.prank(keeper);
        vm.expectRevert(EnsoKeeperSwapModule.OrderExpired.selector);
        module.executeSwap(address(safe), id, _route(SRC_AMOUNT, address(executor), MIN_OUT), MIN_OUT);

        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.SwapCancelled(address(safe), id);
        module.cancelExpiredSwap(address(safe));
        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_cancelSwap_clearsAnOrderWhoseHoldCashModuleDroppedWithoutCallback() public {
        bytes32 id = _request(_order());
        address withdrawRecipient = _dropHoldWithoutCallback();
        assertEq(module.getSwap(address(safe)).swapId, id);

        _warpPastDelay();
        vm.prank(keeper);
        vm.expectRevert(EnsoKeeperSwapModule.WithdrawalHoldMissing.selector);
        module.executeSwap(address(safe), id, _route(SRC_AMOUNT, address(executor), MIN_OUT), MIN_OUT);

        (address[] memory signers, bytes[] memory signatures) = _signCancel();
        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.SwapCancelled(address(safe), id);
        module.cancelSwap(address(safe), signers, signatures);

        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
        // The owners' own withdrawal request is untouched.
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, withdrawRecipient);
    }

    function test_cancelExpiredSwap_clearsAnOrderWhoseHoldCashModuleDroppedWithoutCallback() public {
        SwapOrder memory order = _order();
        bytes32 id = _request(order);
        address withdrawRecipient = _dropHoldWithoutCallback();

        vm.warp(order.deadline + 1);
        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.SwapCancelled(address(safe), id);
        module.cancelExpiredSwap(address(safe));

        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, withdrawRecipient);
    }

    function test_cancelBridgeByCashModule_onlyCashModuleClearsTheOrder() public {
        bytes32 id = _request(_order());
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        module.cancelBridgeByCashModule(address(safe));

        vm.startPrank(address(cashModule));
        vm.expectEmit(address(module));
        emit EnsoKeeperSwapModule.SwapCancelled(address(safe), id);
        module.cancelBridgeByCashModule(address(safe));
        // A second call finds nothing and does nothing.
        module.cancelBridgeByCashModule(address(safe));
        vm.stopPrank();
        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
    }

    // ---- Executor ----

    function test_executor_authorizationCannotBeStolenChangedOrReplayed() public {
        // One external call, so the transient authorization survives under isolated test mode.
        this.exerciseAuthorization();
    }

    function exerciseAuthorization() external {
        bytes memory route = _route(SRC_AMOUNT, address(executor), MIN_OUT);
        bytes32 callHash = keccak256(abi.encodeCall(EnsoRouteExecutor.execute, (address(ensoRouter), usdc, SRC_AMOUNT, 0, dst, route)));
        deal(address(usdc), address(executor), SRC_AMOUNT);

        vm.expectRevert(EnsoRouteExecutor.Unauthorized.selector);
        executor.authorize(address(safe), callHash);
        vm.prank(address(module));
        executor.authorize(address(safe), callHash);
        vm.expectRevert(EnsoRouteExecutor.Unauthorized.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, dst, route);

        vm.startPrank(address(safe));
        vm.expectRevert(EnsoRouteExecutor.Unauthorized.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, dst, _route(SRC_AMOUNT, address(executor), 1));
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, dst, route);
        assertEq(executor.amountOut(), MIN_OUT);
        vm.expectRevert(EnsoRouteExecutor.Unauthorized.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, dst, route);
        vm.stopPrank();

        assertEq(dst.balanceOf(address(safe)), MIN_OUT);
        assertEq(usdc.allowance(address(executor), address(ensoRouter)), 0);
    }

    function test_executor_rejectsInputThatIsOneUnitShort() public {
        this.exerciseShortInput();
    }

    function exerciseShortInput() external {
        bytes memory route = _route(SRC_AMOUNT, address(executor), MIN_OUT);
        uint256 initial = 2;
        deal(address(usdc), address(executor), initial + SRC_AMOUNT - 1);
        bytes32 callHash = keccak256(abi.encodeCall(EnsoRouteExecutor.execute, (address(ensoRouter), usdc, SRC_AMOUNT, initial, dst, route)));
        vm.prank(address(module));
        executor.authorize(address(safe), callHash);

        vm.prank(address(safe));
        vm.expectRevert(EnsoRouteExecutor.IncorrectInputAmount.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, initial, dst, route);
        assertEq(ensoRouter.callCount(), 0);
    }

    // ---- Helpers ----

    function _deployModule(address routePolicy) internal returns (EnsoKeeperSwapModule) {
        address impl = address(new EnsoKeeperSwapModule(address(dataProvider)));
        return EnsoKeeperSwapModule(address(new UUPSProxy(impl, abi.encodeCall(EnsoKeeperSwapModule.initialize, (address(roleRegistry), address(ensoRouter), routePolicy)))));
    }

    function _order() internal view returns (SwapOrder memory) {
        return SwapOrder({ srcToken: address(usdc), srcAmount: SRC_AMOUNT, dstChainId: block.chainid, dstToken: address(dst), recipient: address(safe), minOut: MIN_OUT, deadline: block.timestamp + 1 hours });
    }

    function _route(uint256 srcAmount, address receiver, uint256 dstAmount) internal view returns (bytes memory) {
        return abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), srcAmount, address(dst), receiver, dstAmount));
    }

    function _swapId(SwapOrder memory order, uint256 nonce) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(module), address(safe), nonce, order));
    }

    function _requestDigest(bytes32 prefix, SwapOrder memory order, address router) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(prefix, block.chainid, address(module), safe.nonce(), address(safe), abi.encode(order), router)).toEthSignedMessageHash();
    }

    function _signRequest(SwapOrder memory order) internal view returns (address[] memory, bytes[] memory) {
        return _twoSig(_requestDigest(keccak256("EnsoKeeperSwapModule.requestSwap"), order, module.getEnsoRouter()));
    }

    function _signCancel() internal view returns (address[] memory, bytes[] memory) {
        return _twoSig(keccak256(abi.encodePacked(keccak256("EnsoKeeperSwapModule.cancelSwap"), block.chainid, address(module), safe.nonce(), address(safe))).toEthSignedMessageHash());
    }

    function _twoSig(bytes32 digest) internal view returns (address[] memory, bytes[] memory) {
        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;
        bytes[] memory signatures = new bytes[](2);
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(owner1Pk, digest);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(owner2Pk, digest);
        signatures[0] = abi.encodePacked(r1, s1, v1);
        signatures[1] = abi.encodePacked(r2, s2, v2);
        return (signers, signatures);
    }

    function _request(SwapOrder memory order) internal returns (bytes32) {
        bytes32 id = _swapId(order, safe.nonce());
        (address[] memory signers, bytes[] memory signatures) = _signRequest(order);
        module.requestSwap(address(safe), order, signers, signatures);
        return id;
    }

    function _expectRequestRevert(SwapOrder memory order, address[] memory signers, bytes[] memory signatures, bytes4 selector) internal {
        vm.expectRevert(selector);
        module.requestSwap(address(safe), order, signers, signatures);
    }

    function _expectUnverified(bytes32 id, bytes memory route) internal {
        vm.expectRevert(EnsoKeeperSwapModule.UnverifiedRoute.selector);
        module.executeSwap(address(safe), id, route, MIN_OUT);
    }

    function _expectSingleBatch(bytes memory route) internal {
        address[] memory to = new address[](2);
        to[0] = address(usdc);
        to[1] = address(executor);
        bytes[] memory data = new bytes[](2);
        data[0] = abi.encodeCall(IERC20.transfer, (address(executor), SRC_AMOUNT));
        data[1] = abi.encodeCall(EnsoRouteExecutor.execute, (address(ensoRouter), usdc, SRC_AMOUNT, 0, dst, route));
        vm.expectCall(address(safe), abi.encodeCall(IEtherFiSafe.execTransactionFromModule, (to, new uint256[](2), data)), 1);
    }

    /// @dev Makes the policy approve `route` whatever it contains, to reach the checks behind the policy.
    function _mockPolicyApproval(SwapOrder memory order, bytes memory route, uint256 keeperMinOut) internal {
        bytes32 approval = keccak256(abi.encode(block.chainid, address(module), address(safe), address(executor), address(ensoRouter), order, route, keeperMinOut));
        vm.mockCall(address(policy), abi.encodeCall(ISwapRoutePolicy.validate, (address(safe), address(executor), address(ensoRouter), order, route, keeperMinOut)), abi.encode(approval));
    }

    /// @dev Removes the module from CashModule's withdraw whitelist, then has the owners request their own
    ///      withdrawal. CashModule replaces the module's hold and skips the cancel callback.
    function _dropHoldWithoutCallback() internal returns (address) {
        address[] memory mods = new address[](1);
        mods[0] = address(module);
        vm.prank(owner);
        cashModule.configureModulesCanRequestWithdraw(mods, new bool[](1));

        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = SRC_AMOUNT;
        address withdrawRecipient = makeAddr("withdrawRecipient");
        bytes32 digest = keccak256(abi.encodePacked(CashVerificationLib.REQUEST_WITHDRAWAL_METHOD, block.chainid, address(safe), safe.nonce(), abi.encode(tokens, amounts, withdrawRecipient))).toEthSignedMessageHash();
        (address[] memory signers, bytes[] memory signatures) = _twoSig(digest);
        cashModule.requestWithdrawal(address(safe), tokens, amounts, withdrawRecipient, signers, signatures);
        return withdrawRecipient;
    }

    function _warpPastDelay() internal {
        (uint64 withdrawalDelay,,) = cashModule.getDelays();
        vm.warp(block.timestamp + withdrawalDelay + 1);
    }
}

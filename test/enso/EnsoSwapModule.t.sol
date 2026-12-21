// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { Vm } from "forge-std/Vm.sol";
import { CREATE3 } from "solady/utils/CREATE3.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { FreshSwapLib, IFreshSwapPolicy } from "../../src/enso/FreshSwapLib.sol";
import { EnsoSwapExecutor } from "../../src/enso/EnsoSwapExecutor.sol";
import { EnsoSwapModule } from "../../src/enso/EnsoSwapModule.sol";
import { ICashModule, Mode, SafeData } from "../../src/interfaces/ICashModule.sol";
import { IEtherFiSafe } from "../../src/interfaces/IEtherFiSafe.sol";
import { IDebtManager } from "../../src/interfaces/IDebtManager.sol";
import { ILendGateway } from "../../src/interfaces/ILendGateway.sol";
import { CashVerificationLib } from "../../src/libraries/CashVerificationLib.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";
import { SafeTestSetup } from "../safe/SafeTestSetup.t.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";

/// @dev Mock Enso Router for the forward-calldata path: when called with the encoded
///      `swap(token, amount)`, it pulls `amount` of `token` from the caller (the safe),
///      recording the pull so the test can assert the approve->call->reset flow.
contract EnsoRouterStub {
    address public lastCaller;
    uint256 public pulled;
    uint256 public callCount;
    uint256 public lastValue;

    function swap(address token, uint256 amount) external payable {
        lastCaller = msg.sender;
        IERC20(token).transferFrom(msg.sender, address(this), amount);
        pulled = amount;
        lastValue = msg.value;
        callCount++;
    }

    function swapTo(address srcToken, uint256 srcAmount, address dstToken, address recipient, uint256 dstAmount) external {
        lastCaller = msg.sender;
        IERC20(srcToken).transferFrom(msg.sender, address(this), srcAmount);
        IERC20(dstToken).transfer(recipient, dstAmount);
        pulled = srcAmount;
        callCount++;
    }

    function swapToNative(address srcToken, uint256 srcAmount, address payable recipient, uint256 dstAmount) external {
        lastCaller = msg.sender;
        IERC20(srcToken).transferFrom(msg.sender, address(this), srcAmount);
        (bool success,) = recipient.call{ value: dstAmount }("");
        require(success, "native transfer failed");
        pulled = srcAmount;
        callCount++;
    }

    receive() external payable { }
}

/// @dev Test-only validator for the router stub's single fixed-format swapTo call.
contract StubSwapPolicy is IFreshSwapPolicy {
    address immutable router;

    address immutable allowedInput;

    function supportsInput(address token) external view returns (bool) {
        return token == allowedInput;
    }

    constructor(address stub, address token) {
        allowedInput = token;
        router = stub;
    }

    function validate(address safe, address executor, EnsoSwapModule.StoredSwap calldata swap, uint256 freshMinOut) external view returns (bytes32) {
        if (swap.target != router || swap.swapData.length != 164 || bytes4(swap.swapData[:4]) != EnsoRouterStub.swapTo.selector) return 0;
        (address input, uint256 amount, address output, address receiver,) = abi.decode(swap.swapData[4:], (address, uint256, address, address, uint256));
        if (input != swap.order.srcToken || amount != swap.order.srcAmount || output != swap.order.dstToken || receiver != safe) return 0;
        return keccak256(abi.encode(block.chainid, msg.sender, safe, executor, swap, freshMinOut));
    }
}

/// @dev Pre-upgrade layout and ABI. Only used to seed an existing held order through the proxy.
contract LegacyEnsoStorage is UpgradeableProxy {
    struct LegacySwap {
        EnsoSwapModule.Order order;
        bytes swapData;
        bytes32 swapId;
        address target;
        uint256 nativeFee;
        bool hasWithdrawalHold;
    }

    struct Layout {
        mapping(address => LegacySwap) swaps;
        address ensoRouter;
    }

    function _layout() private pure returns (Layout storage $) {
        assembly {
            $.slot := 0x5a12820f7ccffa3b7965b81854504b7b9081737c3d6393e92a0a755ce6314400
        }
    }

    function seed(ICashModule cash, address safe, LegacySwap calldata swap) external {
        _layout().swaps[safe] = swap;
        cash.requestWithdrawalByModule(safe, swap.order.srcToken, swap.order.srcAmount);
    }

    function getSwap(address safe) external view returns (LegacySwap memory) {
        return _layout().swaps[safe];
    }
}

contract EnsoSwapModuleHarness is EnsoSwapModule {
    constructor(address _etherFiDataProvider, address _tradingSafeFactory) EnsoSwapModule(_etherFiDataProvider, _tradingSafeFactory) { }

    function exposed_validateRecipient(address safe, address recipient) external view {
        _validateRecipient(safe, recipient);
    }
}

contract EnsoSwapModuleTest is SafeTestSetup {
    using MessageHashUtils for bytes32;

    EnsoSwapModule internal module;
    EnsoRouterStub internal ensoRouter;
    address internal keeper = makeAddr("keeper");
    address internal moduleAdmin = makeAddr("moduleAdmin");
    address internal recipient = makeAddr("recipient");
    address internal tradingSafeFactory = makeAddr("tradingSafeFactory");

    uint256 internal constant DST_CHAIN = 1;
    uint256 internal constant SRC_AMOUNT = 1000e6;
    uint256 internal constant MIN_OUT = 990_000_000_000_000;
    uint256 internal constant NATIVE_FEE = 0.001 ether;
    address internal constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    function setUp() public override {
        super.setUp();

        recipient = CREATE3.predictDeterministicAddress(keccak256(abi.encode("TradingSafe", address(safe))), tradingSafeFactory);
        ensoRouter = new EnsoRouterStub();
        address moduleImpl = address(new EnsoSwapModule(address(dataProvider), tradingSafeFactory));
        module = EnsoSwapModule(address(new UUPSProxy(moduleImpl, abi.encodeWithSelector(EnsoSwapModule.initialize.selector, address(roleRegistry), address(ensoRouter)))));

        address[] memory mods = new address[](1);
        mods[0] = address(module);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;

        vm.startPrank(owner);
        dataProvider.configureModules(mods, shouldWhitelist);
        cashModule.configureModulesCanRequestWithdraw(mods, shouldWhitelist);

        roleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), moduleAdmin);
        vm.stopPrank();

        bytes[] memory setupData = new bytes[](1);
        _configureModules(mods, shouldWhitelist, setupData);

        deal(address(usdc), address(safe), SRC_AMOUNT);
    }

    function _enableFresh() internal {
        StubSwapPolicy policy = new StubSwapPolicy(address(ensoRouter), address(usdc));
        vm.prank(moduleAdmin);
        module.initializeFreshSwapExecutor(address(policy));
        vm.prank(owner);
        roleRegistry.grantRole(keccak256("ENSO_SWAP_EXECUTOR_ROLE"), keeper);
    }

    function _freshOrder() internal returns (EnsoSwapModule.Order memory order) {
        order = _baseOrder();
        order.dstChainId = block.chainid;
        order.recipient = address(safe);
        MockERC20 dst = new MockERC20("Output", "OUT", 18);
        dst.mint(address(ensoRouter), MIN_OUT * 2);
        order.dstToken = address(dst);
    }

    function _requestFresh(EnsoSwapModule.Order memory order) internal returns (bytes32 id, bytes memory route) {
        _enableFresh();
        bytes32 digest = keccak256(abi.encodePacked(keccak256("EnsoSwapModule.requestFreshSwap"), block.chainid, address(module), safe.nonce(), address(safe), abi.encode(order), module.getEnsoRouter(), uint256(0))).toEthSignedMessageHash();
        (address[] memory signers, bytes[] memory signatures) = _twoSig(digest);
        id = _expectedSwapId(order, safe.nonce());
        module.requestFreshSwap(address(safe), order, 0, signers, signatures);
        route = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, order.dstToken, address(safe), MIN_OUT));
    }

    function test_freshSwap_authorizationCannotBeStolenChangedOrReplayed() public {
        _enableFresh();
        // Keep authorization and execution in one transaction under Foundry's isolated test mode.
        this.exerciseAuthorization();
    }

    function exerciseAuthorization() external {
        EnsoSwapExecutor executor = module.freshSwapExecutor();
        bytes memory route = _swapData(SRC_AMOUNT);
        bytes32 callHash = keccak256(abi.encodeCall(EnsoSwapExecutor.execute, (address(ensoRouter), usdc, SRC_AMOUNT, 0, route)));
        deal(address(usdc), address(executor), SRC_AMOUNT);
        vm.expectRevert(EnsoSwapExecutor.Unauthorized.selector);
        executor.authorize(address(this), 0, callHash);
        vm.prank(address(module));
        executor.authorize(address(safe), 0, callHash);
        vm.expectRevert(EnsoSwapExecutor.Unauthorized.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, route);

        vm.startPrank(address(safe));
        vm.expectRevert(EnsoSwapExecutor.Unauthorized.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, _swapData(1));
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, route);
        vm.expectRevert(EnsoSwapExecutor.Unauthorized.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, 0, route);
        vm.stopPrank();
        assertEq(usdc.allowance(address(executor), address(ensoRouter)), 0);
    }

    function _expectSingleBatch(bytes memory route) internal {
        address executor = address(module.freshSwapExecutor());
        address[] memory to = new address[](2);
        to[0] = address(usdc);
        to[1] = executor;
        bytes[] memory data = new bytes[](2);
        data[0] = abi.encodeCall(IERC20.transfer, (executor, SRC_AMOUNT));
        data[1] = abi.encodeCall(EnsoSwapExecutor.execute, (address(ensoRouter), usdc, SRC_AMOUNT, 0, route));
        vm.expectCall(address(safe), abi.encodeCall(IEtherFiSafe.execTransactionFromModule, (to, new uint256[](2), data)));
    }

    function test_freshSwap_failsClosedWithoutPolicyOrWhenCodeChanges() public {
        vm.prank(moduleAdmin);
        vm.expectRevert(EnsoSwapModule.MissingConfig.selector);
        module.initializeFreshSwapExecutor(address(0));
        vm.prank(moduleAdmin);
        vm.expectRevert(EnsoSwapModule.MissingConfig.selector);
        module.initializeFreshSwapExecutor(keeper);
        (bytes32 id, bytes memory route) = _requestFresh(_freshOrder());
        _warpPastDelay();
        address policy = module.freshSwapExecutor().policy();
        vm.etch(policy, hex"00");
        vm.expectRevert(EnsoSwapModule.MissingConfig.selector);
        module.freshSwapEligible(address(safe), address(usdc));
        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.MissingConfig.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        assertEq(module.getSwap(address(safe)).swapId, id);
        assertEq(ensoRouter.callCount(), 0);
    }

    function test_freshSwap_unsupportedInputNeverTakesHoldOrNonce() public {
        EnsoSwapModule.Order memory order = _freshOrder();
        StubSwapPolicy policy = new StubSwapPolicy(address(ensoRouter), order.dstToken);
        vm.prank(moduleAdmin);
        module.initializeFreshSwapExecutor(address(policy));
        uint256 nonce = safe.nonce();
        assertFalse(module.freshSwapEligible(address(safe), order.srcToken));
        vm.expectRevert(FreshSwapLib.UnsupportedFreshInput.selector);
        module.requestFreshSwap(address(safe), order, 0, new address[](0), new bytes[](0));
        assertEq(safe.nonce(), nonce);
        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
    }

    function test_freshSwap_rechecksCompatibilityBeforeExecution() public {
        (bytes32 id, bytes memory route) = _requestFresh(_freshOrder());
        _warpPastDelay();
        vm.mockCall(module.freshSwapExecutor().policy(), abi.encodeCall(IFreshSwapPolicy.supportsInput, (address(usdc))), abi.encode(false));
        vm.prank(keeper);
        vm.expectRevert(FreshSwapLib.UnsupportedFreshInput.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        assertEq(module.getSwap(address(safe)).swapId, id);
        assertEq(ensoRouter.callCount(), 0);
    }

    function test_freshSwap_rejectsOneUnitRoundingEvenWithExistingDust() public {
        _enableFresh();
        this.exerciseRounding();
    }

    function exerciseRounding() external {
        EnsoSwapExecutor executor = module.freshSwapExecutor();
        bytes memory route = _swapData(SRC_AMOUNT);
        uint256 initial = 2;
        deal(address(usdc), address(executor), initial + SRC_AMOUNT - 1);
        bytes32 callHash = keccak256(abi.encodeCall(EnsoSwapExecutor.execute, (address(ensoRouter), usdc, SRC_AMOUNT, initial, route)));
        vm.prank(address(module));
        executor.authorize(address(safe), 0, callHash);
        vm.prank(address(safe));
        vm.expectRevert(EnsoSwapExecutor.IncorrectInputAmount.selector);
        executor.execute(address(ensoRouter), usdc, SRC_AMOUNT, initial, route);
        assertEq(ensoRouter.callCount(), 0);
    }

    function test_freshSwap_normalizesPolicyRevertAndMalformedReply() public {
        (bytes32 id, bytes memory route) = _requestFresh(_freshOrder());
        _warpPastDelay();
        address policy = module.freshSwapExecutor().policy();
        bytes memory selector = abi.encodePacked(IFreshSwapPolicy.validate.selector);
        vm.mockCallRevert(policy, selector, abi.encodeWithSelector(FreshSwapLib.MissingConfig.selector));
        vm.prank(keeper);
        vm.expectRevert(FreshSwapLib.UnverifiedRoute.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        vm.clearMockedCalls();
        vm.mockCall(policy, selector, hex"01");
        vm.prank(keeper);
        vm.expectRevert(FreshSwapLib.UnverifiedRoute.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        assertEq(module.getSwap(address(safe)).swapId, id);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(ensoRouter.callCount(), 0);
    }

    function test_freshSwap_rejectsUnverifiedRouteBeforeFunding() public {
        (bytes32 id, bytes memory route) = _requestFresh(_freshOrder());
        _warpPastDelay();
        vm.prank(keeper);
        vm.expectRevert(FreshSwapLib.UnverifiedRoute.selector);
        module.executeFreshSwap(address(safe), id, bytes.concat(route, hex"00"), MIN_OUT);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(ensoRouter.callCount(), 0);
        assertEq(module.getSwap(address(safe)).swapId, id);
    }

    function test_freshSwap_onlyKeeperAfterDelayWithMatchingId() public {
        EnsoSwapModule.Order memory order = _freshOrder();
        vm.expectRevert(EnsoSwapModule.MissingConfig.selector);
        module.freshSwapEligible(address(safe), address(usdc));
        (bytes32 id, bytes memory route) = _requestFresh(order);
        assertTrue(module.freshSwapEligible(address(safe), address(usdc)));
        EnsoSwapModule.StoredSwap memory stored = module.getSwap(address(safe));
        assertEq(stored.swapData.length, 0);
        assertEq(stored.mode, 1);
        assertTrue(stored.hasWithdrawalHold);

        vm.expectRevert(EnsoSwapModule.WrongSwapMode.selector);
        module.executeSwap(address(safe));
        vm.expectRevert(EnsoSwapModule.UnauthorizedExecutor.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);

        vm.startPrank(keeper);
        vm.expectRevert(EnsoSwapModule.WithdrawalDelayNotElapsed.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        _warpPastDelay();
        vm.expectRevert(EnsoSwapModule.UnexpectedSwapId.selector);
        module.executeFreshSwap(address(safe), bytes32(0), route, MIN_OUT);
        vm.expectRevert(EnsoSwapModule.InsufficientOutputAmount.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT + 1);
        _expectSingleBatch(route);
        assertEq(module.executeFreshSwap(address(safe), id, route, MIN_OUT), MIN_OUT);
        vm.stopPrank();

        assertEq(ensoRouter.lastCaller(), address(module.freshSwapExecutor()));
        assertEq(usdc.allowance(address(module.freshSwapExecutor()), address(ensoRouter)), 0);
        assertEq(IERC20(order.dstToken).balanceOf(address(safe)), MIN_OUT);
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
    }

    function test_freshSwap_rejectsOtherInputPartialSpendAndSignedFloorViolation() public {
        EnsoSwapModule.Order memory order = _freshOrder();
        (bytes32 id,) = _requestFresh(order);
        _warpPastDelay();
        MockERC20 other = new MockERC20("Other", "OTHER", 18);
        other.mint(address(safe), SRC_AMOUNT);
        vm.prank(address(safe));
        other.approve(address(ensoRouter), SRC_AMOUNT);

        vm.startPrank(keeper);
        bytes memory route = abi.encodeCall(EnsoRouterStub.swapTo, (address(other), SRC_AMOUNT, order.dstToken, address(safe), MIN_OUT));
        vm.expectRevert(FreshSwapLib.UnverifiedRoute.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        route = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT - 1, order.dstToken, address(safe), MIN_OUT));
        vm.expectRevert(FreshSwapLib.UnverifiedRoute.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        route = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, order.dstToken, address(safe), MIN_OUT - 1));
        vm.expectRevert(EnsoSwapModule.InsufficientOutputAmount.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT - 1);
        vm.stopPrank();
        assertEq(other.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(module.getSwap(address(safe)).swapId, id);
    }

    function test_freshSwap_rejectsNonzeroFeeEvenWhenSigned() public {
        _enableFresh();
        EnsoSwapModule.Order memory order = _freshOrder();
        order.dstToken = NATIVE_TOKEN;
        bytes32 digest = keccak256(abi.encodePacked(keccak256("EnsoSwapModule.requestFreshSwap"), block.chainid, address(module), safe.nonce(), address(safe), abi.encode(order), module.getEnsoRouter(), NATIVE_FEE)).toEthSignedMessageHash();
        (address[] memory signers, bytes[] memory signatures) = _twoSig(digest);
        vm.expectRevert(EnsoSwapModule.InvalidNativeFee.selector);
        module.requestFreshSwap(address(safe), order, NATIVE_FEE, signers, signatures);
        vm.expectRevert(EnsoSwapModule.InvalidSignatures.selector);
        module.requestFreshSwap(address(safe), order, 0, signers, signatures);
    }

    function test_freshSwap_rejectsUnexpectedExecutionValueAndPinsRouter() public {
        EnsoSwapModule.Order memory order = _freshOrder();
        (bytes32 id, bytes memory route) = _requestFresh(order);
        vm.prank(moduleAdmin);
        module.setEnsoRouter(address(0x1234));
        _warpPastDelay();
        deal(keeper, NATIVE_FEE);
        vm.startPrank(keeper);
        vm.expectRevert(EnsoSwapModule.InvalidNativeFee.selector);
        module.executeFreshSwap{ value: NATIVE_FEE }(address(safe), id, route, MIN_OUT);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        vm.stopPrank();
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
    }

    function test_freshSwap_expiryReleasesHold() public {
        EnsoSwapModule.Order memory order = _freshOrder();
        (bytes32 id, bytes memory route) = _requestFresh(order);
        vm.warp(order.deadline + 1);
        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.OrderExpired.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        module.cancelExpiredSwap(address(safe));
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_freshSwap_upgradesHeldLegacyOrderWithoutChangingRouteOrLegacyDecoder() public {
        LegacyEnsoStorage legacy = new LegacyEnsoStorage();
        EnsoSwapModule upgraded = new EnsoSwapModule(address(dataProvider), tradingSafeFactory);
        vm.prank(owner);
        module.upgradeToAndCall(address(legacy), "");

        EnsoSwapModule.Order memory order = _baseOrder();
        bytes32 id = _expectedSwapId(order, safe.nonce());
        bytes memory route = _swapData(SRC_AMOUNT);
        LegacyEnsoStorage proxy = LegacyEnsoStorage(address(module));
        proxy.seed(ICashModule(address(cashModule)), address(safe), LegacyEnsoStorage.LegacySwap(order, route, id, address(ensoRouter), 0, true));

        vm.prank(owner);
        proxy.upgradeToAndCall(address(upgraded), "");
        _enableFresh();
        LegacyEnsoStorage.LegacySwap memory decoded = proxy.getSwap(address(safe));
        assertEq(decoded.swapId, id);
        assertEq(decoded.swapData, route);
        assertEq(decoded.target, address(ensoRouter));
        assertEq(module.getSwap(address(safe)).mode, 0);
        _warpPastDelay();
        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.WrongSwapMode.selector);
        module.executeFreshSwap(address(safe), id, route, MIN_OUT);
        _executeAsKeeper();
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
    }

    function test_freshSwap_rejectsLegacySignatureAndCrossChain() public {
        _enableFresh();
        EnsoSwapModule.Order memory order = _freshOrder();
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, _swapData(SRC_AMOUNT));
        vm.expectRevert(EnsoSwapModule.InvalidSignatures.selector);
        module.requestFreshSwap(address(safe), order, 0, signers, sigs);
        order.dstChainId = DST_CHAIN;
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        module.requestFreshSwap(address(safe), order, 0, signers, sigs);
    }

    // ---- Admin setter ----

    function test_setEnsoRouter_revertsForNonAdmin() public {
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.setEnsoRouter(address(ensoRouter));
    }

    function test_setEnsoRouter_revertsForZero() public {
        vm.prank(moduleAdmin);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        module.setEnsoRouter(address(0));
    }

    function test_setEnsoRouter_storesAndEmits() public {
        address newAddr = makeAddr("newEnsoRouter");
        vm.expectEmit(false, false, false, true, address(module));
        emit EnsoSwapModule.EnsoRouterSet(address(ensoRouter), newAddr);
        vm.prank(moduleAdmin);
        module.setEnsoRouter(newAddr);
        assertEq(module.getEnsoRouter(), newAddr);
    }

    function test_constructor_revertsForZeroTradingSafeFactory() public {
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new EnsoSwapModule(address(dataProvider), address(0));
    }

    function test_initialize_revertsOnZeroConfig() public {
        address impl = address(new EnsoSwapModule(address(dataProvider), tradingSafeFactory));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeWithSelector(EnsoSwapModule.initialize.selector, address(roleRegistry), address(0)));
    }

    // ---- requestSwap ----

    function test_requestSwap_storesSwapAndPlacesHold() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);

        assertEq(module.getOrder(address(safe)).srcAmount, SRC_AMOUNT);
        // The Enso calldata is captured at request for executeSwap to replay verbatim.
        assertEq(module.getSwap(address(safe)).swapData, swapData);
        assertEq(module.getSwap(address(safe)).target, address(ensoRouter));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));
    }

    function test_requestSwapWithNativeFee_storesSignedFeeAndPlacesHold() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, NATIVE_FEE);

        module.requestSwapWithNativeFee(address(safe), order, swapData, NATIVE_FEE, signers, sigs);

        assertEq(module.getSwap(address(safe)).nativeFee, NATIVE_FEE);
        assertEq(address(module).balance, 0, "delayed fee must not be escrowed");
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));
    }

    function test_requestSwapWithNativeFee_revertsWhenFeeIsZero() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, 0);

        vm.expectRevert(EnsoSwapModule.InvalidNativeFee.selector);
        module.requestSwapWithNativeFee(address(safe), order, swapData, 0, signers, sigs);
    }

    function test_requestSwapWithNativeFee_revertsForSameChainNativeOutputToSafe() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        order.dstChainId = block.chainid;
        order.dstToken = NATIVE_TOKEN;
        order.recipient = address(safe);
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, NATIVE_FEE);

        vm.expectRevert(EnsoSwapModule.InvalidNativeFee.selector);
        module.requestSwapWithNativeFee(address(safe), order, swapData, NATIVE_FEE, signers, sigs);
    }

    function test_requestSwapWithNativeFee_revertsWhenDelayedFeeIsSentAtRequest() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, NATIVE_FEE);
        deal(address(this), NATIVE_FEE);

        vm.expectRevert(EnsoSwapModule.InvalidNativeFee.selector);
        module.requestSwapWithNativeFee{ value: NATIVE_FEE }(address(safe), order, swapData, NATIVE_FEE, signers, sigs);
    }

    function test_requestSwapWithNativeFee_revertsWhenSignedFeeIsChanged() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, NATIVE_FEE);

        vm.expectRevert(EnsoSwapModule.InvalidSignatures.selector);
        module.requestSwapWithNativeFee(address(safe), order, swapData, NATIVE_FEE + 1, signers, sigs);
    }

    function test_requestSwap_revertsOnEmptySwapData() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, "");
        vm.expectRevert(EnsoSwapModule.EmptySwapData.selector);
        module.requestSwap(address(safe), order, "", signers, sigs);
    }

    function test_requestSwap_revertsOnInvalidInput() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        order.srcAmount = 0;
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
    }

    function test_requestSwap_revertsForRecipientOutsideUserSafePair() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        order.recipient = makeAddr("attacker");
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        vm.expectRevert(EnsoSwapModule.InvalidRecipient.selector);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
    }

    function test_requestSwap_allowsLocallyDerivedTradingSafeWhenFactoryHasNoCode() public {
        assertEq(tradingSafeFactory.code.length, 0);
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        module.requestSwap(address(safe), order, swapData, signers, sigs);

        assertEq(module.getOrder(address(safe)).recipient, recipient);
    }

    function test_requestSwap_allowsCashSafeItselfAsRecipient() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        order.recipient = address(safe);
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        module.requestSwap(address(safe), order, swapData, signers, sigs);

        assertEq(module.getOrder(address(safe)).recipient, address(safe));
    }

    function test_validateRecipient_allowsTradingSafeSendingToSourceCashSafe() public {
        vm.mockCall(address(dataProvider), abi.encodeWithSignature("getEtherFiSafeFactory()"), abi.encode(tradingSafeFactory));
        EnsoSwapModuleHarness harness = new EnsoSwapModuleHarness(address(dataProvider), tradingSafeFactory);
        address cashSafe = makeAddr("cashSafe");
        address tradingSafe = CREATE3.predictDeterministicAddress(keccak256(abi.encode("TradingSafe", cashSafe)), tradingSafeFactory);

        harness.exposed_validateRecipient(tradingSafe, cashSafe);
    }

    function test_validateRecipient_revertsForTradingSafeSendingToOtherCashSafe() public {
        vm.mockCall(address(dataProvider), abi.encodeWithSignature("getEtherFiSafeFactory()"), abi.encode(tradingSafeFactory));
        EnsoSwapModuleHarness harness = new EnsoSwapModuleHarness(address(dataProvider), tradingSafeFactory);
        address tradingSafe = CREATE3.predictDeterministicAddress(keccak256(abi.encode("TradingSafe", makeAddr("cashSafe"))), tradingSafeFactory);

        vm.expectRevert(EnsoSwapModule.InvalidRecipient.selector);
        harness.exposed_validateRecipient(tradingSafe, makeAddr("otherCashSafe"));
    }

    function test_validateRecipient_revertsForTradingSafeSendingToNestedDerivedAddress() public {
        vm.mockCall(address(dataProvider), abi.encodeWithSignature("getEtherFiSafeFactory()"), abi.encode(tradingSafeFactory));
        EnsoSwapModuleHarness harness = new EnsoSwapModuleHarness(address(dataProvider), tradingSafeFactory);
        address cashSafe = makeAddr("cashSafe");
        address tradingSafe = CREATE3.predictDeterministicAddress(keccak256(abi.encode("TradingSafe", cashSafe)), tradingSafeFactory);
        address nestedTradingSafe = CREATE3.predictDeterministicAddress(keccak256(abi.encode("TradingSafe", tradingSafe)), tradingSafeFactory);

        vm.expectRevert(EnsoSwapModule.InvalidRecipient.selector);
        harness.exposed_validateRecipient(tradingSafe, nestedTradingSafe);
    }

    function test_requestSwap_usesConfiguredModuleWithdrawalDelay() public {
        vm.prank(owner);
        cashModule.configureModuleWithdrawalDelay(address(module), 3, true);

        _request(_baseOrder());

        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.finalizeTime, block.timestamp + 3);
    }

    function test_requestSwap_executesNonCollateralInputImmediately() public {
        MockERC20 nonCollateral = new MockERC20("Non-collateral", "NC", 18);
        nonCollateral.mint(address(safe), SRC_AMOUNT);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.srcToken = address(nonCollateral);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swap, (address(nonCollateral), SRC_AMOUNT));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        module.requestSwap(address(safe), order, swapData, signers, sigs);

        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);
    }

    function test_requestSwapWithNativeFee_executesNonCollateralInputImmediatelyWithRequestFee() public {
        MockERC20 nonCollateral = new MockERC20("Non-collateral", "NC", 18);
        nonCollateral.mint(address(safe), SRC_AMOUNT);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.srcToken = address(nonCollateral);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swap, (address(nonCollateral), SRC_AMOUNT));
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, NATIVE_FEE);
        deal(address(this), NATIVE_FEE);

        module.requestSwapWithNativeFee{ value: NATIVE_FEE }(address(safe), order, swapData, NATIVE_FEE, signers, sigs);

        assertEq(ensoRouter.lastValue(), NATIVE_FEE);
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);
    }

    function test_requestSwapWithNativeFee_revertsWhenImmediateFeeIsMissing() public {
        MockERC20 nonCollateral = new MockERC20("Non-collateral", "NC", 18);
        nonCollateral.mint(address(safe), SRC_AMOUNT);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.srcToken = address(nonCollateral);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swap, (address(nonCollateral), SRC_AMOUNT));
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, NATIVE_FEE);

        vm.expectRevert(EnsoSwapModule.InvalidNativeFee.selector);
        module.requestSwapWithNativeFee(address(safe), order, swapData, NATIVE_FEE, signers, sigs);
    }

    function test_requestSwap_holdsSpendAssetWithZeroLtv() public {
        MockERC20 spendAsset = new MockERC20("Spend", "SP", 6);
        spendAsset.mint(address(safe), SRC_AMOUNT);
        _markSpendOnlyAsset(address(spendAsset));

        EnsoSwapModule.Order memory order = _baseOrder();
        order.srcToken = address(spendAsset);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swap, (address(spendAsset), SRC_AMOUNT));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        module.requestSwap(address(safe), order, swapData, signers, sigs);

        assertEq(ensoRouter.callCount(), 0);
        assertTrue(module.getSwap(address(safe)).hasWithdrawalHold);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));
    }

    function test_requestSwap_gatewayCollateral_debitWithoutDebtExecutesImmediately() public {
        assertFalse(_requestGatewayCollateralSwap(Mode.Debit, false));
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
    }

    function test_requestSwap_gatewayCollateral_debitWithDebtIsHeld() public {
        assertTrue(_requestGatewayCollateralSwap(Mode.Debit, true));
    }

    function test_requestSwap_gatewayCollateral_creditIsHeld() public {
        assertTrue(_requestGatewayCollateralSwap(Mode.Credit, false));
    }

    function test_requestSwap_gatewayCollateral_pendingCreditIsHeld() public {
        assertTrue(_requestGatewayCollateralSwap(Mode.Debit, false, Mode.Credit, block.timestamp + 60));
    }

    function test_requestSwap_gatewayCollateral_pendingDebitSwitchIsHeld() public {
        assertTrue(_requestGatewayCollateralSwap(Mode.Credit, false, Mode.Debit, block.timestamp + 60));
    }

    function test_requestSwap_gatewayCollateral_maturedDebitSwitchExecutesImmediately() public {
        assertFalse(_requestGatewayCollateralSwap(Mode.Credit, false, Mode.Debit, block.timestamp - 1));
    }

    function test_requestSwap_nonCollateralTradeKeepsPendingUserWithdrawal() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = SRC_AMOUNT;
        address withdrawRecipient = makeAddr("withdrawRecipient");
        bytes32 digest = keccak256(abi.encodePacked(CashVerificationLib.REQUEST_WITHDRAWAL_METHOD, block.chainid, address(safe), safe.nonce(), abi.encode(tokens, amounts, withdrawRecipient))).toEthSignedMessageHash();
        (address[] memory wSigners, bytes[] memory wSigs) = _twoSig(digest);
        cashModule.requestWithdrawal(address(safe), tokens, amounts, withdrawRecipient, wSigners, wSigs);

        MockERC20 nonCollateral = new MockERC20("Non-collateral", "NC", 18);
        nonCollateral.mint(address(safe), SRC_AMOUNT);
        EnsoSwapModule.Order memory order = _baseOrder();
        order.srcToken = address(nonCollateral);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swap, (address(nonCollateral), SRC_AMOUNT));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);

        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, withdrawRecipient);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.amounts[0], SRC_AMOUNT);
    }

    function test_requestSwap_revertsForExpiredDeadline() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        order.deadline = block.timestamp;
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
    }

    function test_requestSwap_revertsWhenDeadlineDoesNotOutlastWithdrawalDelay() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        (uint64 withdrawalDelay,,) = cashModule.getDelays();
        order.deadline = block.timestamp + withdrawalDelay;
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        vm.expectRevert(EnsoSwapModule.DeadlineBeforeWithdrawalDelay.selector);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
    }

    function test_requestSwap_revertsWhenWithdrawalDelayIsZero() public {
        vm.prank(owner);
        cashModule.setDelays(0, 0, 0);

        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        vm.expectRevert(EnsoSwapModule.ZeroWithdrawalDelay.selector);
        module.requestSwap(address(safe), order, swapData, signers, sigs);

        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(usdc.balanceOf(address(module)), 0);
    }

    function test_requestSwap_revertsForBadSignature() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        EnsoSwapModule.Order memory tampered = _baseOrder();
        tampered.srcAmount = SRC_AMOUNT + 1;
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(tampered, swapData);
        vm.expectRevert(EnsoSwapModule.InvalidSignatures.selector);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
    }

    function test_requestSwap_revertsWhenOrderAlreadyActive() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        _request(order);

        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory s2, bytes[] memory si2) = _signRequest(order, swapData);
        vm.expectRevert(EnsoSwapModule.OrderAlreadyActive.selector);
        module.requestSwap(address(safe), order, swapData, s2, si2);
    }

    // ---- executeSwap ----

    function test_executeSwap_dispatchesApproveCallReset() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        _request(order);
        _warpPastDelay();

        _executeAsKeeper();

        assertEq(ensoRouter.callCount(), 1);
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
        assertEq(ensoRouter.lastCaller(), address(safe));
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
        // Approval is reset to zero after forwarding the swap.
        assertEq(usdc.allowance(address(safe), address(ensoRouter)), 0);
    }

    function test_executeSwap_forwardsExactKeeperFundedNativeFee() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        _requestWithNativeFee(order, NATIVE_FEE);
        _warpPastDelay();
        deal(keeper, NATIVE_FEE);
        uint256 safeBalanceBefore = address(safe).balance;

        vm.prank(keeper);
        module.executeSwap{ value: NATIVE_FEE }(address(safe));

        assertEq(ensoRouter.lastValue(), NATIVE_FEE);
        assertEq(ensoRouter.lastCaller(), address(safe));
        assertEq(address(safe).balance, safeBalanceBefore, "safe must not subsidize fee");
        assertEq(address(module).balance, 0, "module must not retain fee");
    }

    function test_executeSwap_revertsWhenKeeperFeeDoesNotMatchSignedFee() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        _requestWithNativeFee(order, NATIVE_FEE);
        _warpPastDelay();
        deal(keeper, NATIVE_FEE - 1);

        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.InvalidNativeFee.selector);
        module.executeSwap{ value: NATIVE_FEE - 1 }(address(safe));

        assertEq(module.getSwap(address(safe)).nativeFee, NATIVE_FEE, "order should remain active");
        assertEq(ensoRouter.callCount(), 0, "router must not be called");
    }

    function test_executeSwap_usesRouterSnapshottedAtRequest() public {
        _request(_baseOrder());

        EnsoRouterStub newRouter = new EnsoRouterStub();
        vm.prank(moduleAdmin);
        module.setEnsoRouter(address(newRouter));
        _warpPastDelay();

        _executeAsKeeper();

        assertEq(ensoRouter.callCount(), 1);
        assertEq(newRouter.callCount(), 0);
    }

    function test_requestSwap_revertsWhenRouterChangesAfterSigning() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);

        EnsoRouterStub newRouter = new EnsoRouterStub();
        vm.prank(moduleAdmin);
        module.setEnsoRouter(address(newRouter));

        vm.expectRevert(EnsoSwapModule.InvalidSignatures.selector);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
    }

    function test_executeSwap_sameChainEnforcesRecipientTokenAndMinOut() public {
        MockERC20 dstToken = new MockERC20("Output", "OUT", 18);
        uint256 outputAmount = MIN_OUT + 1;
        dstToken.mint(address(ensoRouter), outputAmount);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.dstChainId = block.chainid;
        order.dstToken = address(dstToken);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(dstToken), recipient, outputAmount));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
        _warpPastDelay();

        _executeAsKeeper();

        assertEq(dstToken.balanceOf(recipient), outputAmount);
    }

    function test_executeSwap_sameChainRevertsWhenOutputBelowMinOut() public {
        MockERC20 dstToken = new MockERC20("Output", "OUT", 18);
        uint256 outputAmount = MIN_OUT - 1;
        dstToken.mint(address(ensoRouter), outputAmount);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.dstChainId = block.chainid;
        order.dstToken = address(dstToken);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(dstToken), recipient, outputAmount));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
        _warpPastDelay();

        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.InsufficientOutputAmount.selector);
        module.executeSwap(address(safe));

        assertEq(module.getOrder(address(safe)).srcToken, address(usdc), "order should remain active");
        assertEq(dstToken.balanceOf(recipient), 0, "router execution should roll back");
    }

    function test_executeSwap_sameChainRevertsWhenRouterPaysDifferentRecipient() public {
        MockERC20 dstToken = new MockERC20("Output", "OUT", 18);
        address wrongRecipient = makeAddr("wrongRecipient");
        dstToken.mint(address(ensoRouter), MIN_OUT);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.dstChainId = block.chainid;
        order.dstToken = address(dstToken);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(dstToken), wrongRecipient, MIN_OUT));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
        _warpPastDelay();

        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.InsufficientOutputAmount.selector);
        module.executeSwap(address(safe));

        assertEq(dstToken.balanceOf(wrongRecipient), 0, "wrong-recipient transfer should roll back");
    }

    function test_executeSwap_sameChainEnforcesNativeOutput() public {
        deal(address(ensoRouter), MIN_OUT);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.dstChainId = block.chainid;
        order.dstToken = NATIVE_TOKEN;
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swapToNative, (address(usdc), SRC_AMOUNT, payable(recipient), MIN_OUT));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
        _warpPastDelay();

        _executeAsKeeper();

        assertEq(recipient.balance, MIN_OUT);
    }

    function test_executeSwap_permissionless_anyCallerCanExecute() public {
        _request(_baseOrder());
        _warpPastDelay();

        // No role required: an arbitrary caller can execute the user-signed stored swap.
        vm.prank(makeAddr("randomCaller"));
        module.executeSwap(address(safe));

        assertEq(ensoRouter.callCount(), 1);
        assertEq(module.getOrder(address(safe)).srcToken, address(0), "order not cleared");
    }

    function test_executeSwap_revertsForNoActiveOrder() public {
        _expectExecuteRevert(EnsoSwapModule.NoActiveOrder.selector, keeper);
    }

    function test_executeSwap_revertsAfterDeadline() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        _request(order);
        vm.warp(order.deadline + 1);
        _expectExecuteRevert(EnsoSwapModule.OrderExpired.selector, keeper);
    }

    function test_executeSwap_revertsBeforeWithdrawalDelayMatures() public {
        _request(_baseOrder());
        _expectExecuteRevert(EnsoSwapModule.WithdrawalDelayNotElapsed.selector, keeper);
    }

    function test_requestSwapWithNativeFee_executesImmediatelyWithoutCashModule() public {
        EnsoSwapModule immediateModule = _deployImmediateModule();
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(immediateModule, order, swapData, NATIVE_FEE);
        deal(address(this), NATIVE_FEE);
        uint256 safeBalanceBefore = address(safe).balance;

        immediateModule.requestSwapWithNativeFee{ value: NATIVE_FEE }(address(safe), order, swapData, NATIVE_FEE, signers, sigs);

        assertEq(ensoRouter.lastValue(), NATIVE_FEE);
        assertEq(ensoRouter.lastCaller(), address(safe));
        assertEq(address(safe).balance, safeBalanceBefore, "safe must not subsidize fee");
        assertEq(address(immediateModule).balance, 0, "module must not retain fee");
        assertEq(immediateModule.getOrder(address(safe)).srcToken, address(0));
    }

    // ---- cancelSwap ----

    function test_cancelSwap_clearsOrderAndHold() public {
        _request(_baseOrder());

        (address[] memory signers, bytes[] memory sigs) = _signCancel();
        // Match the safe topic only; swapId is asserted in the dedicated linking tests.
        vm.expectEmit(true, false, false, false);
        emit EnsoSwapModule.SwapCancelled(address(safe), bytes32(0));
        module.cancelSwap(address(safe), signers, sigs);

        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_cancelSwap_revertsForNoActiveOrder() public {
        (address[] memory signers, bytes[] memory sigs) = _signCancel();
        vm.expectRevert(EnsoSwapModule.NoActiveOrder.selector);
        module.cancelSwap(address(safe), signers, sigs);
    }

    function test_cancelSwap_revertsForBadSig() public {
        _request(_baseOrder());

        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;
        bytes[] memory sigs = new bytes[](2);
        bytes32 baddigest = keccak256("not the right digest").toEthSignedMessageHash();
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(owner1Pk, baddigest);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(owner2Pk, baddigest);
        sigs[0] = abi.encodePacked(r1, s1, v1);
        sigs[1] = abi.encodePacked(r2, s2, v2);

        vm.expectRevert(EnsoSwapModule.InvalidSignatures.selector);
        module.cancelSwap(address(safe), signers, sigs);
    }

    // ---- cancelExpiredSwap ----

    function test_cancelExpiredSwap_clearsOrderAndHold_permissionlessAfterDeadline() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        _request(order);
        vm.warp(order.deadline + 1);

        // No signature and no role: any caller can clean up an expired order.
        vm.expectEmit(true, false, false, false);
        emit EnsoSwapModule.SwapCancelled(address(safe), bytes32(0));
        vm.prank(makeAddr("randomCaller"));
        module.cancelExpiredSwap(address(safe));

        assertEq(module.getOrder(address(safe)).srcToken, address(0), "order not cleared");
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0), "hold not cleared");
    }

    function test_cancelExpiredSwap_revertsForNoActiveOrder() public {
        vm.expectRevert(EnsoSwapModule.NoActiveOrder.selector);
        module.cancelExpiredSwap(address(safe));
    }

    function test_cancelExpiredSwap_revertsBeforeDeadline() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        _request(order);

        // At the deadline (inclusive) it is not yet expired.
        vm.warp(order.deadline);
        vm.expectRevert(EnsoSwapModule.OrderNotExpired.selector);
        module.cancelExpiredSwap(address(safe));
    }

    // ---- swapId linking ----

    /// @dev The swapId committed at request time is `keccak256(chainid, module, safe, nonce, order)`.
    function _expectedSwapId(EnsoSwapModule.Order memory order, uint256 nonce) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(module), address(safe), nonce, order));
    }

    /// @dev Pull the `swapId` topic (topic[2]) of the first recorded log matching `sig`.
    ///      Event topic layout is `[sig, safe, swapId]` for all three lifecycle events.
    function _swapIdFromLogs(bytes32 sig) internal returns (bytes32) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length >= 3 && logs[i].topics[0] == sig) return logs[i].topics[2];
        }
        revert("event not found");
    }

    function test_requestSwap_storesAndEmitsSwapId() public {
        EnsoSwapModule.Order memory order = _baseOrder();
        bytes32 expected = _expectedSwapId(order, safe.nonce());

        vm.recordLogs();
        _request(order);

        assertEq(module.getSwap(address(safe)).swapId, expected, "stored swapId");
        assertEq(_swapIdFromLogs(EnsoSwapModule.SwapRequested.selector), expected, "emitted SwapRequested swapId");
    }

    function test_executeSwap_emitsSameSwapIdAsRequest() public {
        _request(_baseOrder());
        bytes32 stored = module.getSwap(address(safe)).swapId;
        _warpPastDelay();

        vm.recordLogs();
        _executeAsKeeper();

        assertEq(_swapIdFromLogs(EnsoSwapModule.SwapExecuted.selector), stored, "execute swapId links to request");
    }

    function test_cancelSwap_emitsSameSwapIdAsRequest() public {
        _request(_baseOrder());
        bytes32 stored = module.getSwap(address(safe)).swapId;

        (address[] memory signers, bytes[] memory sigs) = _signCancel();
        vm.recordLogs();
        module.cancelSwap(address(safe), signers, sigs);

        assertEq(_swapIdFromLogs(EnsoSwapModule.SwapCancelled.selector), stored, "cancel swapId links to request");
    }

    function test_cancelBridgeByCashModule_emitsSameSwapIdAsRequest() public {
        _request(_baseOrder());
        bytes32 stored = module.getSwap(address(safe)).swapId;

        vm.recordLogs();
        vm.prank(address(cashModule));
        module.cancelBridgeByCashModule(address(safe));

        assertEq(_swapIdFromLogs(EnsoSwapModule.SwapCancelled.selector), stored, "cancelBridge swapId links to request");
    }

    /// @dev Two sequential swaps for the same safe must get distinct ids (the nonce advances).
    function test_swapId_distinctAcrossSequentialSwaps() public {
        bytes32 firstId = _firstSwapIdThenCancel();
        bytes32 secondId = _firstSwapIdThenCancel();
        assertTrue(firstId != bytes32(0), "first id set");
        assertTrue(firstId != secondId, "sequential swaps get distinct ids");
    }

    function _firstSwapIdThenCancel() internal returns (bytes32 id) {
        _request(_baseOrder());
        id = module.getSwap(address(safe)).swapId;
        (address[] memory signers, bytes[] memory sigs) = _signCancel();
        module.cancelSwap(address(safe), signers, sigs);
    }

    // ---- cancelBridgeByCashModule ----

    function test_cancelBridgeByCashModule_clearsOrderOnly() public {
        _request(_baseOrder());

        vm.prank(address(cashModule));
        module.cancelBridgeByCashModule(address(safe));

        assertEq(module.getOrder(address(safe)).srcToken, address(0));
    }

    function test_cancelBridgeByCashModule_revertsForNonCashModule() public {
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        module.cancelBridgeByCashModule(address(safe));
    }

    // ---- Helpers ----

    function _baseOrder() internal returns (EnsoSwapModule.Order memory) {
        return EnsoSwapModule.Order({ srcToken: address(usdc), srcAmount: SRC_AMOUNT, dstChainId: DST_CHAIN, dstToken: makeAddr("dstToken"), recipient: recipient, minOut: MIN_OUT, deadline: block.timestamp + 1 hours });
    }

    /// @dev Enso calldata the mock router understands: pull `amount` of usdc from the safe.
    function _swapData(uint256 amount) internal view returns (bytes memory) {
        return abi.encodeWithSelector(EnsoRouterStub.swap.selector, address(usdc), amount);
    }

    function _signRequest(EnsoSwapModule.Order memory order, bytes memory swapData) internal view returns (address[] memory, bytes[] memory) {
        bytes32 digest = keccak256(abi.encodePacked(keccak256("EnsoSwapModule.requestSwap"), block.chainid, address(module), safe.nonce(), address(safe), abi.encode(order), keccak256(swapData), module.getEnsoRouter())).toEthSignedMessageHash();
        return _twoSig(digest);
    }

    function _signNativeFeeRequest(EnsoSwapModule targetModule, EnsoSwapModule.Order memory order, bytes memory swapData, uint256 nativeFee) internal view returns (address[] memory, bytes[] memory) {
        bytes32 digest = keccak256(abi.encodePacked(keccak256("EnsoSwapModule.requestSwapWithNativeFee"), block.chainid, address(targetModule), safe.nonce(), address(safe), abi.encode(order), keccak256(swapData), targetModule.getEnsoRouter(), nativeFee)).toEthSignedMessageHash();
        return _twoSig(digest);
    }

    function _signCancel() internal view returns (address[] memory, bytes[] memory) {
        bytes32 digest = keccak256(abi.encodePacked(keccak256("EnsoSwapModule.cancelSwap"), block.chainid, address(module), safe.nonce(), address(safe))).toEthSignedMessageHash();
        return _twoSig(digest);
    }

    function _twoSig(bytes32 digest) internal view returns (address[] memory, bytes[] memory) {
        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;
        bytes[] memory sigs = new bytes[](2);
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(owner1Pk, digest);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(owner2Pk, digest);
        sigs[0] = abi.encodePacked(r1, s1, v1);
        sigs[1] = abi.encodePacked(r2, s2, v2);
        return (signers, sigs);
    }

    function _request(EnsoSwapModule.Order memory order) internal {
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);
    }

    function _requestWithNativeFee(EnsoSwapModule.Order memory order, uint256 nativeFee) internal {
        bytes memory swapData = _swapData(SRC_AMOUNT);
        (address[] memory signers, bytes[] memory sigs) = _signNativeFeeRequest(module, order, swapData, nativeFee);
        module.requestSwapWithNativeFee(address(safe), order, swapData, nativeFee, signers, sigs);
    }

    function _deployImmediateModule() internal returns (EnsoSwapModule immediateModule) {
        address[] memory seedModules = new address[](1);
        seedModules[0] = address(module);
        EtherFiDataProvider.InitParams memory params =
            EtherFiDataProvider.InitParams({ _roleRegistry: address(roleRegistry), _cashModule: address(0), _cashLens: address(0), _modules: seedModules, _defaultModules: seedModules, _hook: address(0), _etherFiSafeFactory: dataProvider.getEtherFiSafeFactory(), _priceProvider: dataProvider.getPriceProvider(), _etherFiRecoverySigner: dataProvider.getEtherFiRecoverySigner(), _thirdPartyRecoverySigner: dataProvider.getThirdPartyRecoverySigner(), _refundWallet: dataProvider.getRefundWallet() });
        address immediateDataProviderImpl = address(new EtherFiDataProvider());
        EtherFiDataProvider immediateDataProvider = EtherFiDataProvider(address(new UUPSProxy(immediateDataProviderImpl, abi.encodeCall(EtherFiDataProvider.initialize, (params)))));

        address immediateModuleImpl = address(new EnsoSwapModule(address(immediateDataProvider), tradingSafeFactory));
        immediateModule = EnsoSwapModule(address(new UUPSProxy(immediateModuleImpl, abi.encodeCall(EnsoSwapModule.initialize, (address(roleRegistry), address(ensoRouter))))));

        address[] memory modules = new address[](1);
        modules[0] = address(immediateModule);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;
        bytes[] memory setupData = new bytes[](1);

        vm.prank(owner);
        dataProvider.configureModules(modules, shouldWhitelist);
        _configureModules(modules, shouldWhitelist, setupData);
    }

    /// @dev Marks `asset` as a card spend asset that is NOT collateral on both engines, and whitelists it
    ///      as a CashModule withdraw asset so the hold can be placed.
    function _markSpendOnlyAsset(address asset) internal {
        vm.mockCall(address(debtManager), abi.encodeCall(IDebtManager.isCollateralToken, (asset)), abi.encode(false));
        vm.mockCall(address(debtManager), abi.encodeCall(IDebtManager.isBorrowToken, (asset)), abi.encode(true));
        vm.mockCall(address(gateway), abi.encodeCall(ILendGateway.ltv, (asset)), abi.encode(uint256(0)));
        vm.mockCall(address(gateway), abi.encodeCall(ILendGateway.isSpendAsset, (asset)), abi.encode(true));

        address[] memory assets = new address[](1);
        assets[0] = asset;
        bool[] memory whitelist = new bool[](1);
        whitelist[0] = true;
        vm.prank(owner);
        cashModule.configureWithdrawAssets(assets, whitelist);
    }

    /// @dev Requests a swap of a fresh gateway collateral asset (LTV != 0, not a spend asset) under the given
    ///      mode / debt state and returns whether it was placed behind a CashModule hold.
    function _requestGatewayCollateralSwap(Mode mode, bool hasDebt) internal returns (bool held) {
        return _requestGatewayCollateralSwap(mode, hasDebt, Mode.Debit, 0);
    }

    function _requestGatewayCollateralSwap(Mode mode, bool hasDebt, Mode incomingMode, uint256 incomingModeStartTime) internal returns (bool held) {
        MockERC20 collateral = new MockERC20("Collateral", "COL", 18);
        collateral.mint(address(safe), SRC_AMOUNT);
        SafeData memory data = cashModule.getData(address(safe));
        data.mode = mode;
        data.incomingMode = incomingMode;
        data.incomingModeStartTime = incomingModeStartTime;
        vm.mockCall(address(cashModule), abi.encodeCall(ICashModule.usesLendGateway, (address(safe))), abi.encode(true));
        vm.mockCall(address(cashModule), abi.encodeCall(ICashModule.getData, (address(safe))), abi.encode(data));
        Mode effectiveMode = incomingModeStartTime != 0 && block.timestamp > incomingModeStartTime ? incomingMode : mode;
        vm.mockCall(address(cashModule), abi.encodeCall(ICashModule.getMode, (address(safe))), abi.encode(effectiveMode));
        vm.mockCall(address(gateway), abi.encodeCall(ILendGateway.ltv, (address(collateral))), abi.encode(uint256(80e18)));
        vm.mockCall(address(gateway), abi.encodeCall(ILendGateway.hasDebt, (address(safe))), abi.encode(hasDebt));

        address[] memory assets = new address[](1);
        assets[0] = address(collateral);
        bool[] memory whitelist = new bool[](1);
        whitelist[0] = true;
        vm.prank(owner);
        cashModule.configureWithdrawAssets(assets, whitelist);

        EnsoSwapModule.Order memory order = _baseOrder();
        order.srcToken = address(collateral);
        bytes memory swapData = abi.encodeCall(EnsoRouterStub.swap, (address(collateral), SRC_AMOUNT));
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, swapData);
        module.requestSwap(address(safe), order, swapData, signers, sigs);

        vm.clearMockedCalls();
        held = cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient == address(module);
    }

    function _warpPastDelay() internal {
        (uint64 withdrawalDelay,,) = cashModule.getDelays();
        vm.warp(block.timestamp + withdrawalDelay + 1);
    }

    function _executeAsKeeper() internal {
        vm.prank(keeper);
        module.executeSwap(address(safe));
    }

    function _expectExecuteRevert(bytes4 selector, address caller) internal {
        vm.prank(caller);
        vm.expectRevert(selector);
        module.executeSwap(address(safe));
    }
}

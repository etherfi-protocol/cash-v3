// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { Vm } from "forge-std/Vm.sol";
import { CREATE3 } from "solady/utils/CREATE3.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { EnsoSwapExecutor } from "../../src/enso/EnsoSwapExecutor.sol";
import { EnsoSwapModule } from "../../src/enso/EnsoSwapModule.sol";
import { ICashModule, Mode, SafeData } from "../../src/interfaces/ICashModule.sol";
import { IDebtManager } from "../../src/interfaces/IDebtManager.sol";
import { ILendGateway } from "../../src/interfaces/ILendGateway.sol";
import { CashVerificationLib } from "../../src/libraries/CashVerificationLib.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafeErrors } from "../../src/safe/EtherFiSafeErrors.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";
import { SafeTestSetup } from "../safe/SafeTestSetup.t.sol";

/// @dev Mock Enso Router for the forward-calldata path: when called with the encoded
///      `swap(token, amount)`, it pulls `amount` of `token` from the caller (the safe),
///      recording the pull so the test can assert the approve->call->reset flow.
contract EnsoRouterStub {
    address public lastCaller;
    uint256 public pulled;
    uint256 public callCount;
    uint256 public lastValue;
    bool public hookSucceeded;
    bytes public hookResult;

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

    /// @dev A route that keeps the input and only triggers `hook`, e.g. a payout that anyone can call.
    function swapWithHook(address srcToken, uint256 srcAmount, address hookTarget, bytes calldata hookData) external {
        IERC20(srcToken).transferFrom(msg.sender, address(this), srcAmount);
        (bool success,) = hookTarget.call(hookData);
        require(success, "hook failed");
    }

    /// @dev A full fill that also calls `hook` and keeps its revert reason, so the swap itself still succeeds.
    function swapToWithHook(address srcToken, uint256 srcAmount, address dstToken, address recipient, uint256 dstAmount, address hookTarget, bytes calldata hookData) external {
        IERC20(srcToken).transferFrom(msg.sender, address(this), srcAmount);
        (hookSucceeded, hookResult) = hookTarget.call(hookData);
        IERC20(dstToken).transfer(recipient, dstAmount);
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

/// @dev Pre-upgrade layout. Only used to seed an existing held order through the proxy.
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

    function seed(ICashModule cash, address safe, LegacySwap calldata swap) external {
        Layout storage $;
        assembly {
            $.slot := 0x5a12820f7ccffa3b7965b81854504b7b9081737c3d6393e92a0a755ce6314400
        }
        $.swaps[safe] = swap;
        cash.requestWithdrawalByModule(safe, swap.order.srcToken, swap.order.srcAmount);
    }
}

contract EnsoSwapModuleHarness is EnsoSwapModule {
    constructor(address _etherFiDataProvider, address _tradingSafeFactory) EnsoSwapModule(_etherFiDataProvider, _tradingSafeFactory, address(1)) { }

    function exposed_validateRecipient(address safe, address recipient) external view {
        _validateRecipient(safe, recipient);
    }
}

contract EnsoSwapModuleTest is SafeTestSetup {
    using MessageHashUtils for bytes32;

    EnsoSwapModule internal module;
    EnsoRouterStub internal ensoRouter;
    EnsoSwapExecutor internal executor;
    address internal keeper = makeAddr("keeper");
    address internal moduleAdmin = makeAddr("moduleAdmin");
    address internal recipient = makeAddr("recipient");
    address internal tradingSafeFactory = makeAddr("tradingSafeFactory");

    uint256 internal constant DST_CHAIN = 1;
    uint256 internal constant SRC_AMOUNT = 1000e6;
    uint256 internal constant MIN_OUT = 990_000_000_000_000;
    uint256 internal constant NATIVE_FEE = 0.001 ether;
    bytes32 internal constant KEEPER_DIGEST_VECTOR = 0xa1a020e470dde67dbe5367a3572953e7f3106301e8c6dbd72c8e6af7de1d7593;
    address internal constant NATIVE_TOKEN = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    function setUp() public override {
        super.setUp();

        recipient = CREATE3.predictDeterministicAddress(keccak256(abi.encode("TradingSafe", address(safe))), tradingSafeFactory);
        ensoRouter = new EnsoRouterStub();
        executor = new EnsoSwapExecutor(address(dataProvider));
        address moduleImpl = address(new EnsoSwapModule(address(dataProvider), tradingSafeFactory, address(executor)));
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

    // ---- Keeper route ----

    function _grantKeeper() internal {
        vm.prank(owner);
        roleRegistry.grantRole(keccak256("ENSO_SWAP_KEEPER_ROLE"), keeper);
    }

    function _keeperOrder() internal returns (EnsoSwapModule.Order memory order) {
        order = _baseOrder();
        order.dstChainId = block.chainid;
        order.recipient = address(safe);
        MockERC20 dst = new MockERC20("Output", "OUT", 18);
        dst.mint(address(ensoRouter), MIN_OUT * 2);
        order.dstToken = address(dst);
    }

    function _signKeeper(EnsoSwapModule.Order memory order) internal view returns (address[] memory, bytes[] memory) {
        return _twoSig(_keeperDigest(block.chainid, address(module), safe.nonce(), address(safe), order, module.getEnsoRouter()));
    }

    function _keeperDigest(uint256 chainId, address module_, uint256 nonce, address safe_, EnsoSwapModule.Order memory order, address router) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(keccak256("EnsoSwapModule.requestKeeperSwap"), chainId, module_, nonce, safe_, abi.encode(order), router)).toEthSignedMessageHash();
    }

    // The module accepts signatures over `_keeperDigest` (every request test), so this pins the same
    // encoding to fixed inputs. cash-be asserts this vector in request-swap-digest.spec.ts.
    function test_requestKeeperSwap_digestFixedVector() public pure {
        EnsoSwapModule.Order memory order = EnsoSwapModule.Order({ srcToken: 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85, srcAmount: 1_000_000, dstChainId: 10, dstToken: 0x4200000000000000000000000000000000000006, recipient: 0x1111111111111111111111111111111111111111, minOut: 990_000, deadline: 1_800_000_000 });
        bytes32 digest = _keeperDigest(10, 0xac6BcA0bB66D4587171CFc77b19E5E68F74De55e, 7, 0x1111111111111111111111111111111111111111, order, 0xF75584eF6673aD213a685a1B58Cc0330B8eA22Cf);
        assertEq(digest, KEEPER_DIGEST_VECTOR);
    }

    function _requestKeeper(EnsoSwapModule.Order memory order) internal returns (bytes32 id) {
        _grantKeeper();
        (address[] memory signers, bytes[] memory signatures) = _signKeeper(order);
        id = _expectedSwapId(order, safe.nonce());
        module.requestKeeperSwap(address(safe), order, signers, signatures);
    }

    function _keeperRoute(EnsoSwapModule.Order memory order, uint256 amountOut) internal view returns (bytes memory) {
        return abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, order.dstToken, address(executor), amountOut));
    }

    /// @dev What the safe reverts with when the executor call, the second call of the batch, fails.
    function _executorCallFailed() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(EtherFiSafeErrors.CallFailed.selector, 1);
    }

    function test_keeperSwap_storesNoRouteAndOnlyKeeperExecutesAfterDelay() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        bytes memory route = _keeperRoute(order, MIN_OUT);

        EnsoSwapModule.StoredSwap memory stored = module.getSwap(address(safe));
        assertEq(stored.swapId, id);
        assertEq(stored.swapData.length, 0);
        assertTrue(stored.keeperRouted);
        assertTrue(stored.hasWithdrawalHold);
        assertEq(stored.target, address(ensoRouter));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));

        vm.expectRevert(EnsoSwapModule.WrongSwapMode.selector);
        module.executeSwap(address(safe));
        vm.expectRevert(EnsoSwapModule.UnauthorizedKeeper.selector);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);

        vm.startPrank(keeper);
        vm.expectRevert(EnsoSwapModule.WithdrawalDelayNotElapsed.selector);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);
        _warpPastDelay();
        vm.expectRevert(EnsoSwapModule.UnexpectedSwapId.selector);
        module.executeKeeperSwap(address(safe), bytes32(0), route, MIN_OUT);
        vm.expectRevert(EnsoSwapModule.EmptySwapData.selector);
        module.executeKeeperSwap(address(safe), id, "", MIN_OUT);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);
        vm.stopPrank();

        assertEq(ensoRouter.lastCaller(), address(executor));
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
        assertEq(usdc.allowance(address(safe), address(executor)), 0);
        assertEq(usdc.allowance(address(executor), address(ensoRouter)), 0);
        assertEq(IERC20(order.dstToken).balanceOf(address(safe)), MIN_OUT);
        assertEq(IERC20(order.dstToken).balanceOf(address(executor)), 0);
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_keeperSwap_enforcesBothFloorsAndKeepsTheOrderOnAMiss() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        _warpPastDelay();

        vm.startPrank(keeper);
        // The keeper's floor is above what the route delivers.
        vm.expectRevert(_executorCallFailed());
        module.executeKeeperSwap(address(safe), id, _keeperRoute(order, MIN_OUT), MIN_OUT + 1);
        // A keeper floor below the signed minimum does not lower it.
        vm.expectRevert(_executorCallFailed());
        module.executeKeeperSwap(address(safe), id, _keeperRoute(order, MIN_OUT - 1), 1);
        vm.stopPrank();

        assertEq(module.getSwap(address(safe)).swapId, id);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);

        vm.prank(keeper);
        module.executeKeeperSwap(address(safe), id, _keeperRoute(order, MIN_OUT + 5), MIN_OUT + 5);
        assertEq(IERC20(order.dstToken).balanceOf(address(safe)), MIN_OUT + 5);
    }

    // The attack the executor exists for: the route keeps the input and has the safe paid by something
    // anyone can trigger. Those tokens reach the safe, not the executor, so they do not count.
    function test_keeperSwap_ignoresTokensThatReachTheSafeOutsideTheRoute() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        _warpPastDelay();

        bytes memory payout = abi.encodeCall(MockERC20.mint, (address(safe), MIN_OUT * 2));
        bytes memory route = abi.encodeCall(EnsoRouterStub.swapWithHook, (address(usdc), SRC_AMOUNT, order.dstToken, payout));
        vm.prank(keeper);
        vm.expectRevert(_executorCallFailed());
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);

        assertEq(module.getSwap(address(safe)).swapId, id);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(IERC20(order.dstToken).balanceOf(address(safe)), 0);
    }

    // The route calls back with a signed request that is valid once the first order is cleared, so only
    // the reentrancy guard stops it. The same request goes through right after the swap.
    function test_keeperSwap_routeCannotReenterTheModule() public {
        deal(address(usdc), address(safe), SRC_AMOUNT * 2);
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        _warpPastDelay();

        EnsoSwapModule.Order memory next = order;
        next.deadline = block.timestamp + 30 minutes;
        (address[] memory signers, bytes[] memory signatures) = _signKeeper(next);
        bytes memory reenter = abi.encodeCall(EnsoSwapModule.requestKeeperSwap, (address(safe), next, signers, signatures));
        bytes memory route = abi.encodeCall(EnsoRouterStub.swapToWithHook, (address(usdc), SRC_AMOUNT, order.dstToken, address(executor), MIN_OUT, address(module), reenter));
        vm.prank(keeper);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);

        assertFalse(ensoRouter.hookSucceeded());
        assertEq(ensoRouter.hookResult(), abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        assertEq(module.getOrder(address(safe)).srcToken, address(0));

        module.requestKeeperSwap(address(safe), next, signers, signatures);
        assertTrue(module.getSwap(address(safe)).keeperRouted);
    }

    // cash-be uses this order of checks to ask whether its signer holds the role before it offers the mode.
    function test_executeKeeperSwap_checksTheRoleBeforeTheOrder() public {
        vm.startPrank(keeper);
        vm.expectRevert(EnsoSwapModule.UnauthorizedKeeper.selector);
        module.executeKeeperSwap(address(safe), bytes32(0), "", 0);
        vm.stopPrank();
        _grantKeeper();
        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.WrongSwapMode.selector);
        module.executeKeeperSwap(address(safe), bytes32(0), "", 0);
    }

    function test_executor_onlyRunsForAnEtherFiSafe() public {
        vm.expectRevert(EnsoSwapExecutor.OnlyEtherFiSafe.selector);
        executor.swap(address(usdc), address(usdc), 0, address(usdc), abi.encodeCall(IERC20.approve, (address(this), type(uint256).max)), 0);
        assertEq(usdc.allowance(address(executor), address(this)), 0);
    }

    function test_executor_constructorRevertsForZeroDataProvider() public {
        vm.expectRevert(EnsoSwapExecutor.InvalidInput.selector);
        new EnsoSwapExecutor(address(0));
    }

    function test_keeperSwap_returnsUnspentInputToTheSafe() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        _warpPastDelay();

        bytes memory route = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT / 2, order.dstToken, address(executor), MIN_OUT));
        vm.prank(keeper);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);

        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT / 2);
        assertEq(usdc.balanceOf(address(executor)), 0);
        assertEq(usdc.allowance(address(executor), address(ensoRouter)), 0);
    }

    function test_keeperSwap_leavesTokensSentToTheExecutorByMistake() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        _warpPastDelay();
        deal(address(usdc), address(executor), 7);
        MockERC20(order.dstToken).mint(address(executor), 9);

        bytes memory route = abi.encodeCall(EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT / 2, order.dstToken, address(executor), MIN_OUT));
        vm.prank(keeper);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);

        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT / 2);
        assertEq(IERC20(order.dstToken).balanceOf(address(safe)), MIN_OUT);
        assertEq(usdc.balanceOf(address(executor)), 7);
        assertEq(IERC20(order.dstToken).balanceOf(address(executor)), 9);
    }

    function test_recoverTokens_sendsStrayTokensToTheRecipient() public {
        deal(address(usdc), address(executor), 7);
        address receiver = makeAddr("receiver");

        vm.expectEmit(true, true, true, true, address(executor));
        emit EnsoSwapExecutor.TokensRecovered(address(usdc), receiver, 5);
        vm.prank(owner);
        executor.recoverTokens(address(usdc), receiver, 5);

        assertEq(usdc.balanceOf(receiver), 5);
        assertEq(usdc.balanceOf(address(executor)), 2);
    }

    function test_recoverTokens_onlyAdminTimelock() public {
        deal(address(usdc), address(executor), 7);
        address[3] memory callers = [address(safe), keeper, makeAddr("admin")];
        bytes32 adminRole = roleRegistry.ADMIN_ROLE();
        vm.prank(owner);
        roleRegistry.grantRole(adminRole, callers[2]);

        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
            executor.recoverTokens(address(usdc), callers[i], 7);
        }
        assertEq(usdc.balanceOf(address(executor)), 7);
    }

    function test_recoverTokens_rejectsZeroRecipientOrAmount() public {
        deal(address(usdc), address(executor), 7);
        vm.startPrank(owner);
        vm.expectRevert(EnsoSwapExecutor.InvalidInput.selector);
        executor.recoverTokens(address(usdc), address(0), 7);
        vm.expectRevert(EnsoSwapExecutor.InvalidInput.selector);
        executor.recoverTokens(address(usdc), owner, 0);
        vm.stopPrank();
    }

    // The router holds the role here, so only the reentrancy guard keeps it from taking the member's funds.
    function test_recoverTokens_cannotRunDuringASwap() public {
        bytes32 role = roleRegistry.ADMIN_TIMELOCK_ROLE();
        vm.prank(owner);
        roleRegistry.grantRole(role, address(ensoRouter));
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        _warpPastDelay();

        bytes memory recover = abi.encodeCall(EnsoSwapExecutor.recoverTokens, (address(usdc), address(ensoRouter), 1));
        bytes memory route = abi.encodeCall(EnsoRouterStub.swapToWithHook, (address(usdc), SRC_AMOUNT - 1, order.dstToken, address(executor), MIN_OUT, address(executor), recover));
        vm.prank(keeper);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);

        assertFalse(ensoRouter.hookSucceeded());
        assertEq(ensoRouter.hookResult(), abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        assertEq(usdc.balanceOf(address(safe)), 1);
    }

    // A user withdrawal takes the safe's single CashModule slot, which drops the module's hold and its order.
    function test_keeperSwap_isClearedWhenCashModuleReplacesTheHold() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);

        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = SRC_AMOUNT;
        address withdrawRecipient = makeAddr("withdrawRecipient");
        bytes32 digest = keccak256(abi.encodePacked(CashVerificationLib.REQUEST_WITHDRAWAL_METHOD, block.chainid, address(safe), safe.nonce(), abi.encode(tokens, amounts, withdrawRecipient))).toEthSignedMessageHash();
        (address[] memory wSigners, bytes[] memory wSigs) = _twoSig(digest);
        cashModule.requestWithdrawal(address(safe), tokens, amounts, withdrawRecipient, wSigners, wSigs);

        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, withdrawRecipient);
        _warpPastDelay();
        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.WrongSwapMode.selector);
        module.executeKeeperSwap(address(safe), id, _keeperRoute(order, MIN_OUT), MIN_OUT);
    }

    function test_keeperSwap_usesTheRouterPinnedAtRequest() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        vm.prank(moduleAdmin);
        module.setEnsoRouter(address(0x1234));
        _warpPastDelay();

        vm.prank(keeper);
        module.executeKeeperSwap(address(safe), id, _keeperRoute(order, MIN_OUT), MIN_OUT);
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
    }

    function test_keeperSwap_expiryReleasesHold() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        bytes32 id = _requestKeeper(order);
        vm.warp(order.deadline + 1);
        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.OrderExpired.selector);
        module.executeKeeperSwap(address(safe), id, _keeperRoute(order, MIN_OUT), MIN_OUT);
        module.cancelExpiredSwap(address(safe));
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_keeperSwap_signedCancelReleasesHold() public {
        _requestKeeper(_keeperOrder());
        (address[] memory signers, bytes[] memory sigs) = _signCancel();
        module.cancelSwap(address(safe), signers, sigs);
        assertEq(module.getOrder(address(safe)).srcToken, address(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(0));
    }

    function test_requestKeeperSwap_rejectsASignedRouteSignature() public {
        EnsoSwapModule.Order memory order = _keeperOrder();
        uint256 nonce = safe.nonce();
        (address[] memory signers, bytes[] memory sigs) = _signRequest(order, _swapData(SRC_AMOUNT));
        vm.expectRevert(EnsoSwapModule.InvalidSignatures.selector);
        module.requestKeeperSwap(address(safe), order, signers, sigs);

        assertEq(safe.nonce(), nonce);
        assertEq(module.getSwap(address(safe)).swapId, bytes32(0));
    }

    /// @dev Each case is a valid, correctly signed keeper order with one field changed, so a request
    ///      that goes through means the check for that field is gone.
    function _expectKeeperRequestRejected(EnsoSwapModule.Order memory bad) internal {
        (address[] memory signers, bytes[] memory sigs) = _signKeeper(bad);
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        module.requestKeeperSwap(address(safe), bad, signers, sigs);
    }

    function test_requestKeeperSwap_rejectsACrossChainOrder() public {
        EnsoSwapModule.Order memory bad = _keeperOrder();
        bad.dstChainId = DST_CHAIN;
        _expectKeeperRequestRejected(bad);
    }

    function test_requestKeeperSwap_rejectsARecipientOtherThanTheSafe() public {
        EnsoSwapModule.Order memory bad = _keeperOrder();
        bad.recipient = recipient;
        _expectKeeperRequestRejected(bad);
    }

    function test_requestKeeperSwap_rejectsTheSameTokenOnBothSides() public {
        EnsoSwapModule.Order memory bad = _keeperOrder();
        bad.dstToken = bad.srcToken;
        _expectKeeperRequestRejected(bad);
    }

    function test_requestKeeperSwap_rejectsAnInputWithNoHold() public {
        EnsoSwapModule.Order memory bad = _keeperOrder();
        bad.srcToken = address(new MockERC20("Non-collateral", "NC", 18)); // no hold, so nothing to wait for
        _expectKeeperRequestRejected(bad);
    }

    function test_requestKeeperSwap_rejectsANativeInput() public {
        EnsoSwapModule.Order memory bad = _keeperOrder();
        bad.srcToken = NATIVE_TOKEN;
        _expectKeeperRequestRejected(bad);
    }

    function test_requestKeeperSwap_rejectsADeadlineMoreThanAnHourAway() public {
        EnsoSwapModule.Order memory bad = _keeperOrder();
        bad.deadline = block.timestamp + 1 hours + 1;
        _expectKeeperRequestRejected(bad);
    }

    function test_requestKeeperSwap_rejectsANativeOutput() public {
        EnsoSwapModule.Order memory bad = _keeperOrder();
        bad.dstToken = NATIVE_TOKEN;
        _expectKeeperRequestRejected(bad);
    }

    function test_keeperSwap_upgradeKeepsAHeldSignedRouteOrder() public {
        LegacyEnsoStorage legacy = new LegacyEnsoStorage();
        EnsoSwapModule upgraded = new EnsoSwapModule(address(dataProvider), tradingSafeFactory, address(executor));
        vm.prank(owner);
        module.upgradeToAndCall(address(legacy), "");

        EnsoSwapModule.Order memory order = _baseOrder();
        bytes32 id = _expectedSwapId(order, safe.nonce());
        bytes memory route = _swapData(SRC_AMOUNT);
        LegacyEnsoStorage(address(module)).seed(ICashModule(address(cashModule)), address(safe), LegacyEnsoStorage.LegacySwap(order, route, id, address(ensoRouter), 0, true));

        vm.prank(owner);
        module.upgradeToAndCall(address(upgraded), "");
        _grantKeeper();

        EnsoSwapModule.StoredSwap memory stored = module.getSwap(address(safe));
        assertEq(stored.swapId, id);
        assertEq(stored.swapData, route);
        assertFalse(stored.keeperRouted);

        _warpPastDelay();
        vm.prank(keeper);
        vm.expectRevert(EnsoSwapModule.WrongSwapMode.selector);
        module.executeKeeperSwap(address(safe), id, route, MIN_OUT);
        _executeAsKeeper();
        assertEq(ensoRouter.pulled(), SRC_AMOUNT);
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
        new EnsoSwapModule(address(dataProvider), address(0), address(executor));
    }

    function test_constructor_requiresAnExecutorOnlyWhereThereIsACashModule() public {
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new EnsoSwapModule(address(dataProvider), tradingSafeFactory, address(0));

        vm.mockCall(address(dataProvider), abi.encodeWithSelector(EtherFiDataProvider.getCashModule.selector), abi.encode(address(0)));
        assertEq(new EnsoSwapModule(address(dataProvider), tradingSafeFactory, address(0)).keeperSwapExecutor(), address(0));
    }

    function test_initialize_revertsOnZeroConfig() public {
        address impl = address(new EnsoSwapModule(address(dataProvider), tradingSafeFactory, address(executor)));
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

        address immediateModuleImpl = address(new EnsoSwapModule(address(immediateDataProvider), tradingSafeFactory, address(executor)));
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

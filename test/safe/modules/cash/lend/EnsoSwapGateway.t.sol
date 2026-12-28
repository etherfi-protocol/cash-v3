// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { CREATE3 } from "solady/utils/CREATE3.sol";

import { UUPSProxy } from "../../../../../src/UUPSProxy.sol";
import { EnsoSwapExecutor } from "../../../../../src/enso/EnsoSwapExecutor.sol";
import { EnsoSwapModule } from "../../../../../src/enso/EnsoSwapModule.sol";
import { ModuleCheckBalance } from "../../../../../src/modules/ModuleCheckBalance.sol";
import { CashGatewayTestSetup } from "./CashGatewayTestSetup.t.sol";

/// @dev Minimal Enso Router stand-in: pulls the input from the caller (the safe) and, for the
///      same-chain shape, pays a pre-funded output to the recipient. Lets the sandwich be asserted
///      against the real LendGateway without live Enso calldata.
contract EnsoRouterStub {
    function swap(address token, uint256 amount) external {
        IERC20(token).transferFrom(msg.sender, address(this), amount);
    }

    /// @dev Makes `hookData` call to `hookTarget` before the pull, standing in for a callback-capable route.
    function swapWithHook(address token, uint256 amount, address hookTarget, bytes calldata hookData) external {
        (bool ok, bytes memory reason) = hookTarget.call(hookData);
        if (!ok) assembly { revert(add(reason, 32), mload(reason)) }
        IERC20(token).transferFrom(msg.sender, address(this), amount);
    }

    function swapTo(address srcToken, uint256 srcAmount, address dstToken, address recipient, uint256 dstAmount) external {
        IERC20(srcToken).transferFrom(msg.sender, address(this), srcAmount);
        IERC20(dstToken).transfer(recipient, dstAmount);
    }
}

/**
 * @title EnsoSwapGatewayTest
 * @notice Exercises EnsoSwapModule's Aave sandwich against the real LendGateway: a gateway safe's
 *         input may be supplied to Aave, so the request-time sourcing (CashModule hold) and the
 *         module's execute-time bookends must withdraw it back, swap, and re-supply a same-chain
 *         output delivered to the safe. Runs on the Optimism fork under the lend profile.
 */
contract EnsoSwapGatewayTest is CashGatewayTestSetup {
    using MessageHashUtils for bytes32;

    EnsoSwapModule internal swapModule;
    EnsoRouterStub internal router;
    address internal keeper = makeAddr("keeper");
    EnsoSwapExecutor internal executor;
    address internal tradingSafeFactory = makeAddr("tradingSafeFactory");
    address internal destinationRecipient;

    uint256 internal constant SRC_AMOUNT = 1_000e6;
    uint256 internal constant OUT_AMOUNT = 1 ether;

    function setUp() public override {
        super.setUp();

        destinationRecipient = CREATE3.predictDeterministicAddress(keccak256(abi.encode("TradingSafe", address(safe))), tradingSafeFactory);
        router = new EnsoRouterStub();
        executor = new EnsoSwapExecutor(address(dataProvider));
        address impl = address(new EnsoSwapModule(address(dataProvider), tradingSafeFactory, address(executor)));
        swapModule = EnsoSwapModule(address(new UUPSProxy(
            impl,
            abi.encodeWithSelector(EnsoSwapModule.initialize.selector, address(roleRegistry), address(router))
        )));
        _enableModule(address(swapModule));

        vm.startPrank(owner);
        cashModule.configureModulesCanRequestWithdraw(_addr1(address(swapModule)), _bool1(true));
        // The sandwich drives gateway withdraw / supply on the safe's behalf, so it must be an authorized driver.
        gw.setDriver(address(swapModule), true);
        vm.stopPrank();
    }

    // The whole flow sources from Aave: request-time sourcing pulls the supplied input loose, and the
    // executed same-chain swap re-supplies the output to Aave as collateral. Nothing is left loose.
    function test_executeSwap_sourcesInputFromAaveAndResuppliesSameChainOutput() public {
        _supplyToGateway(address(safe), address(usdc), SRC_AMOUNT);
        assertEq(usdc.balanceOf(address(safe)), 0, "fixture: input sits in Aave, not loose");

        deal(address(weETH), address(router), OUT_AMOUNT);
        EnsoSwapModule.Order memory order = _sameChainOrderToSafe();
        bytes memory swapData = abi.encodeCall(
            EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(weETH), address(safe), OUT_AMOUNT)
        );
        _request(order, swapData);

        // Request-time sourcing (CashModule hold) pulled the input out of Aave into the safe.
        assertApproxEqAbs(gw.suppliedOf(address(safe), address(usdc)), 0, 1, "input not pulled from Aave at request");
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT, "input not loose after request");

        _warpPastDelay();
        vm.prank(keeper);
        swapModule.executeSwap(address(safe));

        assertEq(usdc.balanceOf(address(safe)), 0, "input not consumed by the router");
        assertApproxEqAbs(gw.suppliedOf(address(safe), address(weETH)), OUT_AMOUNT, 1, "output not re-supplied to Aave");
        assertEq(weETH.balanceOf(address(safe)), 0, "output left loose in safe");
    }

    // The keeper-routed path keeps both bookends: the input comes out of Aave at request, the route runs
    // through the executor, and the output it hands back is re-supplied as collateral.
    function test_executeKeeperSwap_sourcesInputFromAaveAndResuppliesOutput() public {
        _supplyToGateway(address(safe), address(usdc), SRC_AMOUNT);
        deal(address(weETH), address(router), OUT_AMOUNT);
        bytes32 keeperRole = swapModule.ENSO_SWAP_KEEPER_ROLE();
        vm.prank(owner);
        roleRegistry.grantRole(keeperRole, keeper);

        EnsoSwapModule.Order memory order = _sameChainOrderToSafe();
        order.deadline = block.timestamp + 1 hours; // a keeper-routed order may stay open for an hour at most
        uint256 nonce = safe.nonce();
        bytes32 digest = keccak256(abi.encodePacked(
            keccak256("EnsoSwapModule.requestKeeperSwap"),
            block.chainid,
            address(swapModule),
            nonce,
            address(safe),
            abi.encode(order),
            swapModule.getEnsoRouter()
        )).toEthSignedMessageHash();
        (address[] memory signers, bytes[] memory sigs) = _twoSig(digest);
        swapModule.requestKeeperSwap(address(safe), order, signers, sigs);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT, "input not loose after request");

        _warpPastDelay();
        bytes memory route = abi.encodeCall(
            EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(weETH), address(executor), OUT_AMOUNT)
        );
        bytes32 swapId = keccak256(abi.encode(block.chainid, address(swapModule), address(safe), nonce, order));
        vm.prank(keeper);
        swapModule.executeKeeperSwap(address(safe), swapId, route, OUT_AMOUNT);

        assertEq(usdc.balanceOf(address(safe)), 0, "input not consumed by the router");
        assertApproxEqAbs(gw.suppliedOf(address(safe), address(weETH)), OUT_AMOUNT, 1, "output not re-supplied to Aave");
        assertEq(weETH.balanceOf(address(safe)), 0, "output left loose in safe");
        assertEq(weETH.balanceOf(address(executor)), 0, "output left in the executor");
    }

    // The execute-time front bookend: the input was loose at request (no pull), then got supplied into
    // Aave during the withdrawal delay. executeSwap must pull the shortfall back out to fund the swap.
    function test_executeSwap_pullsShortfallSuppliedDuringDelay() public {
        deal(address(usdc), address(safe), SRC_AMOUNT);
        _request(_crossChainOrder(), abi.encodeCall(EnsoRouterStub.swap, (address(usdc), SRC_AMOUNT)));

        // Simulate the loose input landing in Aave during the delay window.
        vm.startPrank(driver);
        gw.supply(address(safe), address(usdc), SRC_AMOUNT);
        gw.setUsingAsCollateral(address(safe), address(usdc), true);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(safe)), 0, "fixture: input moved into Aave");

        _warpPastDelay();
        vm.prank(keeper);
        swapModule.executeSwap(address(safe));

        assertApproxEqAbs(gw.suppliedOf(address(safe), address(usdc)), 0, 2, "shortfall not pulled from Aave at execute");
        assertEq(usdc.balanceOf(address(safe)), 0, "input not consumed by the router");
    }

    // The sandwich is engine-gated: a legacy safe's swap must not touch Aave — the output stays loose
    // where the DebtManager can see it.
    function test_executeSwap_legacySafe_outputStaysLoose() public {
        _forceLegacyEngine(address(safe));
        deal(address(usdc), address(safe), SRC_AMOUNT);
        deal(address(weETH), address(router), OUT_AMOUNT);

        EnsoSwapModule.Order memory order = _sameChainOrderToSafe();
        bytes memory swapData = abi.encodeCall(
            EnsoRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(weETH), address(safe), OUT_AMOUNT)
        );
        _request(order, swapData);
        _warpPastDelay();

        vm.prank(keeper);
        swapModule.executeSwap(address(safe));

        assertEq(weETH.balanceOf(address(safe)), OUT_AMOUNT, "output must stay loose in the safe");
        assertEq(gw.suppliedOf(address(safe), address(weETH)), 0, "output must not be supplied to Aave");
    }

    // L-01: a callback during the router call places a new hold on the input before the router pulls it.
    // The hold's request-time balance check passes, so only the post-call check can reject the under-backed hold.
    function test_executeSwap_revertsWhenCallbackHoldIsUnderBacked() public {
        deal(address(usdc), address(safe), SRC_AMOUNT);
        bytes memory innerSwapData = abi.encodeCall(EnsoRouterStub.swap, (address(usdc), SRC_AMOUNT));
        _request(_crossChainOrder(), abi.encodeCall(
            EnsoRouterStub.swapWithHook, (address(usdc), SRC_AMOUNT, address(swapModule), _requestCalldataAtNonce(_crossChainOrder(), innerSwapData, safe.nonce() + 1))
        ));
        _warpPastDelay();

        vm.expectRevert(ModuleCheckBalance.PendingWithdrawalUnderBacked.selector);
        vm.prank(keeper);
        swapModule.executeSwap(address(safe));
    }

    // ---- Helpers ----

    function _sameChainOrderToSafe() internal view returns (EnsoSwapModule.Order memory) {
        return EnsoSwapModule.Order({
            srcToken: address(usdc),
            srcAmount: SRC_AMOUNT,
            dstChainId: block.chainid,
            dstToken: address(weETH),
            recipient: address(safe),
            minOut: OUT_AMOUNT,
            deadline: block.timestamp + 3 days
        });
    }

    function _crossChainOrder() internal returns (EnsoSwapModule.Order memory) {
        return EnsoSwapModule.Order({
            srcToken: address(usdc),
            srcAmount: SRC_AMOUNT,
            dstChainId: 1,
            dstToken: makeAddr("dstToken"),
            recipient: destinationRecipient,
            minOut: 1,
            deadline: block.timestamp + 3 days
        });
    }

    function _request(EnsoSwapModule.Order memory order, bytes memory swapData) internal {
        (bool ok, bytes memory reason) = address(swapModule).call(_requestCalldataAtNonce(order, swapData, safe.nonce()));
        if (!ok) assembly { revert(add(reason, 32), mload(reason)) }
    }

    function _requestCalldataAtNonce(EnsoSwapModule.Order memory order, bytes memory swapData, uint256 nonce) internal view returns (bytes memory) {
        bytes32 digest = keccak256(abi.encodePacked(
            keccak256("EnsoSwapModule.requestSwap"),
            block.chainid,
            address(swapModule),
            nonce,
            address(safe),
            abi.encode(order),
            keccak256(swapData),
            swapModule.getEnsoRouter()
        )).toEthSignedMessageHash();
        (address[] memory signers, bytes[] memory sigs) = _twoSig(digest);
        return abi.encodeCall(EnsoSwapModule.requestSwap, (address(safe), order, swapData, signers, sigs));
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

    function _warpPastDelay() internal {
        (uint64 withdrawalDelay,,) = cashModule.getDelays();
        vm.warp(block.timestamp + withdrawalDelay + 1);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/interfaces/IERC20Metadata.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { Test } from "forge-std/Test.sol";

import { ICashModule } from "../../../../src/interfaces/ICashModule.sol";
import { IOpenOceanCaller, OpenOceanSwapDescription } from "../../../../src/interfaces/IOpenOcean.sol";
import { OpenOceanSwapModule, ModuleBase, ModuleCheckBalance } from "../../../../src/modules/openocean-swap/OpenOceanSwapModule.sol";
import { ArrayDeDupLib, EtherFiDataProvider, EtherFiSafe, EtherFiSafeErrors, SafeTestSetup, IDebtManager } from "../../SafeTestSetup.t.sol";
import { EtherFiSafeErrors } from "../../../../src/safe/EtherFiSafeErrors.sol";
import { CashVerificationLib } from "../../../../src/libraries/CashVerificationLib.sol";
import { UUPSProxy } from "../../../../src/UUPSProxy.sol";
import { IEtherFiDataProvider } from "../../../../src/interfaces/IEtherFiDataProvider.sol";

contract CallbackOpenOceanRouter {
    ICashModule internal immutable cashModule;

    constructor(ICashModule _cashModule) {
        cashModule = _cashModule;
    }

    function swap(
        IOpenOceanCaller,
        OpenOceanSwapDescription calldata desc,
        IOpenOceanCaller.CallDescription[] calldata
    ) external returns (uint256 returnAmount) {
        // Place a hold while the input is still in the Safe, then consume the same input.
        cashModule.requestWithdrawalByModule(msg.sender, address(desc.srcToken), desc.amount);
        desc.srcToken.transferFrom(msg.sender, address(this), desc.amount);
        desc.dstToken.transfer(desc.dstReceiver, desc.minReturnAmount);
        return desc.minReturnAmount;
    }
}

contract OpenOceanSwapModuleTest is SafeTestSetup {
    using MessageHashUtils for bytes32;

    OpenOceanSwapModule public openOceanSwapModule;
    address public openOceanSwapRouter = 0x6352a56caadC4F1E25CD6c75970Fa768A3304e64;
    address public ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    function setUp() public override {
        super.setUp();

        openOceanSwapModule = OpenOceanSwapModule(address(new UUPSProxy(address(new OpenOceanSwapModule(openOceanSwapRouter, address(dataProvider))), abi.encodeCall(OpenOceanSwapModule.initialize, (address(IEtherFiDataProvider(address(dataProvider)).roleRegistry()))))));

        address[] memory modules = new address[](1);
        modules[0] = address(openOceanSwapModule);

        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;

        vm.prank(owner);
        dataProvider.configureModules(modules, shouldWhitelist);

        bytes[] memory setupData = new bytes[](1);

        _configureModules(modules, shouldWhitelist, setupData);
    }

    function test_swap_worksWithERC20toERC20() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        uint256 balanceBefore = weETH.balanceOf(address(safe));

        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);

        uint256 nonceAfter = safe.nonce();
        uint256 balanceAfter = weETH.balanceOf(address(safe));

        assertEq(nonceBefore + 1, nonceAfter);
        assertGt(balanceAfter, balanceBefore);
    }

    function test_swap_worksWithERC20toNative() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = ETH;
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        uint256 balanceBefore = address(safe).balance;

        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);

        uint256 balanceAfter = address(safe).balance;

        assertGt(balanceAfter, balanceBefore);
    }

    function test_swap_worksWithNativeToERC20() public {
        address fromAsset = ETH;
        uint256 fromAssetAmount = 1 ether;
        address toAsset = address(usdc);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            18
        );

        deal(address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        uint256 balanceBefore = usdc.balanceOf(address(safe));

        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);

        uint256 balanceAfter = usdc.balanceOf(address(safe));

        assertGt(balanceAfter, balanceBefore);
    }

    function test_swap_revertsWhenSwappingToSameAsset() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(usdc); // Same asset
        uint256 minToAssetAmount = 1;
        bytes memory swapData = "";

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        vm.expectRevert(OpenOceanSwapModule.SwappingToSameAsset.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_revertsWhenInsufficientERC20Balance() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        // Not providing any balance to the safe
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        vm.expectRevert(ModuleCheckBalance.InsufficientAvailableBalanceOnSafe.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_failsWhenPendingWithdrawalBlocksIt() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 1;

        deal(address(usdc), address(safe), fromAssetAmount);

        address[] memory tokens = new address[](1);
        tokens[0] = address(fromAsset);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1;
        _requestWithdrawal(tokens, amounts, address(1));

        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        vm.expectRevert(ModuleCheckBalance.InsufficientAvailableBalanceOnSafe.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_revertsWhenCallbackCreatesUnderBackedHold() public {
        CallbackOpenOceanRouter callbackRouter = new CallbackOpenOceanRouter(cashModule);
        OpenOceanSwapModule callbackModule = OpenOceanSwapModule(address(new UUPSProxy(address(new OpenOceanSwapModule(address(callbackRouter), address(dataProvider))), abi.encodeCall(OpenOceanSwapModule.initialize, (address(roleRegistry))))));

        address[] memory modules = new address[](2);
        modules[0] = address(callbackModule);
        modules[1] = address(callbackRouter);
        bool[] memory shouldWhitelist = new bool[](2);
        shouldWhitelist[0] = true;
        shouldWhitelist[1] = true;

        vm.startPrank(owner);
        dataProvider.configureModules(modules, shouldWhitelist);
        address[] memory withdrawalModules = new address[](1);
        withdrawalModules[0] = address(callbackRouter);
        bool[] memory enableWithdrawal = new bool[](1);
        enableWithdrawal[0] = true;
        cashModule.configureModulesCanRequestWithdraw(withdrawalModules, enableWithdrawal);
        vm.stopPrank();

        address[] memory safeModules = new address[](1);
        safeModules[0] = address(callbackModule);
        bool[] memory enableSafeModule = new bool[](1);
        enableSafeModule[0] = true;
        _configureModules(safeModules, enableSafeModule, new bytes[](1));

        uint256 fromAssetAmount = 100e6;
        uint256 minToAssetAmount = 1;
        deal(address(usdc), address(safe), fromAssetAmount);
        deal(address(weETH), address(callbackRouter), minToAssetAmount);

        OpenOceanSwapDescription memory desc = OpenOceanSwapDescription({
            srcToken: IERC20(address(usdc)),
            dstToken: IERC20(address(weETH)),
            srcReceiver: address(callbackRouter),
            dstReceiver: address(safe),
            amount: fromAssetAmount,
            minReturnAmount: minToAssetAmount,
            guaranteedAmount: minToAssetAmount,
            flags: 0,
            referrer: address(0),
            permit: ""
        });
        IOpenOceanCaller.CallDescription[] memory calls = new IOpenOceanCaller.CallDescription[](0);
        bytes memory swapData = abi.encodeCall(
            CallbackOpenOceanRouter.swap,
            (IOpenOceanCaller(address(0)), desc, calls)
        );
        (address[] memory owners, bytes[] memory signatures) = _createSwapSignaturesFor(
            callbackModule,
            safe.nonce(),
            address(usdc),
            address(weETH),
            fromAssetAmount,
            minToAssetAmount,
            swapData
        );

        vm.expectRevert(ModuleCheckBalance.PendingWithdrawalUnderBacked.selector);
        callbackModule.swap(address(safe), address(usdc), address(weETH), fromAssetAmount, minToAssetAmount, swapData, owners, signatures);

        assertEq(usdc.balanceOf(address(safe)), fromAssetAmount, "revert should restore Safe input");
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0, "callback hold should roll back");
    }

    function test_swap_revertsWhenInsufficientNativeBalance() public {
        address fromAsset = ETH;
        uint256 fromAssetAmount = 1 ether;
        address toAsset = address(usdc);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            18
        );

        // Not providing any ETH to the safe
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        vm.expectRevert(ModuleCheckBalance.InsufficientAvailableBalanceOnSafe.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_revertsWhenZeroMinimumOutput() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 0; // Zero minimum output
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        vm.expectRevert(ModuleBase.InvalidInput.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_revertsWithInvalidSignature() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        // Create signature with wrong parameters (different amount)
        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount + 1, minToAssetAmount, swapData);

        vm.expectRevert(OpenOceanSwapModule.InvalidSignatures.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_revertsWhenNonAdminSigner() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        // Try with non-admin signer
        address nonAdmin = makeAddr("nonAdmin");
        owners[0] = nonAdmin;

        vm.expectRevert(abi.encodeWithSelector(EtherFiSafeErrors.InvalidSigner.selector, 0));
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_correctlyIncrementsNonce() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 10e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid),
            address(safe),
            address(safe),
            fromAsset,
            toAsset,
            fromAssetAmount,
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);

        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);

        uint256 nonceAfter = safe.nonce();
        assertEq(nonceAfter, nonceBefore + 1);

        // Try to reuse the same signature (should fail due to nonce increment)
        vm.expectRevert(OpenOceanSwapModule.InvalidSignatures.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_whenMinimumOutputExceeds() public {
        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        // Set very high minimum output that can't be achieved
        uint256 minToAssetAmount = 1000 ether;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        vm.expectRevert();
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    function test_swap_reverts_whenUserCashPositionNotHealthy() public {
        vm.mockCallRevert(
            address(debtManager), 
            abi.encodeWithSelector(IDebtManager.ensureHealth.selector, address(safe)), 
            abi.encodeWithSelector(IDebtManager.AccountUnhealthy.selector)
        );

        address fromAsset = address(usdc);
        uint256 fromAssetAmount = 100e6;
        address toAsset = address(weETH);
        uint256 minToAssetAmount = 1;
        bytes memory swapData = getQuoteOpenOcean(
            vm.toString(block.chainid), 
            address(safe), 
            address(safe), 
            fromAsset, 
            toAsset, 
            fromAssetAmount, 
            IERC20Metadata(fromAsset).decimals()
        );

        deal(address(usdc), address(safe), fromAssetAmount);
        
        uint256 nonceBefore = safe.nonce();

        (address[] memory owners, bytes[] memory signatures) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);

        vm.expectRevert(IDebtManager.AccountUnhealthy.selector);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData, owners, signatures);
    }

    
    function _swapAndVerifyNonce(address fromAsset, address toAsset, uint256 fromAssetAmount, uint256 minToAssetAmount, uint256 nonceBefore) internal {
        // Use a smaller amount for the second swap to avoid price impact issues
        // The OpenOcean API quotes against live state, not the forked state
        uint256 smallAmount = fromAssetAmount / 10;
        bytes memory swapData2 = getQuoteOpenOcean(
            vm.toString(block.chainid),
            address(safe),
            address(safe),
            fromAsset,
            toAsset,
            smallAmount,
            IERC20Metadata(fromAsset).decimals()
        );
        (address[] memory owners2, bytes[] memory signatures2) = _createSwapSignatures(nonceBefore, fromAsset, toAsset, smallAmount, minToAssetAmount, swapData2);
        openOceanSwapModule.swap(address(safe), fromAsset, toAsset, smallAmount, minToAssetAmount, swapData2, owners2, signatures2);

        uint256 nonceFinal = safe.nonce();
        assertEq(nonceFinal, nonceBefore + 1);
    }

    function _createSwapSignatures(
        uint256 nonceBefore, 
        address fromAsset, 
        address toAsset, 
        uint256 fromAssetAmount, 
        uint256 minToAssetAmount, 
        bytes memory swapData
    ) internal view returns (address[] memory, bytes[] memory) {
        return _createSwapSignaturesFor(openOceanSwapModule, nonceBefore, fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData);
    }

    function _createSwapSignaturesFor(
        OpenOceanSwapModule targetModule,
        uint256 nonceBefore,
        address fromAsset,
        address toAsset,
        uint256 fromAssetAmount,
        uint256 minToAssetAmount,
        bytes memory swapData
    ) internal view returns (address[] memory, bytes[] memory) {
        bytes32 digestHash = keccak256(abi.encodePacked(
            targetModule.SWAP_SIG(),
            block.chainid,
            address(targetModule),
            nonceBefore,
            address(safe),
            abi.encode(fromAsset, toAsset, fromAssetAmount, minToAssetAmount, swapData)
        )).toEthSignedMessageHash();

        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(owner1Pk, digestHash);
        bytes memory signature1 = abi.encodePacked(r1, s1, v1);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(owner2Pk, digestHash);
        bytes memory signature2 = abi.encodePacked(r2, s2, v2);

        address[] memory owners = new address[](2);
        owners[0] = owner1;
        owners[1] = owner2;

        bytes[] memory signatures = new bytes[](2);
        signatures[0] = signature1;
        signatures[1] = signature2;

        return (owners, signatures);
    }

    function getQuoteOpenOcean(
        string memory chainId,
        address from,
        address to,
        address srcToken,
        address dstToken,
        uint256 amount,
        uint8 srcTokenDecimals
    ) internal returns (bytes memory data) {
        string[] memory inputs = new string[](10);
        inputs[0] = "npx";
        inputs[1] = "tsx";
        inputs[2] = "test/getQuoteOpenOcean.ts";
        inputs[3] = chainId;
        inputs[4] = vm.toString(from);
        inputs[5] = vm.toString(to);
        inputs[6] = vm.toString(srcToken);
        inputs[7] = vm.toString(dstToken);
        inputs[8] = vm.toString(amount);
        inputs[9] = vm.toString(srcTokenDecimals);

        return vm.ffi(inputs);
    }

    function _requestWithdrawal(address[] memory tokens, uint256[] memory amounts, address recipient) internal {
        bytes32 digestHash = keccak256(abi.encodePacked(CashVerificationLib.REQUEST_WITHDRAWAL_METHOD, block.chainid, address(safe), safe.nonce(), abi.encode(tokens, amounts, recipient))).toEthSignedMessageHash();

        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(owner1Pk, digestHash);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(owner2Pk, digestHash);

        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;

        bytes[] memory signatures = new bytes[](2);
        signatures[0] = abi.encodePacked(r1, s1, v1);
        signatures[1] = abi.encodePacked(r2, s2, v2);

        cashModule.requestWithdrawal(address(safe), tokens, amounts, recipient, signers, signatures);
    }
}

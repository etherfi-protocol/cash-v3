// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";

import { RefundDispatcher, Ownable, IERC20, UUPSUpgradeable } from "../../src/refund-dispatcher/RefundDispatcher.sol";
import { UUPSProxy } from "../../src/UUPSProxy.sol";

contract RefundDispatcherTest is Test {
    RefundDispatcher public refundDispatcher;
    address public owner = makeAddr("owner");
    address public refundWalletOnOptimism = makeAddr("refundWalletOnOptimism");

    function setUp() public {
        string memory mainnetRpc = vm.envString("MAINNET_RPC");
        if (bytes(mainnetRpc).length == 0) mainnetRpc = "https://mainnet.gateway.tenderly.co";
        
        vm.createSelectFork(mainnetRpc);
        address refundDispatcherImpl = address(new RefundDispatcher());
        refundDispatcher = RefundDispatcher(address(new UUPSProxy(refundDispatcherImpl, abi.encodeWithSelector(RefundDispatcher.initialize.selector, owner, refundWalletOnOptimism))));
    }

    function test_initialize() public view {
        assertEq(refundDispatcher.owner(), owner);
        assertEq(refundDispatcher.refundWalletOnOptimism(), refundWalletOnOptimism);
    }

    function test_setRefundWalletOnOptimism() public {
        address newRefundWalletOnOptimism = makeAddr("newRefundWalletOnOptimism");
        vm.prank(owner);
        vm.expectEmit(true, true, true, true);
        emit RefundDispatcher.RefundWalletSet(refundWalletOnOptimism, newRefundWalletOnOptimism);
        refundDispatcher.setRefundWalletOnOptimism(newRefundWalletOnOptimism);
        assertEq(refundDispatcher.refundWalletOnOptimism(), newRefundWalletOnOptimism);

        vm.prank(owner);
        vm.expectRevert(RefundDispatcher.InvalidInput.selector);
        refundDispatcher.setRefundWalletOnOptimism(address(0));

        vm.prank(makeAddr("notOwner"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        refundDispatcher.setRefundWalletOnOptimism(newRefundWalletOnOptimism);
    }

    function test_bridgeViaCCTP() public {
        uint256 amount = 10e6;
        deal(refundDispatcher.USDC(), address(refundDispatcher), amount);
 
        vm.prank(owner);
        vm.expectEmit(true, true, true, true);
        emit RefundDispatcher.BridgeViaCCTP(refundDispatcher.USDC(), amount, refundDispatcher.CCTP_DEST_DOMAIN_OPTIMISM(), bytes32(uint256(uint160(refundWalletOnOptimism))));
        refundDispatcher.bridgeViaCCTP(amount);

        uint256 balance = IERC20(refundDispatcher.USDC()).balanceOf(address(refundDispatcher));
        assertEq(balance, 0);
    }

    function test_bridgeViaCCTP_whenAmountIsGreaterThanBalance() public {
        uint256 amount = 10e6;
        uint256 balance = amount / 2;
        deal(refundDispatcher.USDC(), address(refundDispatcher), balance);

        vm.expectEmit(true, true, true, true);
        emit RefundDispatcher.BridgeViaCCTP(refundDispatcher.USDC(), balance, refundDispatcher.CCTP_DEST_DOMAIN_OPTIMISM(), bytes32(uint256(uint160(refundWalletOnOptimism))));
        refundDispatcher.bridgeViaCCTP(amount);

        uint256 balanceAfter = IERC20(refundDispatcher.USDC()).balanceOf(address(refundDispatcher));
        assertEq(balanceAfter, 0);
    }

    function test_onlyOwnerCanUpgradeTheContract() public {
        address newImplementation = address(new RefundDispatcher());
        vm.prank(makeAddr("notOwner"));
        vm.expectRevert(Ownable.Unauthorized.selector);
        UUPSUpgradeable(address(refundDispatcher)).upgradeToAndCall(newImplementation, "");

        vm.prank(owner);
        vm.expectEmit(true, true, true, true);
        emit IERC1967.Upgraded(newImplementation);
        UUPSUpgradeable(address(refundDispatcher)).upgradeToAndCall(newImplementation, "");
    }
}
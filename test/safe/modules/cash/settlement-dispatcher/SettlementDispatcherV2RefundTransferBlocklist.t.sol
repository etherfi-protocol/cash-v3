// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";

import { UUPSProxy } from "../../../../../src/UUPSProxy.sol";
import { SettlementDispatcherV2 } from "../../../../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { RoleRegistry } from "../../../../../src/role-registry/RoleRegistry.sol";
import { BinSponsor } from "../../../../../src/interfaces/ICashModule.sol";
import { Constants } from "../../../../../src/utils/Constants.sol";
import { MockERC20 } from "../../../../../src/mocks/MockERC20.sol";

/**
 * @notice Per-token blocklist that stops `transferFundsToRefundWallet` for selected tokens.
 * @dev Access control for the setter on every bin sponsor is covered in SettlementDispatcherV2SettingsTimelock.t.sol.
 */
contract SettlementDispatcherV2RefundTransferBlocklistTest is Test, Constants {
    bytes32 constant BRIDGER_ROLE = keccak256("SETTLEMENT_DISPATCHER_BRIDGER_ROLE");

    SettlementDispatcherV2 dispatcher;
    MockERC20 usdc;
    MockERC20 eurc;
    MockERC20 zchf;

    address owner = makeAddr("owner");
    address settingsTimelock = makeAddr("settingsTimelock");
    address bridger = makeAddr("bridger");
    address dataProvider = makeAddr("dataProvider");
    address refundWallet = makeAddr("refundWallet");

    function setUp() public {
        vm.mockCall(dataProvider, abi.encodeWithSignature("getRefundWallet()"), abi.encode(refundWallet));

        usdc = new MockERC20("USDC", "USDC", 6);
        eurc = new MockERC20("EURC", "EURC", 6);
        zchf = new MockERC20("ZCHF", "ZCHF", 18);

        vm.startPrank(owner);
        address rrImpl = address(new RoleRegistry(dataProvider));
        RoleRegistry roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));

        address impl = address(new SettlementDispatcherV2(BinSponsor.Rain, dataProvider));
        address[] memory emptyTokens = new address[](0);
        SettlementDispatcherV2.DestinationData[] memory emptyDest = new SettlementDispatcherV2.DestinationData[](0);
        dispatcher = SettlementDispatcherV2(payable(address(new UUPSProxy(
            impl, abi.encodeWithSelector(SettlementDispatcherV2.initialize.selector, address(roleRegistry), emptyTokens, emptyDest)
        ))));

        roleRegistry.grantRole(dispatcher.SETTLEMENT_DISPATCHER_TIMELOCK_ROLE(), settingsTimelock);
        roleRegistry.grantRole(BRIDGER_ROLE, bridger);
        vm.stopPrank();

        usdc.mint(address(dispatcher), 1000e6);
        eurc.mint(address(dispatcher), 1000e6);
        zchf.mint(address(dispatcher), 1000e18);
        vm.deal(address(dispatcher), 10 ether);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  SETTER
    // ═══════════════════════════════════════════════════════════════

    function test_setRefundTransferBlocked_blocksAndEmits() public {
        assertFalse(dispatcher.isRefundTransferBlocked(address(usdc)));

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferBlockedSet(address(usdc), true);
        _setBlocked(address(usdc), true);

        assertTrue(dispatcher.isRefundTransferBlocked(address(usdc)));
    }

    function test_setRefundTransferBlocked_unblocksAndEmits() public {
        _setBlocked(address(usdc), true);

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferBlockedSet(address(usdc), false);
        _setBlocked(address(usdc), false);

        assertFalse(dispatcher.isRefundTransferBlocked(address(usdc)));
    }

    function test_setRefundTransferBlocked_setsMultipleTokens() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = ETH;
        bool[] memory blocked = new bool[](2);
        blocked[0] = true;
        blocked[1] = true;

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferBlockedSet(address(usdc), true);
        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferBlockedSet(ETH, true);
        vm.prank(settingsTimelock);
        dispatcher.setRefundTransferBlocked(tokens, blocked);

        assertTrue(dispatcher.isRefundTransferBlocked(address(usdc)));
        assertTrue(dispatcher.isRefundTransferBlocked(ETH));
        assertFalse(dispatcher.isRefundTransferBlocked(address(eurc)));
    }

    function test_setRefundTransferBlocked_reverts_whenArrayLengthMismatch() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(eurc);
        bool[] memory blocked = new bool[](1);
        blocked[0] = true;

        vm.prank(settingsTimelock);
        vm.expectRevert(SettlementDispatcherV2.ArrayLengthMismatch.selector);
        dispatcher.setRefundTransferBlocked(tokens, blocked);
    }

    function test_setRefundTransferBlocked_reverts_whenTokenIsZeroAddress() public {
        vm.prank(settingsTimelock);
        vm.expectRevert(SettlementDispatcherV2.InvalidValue.selector);
        _setBlockedUnpranked(address(0), true);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  TRANSFER TO REFUND WALLET
    // ═══════════════════════════════════════════════════════════════

    function test_transferFundsToRefundWallet_reverts_whenTokenBlocked() public {
        _setBlocked(address(usdc), true);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferBlocked.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);

        assertEq(usdc.balanceOf(address(dispatcher)), 1000e6);
        assertEq(usdc.balanceOf(refundWallet), 0);
    }

    function test_transferFundsToRefundWallet_reverts_whenFullBalanceOfBlockedTokenRequested() public {
        _setBlocked(address(usdc), true);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferBlocked.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 0);
    }

    function test_transferFundsToRefundWallet_reverts_whenEthBlocked() public {
        _setBlocked(ETH, true);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferBlocked.selector);
        dispatcher.transferFundsToRefundWallet(ETH, 1 ether);

        assertEq(address(dispatcher).balance, 10 ether);
    }

    function test_transferFundsToRefundWallet_unblockedTokensStillTransfer_whenAnotherTokenBlocked() public {
        _setBlocked(address(usdc), true);

        vm.startPrank(bridger);
        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.TransferToRefundWallet(address(eurc), refundWallet, 100e6);
        dispatcher.transferFundsToRefundWallet(address(eurc), 100e6);

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.TransferToRefundWallet(address(zchf), refundWallet, 100e18);
        dispatcher.transferFundsToRefundWallet(address(zchf), 100e18);
        vm.stopPrank();

        assertEq(eurc.balanceOf(refundWallet), 100e6);
        assertEq(zchf.balanceOf(refundWallet), 100e18);
    }

    function test_transferFundsToRefundWallet_succeedsAgain_afterUnblock() public {
        _setBlocked(address(usdc), true);
        _setBlocked(address(usdc), false);

        vm.prank(bridger);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);

        assertEq(usdc.balanceOf(refundWallet), 100e6);
        assertEq(usdc.balanceOf(address(dispatcher)), 900e6);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  HELPERS
    // ═══════════════════════════════════════════════════════════════

    function _setBlocked(address token, bool blocked) internal {
        vm.prank(settingsTimelock);
        _setBlockedUnpranked(token, blocked);
    }

    function _setBlockedUnpranked(address token, bool blocked) internal {
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        bool[] memory flags = new bool[](1);
        flags[0] = blocked;
        dispatcher.setRefundTransferBlocked(tokens, flags);
    }
}

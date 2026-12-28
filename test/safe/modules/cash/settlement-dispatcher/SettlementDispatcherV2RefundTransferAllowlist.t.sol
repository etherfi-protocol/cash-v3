// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { Test } from "forge-std/Test.sol";

import { UUPSProxy } from "../../../../../src/UUPSProxy.sol";
import { BinSponsor } from "../../../../../scripts/utils/BinSponsor.sol";
import { MockERC20 } from "../../../../../src/mocks/MockERC20.sol";
import { RoleRegistry } from "../../../../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../../../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { Constants } from "../../../../../src/utils/Constants.sol";

/**
 * @notice Per-token allowlist: `transferFundsToRefundWallet` only moves tokens the settings timelock allowed.
 * @dev Access control for the setter on every bin sponsor is covered in SettlementDispatcherV2SettingsTimelock.t.sol.
 */
contract SettlementDispatcherV2RefundTransferAllowlistTest is Test, Constants {
    bytes32 constant BRIDGER_ROLE = keccak256("SETTLEMENT_DISPATCHER_BRIDGER_ROLE");
    bytes32 constant ADMIN_TIMELOCK_ROLE = keccak256("ADMIN_TIMELOCK_ROLE");

    RoleRegistry roleRegistry;
    SettlementDispatcherV2 dispatcher;
    MockERC20 usdc;
    MockERC20 eurc;
    MockERC20 zchf;

    address owner = makeAddr("owner");
    address adminTimelock = makeAddr("adminTimelock");
    address settingsTimelock = makeAddr("settingsTimelock");
    address bridger = makeAddr("bridger");
    address dataProvider = makeAddr("dataProvider");
    address refundWallet = makeAddr("refundWallet");
    address timedPauser = makeAddr("timedPauser");
    address pauseAdmin = makeAddr("pauseAdmin");

    function setUp() public {
        vm.mockCall(dataProvider, abi.encodeWithSignature("getRefundWallet()"), abi.encode(refundWallet));

        usdc = new MockERC20("USDC", "USDC", 6);
        eurc = new MockERC20("EURC", "EURC", 6);
        zchf = new MockERC20("ZCHF", "ZCHF", 18);

        vm.startPrank(owner);
        address rrImpl = address(new RoleRegistry(dataProvider));
        roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));

        dispatcher = _deploy(BinSponsor.Rain);

        roleRegistry.grantRole(dispatcher.SETTLEMENT_DISPATCHER_TIMELOCK_ROLE(), settingsTimelock);
        dispatcher.setUseSettlementDispatcherTimelock(true);
        roleRegistry.grantRole(ADMIN_TIMELOCK_ROLE, adminTimelock);
        roleRegistry.grantRole(BRIDGER_ROLE, bridger);
        roleRegistry.grantRole(roleRegistry.TIMED_PAUSER(), timedPauser);
        roleRegistry.grantRole(roleRegistry.PAUSE_ADMIN(), pauseAdmin);
        vm.stopPrank();

        _fund(dispatcher);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  SETTER
    // ═══════════════════════════════════════════════════════════════

    function test_setRefundTransferAllowed_allowsAndEmits() public {
        assertFalse(dispatcher.isRefundTransferAllowed(address(usdc)));

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferAllowedSet(address(usdc), true);
        _setAllowed(address(usdc), true);

        assertTrue(dispatcher.isRefundTransferAllowed(address(usdc)));
    }

    function test_setRefundTransferAllowed_disallowsAndEmits() public {
        _setAllowed(address(usdc), true);

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferAllowedSet(address(usdc), false);
        _setAllowed(address(usdc), false);

        assertFalse(dispatcher.isRefundTransferAllowed(address(usdc)));
    }

    function test_setRefundTransferAllowed_setsMultipleTokens() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = ETH;
        bool[] memory allowed = new bool[](2);
        allowed[0] = true;
        allowed[1] = true;

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferAllowedSet(address(usdc), true);
        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.RefundTransferAllowedSet(ETH, true);
        vm.prank(settingsTimelock);
        dispatcher.setRefundTransferAllowed(tokens, allowed);

        assertTrue(dispatcher.isRefundTransferAllowed(address(usdc)));
        assertTrue(dispatcher.isRefundTransferAllowed(ETH));
        assertFalse(dispatcher.isRefundTransferAllowed(address(eurc)));
    }

    function test_setRefundTransferAllowed_reverts_whenArrayLengthMismatch() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(eurc);
        bool[] memory allowed = new bool[](1);
        allowed[0] = true;

        vm.prank(settingsTimelock);
        vm.expectRevert(SettlementDispatcherV2.ArrayLengthMismatch.selector);
        dispatcher.setRefundTransferAllowed(tokens, allowed);
    }

    function test_setRefundTransferAllowed_reverts_whenTokenIsZeroAddress() public {
        vm.prank(settingsTimelock);
        vm.expectRevert(SettlementDispatcherV2.InvalidValue.selector);
        _setAllowedUnpranked(dispatcher, address(0), true);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  TRANSFER TO REFUND WALLET
    // ═══════════════════════════════════════════════════════════════

    function test_transferFundsToRefundWallet_reverts_forEveryToken_whenAllowlistEmpty() public {
        vm.startPrank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(address(eurc), 100e6);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(address(zchf), 100e18);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(ETH, 1 ether);
        vm.stopPrank();

        _assertUntouched();
    }

    function test_transferFundsToRefundWallet_reverts_whenTokenNotAllowed() public {
        _setAllowed(address(eurc), true);
        _setAllowed(address(zchf), true);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);

        assertEq(usdc.balanceOf(address(dispatcher)), 1000e6);
        assertEq(usdc.balanceOf(refundWallet), 0);
    }

    function test_transferFundsToRefundWallet_reverts_whenFullBalanceOfNotAllowedTokenRequested() public {
        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 0);
    }

    function test_transferFundsToRefundWallet_reverts_whenEthNotAllowed() public {
        _setAllowed(address(usdc), true);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(ETH, 1 ether);

        assertEq(address(dispatcher).balance, 10 ether);
    }

    function test_transferFundsToRefundWallet_reverts_whenPaused() public {
        _setAllowed(address(usdc), true);
        _setAllowed(ETH, true);

        vm.prank(pauseAdmin);
        dispatcher.pause();

        vm.startPrank(bridger);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 0);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        dispatcher.transferFundsToRefundWallet(ETH, 1 ether);
        vm.stopPrank();

        _assertUntouched();

        vm.prank(pauseAdmin);
        dispatcher.unpause();

        vm.prank(bridger);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);
        assertEq(usdc.balanceOf(refundWallet), 100e6);
    }

    function test_transferFundsToRefundWallet_reverts_duringTimedPause_thenWorksOnceItLifts() public {
        _setAllowed(address(usdc), true);

        vm.prank(timedPauser);
        dispatcher.pauseUntil(4 hours);

        vm.prank(bridger);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);
        _assertUntouched();

        vm.warp(block.timestamp + 4 hours);

        vm.prank(bridger);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);
        assertEq(usdc.balanceOf(refundWallet), 100e6);
    }

    function test_transferFundsToRefundWallet_transfersAllowedTokens() public {
        _setAllowed(address(eurc), true);
        _setAllowed(address(zchf), true);
        _setAllowed(ETH, true);

        vm.startPrank(bridger);
        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.TransferToRefundWallet(address(eurc), refundWallet, 100e6);
        dispatcher.transferFundsToRefundWallet(address(eurc), 100e6);

        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.TransferToRefundWallet(address(zchf), refundWallet, 100e18);
        dispatcher.transferFundsToRefundWallet(address(zchf), 100e18);

        dispatcher.transferFundsToRefundWallet(ETH, 1 ether);
        vm.stopPrank();

        assertEq(eurc.balanceOf(refundWallet), 100e6);
        assertEq(zchf.balanceOf(refundWallet), 100e18);
        assertEq(refundWallet.balance, 1 ether);
    }

    function test_transferFundsToRefundWallet_reverts_afterTokenDisallowed() public {
        _setAllowed(address(usdc), true);

        vm.prank(bridger);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);
        assertEq(usdc.balanceOf(refundWallet), 100e6);

        _setAllowed(address(usdc), false);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        dispatcher.transferFundsToRefundWallet(address(usdc), 100e6);

        assertEq(usdc.balanceOf(refundWallet), 100e6);
        assertEq(usdc.balanceOf(address(dispatcher)), 900e6);
    }

    /// @dev The allowlist applies on every bin sponsor; where useSettlementDispatcherTimelock is false, the admin timelock manages it.
    function test_transferFundsToRefundWallet_onCardOrder_requiresAllowlist() public {
        vm.prank(owner);
        SettlementDispatcherV2 cardOrder = _deploy(BinSponsor.CardOrder);
        _fund(cardOrder);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        cardOrder.transferFundsToRefundWallet(address(usdc), 100e6);

        vm.prank(adminTimelock);
        _setAllowedUnpranked(cardOrder, address(usdc), true);

        vm.prank(bridger);
        cardOrder.transferFundsToRefundWallet(address(usdc), 100e6);
        assertEq(usdc.balanceOf(refundWallet), 100e6);
    }

    // ═══════════════════════════════════════════════════════════════
    //                  HELPERS
    // ═══════════════════════════════════════════════════════════════

    function _deploy(uint8 sponsor) internal returns (SettlementDispatcherV2) {
        address impl = address(new SettlementDispatcherV2(sponsor, dataProvider));
        address[] memory emptyTokens = new address[](0);
        SettlementDispatcherV2.DestinationData[] memory emptyDest = new SettlementDispatcherV2.DestinationData[](0);
        return SettlementDispatcherV2(payable(address(new UUPSProxy(impl, abi.encodeWithSelector(SettlementDispatcherV2.initialize.selector, address(roleRegistry), emptyTokens, emptyDest)))));
    }

    function _fund(SettlementDispatcherV2 d) internal {
        usdc.mint(address(d), 1000e6);
        eurc.mint(address(d), 1000e6);
        zchf.mint(address(d), 1000e18);
        vm.deal(address(d), 10 ether);
    }

    function _assertUntouched() internal view {
        assertEq(usdc.balanceOf(address(dispatcher)), 1000e6);
        assertEq(eurc.balanceOf(address(dispatcher)), 1000e6);
        assertEq(zchf.balanceOf(address(dispatcher)), 1000e18);
        assertEq(address(dispatcher).balance, 10 ether);
        assertEq(usdc.balanceOf(refundWallet), 0);
        assertEq(eurc.balanceOf(refundWallet), 0);
        assertEq(zchf.balanceOf(refundWallet), 0);
        assertEq(refundWallet.balance, 0);
    }

    function _setAllowed(address token, bool allowed) internal {
        vm.prank(settingsTimelock);
        _setAllowedUnpranked(dispatcher, token, allowed);
    }

    function _setAllowedUnpranked(SettlementDispatcherV2 d, address token, bool allowed) internal {
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        bool[] memory flags = new bool[](1);
        flags[0] = allowed;
        d.setRefundTransferAllowed(tokens, flags);
    }
}

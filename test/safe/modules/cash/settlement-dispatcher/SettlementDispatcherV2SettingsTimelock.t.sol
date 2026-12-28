// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";

import { UUPSProxy } from "../../../../../src/UUPSProxy.sol";
import { IBoringOnChainQueue } from "../../../../../src/interfaces/IBoringOnChainQueue.sol";
import { BinSponsor } from "../../../../../scripts/utils/BinSponsor.sol";
import { MockERC20 } from "../../../../../src/mocks/MockERC20.sol";
import { RoleRegistry } from "../../../../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../../../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { Constants } from "../../../../../src/utils/Constants.sol";
import { UpgradeableProxy } from "../../../../../src/utils/UpgradeableProxy.sol";

/**
 * @notice Access control for the SettlementDispatcherV2 admin functions across every bin sponsor.
 * @dev Every dispatcher starts with useSettlementDispatcherTimelock false. setUp has the upgrade timelock (the
 *      role registry owner) set it to true on Rain and Reap, matching the planned rollout. Where it is true,
 *      setSettlementRecipients, setDestinationData, setCCTPConfig and setRefundTransferAllowed require
 *      SETTLEMENT_DISPATCHER_TIMELOCK_ROLE and revert `Unauthorized` for anyone else, including ADMIN_TIMELOCK_ROLE
 *      holders. Every other admin function stays on ADMIN_TIMELOCK_ROLE. Where it is false (PIX, CardOrder and
 *      Corporate here), every admin function stays on ADMIN_TIMELOCK_ROLE. On every dispatcher, withdrawFunds and
 *      setUseSettlementDispatcherTimelock are callable only by the role registry owner.
 */
contract SettlementDispatcherV2SettingsTimelockTest is Test, Constants {
    enum AdminFn {
        WithdrawFunds,
        SetSettlementRecipients,
        SetDestinationData,
        SetCCTPConfig,
        SetRefundWallet,
        SetFraxConfig,
        SetMidasRedemptionVault,
        SetLiquidAssetWithdrawQueue,
        SetRefundTransferAllowed
    }

    bytes32 constant SETTINGS_TIMELOCK_ROLE = keccak256("SETTLEMENT_DISPATCHER_TIMELOCK_ROLE");
    bytes32 constant ADMIN_TIMELOCK_ROLE = keccak256("ADMIN_TIMELOCK_ROLE");

    RoleRegistry roleRegistry;
    MockERC20 token;

    address owner = makeAddr("owner");
    address adminTimelock = makeAddr("adminTimelock");
    address settingsTimelock = makeAddr("settingsTimelock");
    address randomCaller = makeAddr("randomCaller");
    address dataProvider = makeAddr("dataProvider");
    address recipient = makeAddr("recipient");
    address target = makeAddr("target");
    address boringQueue = makeAddr("boringQueue");

    mapping(uint8 => SettlementDispatcherV2) dispatchers;

    function setUp() public {
        vm.mockCall(dataProvider, abi.encodeWithSignature("getRefundWallet()"), abi.encode(makeAddr("defaultRefund")));
        vm.mockCall(boringQueue, abi.encodeWithSelector(IBoringOnChainQueue.boringVault.selector), abi.encode(address(target)));

        token = new MockERC20("USDC", "USDC", 6);

        vm.startPrank(owner);
        address rrImpl = address(new RoleRegistry(dataProvider));
        roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));

        roleRegistry.grantRole(ADMIN_TIMELOCK_ROLE, adminTimelock);
        roleRegistry.grantRole(SETTINGS_TIMELOCK_ROLE, settingsTimelock);
        vm.stopPrank();

        dispatchers[BinSponsor.Rain] = _deploy(BinSponsor.Rain);
        dispatchers[BinSponsor.Reap] = _deploy(BinSponsor.Reap);
        dispatchers[BinSponsor.PIX] = _deploy(BinSponsor.PIX);
        dispatchers[BinSponsor.CardOrder] = _deploy(BinSponsor.CardOrder);
        dispatchers[BinSponsor.Corporate] = _deploy(BinSponsor.Corporate);

        vm.startPrank(owner);
        dispatchers[BinSponsor.Rain].setUseSettlementDispatcherTimelock(true);
        dispatchers[BinSponsor.Reap].setUseSettlementDispatcherTimelock(true);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //                  ROLE GETTERS
    // ═══════════════════════════════════════════════════════════════

    function test_settlementDispatcherTimelockRole_matchesRoleName() public view {
        assertEq(dispatchers[BinSponsor.Rain].SETTLEMENT_DISPATCHER_TIMELOCK_ROLE(), SETTINGS_TIMELOCK_ROLE);
    }

    function test_settingsTimelockRole_isSettlementDispatcherTimelockRole_onRainAndReap() public view {
        assertEq(dispatchers[BinSponsor.Rain].settingsTimelockRole(), SETTINGS_TIMELOCK_ROLE);
        assertEq(dispatchers[BinSponsor.Reap].settingsTimelockRole(), SETTINGS_TIMELOCK_ROLE);
    }

    function test_settingsTimelockRole_isAdminTimelockRole_onPixCardOrderAndCorporate() public view {
        assertEq(dispatchers[BinSponsor.PIX].settingsTimelockRole(), ADMIN_TIMELOCK_ROLE);
        assertEq(dispatchers[BinSponsor.CardOrder].settingsTimelockRole(), ADMIN_TIMELOCK_ROLE);
        assertEq(dispatchers[BinSponsor.Corporate].settingsTimelockRole(), ADMIN_TIMELOCK_ROLE);
    }

    // ═══════════════════════════════════════════════════════════════
    //          USE SETTLEMENT DISPATCHER TIMELOCK CONFIG
    // ═══════════════════════════════════════════════════════════════

    function test_useSettlementDispatcherTimelock_defaultsToFalse_onEverySponsor() public {
        uint8[6] memory sponsors = [BinSponsor.Reap, BinSponsor.Rain, BinSponsor.PIX, BinSponsor.CardOrder, BinSponsor.Corporate, type(uint8).max];
        for (uint256 i = 0; i < sponsors.length; i++) {
            SettlementDispatcherV2 d = _deploy(sponsors[i]);
            assertFalse(d.useSettlementDispatcherTimelock());
            assertEq(d.settingsTimelockRole(), ADMIN_TIMELOCK_ROLE);
        }
    }

    function test_setUseSettlementDispatcherTimelock_setsAndEmits() public {
        SettlementDispatcherV2 d = dispatchers[BinSponsor.Corporate];

        vm.expectEmit(address(d));
        emit SettlementDispatcherV2.UseSettlementDispatcherTimelockSet(true);
        vm.prank(owner);
        d.setUseSettlementDispatcherTimelock(true);

        assertTrue(d.useSettlementDispatcherTimelock());
        assertEq(d.settingsTimelockRole(), SETTINGS_TIMELOCK_ROLE);
    }

    function test_setUseSettlementDispatcherTimelock_onlyRoleRegistryOwner() public {
        address[3] memory callers = [adminTimelock, settingsTimelock, randomCaller];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(UpgradeableProxy.OnlyRoleRegistryOwner.selector);
            dispatchers[BinSponsor.Rain].setUseSettlementDispatcherTimelock(false);

            vm.prank(callers[i]);
            vm.expectRevert(UpgradeableProxy.OnlyRoleRegistryOwner.selector);
            dispatchers[BinSponsor.PIX].setUseSettlementDispatcherTimelock(true);
        }
        assertTrue(dispatchers[BinSponsor.Rain].useSettlementDispatcherTimelock());
        assertFalse(dispatchers[BinSponsor.PIX].useSettlementDispatcherTimelock());
    }

    function test_setUseSettlementDispatcherTimelock_false_movesSettingsBackToAdminTimelock() public {
        vm.prank(owner);
        dispatchers[BinSponsor.Rain].setUseSettlementDispatcherTimelock(false);

        assertEq(dispatchers[BinSponsor.Rain].settingsTimelockRole(), ADMIN_TIMELOCK_ROLE);
        _assertAdminTimelockOnly(BinSponsor.Rain, AdminFn.SetCCTPConfig);
        _assertAdminTimelockOnly(BinSponsor.Rain, AdminFn.SetRefundTransferAllowed);
    }

    function test_setUseSettlementDispatcherTimelock_true_movesSettingsToSettlementDispatcherTimelock() public {
        vm.prank(owner);
        dispatchers[BinSponsor.Corporate].setUseSettlementDispatcherTimelock(true);

        SettlementDispatcherV2 d = dispatchers[BinSponsor.Corporate];
        _expectRevertAs(d, AdminFn.SetCCTPConfig, adminTimelock, abi.encodeWithSelector(UpgradeableProxy.Unauthorized.selector));
        _expectSuccessAs(d, AdminFn.SetCCTPConfig, settingsTimelock);
        _assertAdminTimelockOnly(BinSponsor.Corporate, AdminFn.SetRefundWallet);
    }

    function test_setUseSettlementDispatcherTimelock_inUpgradeToAndCall() public {
        SettlementDispatcherV2 d = dispatchers[BinSponsor.PIX];
        address newImpl = address(new SettlementDispatcherV2(BinSponsor.PIX, dataProvider));

        vm.prank(owner);
        d.upgradeToAndCall(newImpl, abi.encodeCall(SettlementDispatcherV2.setUseSettlementDispatcherTimelock, (true)));

        assertTrue(d.useSettlementDispatcherTimelock());
    }

    // ═══════════════════════════════════════════════════════════════
    //          RAIN AND REAP: SETTINGS TIMELOCK FUNCTIONS
    // ═══════════════════════════════════════════════════════════════

    function test_setSettlementRecipients_onRainAndReap_onlySettingsTimelock() public {
        _assertSettingsTimelockOnly(AdminFn.SetSettlementRecipients);
    }

    function test_setDestinationData_onRainAndReap_onlySettingsTimelock() public {
        _assertSettingsTimelockOnly(AdminFn.SetDestinationData);
    }

    function test_setCCTPConfig_onRainAndReap_onlySettingsTimelock() public {
        _assertSettingsTimelockOnly(AdminFn.SetCCTPConfig);
    }

    function test_setRefundTransferAllowed_onRainAndReap_onlySettingsTimelock() public {
        _assertSettingsTimelockOnly(AdminFn.SetRefundTransferAllowed);
    }

    // ═══════════════════════════════════════════════════════════════
    //          RAIN AND REAP: ADMIN TIMELOCK FUNCTIONS
    // ═══════════════════════════════════════════════════════════════

    function test_setRefundWallet_onRainAndReap_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnRainAndReap(AdminFn.SetRefundWallet);
    }

    function test_setFraxConfig_onRainAndReap_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnRainAndReap(AdminFn.SetFraxConfig);
    }

    function test_setMidasRedemptionVault_onRainAndReap_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnRainAndReap(AdminFn.SetMidasRedemptionVault);
    }

    function test_setLiquidAssetWithdrawQueue_onRainAndReap_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnRainAndReap(AdminFn.SetLiquidAssetWithdrawQueue);
    }

    // ═══════════════════════════════════════════════════════════════
    //          PIX, CARD ORDER AND CORPORATE: EVERY ADMIN FUNCTION
    // ═══════════════════════════════════════════════════════════════

    function test_setSettlementRecipients_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetSettlementRecipients);
    }

    function test_setDestinationData_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetDestinationData);
    }

    function test_setCCTPConfig_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetCCTPConfig);
    }

    function test_setRefundWallet_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetRefundWallet);
    }

    function test_setFraxConfig_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetFraxConfig);
    }

    function test_setMidasRedemptionVault_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetMidasRedemptionVault);
    }

    function test_setLiquidAssetWithdrawQueue_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetLiquidAssetWithdrawQueue);
    }

    function test_setRefundTransferAllowed_onPixCardOrderAndCorporate_onlyAdminTimelock() public {
        _assertAdminTimelockOnlyOnOtherSponsors(AdminFn.SetRefundTransferAllowed);
    }

    // ═══════════════════════════════════════════════════════════════
    //          EVERY DISPATCHER: ROLE REGISTRY OWNER FUNCTIONS
    // ═══════════════════════════════════════════════════════════════

    function test_withdrawFunds_onEverySponsor_onlyRoleRegistryOwner() public {
        uint8[5] memory sponsors = [BinSponsor.Rain, BinSponsor.Reap, BinSponsor.PIX, BinSponsor.CardOrder, BinSponsor.Corporate];
        bytes memory err = abi.encodeWithSelector(UpgradeableProxy.OnlyRoleRegistryOwner.selector);
        for (uint256 i = 0; i < sponsors.length; i++) {
            SettlementDispatcherV2 d = dispatchers[sponsors[i]];

            _expectRevertAs(d, AdminFn.WithdrawFunds, adminTimelock, err);
            _expectRevertAs(d, AdminFn.WithdrawFunds, settingsTimelock, err);
            _expectRevertAs(d, AdminFn.WithdrawFunds, randomCaller, err);
            _expectSuccessAs(d, AdminFn.WithdrawFunds, owner);
        }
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

    function _assertSettingsTimelockOnly(AdminFn fn) internal {
        uint8[2] memory sponsors = [BinSponsor.Rain, BinSponsor.Reap];
        for (uint256 i = 0; i < sponsors.length; i++) {
            SettlementDispatcherV2 d = dispatchers[sponsors[i]];

            _expectRevertAs(d, fn, adminTimelock, abi.encodeWithSelector(UpgradeableProxy.Unauthorized.selector));
            _expectRevertAs(d, fn, randomCaller, abi.encodeWithSelector(UpgradeableProxy.Unauthorized.selector));
            _expectSuccessAs(d, fn, settingsTimelock);
        }
    }

    function _assertAdminTimelockOnly(uint8 sponsor, AdminFn fn) internal {
        SettlementDispatcherV2 d = dispatchers[sponsor];

        _expectRevertAs(d, fn, settingsTimelock, abi.encodeWithSelector(RoleRegistry.OnlyAdminTimelock.selector));
        _expectRevertAs(d, fn, randomCaller, abi.encodeWithSelector(RoleRegistry.OnlyAdminTimelock.selector));
        _expectSuccessAs(d, fn, adminTimelock);
    }

    function _assertAdminTimelockOnlyOnRainAndReap(AdminFn fn) internal {
        _assertAdminTimelockOnly(BinSponsor.Rain, fn);
        _assertAdminTimelockOnly(BinSponsor.Reap, fn);
    }

    function _assertAdminTimelockOnlyOnOtherSponsors(AdminFn fn) internal {
        _assertAdminTimelockOnly(BinSponsor.PIX, fn);
        _assertAdminTimelockOnly(BinSponsor.CardOrder, fn);
        _assertAdminTimelockOnly(BinSponsor.Corporate, fn);
    }

    function _expectRevertAs(SettlementDispatcherV2 d, AdminFn fn, address caller, bytes memory revertData) internal {
        _prepare(d, fn);
        vm.prank(caller);
        vm.expectRevert(revertData);
        _invoke(d, fn);
    }

    function _expectSuccessAs(SettlementDispatcherV2 d, AdminFn fn, address caller) internal {
        _prepare(d, fn);
        vm.prank(caller);
        _invoke(d, fn);
        _assertApplied(d, fn);
    }

    function _prepare(SettlementDispatcherV2 d, AdminFn fn) internal {
        if (fn == AdminFn.WithdrawFunds) token.mint(address(d), 100e6);
    }

    /// @dev Makes exactly one external call to the dispatcher so a preceding prank and expectRevert apply to it.
    function _invoke(SettlementDispatcherV2 d, AdminFn fn) internal {
        if (fn == AdminFn.WithdrawFunds) {
            // Amount 0 withdraws the full balance, so a success leaves the dispatcher empty.
            d.withdrawFunds(address(token), recipient, 0);
        } else if (fn == AdminFn.SetSettlementRecipients) {
            address[] memory tokens = new address[](1);
            tokens[0] = address(token);
            address[] memory recipients = new address[](1);
            recipients[0] = recipient;
            d.setSettlementRecipients(tokens, recipients);
        } else if (fn == AdminFn.SetDestinationData) {
            address[] memory tokens = new address[](1);
            tokens[0] = address(token);
            SettlementDispatcherV2.DestinationData[] memory destDatas = new SettlementDispatcherV2.DestinationData[](1);
            destDatas[0] = SettlementDispatcherV2.DestinationData({ destEid: 0, destRecipient: recipient, stargate: address(0), useCanonicalBridge: false, minGasLimit: 0, isOFT: false, remoteToken: address(0), useCCTP: true });
            d.setDestinationData(tokens, destDatas);
        } else if (fn == AdminFn.SetCCTPConfig) {
            d.setCCTPConfig(target, 0, 0, 2000);
        } else if (fn == AdminFn.SetRefundWallet) {
            d.setRefundWallet(target);
        } else if (fn == AdminFn.SetFraxConfig) {
            d.setFraxConfig(target, target, address(0), address(0));
        } else if (fn == AdminFn.SetMidasRedemptionVault) {
            d.setMidasRedemptionVault(address(token), target);
        } else if (fn == AdminFn.SetLiquidAssetWithdrawQueue) {
            d.setLiquidAssetWithdrawQueue(target, boringQueue);
        } else if (fn == AdminFn.SetRefundTransferAllowed) {
            address[] memory tokens = new address[](1);
            tokens[0] = address(token);
            bool[] memory allowed = new bool[](1);
            allowed[0] = true;
            d.setRefundTransferAllowed(tokens, allowed);
        }
    }

    function _assertApplied(SettlementDispatcherV2 d, AdminFn fn) internal view {
        if (fn == AdminFn.WithdrawFunds) {
            assertEq(token.balanceOf(address(d)), 0, "dispatcher balance");
        } else if (fn == AdminFn.SetSettlementRecipients) {
            assertEq(d.getSettlementRecipient(address(token)), recipient, "settlement recipient");
        } else if (fn == AdminFn.SetDestinationData) {
            assertEq(d.destinationData(address(token)).destRecipient, recipient, "destination recipient");
        } else if (fn == AdminFn.SetCCTPConfig) {
            (address messenger,,,) = d.getCCTPConfig();
            assertEq(messenger, target, "cctp messenger");
        } else if (fn == AdminFn.SetRefundWallet) {
            assertEq(d.getRefundWallet(), target, "refund wallet");
        } else if (fn == AdminFn.SetFraxConfig) {
            (address fraxUsd,,,) = d.getFraxConfig();
            assertEq(fraxUsd, target, "frax usd");
        } else if (fn == AdminFn.SetMidasRedemptionVault) {
            assertEq(d.getMidasRedemptionVault(address(token)), target, "midas vault");
        } else if (fn == AdminFn.SetLiquidAssetWithdrawQueue) {
            assertEq(d.getLiquidAssetWithdrawQueue(target), boringQueue, "liquid queue");
        } else if (fn == AdminFn.SetRefundTransferAllowed) {
            assertTrue(d.isRefundTransferAllowed(address(token)), "refund transfer allowed");
        }
    }
}

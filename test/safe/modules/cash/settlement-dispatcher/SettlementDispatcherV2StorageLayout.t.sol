// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";

import { UUPSProxy } from "../../../../../src/UUPSProxy.sol";
import { IBoringOnChainQueue } from "../../../../../src/interfaces/IBoringOnChainQueue.sol";
import { BinSponsor } from "../../../../../scripts/utils/BinSponsor.sol";
import { RoleRegistry } from "../../../../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../../../../src/settlement-dispatcher/SettlementDispatcherV2.sol";

/**
 * @title SettlementDispatcherV2StorageLayoutTest
 * @notice Pins every field of the ERC-7201 SettlementDispatcherV2Storage struct to its slot and offset.
 *         Deployed dispatchers are upgraded in place, so a reordered, resized or inserted field would
 *         silently corrupt live settlement config. New fields may only be appended after the last slot.
 * @dev Writes each field through its setter, then reads the raw slot with `vm.load`. The same layout
 *      can be checked by hand with
 *      `forge inspect src/settlement-dispatcher/SettlementDispatcherV2.sol:SettlementDispatcherV2 storageLayout`.
 */
contract SettlementDispatcherV2StorageLayoutTest is Test {
    bytes32 constant BASE = 0xf9bbc2c9d8f35ec9e02af943e054f7195eedb0f8bb965ae30b9402b4b7cf0100;

    uint256 constant DESTINATION_DATA_SLOT = 0;
    uint256 constant LIQUID_WITHDRAW_QUEUE_SLOT = 1;
    uint256 constant REFUND_WALLET_SLOT = 2;
    uint256 constant FRAX_USD_SLOT = 3;
    uint256 constant FRAX_CUSTODIAN_SLOT = 4;
    uint256 constant FRAX_REMOTE_HOP_SLOT = 5;
    uint256 constant FRAX_ASYNC_REDEEM_RECIPIENT_SLOT = 6;
    uint256 constant MIDAS_REDEMPTION_VAULT_SLOT = 7;
    uint256 constant SETTLEMENT_RECIPIENT_SLOT = 8;
    uint256 constant CCTP_TOKEN_MESSENGER_AND_DOMAIN_SLOT = 9;
    uint256 constant CCTP_MAX_FEE_SLOT = 10;
    uint256 constant CCTP_MIN_FINALITY_THRESHOLD_SLOT = 11;
    uint256 constant REFUND_TRANSFER_ALLOWED_SLOT = 12;
    uint256 constant USE_SETTLEMENT_DISPATCHER_TIMELOCK_SLOT = 13;

    SettlementDispatcherV2 dispatcher;

    address owner = makeAddr("owner");
    address admin = makeAddr("admin");
    address dataProvider = makeAddr("dataProvider");
    address token = makeAddr("token");
    address destRecipient = makeAddr("destRecipient");
    address liquidAsset = makeAddr("liquidAsset");
    address boringQueue = makeAddr("boringQueue");
    address refundWallet = makeAddr("refundWallet");
    address fraxUsd = makeAddr("fraxUsd");
    address fraxCustodian = makeAddr("fraxCustodian");
    address fraxRemoteHop = makeAddr("fraxRemoteHop");
    address fraxAsyncRedeemRecipient = makeAddr("fraxAsyncRedeemRecipient");
    address midasToken = makeAddr("midasToken");
    address midasVault = makeAddr("midasVault");
    address settlementRecipient = makeAddr("settlementRecipient");
    address cctpTokenMessenger = makeAddr("cctpTokenMessenger");

    uint32 constant DEST_EID = 30_101;
    uint32 constant CCTP_DOMAIN = 7;
    uint256 constant CCTP_MAX_FEE = 123_456;
    uint32 constant CCTP_MIN_FINALITY = 2000;

    function setUp() public {
        vm.mockCall(dataProvider, abi.encodeWithSignature("getRefundWallet()"), abi.encode(makeAddr("defaultRefund")));
        vm.mockCall(boringQueue, abi.encodeWithSelector(IBoringOnChainQueue.boringVault.selector), abi.encode(liquidAsset));

        vm.startPrank(owner);
        address rrImpl = address(new RoleRegistry(dataProvider));
        RoleRegistry roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));

        address impl = address(new SettlementDispatcherV2(BinSponsor.Reap, dataProvider));
        address[] memory emptyTokens = new address[](0);
        SettlementDispatcherV2.DestinationData[] memory emptyDest = new SettlementDispatcherV2.DestinationData[](0);
        dispatcher = SettlementDispatcherV2(payable(address(new UUPSProxy(impl, abi.encodeWithSelector(SettlementDispatcherV2.initialize.selector, address(roleRegistry), emptyTokens, emptyDest)))));

        roleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), admin);
        roleRegistry.grantRole(dispatcher.settingsTimelockRole(), admin);
        vm.stopPrank();
    }

    function test_storageLocation_matchesErc7201Formula() public pure {
        bytes32 expected = keccak256(abi.encode(uint256(keccak256("etherfi.storage.SettlementDispatcherV2")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(BASE, expected);
    }

    function test_storageLayout_existingFieldsKeepTheirSlots() public {
        _writeAllFields();

        // destinationData[token]: first struct word packs destEid (offset 0) and destRecipient (offset 4)
        bytes32 destWord = vm.load(address(dispatcher), _mappingSlot(token, DESTINATION_DATA_SLOT));
        assertEq(uint256(destWord), (uint256(uint160(destRecipient)) << 32) | DEST_EID, "destinationData");

        assertEq(_loadAddress(_mappingSlot(liquidAsset, LIQUID_WITHDRAW_QUEUE_SLOT)), boringQueue, "liquidWithdrawQueue");
        assertEq(_loadAddress(_slot(REFUND_WALLET_SLOT)), refundWallet, "refundWallet");
        assertEq(_loadAddress(_slot(FRAX_USD_SLOT)), fraxUsd, "fraxUsd");
        assertEq(_loadAddress(_slot(FRAX_CUSTODIAN_SLOT)), fraxCustodian, "fraxCustodian");
        assertEq(_loadAddress(_slot(FRAX_REMOTE_HOP_SLOT)), fraxRemoteHop, "fraxRemoteHop");
        assertEq(_loadAddress(_slot(FRAX_ASYNC_REDEEM_RECIPIENT_SLOT)), fraxAsyncRedeemRecipient, "fraxAsyncRedeemRecipient");
        assertEq(_loadAddress(_mappingSlot(midasToken, MIDAS_REDEMPTION_VAULT_SLOT)), midasVault, "midasRedemptionVault");
        assertEq(_loadAddress(_mappingSlot(token, SETTLEMENT_RECIPIENT_SLOT)), settlementRecipient, "settlementRecipient");

        // cctpTokenMessenger (offset 0) and cctpDestinationDomain (offset 20) share a slot
        bytes32 cctpWord = vm.load(address(dispatcher), _slot(CCTP_TOKEN_MESSENGER_AND_DOMAIN_SLOT));
        assertEq(uint256(cctpWord), uint256(uint160(cctpTokenMessenger)) | (uint256(CCTP_DOMAIN) << 160), "cctpTokenMessenger and domain");
        assertEq(uint256(vm.load(address(dispatcher), _slot(CCTP_MAX_FEE_SLOT))), CCTP_MAX_FEE, "cctpMaxFee");
        assertEq(uint256(vm.load(address(dispatcher), _slot(CCTP_MIN_FINALITY_THRESHOLD_SLOT))), CCTP_MIN_FINALITY, "cctpMinFinalityThreshold");
    }

    function test_storageLayout_refundTransferAllowedIsAppendedAfterLastField() public {
        _writeAllFields();

        address[] memory tokens = new address[](1);
        tokens[0] = token;
        bool[] memory allowed = new bool[](1);
        allowed[0] = true;
        vm.prank(admin);
        dispatcher.setRefundTransferAllowed(tokens, allowed);

        assertEq(uint256(vm.load(address(dispatcher), _mappingSlot(token, REFUND_TRANSFER_ALLOWED_SLOT))), 1, "refundTransferAllowed");
        assertEq(uint256(vm.load(address(dispatcher), _slot(CCTP_MIN_FINALITY_THRESHOLD_SLOT))), CCTP_MIN_FINALITY, "cctpMinFinalityThreshold unchanged");
    }

    function test_storageLayout_useSettlementDispatcherTimelockIsAppendedAfterAllowlist() public {
        _writeAllFields();
        assertEq(uint256(vm.load(address(dispatcher), _slot(USE_SETTLEMENT_DISPATCHER_TIMELOCK_SLOT))), 0, "default false");

        vm.prank(owner);
        dispatcher.setUseSettlementDispatcherTimelock(true);

        assertEq(uint256(vm.load(address(dispatcher), _slot(USE_SETTLEMENT_DISPATCHER_TIMELOCK_SLOT))), 1, "useSettlementDispatcherTimelock");
        assertEq(uint256(vm.load(address(dispatcher), _slot(CCTP_MIN_FINALITY_THRESHOLD_SLOT))), CCTP_MIN_FINALITY, "cctpMinFinalityThreshold unchanged");
    }

    function _writeAllFields() internal {
        vm.startPrank(admin);

        address[] memory tokens = new address[](1);
        tokens[0] = token;
        SettlementDispatcherV2.DestinationData[] memory destDatas = new SettlementDispatcherV2.DestinationData[](1);
        destDatas[0] = SettlementDispatcherV2.DestinationData({ destEid: DEST_EID, destRecipient: destRecipient, stargate: address(0), useCanonicalBridge: false, minGasLimit: 0, isOFT: false, remoteToken: address(0), useCCTP: true });
        dispatcher.setDestinationData(tokens, destDatas);

        dispatcher.setLiquidAssetWithdrawQueue(liquidAsset, boringQueue);
        dispatcher.setRefundWallet(refundWallet);
        dispatcher.setFraxConfig(fraxUsd, fraxCustodian, fraxRemoteHop, fraxAsyncRedeemRecipient);
        dispatcher.setMidasRedemptionVault(midasToken, midasVault);

        address[] memory recipients = new address[](1);
        recipients[0] = settlementRecipient;
        dispatcher.setSettlementRecipients(tokens, recipients);

        dispatcher.setCCTPConfig(cctpTokenMessenger, CCTP_DOMAIN, CCTP_MAX_FEE, CCTP_MIN_FINALITY);

        vm.stopPrank();
    }

    function _slot(uint256 index) internal pure returns (bytes32) {
        return bytes32(uint256(BASE) + index);
    }

    function _mappingSlot(address key, uint256 index) internal pure returns (bytes32) {
        return keccak256(abi.encode(key, _slot(index)));
    }

    function _loadAddress(bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(vm.load(address(dispatcher), slot))));
    }
}

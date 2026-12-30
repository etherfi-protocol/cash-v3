// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";

import { BinSponsor } from "../../scripts/utils/BinSponsor.sol";
import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { Cashback, WithdrawalRequest } from "../../src/interfaces/ICashModule.sol";
import { IL2StandardBridge } from "../../src/interfaces/IL2StandardBridge.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { ModuleCheckBalance } from "../../src/modules/ModuleCheckBalance.sol";
import { ModuleLendGatewaySandwich } from "../../src/modules/ModuleLendGatewaySandwich.sol";
import { StableWrapModule } from "../../src/modules/stable-wrap/StableWrapModule.sol";
import { PriceProvider } from "../../src/oracle/PriceProvider.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { StableVault } from "../../src/stable-vault/StableVault.sol";
import { CashModuleTestSetup } from "../safe/modules/cash/CashModuleTestSetup.t.sol";

/// Chainlink-style feed with a fixed answer.
contract FixedPriceFeed {
    int256 internal immutable answer;

    constructor(int256 _answer) {
        answer = _answer;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

/// A module that sources its input the way every gateway consumer does.
contract SourcingHarness is ModuleBase, ModuleLendGatewaySandwich {
    constructor(address _dataProvider) ModuleBase(_dataProvider) ModuleCheckBalance(_dataProvider) { }

    function pullAndRequire(address safe, address asset, uint256 amount) external {
        _pullAndRequire(safe, asset, amount);
    }

    function unwrapStableIfShort(address safe, address asset, uint256 amount) external {
        _unwrapStableIfShort(safe, asset, amount);
    }

    function requiresSolvencyHold(address safe, address asset) external view returns (bool) {
        return _requiresSolvencyHold(safe, asset);
    }

    function solvencyHoldAsset(address asset) external view returns (address) {
        return _solvencyHoldAsset(asset);
    }
}

/**
 * @title StableWrapperFlowsTest
 * @notice A safe holds a non-dollar stablecoin as its StableVault wrapper. It is wrapped on receipt, unwrapped
 *         before a withdrawal or a module operation uses it, and spent as the wrapper, which the settlement
 *         dispatcher unwraps when it settles.
 */
contract StableWrapperFlowsTest is CashModuleTestSetup {
    MockERC20 internal brl;
    StableVault internal eBRL;
    StableWrapModule internal wrapModule;
    SourcingHarness internal harness;

    address internal keeper = makeAddr("keeper");
    address internal settlementRecipient = makeAddr("settlementRecipient");

    uint256 internal constant AMOUNT = 1000e6;
    /// 1 BRL = 0.20 USD
    int256 internal constant BRL_USD = 0.2e8;

    function setUp() public override {
        super.setUp();

        brl = new MockERC20("Brazilian Real Stablecoin", "BRL", 6);
        address vaultImpl = address(new StableVault("ether.fi BRL", "eBRL", address(brl)));
        eBRL = StableVault(address(new UUPSProxy(vaultImpl, abi.encodeWithSelector(StableVault.initialize.selector, address(roleRegistry)))));

        address moduleImpl = address(new StableWrapModule(address(dataProvider)));
        wrapModule = StableWrapModule(address(new UUPSProxy(moduleImpl, abi.encodeWithSelector(StableWrapModule.initialize.selector, address(roleRegistry)))));
        harness = new SourcingHarness(address(dataProvider));
        _enableModule(address(wrapModule));
        _enableModule(address(harness));

        vm.startPrank(owner);
        dataProvider.setStableWrappers(_addr(address(brl)), _addr(address(eBRL)));

        // The wrapper is what the safe holds: it is the withdrawable and spendable token, priced off BRL/USD
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        cashModule.configureWithdrawAssets(_addr(address(eBRL)), yes);

        PriceProvider.Config[] memory configs = new PriceProvider.Config[](1);
        configs[0] = PriceProvider.Config({ oracle: address(new FixedPriceFeed(BRL_USD)), priceFunctionCalldata: hex"", isChainlinkType: true, oraclePriceDecimals: 8, maxStaleness: 1 days, dataType: PriceProvider.ReturnType.Int256, isBaseTokenEth: false, isStableToken: false, isBaseTokenBtc: false });
        priceProvider.setTokenConfig(_addr(address(eBRL)), configs);

        settlementDispatcherReap.setSettlementRecipients(_addr(address(brl)), _addr(settlementRecipient));
        vm.stopPrank();

        gateway.setSpendAsset(address(eBRL), true);
    }

    // ───────────────────────── data provider ─────────────────────────

    function test_setStableWrappers_storesBothDirections() public view {
        assertEq(dataProvider.getStableWrapper(address(brl)), address(eBRL));
        assertEq(dataProvider.getStableUnderlying(address(eBRL)), address(brl));
        assertEq(dataProvider.getStableWrapper(address(usdc)), address(0));
        assertEq(dataProvider.getStableUnderlying(address(usdc)), address(0));
    }

    function test_setStableWrappers_removesPair() public {
        vm.prank(owner);
        vm.expectEmit(true, true, true, true);
        emit EtherFiDataProvider.StableWrapperSet(address(brl), address(0));
        dataProvider.setStableWrappers(_addr(address(brl)), _addr(address(0)));

        assertEq(dataProvider.getStableWrapper(address(brl)), address(0));
        assertEq(dataProvider.getStableUnderlying(address(eBRL)), address(0));
    }

    function test_setStableWrappers_replacingWrapperClearsTheOldOne() public {
        address newImpl = address(new StableVault("ether.fi BRL v2", "eBRL2", address(brl)));
        address newVault = address(new UUPSProxy(newImpl, abi.encodeWithSelector(StableVault.initialize.selector, address(roleRegistry))));

        vm.prank(owner);
        dataProvider.setStableWrappers(_addr(address(brl)), _addr(newVault));

        assertEq(dataProvider.getStableWrapper(address(brl)), newVault);
        assertEq(dataProvider.getStableUnderlying(newVault), address(brl));
        assertEq(dataProvider.getStableUnderlying(address(eBRL)), address(0));
    }

    function test_setStableWrappers_fails_whenCallerIsNotAdminTimelock() public {
        vm.prank(notOwner);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        dataProvider.setStableWrappers(_addr(address(brl)), _addr(address(eBRL)));
    }

    function test_setStableWrappers_fails_whenWrapperWrapsAnotherToken() public {
        vm.prank(owner);
        vm.expectRevert(EtherFiDataProvider.InvalidStableWrapper.selector);
        dataProvider.setStableWrappers(_addr(address(usdc)), _addr(address(eBRL)));
    }

    function test_setStableWrappers_fails_whenWrapperIsWrappedAgain() public {
        // A vault over eBRL would chain two wrappers
        address impl = address(new StableVault("double", "DBL", address(eBRL)));
        address chained = address(new UUPSProxy(impl, abi.encodeWithSelector(StableVault.initialize.selector, address(roleRegistry))));

        vm.prank(owner);
        vm.expectRevert(EtherFiDataProvider.InvalidStableWrapper.selector);
        dataProvider.setStableWrappers(_addr(address(eBRL)), _addr(chained));
    }

    function test_setStableWrappers_fails_whenArrayLengthMismatch() public {
        vm.prank(owner);
        vm.expectRevert(EtherFiDataProvider.ArrayLengthMismatch.selector);
        dataProvider.setStableWrappers(_addr(address(brl)), new address[](2));
    }

    // ───────────────────────── wrap on receipt ─────────────────────────

    function test_wrap_wrapsTheSafesStablecoinIntoTheSafe() public {
        brl.mint(address(safe), AMOUNT);

        vm.prank(keeper);
        vm.expectEmit(true, true, true, true);
        emit StableWrapModule.Wrapped(address(safe), address(brl), address(eBRL), AMOUNT, AMOUNT);
        uint256 received = wrapModule.wrap(address(safe), address(brl));

        assertEq(received, AMOUNT);
        assertEq(brl.balanceOf(address(safe)), 0, "stablecoin left in the safe");
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT, "wrapper not credited to the safe");
        assertEq(brl.balanceOf(address(eBRL)), AMOUNT, "vault not backed");
        assertEq(brl.allowance(address(safe), address(eBRL)), 0, "allowance left on the vault");
    }

    function test_wrap_fails_forATokenWithNoWrapper() public {
        deal(address(usdc), address(safe), AMOUNT);
        vm.expectRevert(StableWrapModule.WrapperNotSet.selector);
        wrapModule.wrap(address(safe), address(usdc));
    }

    function test_wrap_fails_whenNothingToWrap() public {
        vm.expectRevert(StableWrapModule.NothingToWrap.selector);
        wrapModule.wrap(address(safe), address(brl));
    }

    function test_wrap_fails_forANonSafe() public {
        vm.expectRevert(ModuleBase.OnlyEtherFiSafe.selector);
        wrapModule.wrap(makeAddr("notASafe"), address(brl));
    }

    function test_wrap_fails_whenPaused() public {
        brl.mint(address(safe), AMOUNT);
        vm.prank(pauser);
        wrapModule.pause();

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        wrapModule.wrap(address(safe), address(brl));
    }

    function test_wrapMany_skipsASafeThatFails() public {
        brl.mint(address(safe), AMOUNT);
        address[] memory safes = new address[](2);
        safes[0] = makeAddr("notASafe");
        safes[1] = address(safe);

        vm.expectEmit(true, true, true, true);
        emit StableWrapModule.WrapSkipped(safes[0], address(brl), abi.encodeWithSelector(ModuleBase.OnlyEtherFiSafe.selector));
        uint256 wrapped = wrapModule.wrapMany(safes, address(brl));

        assertEq(wrapped, 1);
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT);
    }

    function test_wrapSelf_fails_whenCalledFromOutside() public {
        brl.mint(address(safe), AMOUNT);
        vm.expectRevert(StableWrapModule.OnlySelf.selector);
        wrapModule.wrapSelf(address(safe), address(brl));
    }

    // ───────────────────────── withdrawals ─────────────────────────

    function test_withdrawal_sendsTheStablecoinAndBurnsTheWrapper() public {
        _fundSafeWithWrapper(AMOUNT);
        uint256 amount = 400e6;

        _requestWithdrawal(_addr(address(eBRL)), _uint(amount), withdrawRecipient);
        // The hold sits on the wrapper through the delay; nothing is unwrapped yet
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT);
        assertEq(cashModule.getPendingWithdrawalAmount(address(safe), address(eBRL)), amount);

        _passWithdrawalDelay();
        cashModule.processWithdrawal(address(safe));

        assertEq(brl.balanceOf(withdrawRecipient), amount, "recipient did not get the stablecoin");
        assertEq(eBRL.balanceOf(withdrawRecipient), 0, "the wrapper left the safe");
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT - amount);
        assertEq(brl.balanceOf(address(safe)), 0);
        assertEq(eBRL.totalSupply(), AMOUNT - amount);
        assertEq(brl.balanceOf(address(eBRL)), AMOUNT - amount, "vault supply and backing diverged");
    }

    function test_withdrawal_mixedWithAPlainToken() public {
        _fundSafeWithWrapper(AMOUNT);
        deal(address(usdc), address(safe), 50e6);

        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(eBRL);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 50e6;
        amounts[1] = AMOUNT;

        _requestWithdrawal(tokens, amounts, withdrawRecipient);
        _passWithdrawalDelay();
        cashModule.processWithdrawal(address(safe));

        assertEq(usdc.balanceOf(withdrawRecipient), 50e6);
        assertEq(brl.balanceOf(withdrawRecipient), AMOUNT);
        assertEq(eBRL.totalSupply(), 0);
    }

    function test_withdrawal_cancelLeavesTheWrapperInTheSafe() public {
        _fundSafeWithWrapper(AMOUNT);
        _requestWithdrawal(_addr(address(eBRL)), _uint(AMOUNT), withdrawRecipient);
        _cancelWithdrawal(_addr(address(eBRL)), _uint(AMOUNT), withdrawRecipient);

        assertEq(eBRL.balanceOf(address(safe)), AMOUNT);
        assertEq(brl.balanceOf(address(safe)), 0);
    }

    function test_withdrawal_fails_whileTheVaultIsPaused_andKeepsTheRequest() public {
        _fundSafeWithWrapper(AMOUNT);
        _requestWithdrawal(_addr(address(eBRL)), _uint(AMOUNT), withdrawRecipient);
        _passWithdrawalDelay();

        vm.prank(pauser);
        eBRL.pause();
        vm.expectRevert();
        cashModule.processWithdrawal(address(safe));

        assertEq(eBRL.balanceOf(address(safe)), AMOUNT);
        assertEq(cashModule.getPendingWithdrawalAmount(address(safe), address(eBRL)), AMOUNT);

        vm.prank(unpauser);
        eBRL.unpause();
        cashModule.processWithdrawal(address(safe));
        assertEq(brl.balanceOf(withdrawRecipient), AMOUNT);
    }

    /// The hold stays on the wrapper, so a card spend that needs the reserved balance still wins over it.
    function test_withdrawal_aSpendStillWinsOverTheHold() public {
        _fundSafeWithWrapper(AMOUNT);
        _requestWithdrawal(_addr(address(eBRL)), _uint(AMOUNT), withdrawRecipient);

        // 100 USD at 0.20 USD per BRL takes 500 eBRL out of the reserved balance
        _spend(address(eBRL), 100e6);

        assertEq(eBRL.balanceOf(address(settlementDispatcherReap)), 500e6);
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT - 500e6);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0, "the request survived the spend");
    }

    // ───────────────────────── spend and settlement ─────────────────────────

    function test_spend_takesTheWrapperAtTheFeedPrice() public {
        _fundSafeWithWrapper(AMOUNT);

        _spend(address(eBRL), 10e6);

        // 10 USD / 0.20 USD per BRL = 50 eBRL, still wrapped when it reaches the dispatcher
        assertEq(eBRL.balanceOf(address(settlementDispatcherReap)), 50e6);
        assertEq(brl.balanceOf(address(settlementDispatcherReap)), 0);
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT - 50e6);
    }

    function test_settle_unwrapsAndPaysTheStablecoin() public {
        _fundSafeWithWrapper(AMOUNT);
        _spend(address(eBRL), 10e6);

        vm.prank(owner);
        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.StableUnwrapped(address(eBRL), address(brl), 50e6);
        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.FundsSettled(address(brl), settlementRecipient, 50e6);
        settlementDispatcherReap.settle(address(eBRL), 50e6);

        assertEq(brl.balanceOf(settlementRecipient), 50e6);
        assertEq(eBRL.balanceOf(address(settlementDispatcherReap)), 0);
        assertEq(brl.balanceOf(address(settlementDispatcherReap)), 0);
        assertEq(eBRL.totalSupply(), brl.balanceOf(address(eBRL)), "vault supply and backing diverged");
    }

    function test_settle_fails_whenTheDispatcherHoldsLessWrapper() public {
        _fundSafeWithWrapper(AMOUNT);
        _spend(address(eBRL), 10e6);

        vm.prank(owner);
        vm.expectRevert(SettlementDispatcherV2.InsufficientBalance.selector);
        settlementDispatcherReap.settle(address(eBRL), 50e6 + 1);
    }

    function test_settle_fails_whenTheStablecoinHasNoRecipient() public {
        // The recipient is looked up on the stablecoin, not on the wrapper
        vm.prank(owner);
        settlementDispatcherRain.setSettlementRecipients(_addr(address(eBRL)), _addr(settlementRecipient));
        brl.mint(address(this), 50e6);
        brl.approve(address(eBRL), 50e6);
        eBRL.deposit(50e6);
        eBRL.transfer(address(settlementDispatcherRain), 50e6);

        vm.prank(owner);
        vm.expectRevert(SettlementDispatcherV2.SettlementRecipientNotSet.selector);
        settlementDispatcherRain.settle(address(eBRL), 50e6);
    }

    function test_settle_leavesAPlainTokenAlone() public {
        deal(address(usdc), address(settlementDispatcherReap), 50e6);
        vm.startPrank(owner);
        settlementDispatcherReap.setSettlementRecipients(_addr(address(usdc)), _addr(settlementRecipient));
        settlementDispatcherReap.settle(address(usdc), 50e6);
        vm.stopPrank();

        assertEq(usdc.balanceOf(settlementRecipient), 50e6);
    }

    function test_bridge_unwrapsAndBridgesTheStablecoin() public {
        _fundSafeWithWrapper(AMOUNT);
        _spend(address(eBRL), 10e6);

        address l1Brl = makeAddr("l1Brl");
        address destRecipient = makeAddr("destRecipient");
        SettlementDispatcherV2.DestinationData[] memory destDatas = new SettlementDispatcherV2.DestinationData[](1);
        destDatas[0] = SettlementDispatcherV2.DestinationData({ destEid: 0, destRecipient: destRecipient, stargate: address(0), useCanonicalBridge: true, minGasLimit: 200_000, isOFT: false, remoteToken: l1Brl, useCCTP: false });

        address l2Bridge = settlementDispatcherReap.L2_STANDARD_BRIDGE();
        bytes memory bridgeCall = abi.encodeCall(IL2StandardBridge.bridgeERC20To, (address(brl), l1Brl, destRecipient, 50e6, 200_000, ""));
        vm.mockCall(l2Bridge, bridgeCall, "");

        vm.startPrank(owner);
        settlementDispatcherReap.setDestinationData(_addr(address(brl)), destDatas);
        vm.expectCall(l2Bridge, bridgeCall);
        vm.expectEmit(true, true, true, true);
        emit SettlementDispatcherV2.StableUnwrapped(address(eBRL), address(brl), 50e6);
        settlementDispatcherReap.bridge(address(eBRL), 50e6, 0);
        vm.stopPrank();

        assertEq(eBRL.balanceOf(address(settlementDispatcherReap)), 0);
        assertEq(brl.balanceOf(address(settlementDispatcherReap)), 50e6, "mocked bridge pulls nothing, so the unwrapped stablecoin stays");
    }

    // ───────────────────────── module operations ─────────────────────────

    function test_pullAndRequire_unwrapsOnlyTheShortfall() public {
        _fundSafeWithWrapper(AMOUNT);
        brl.mint(address(safe), 100e6);

        vm.expectEmit(true, true, true, true);
        emit ModuleCheckBalance.StableUnwrapped(address(safe), address(eBRL), address(brl), 300e6);
        harness.pullAndRequire(address(safe), address(brl), 400e6);

        assertEq(brl.balanceOf(address(safe)), 400e6);
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT - 300e6);
    }

    function test_pullAndRequire_doesNotUnwrapWhenTheStablecoinIsLoose() public {
        _fundSafeWithWrapper(AMOUNT);
        brl.mint(address(safe), 400e6);

        harness.pullAndRequire(address(safe), address(brl), 400e6);

        assertEq(eBRL.balanceOf(address(safe)), AMOUNT);
    }

    function test_pullAndRequire_leavesTheWrapperUnderAHoldAlone() public {
        _fundSafeWithWrapper(AMOUNT);
        _requestWithdrawal(_addr(address(eBRL)), _uint(700e6), withdrawRecipient);

        // Only 300 eBRL is free, so 400 BRL cannot be sourced
        vm.expectRevert(ModuleCheckBalance.InsufficientAvailableBalanceOnSafe.selector);
        harness.pullAndRequire(address(safe), address(brl), 400e6);

        harness.pullAndRequire(address(safe), address(brl), 300e6);
        assertEq(eBRL.balanceOf(address(safe)), 700e6);
        assertEq(brl.balanceOf(address(safe)), 300e6);
    }

    function test_pullAndRequire_fails_whenTheSafeHoldsTooLittle() public {
        _fundSafeWithWrapper(100e6);
        vm.expectRevert(ModuleCheckBalance.InsufficientAvailableBalanceOnSafe.selector);
        harness.pullAndRequire(address(safe), address(brl), 100e6 + 1);
    }

    function test_pullAndRequire_leavesAPlainTokenAlone() public {
        deal(address(usdc), address(safe), 100e6);
        harness.pullAndRequire(address(safe), address(usdc), 100e6);
        assertEq(usdc.balanceOf(address(safe)), 100e6);
    }

    function test_unwrapStableIfShort_unwrapsTheShortfall() public {
        _fundSafeWithWrapper(AMOUNT);
        harness.unwrapStableIfShort(address(safe), address(brl), 250e6);

        assertEq(brl.balanceOf(address(safe)), 250e6);
        assertEq(eBRL.balanceOf(address(safe)), AMOUNT - 250e6);
    }

    /// A swap of the stablecoin drains the wrapper, a spend asset, so it needs the hold a spend asset needs.
    function test_requiresSolvencyHold_followsTheWrapper() public {
        assertTrue(harness.requiresSolvencyHold(address(safe), address(brl)));
        assertEq(harness.solvencyHoldAsset(address(brl)), address(eBRL));
        assertEq(harness.solvencyHoldAsset(address(usdc)), address(usdc));

        gateway.setSpendAsset(address(eBRL), false);
        assertFalse(harness.requiresSolvencyHold(address(safe), address(brl)));
    }

    // ───────────────────────── helpers ─────────────────────────

    function _fundSafeWithWrapper(uint256 amount) internal {
        brl.mint(address(safe), amount);
        wrapModule.wrap(address(safe), address(brl));
    }

    function _spend(address token, uint256 amountInUsd) internal {
        Cashback[] memory cashbacks;
        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), txId, BinSponsor.Reap, _addr(token), _uint(amountInUsd), cashbacks);
    }

    function _passWithdrawalDelay() internal {
        (uint64 withdrawalDelay,,) = cashModule.getDelays();
        vm.warp(block.timestamp + withdrawalDelay + 1);
    }

    function _enableModule(address module) internal {
        address[] memory modules = _addr(module);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;

        vm.prank(owner);
        dataProvider.configureModules(modules, shouldWhitelist);
        _configureModules(modules, shouldWhitelist, new bytes[](1));
    }

    function _addr(address value) internal pure returns (address[] memory values) {
        values = new address[](1);
        values[0] = value;
    }

    function _uint(uint256 value) internal pure returns (uint256[] memory values) {
        values = new uint256[](1);
        values[0] = value;
    }
}

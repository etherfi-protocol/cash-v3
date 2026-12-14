// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { stdJson } from "forge-std/StdJson.sol";
import { Test, console } from "forge-std/Test.sol";

import { RoleRegateProdConfig } from "../../scripts/role-regate/RoleRegateProdConfig.sol";
import { ChainConfig } from "../utils/Utils.sol";
import { TradingStackBytecode } from "./TradingStackBytecode.sol";

import { AcrossSwapModule } from "../../src/across/AcrossSwapModule.sol";
import { CashbackDistributor } from "../../src/cashback-distributor/CashbackDistributor.sol";
import { EnsoSwapModule } from "../../src/enso/EnsoSwapModule.sol";
import { AaveV4Lens } from "../../src/lens/AaveV4Lens.sol";
import { SafeErc1271Lib } from "../../src/libraries/SafeErc1271Lib.sol";
import { StockMigrationModule } from "../../src/migration/StockMigrationModule.sol";
import { CashLiquidationHelper } from "../../src/modules/cash/CashLiquidationHelper.sol";
import { CCTPModule } from "../../src/modules/cctp/CCTPModule.sol";
import { MidasLiquifierModule } from "../../src/modules/etherfi/MidasLiquifierModule.sol";
import { BeHYPEStakeModule } from "../../src/modules/hype/BeHYPEStakeModule.sol";
import { LendGateway } from "../../src/modules/lend-gateway/LendGateway.sol";
import { MidasModule } from "../../src/modules/midas/MidasModule.sol";
import { AssetRecoveryModule } from "../../src/modules/recovery/AssetRecoveryModule.sol";
import { SafeAssetRecoveryModule } from "../../src/modules/recovery/SafeAssetRecoveryModule.sol";
import { StockWithdrawModule } from "../../src/stock-withdraw/StockWithdrawModule.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { CashbackDispatcher } from "../../src/cashback-dispatcher/CashbackDispatcher.sol";
import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { DebtManagerAdmin } from "../../src/debt-manager/DebtManagerAdmin.sol";
import { DebtManagerCore } from "../../src/debt-manager/DebtManagerCore.sol";
import { EtherFiHook } from "../../src/hook/EtherFiHook.sol";
import { BinSponsor } from "../../scripts/utils/BinSponsor.sol";
import { CashEventEmitter } from "../../src/modules/cash/CashEventEmitter.sol";
import { CashLens } from "../../src/modules/cash/CashLens.sol";
import { CashModuleCore } from "../../src/modules/cash/CashModuleCore.sol";
import { CashModuleSetters } from "../../src/modules/cash/CashModuleSetters.sol";
import { EtherFiLiquidModule } from "../../src/modules/etherfi/EtherFiLiquidModule.sol";
import { EtherFiLiquidModuleWithReferrer } from "../../src/modules/etherfi/EtherFiLiquidModuleWithReferrer.sol";
import { EtherFiStakeModule } from "../../src/modules/etherfi/EtherFiStakeModule.sol";
import { LiquidUSDLiquifierOPModule } from "../../src/modules/etherfi/LiquidUSDLiquifierOP.sol";
import { FraxModule } from "../../src/modules/frax/FraxModule.sol";
import { OpenOceanSwapModule } from "../../src/modules/openocean-swap/OpenOceanSwapModule.sol";
import { StargateModule } from "../../src/modules/stargate/StargateModule.sol";
import { PriceProviderV2 } from "../../src/oracle/PriceProviderV2.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafe } from "../../src/safe/EtherFiSafe.sol";
import { EtherFiSafeFactory } from "../../src/safe/EtherFiSafeFactory.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { TopUpDest } from "../../src/top-up/TopUpDest.sol";

/// @title OP Mainnet Bytecode Verification
/// @notice Verifies that every deployed contract on OP mainnet matches the bytecode from this repo.
///         Reads implementation addresses directly from proxy storage slots on-chain.
///
/// Usage:
///   TEST_CHAIN=10 forge test --match-contract VerifyOPMainnetBytecode -vv
contract VerifyOPMainnetBytecode is TradingStackBytecode, RoleRegateProdConfig {
    /// @dev The Optimism trading data provider shares the Cash data provider's pre-re-gating implementation
    function _tradingDataProviderPreRegate(address impl) internal pure override returns (bool) {
        return impl == OLD_OP_DP_IMPL;
    }

    // Deployed proxy addresses from deployments.json
    address dataProviderProxy;
    address roleRegistryProxy;
    address cashModuleProxy;
    address cashLensProxy;
    address cashEventEmitterProxy;
    address cashbackDispatcherProxy;
    address debtManagerProxy;
    address priceProviderProxy;
    address hookProxy;
    address safeFactoryProxy;
    address settlementReapProxy;
    address settlementRainProxy;
    address settlementPixProxy;
    address settlementCardOrderProxy;
    address topUpDestProxy;
    address openOceanSwapModule;
    address etherFiLiquidModule;
    address etherFiLiquidModuleWithReferrer;
    address stargateModule;
    address fraxModule;
    address liquidUsdLiquifierProxy;
    address etherFiStakeModule;

    // Resolved implementation addresses (read from EIP-1967 slot)
    address dataProviderImpl;
    address roleRegistryImpl;
    address cashModuleCoreImpl;
    address cashLensImpl;
    address cashEventEmitterImpl;
    address cashbackDispatcherImpl;
    address debtManagerCoreImpl;
    address priceProviderImpl;
    address hookImpl;
    address safeFactoryImpl;
    address safeImpl; // read from factory
    address settlementReapImpl;
    address settlementRainImpl;
    address settlementPixImpl;
    address settlementCardOrderImpl;
    address topUpDestImpl;

    // CashModule setters impl (stored in CashModuleCore storage)
    address cashModuleSettersImpl;
    // DebtManager admin impl (stored in DebtManagerCore storage)
    address debtManagerAdminImpl;

    ChainConfig cc;
    string deployments;
    string fixtures;

    function setUp() public {
        string memory rpc = _tryEnv("OPTIMISM_RPC", "https://mainnet.optimism.io");
        vm.createSelectFork(rpc);
        _load();
    }

    function _load() internal {
        cc = getChainConfig(vm.toString(block.chainid));
        _loadTrading();

        deployments = readDeploymentFile();
        fixtures = vm.readFile(string.concat(vm.projectRoot(), "/deployments/mainnet/fixtures/fixtures.json"));

        dataProviderProxy = stdJson.readAddress(deployments, ".addresses.EtherFiDataProvider");
        roleRegistryProxy = stdJson.readAddress(deployments, ".addresses.RoleRegistry");
        cashModuleProxy = stdJson.readAddress(deployments, ".addresses.CashModule");
        cashLensProxy = stdJson.readAddress(deployments, ".addresses.CashLens");
        cashEventEmitterProxy = stdJson.readAddress(deployments, ".addresses.CashEventEmitter");
        cashbackDispatcherProxy = stdJson.readAddress(deployments, ".addresses.CashbackDispatcher");
        debtManagerProxy = stdJson.readAddress(deployments, ".addresses.DebtManager");
        priceProviderProxy = stdJson.readAddress(deployments, ".addresses.PriceProvider");
        hookProxy = stdJson.readAddress(deployments, ".addresses.EtherFiHook");
        safeFactoryProxy = stdJson.readAddress(deployments, ".addresses.EtherFiSafeFactory");
        settlementReapProxy = stdJson.readAddress(deployments, ".addresses.SettlementDispatcherReap");
        settlementRainProxy = stdJson.readAddress(deployments, ".addresses.SettlementDispatcherRain");
        settlementPixProxy = stdJson.readAddress(deployments, ".addresses.SettlementDispatcherPix");
        settlementCardOrderProxy = stdJson.readAddress(deployments, ".addresses.SettlementDispatcherCardOrder");
        topUpDestProxy = stdJson.readAddress(deployments, ".addresses.TopUpDest");
        openOceanSwapModule = stdJson.readAddress(deployments, ".addresses.OpenOceanSwapModule");
        etherFiLiquidModule = stdJson.readAddress(deployments, ".addresses.EtherFiLiquidModule");
        etherFiLiquidModuleWithReferrer = stdJson.readAddress(deployments, ".addresses.EtherFiLiquidModuleWithReferrer");
        stargateModule = stdJson.readAddress(deployments, ".addresses.StargateModule");
        fraxModule = stdJson.readAddress(deployments, ".addresses.FraxModule");
        liquidUsdLiquifierProxy = stdJson.readAddress(deployments, ".addresses.LiquidUSDLiquifierModule");
        etherFiStakeModule = stdJson.readAddress(deployments, ".addresses.EtherFiStakeModule");

        // Read implementation addresses from EIP-1967 slots
        dataProviderImpl = _getImpl(dataProviderProxy);
        roleRegistryImpl = _getImpl(roleRegistryProxy);
        cashModuleCoreImpl = _getImpl(cashModuleProxy);
        cashLensImpl = _getImpl(cashLensProxy);
        cashEventEmitterImpl = _getImpl(cashEventEmitterProxy);
        cashbackDispatcherImpl = _getImpl(cashbackDispatcherProxy);
        debtManagerCoreImpl = _getImpl(debtManagerProxy);
        priceProviderImpl = _getImpl(priceProviderProxy);
        hookImpl = _getImpl(hookProxy);
        safeFactoryImpl = _getImpl(safeFactoryProxy);
        settlementReapImpl = _getImpl(settlementReapProxy);
        settlementRainImpl = _getImpl(settlementRainProxy);
        settlementPixImpl = _getImpl(settlementPixProxy);
        settlementCardOrderImpl = _getImpl(settlementCardOrderProxy);
        topUpDestImpl = _getImpl(topUpDestProxy);

        // Read safe impl from beacon
        safeImpl = UpgradeableBeacon(EtherFiSafeFactory(safeFactoryProxy).beacon()).implementation();

        // Read CashModuleSetters impl from CashModuleCore
        cashModuleSettersImpl = CashModuleCore(cashModuleProxy).getCashModuleSetters();

        // Read DebtManagerAdmin impl from DebtManagerCore
        debtManagerAdminImpl = DebtManagerCore(debtManagerProxy).getDebtManagerAdmin();
    }

    // ---- Core infrastructure ----

    function test_verifyBytecode_EtherFiDataProvider() public {
        vm.skip(dataProviderImpl == OLD_OP_DP_IMPL); // pre-rollout: the pending check covers the new impl
        address local = address(new EtherFiDataProvider());
        _verify("EtherFiDataProvider", dataProviderImpl, local);
    }

    function test_verifyBytecode_RoleRegistry() public {
        address local = address(new RoleRegistry(dataProviderProxy));
        _verify("RoleRegistry", roleRegistryImpl, local);
    }

    function test_verifyBytecode_EtherFiSafe() public {
        address local = address(new EtherFiSafe(dataProviderProxy));
        _verify("EtherFiSafe", safeImpl, local);
    }

    function test_verifyBytecode_EtherFiSafeFactory() public {
        // The placeholder-upgrade reinitialize hook was removed (the OP prod bootstrap already ran),
        // so the factory bytecode no longer matches the deployed implementation. Re-enable after the
        // next factory deployment.
        vm.skip(true);
        address local = address(new EtherFiSafeFactory());
        _verify("EtherFiSafeFactory", safeFactoryImpl, local);
    }

    function test_verifyBytecode_EtherFiHook() public {
        address local = address(new EtherFiHook(dataProviderProxy));
        _verify("EtherFiHook", hookImpl, local);
    }

    // ---- Cash module ----

    function test_verifyBytecode_CashModuleCore() public {
        vm.skip(cashModuleCoreImpl == PRE_386_CORE_IMPL); // pre-rollout: the pending #386 check covers the new impl
        address local = address(new CashModuleCore(dataProviderProxy));
        _verify("CashModuleCore", cashModuleCoreImpl, local);
    }

    function test_verifyBytecode_CashModuleSetters() public {
        // pre-rollout: the pending #386 check covers the new setters
        vm.skip(cashModuleSettersImpl == OLD_SETTERS || cashModuleSettersImpl == PRE_386_SETTERS_IMPL);
        address local = address(new CashModuleSetters(dataProviderProxy));
        _verify("CashModuleSetters", cashModuleSettersImpl, local);
    }

    function test_verifyBytecode_CashLens() public {
        address local = address(new CashLens(cashModuleProxy, dataProviderProxy));
        _verify("CashLens", cashLensImpl, local);
    }

    function test_verifyBytecode_CashEventEmitter() public {
        vm.skip(cashEventEmitterImpl == PRE_386_EMITTER_IMPL); // pre-rollout: the pending #386 check covers the new impl
        address local = address(new CashEventEmitter(cashModuleProxy));
        _verify("CashEventEmitter", cashEventEmitterImpl, local);
    }

    function test_verifyBytecode_CashbackDispatcher() public {
        address local = address(new CashbackDispatcher(dataProviderProxy));
        _verify("CashbackDispatcher", cashbackDispatcherImpl, local);
    }

    // ---- Debt manager ----

    function test_verifyBytecode_DebtManagerCore() public {
        vm.skip(debtManagerCoreImpl == PRE_386_DEBT_MANAGER_IMPL); // pre-rollout: the pending #386 check covers the new impl
        address local = address(new DebtManagerCore(dataProviderProxy));
        _verify("DebtManagerCore", debtManagerCoreImpl, local);
    }

    function test_verifyBytecode_DebtManagerAdmin() public {
        address local = address(new DebtManagerAdmin(dataProviderProxy));
        _verify("DebtManagerAdmin", debtManagerAdminImpl, local);
    }

    // ---- Oracle ----

    function test_verifyBytecode_PriceProvider() public {
        address local = address(new PriceProviderV2());
        _verify("PriceProvider", priceProviderImpl, local);
    }

    // ---- Settlement dispatchers ----

    function test_verifyBytecode_SettlementDispatcherReap() public {
        vm.skip(settlementReapImpl == PRE_386_REAP_IMPL); // pre-rollout: the pending #386 check covers the new impl
        address local = address(new SettlementDispatcherV2(BinSponsor.Reap, dataProviderProxy));
        _verify("SettlementDispatcherReap", settlementReapImpl, local);
    }

    function test_verifyBytecode_SettlementDispatcherRain() public {
        vm.skip(settlementRainImpl == PRE_386_RAIN_IMPL); // pre-rollout: the pending #386 check covers the new impl
        address local = address(new SettlementDispatcherV2(BinSponsor.Rain, dataProviderProxy));
        _verify("SettlementDispatcherRain", settlementRainImpl, local);
    }

    function test_verifyBytecode_SettlementDispatcherPix() public {
        vm.skip(settlementPixImpl == PRE_386_PIX_IMPL); // pre-rollout: the pending #386 check covers the new impl
        address local = address(new SettlementDispatcherV2(BinSponsor.PIX, dataProviderProxy));
        _verify("SettlementDispatcherPix", settlementPixImpl, local);
    }

    function test_verifyBytecode_SettlementDispatcherCardOrder() public {
        vm.skip(settlementCardOrderImpl == PRE_386_CARD_ORDER_IMPL); // pre-rollout: the pending #386 check covers the new impl
        address local = address(new SettlementDispatcherV2(BinSponsor.CardOrder, dataProviderProxy));
        _verify("SettlementDispatcherCardOrder", settlementCardOrderImpl, local);
    }

    // ---- Top up ----

    function test_verifyBytecode_TopUpDest() public {
        // The stock wrapper additions are not live yet: the proxy runs the previous impl until the xStocks
        // bundle executes upgradeToAndCall. Re-enable once it does.
        vm.skip(true);
        address local = address(new TopUpDest(dataProviderProxy, cc.weth));
        _verify("TopUpDest", topUpDestImpl, local);
    }

    // ---- Modules (non-proxy, deployed via CREATE3) ----

    function test_verifyBytecode_OpenOceanSwapModule() public {
        address local = address(new OpenOceanSwapModule(cc.swapRouterOpenOcean, dataProviderProxy));
        _verify("OpenOceanSwapModule", openOceanSwapModule, local);
    }

    function test_verifyBytecode_EtherFiLiquidModule() public {
        address[] memory assets = new address[](4);
        assets[0] = cc.liquidEth;
        assets[1] = cc.liquidBtc;
        assets[2] = cc.liquidUsd;
        assets[3] = cc.ebtc;

        address[] memory tellers = new address[](4);
        tellers[0] = cc.liquidEthTeller;
        tellers[1] = cc.liquidBtcTeller;
        tellers[2] = cc.liquidUsdTeller;
        tellers[3] = cc.ebtcTeller;

        address local = address(new EtherFiLiquidModule(assets, tellers, dataProviderProxy, cc.weth));
        _verify("EtherFiLiquidModule", etherFiLiquidModule, local);
    }

    function test_verifyBytecode_EtherFiLiquidModuleWithReferrer() public {
        address[] memory assets = new address[](1);
        assets[0] = cc.sethfi;

        address[] memory tellers = new address[](1);
        tellers[0] = cc.sethfiTeller;

        address local = address(new EtherFiLiquidModuleWithReferrer(assets, tellers, dataProviderProxy, cc.weth));
        _verify("EtherFiLiquidModuleWithReferrer", etherFiLiquidModuleWithReferrer, local);
    }

    function test_verifyBytecode_StargateModule() public {
        address[] memory assets = new address[](2);
        assets[0] = cc.usdc;
        assets[1] = cc.weETH;

        StargateModule.AssetConfig[] memory configs = new StargateModule.AssetConfig[](2);
        configs[0] = StargateModule.AssetConfig({ isOFT: false, pool: cc.stargateUsdcPool });
        configs[1] = StargateModule.AssetConfig({ isOFT: true, pool: cc.weETH });

        address local = address(new StargateModule(assets, configs, dataProviderProxy));
        _verify("StargateModule", stargateModule, local);
    }

    function test_verifyBytecode_FraxModule() public {
        vm.skip(fraxModule == OLD_FRAX); // the pre-re-gating module stays enabled; the pending check covers the new one
        address local = address(new FraxModule(dataProviderProxy, cc.fraxusd, cc.fraxCustodian, cc.fraxRemoteHop));
        _verify("FraxModule", fraxModule, local);
    }

    function test_verifyBytecode_EtherFiStakeModule() public {
        address local = address(new EtherFiStakeModule(dataProviderProxy, cc.syncPool, cc.weth, cc.weETH));
        _verify("EtherFiStakeModule", etherFiStakeModule, local);
    }

    function test_verifyBytecode_LiquidUSDLiquifierModule() public {
        address liquifierImpl = _getImpl(liquidUsdLiquifierProxy);
        vm.skip(liquifierImpl == OLD_LIQUIFIER_IMPL); // pre-rollout: the pending check covers the new impl
        address local = address(new LiquidUSDLiquifierOPModule(debtManagerProxy, dataProviderProxy));
        _verify("LiquidUSDLiquifierModule", liquifierImpl, local);
    }

    // ---- Swap, lend and withdraw proxies ----

    function test_verifyBytecode_AcrossSwapModule() public {
        address local = address(new AcrossSwapModule(dataProviderProxy, _tradingAddr("TradingSafeFactory")));
        _verify("AcrossSwapModule", _getImpl(_cash("AcrossSwapModule")), local);
    }

    function test_verifyBytecode_EnsoSwapModule() public {
        address local = address(new EnsoSwapModule(dataProviderProxy, _tradingAddr("TradingSafeFactory")));
        _verify("EnsoSwapModule", _getImpl(_cash("EnsoSwapModule")), local);
    }

    function test_verifyBytecode_LendGateway() public {
        address gateway = _cash("LendGateway");
        vm.skip(_getImpl(gateway) == OLD_GW_IMPL); // pre-rollout: the pending check covers the new impl
        address local = address(new LendGateway(dataProviderProxy, address(LendGateway(gateway).spoke())));
        _verify("LendGateway", _getImpl(gateway), local);
    }

    function test_verifyBytecode_StockWithdrawModule() public {
        address local = address(new StockWithdrawModule(dataProviderProxy));
        _verify("StockWithdrawModule", _getImpl(_cash("StockWithdrawModule")), local);
    }

    // ---- Immutable modules, rebuilt from the constructor config they report ----

    function test_verifyBytecode_BeHYPEStakeModule() public {
        BeHYPEStakeModule live = BeHYPEStakeModule(_cash("BeHYPEStakeModule"));
        address local = address(new BeHYPEStakeModule(dataProviderProxy, address(live.staker()), live.whype(), live.beHYPE(), live.getRefundGasLimit()));
        _verify("BeHYPEStakeModule", _cash("BeHYPEStakeModule"), local);
    }

    function test_verifyBytecode_MidasModule() public {
        vm.skip(_cash("MidasModule") == OLD_MIDAS); // the pre-re-gating module stays enabled; the pending check covers the new one
        MidasModule live = MidasModule(_cash("MidasModule"));
        string[3] memory names = ["liquidReserve", "liquidEUR", "liquidRWA"];
        uint256 count;
        for (uint256 i = 0; i < names.length; ++i) {
            (address deposit,) = live.vaults(_fixture(names[i]));
            if (deposit != address(0)) ++count;
        }
        require(count > 0, "Midas module has no configured vaults");
        address[] memory tokens = new address[](count);
        address[] memory deposits = new address[](count);
        address[] memory redemptions = new address[](count);
        uint256 j;
        for (uint256 i = 0; i < names.length; ++i) {
            address token = _fixture(names[i]);
            (address deposit, address redemption) = live.vaults(token);
            if (deposit == address(0)) continue;
            tokens[j] = token;
            deposits[j] = deposit;
            redemptions[j] = redemption;
            ++j;
        }
        address local = address(new MidasModule(dataProviderProxy, tokens, deposits, redemptions));
        _verify("MidasModule", _cash("MidasModule"), local);
    }

    // ---- Other cash contracts ----

    function test_verifyBytecode_CCTPModule() public {
        // CCTPModule setters moved from CCTP_MODULE_ADMIN_ROLE to ADMIN_TIMELOCK_ROLE (#343). The module is not
        // upgradeable, so prod keeps the old bytecode until the re-gated module is deployed and
        // deployments.json points at it. Re-enable then.
        vm.skip(true);
        CCTPModule live = CCTPModule(_cash("CCTPModule"));
        address[] memory assets = new address[](1);
        assets[0] = cc.usdc;
        CCTPModule.AssetConfig[] memory configs = new CCTPModule.AssetConfig[](1);
        configs[0] = live.getAssetConfig(cc.usdc);
        address local = address(new CCTPModule(assets, configs, dataProviderProxy));
        _verify("CCTPModule", address(live), local);
    }

    function test_verifyBytecode_AssetRecoveryModule() public {
        AssetRecoveryModule live = AssetRecoveryModule(_cash("AssetRecoveryModule"));
        address local = address(new AssetRecoveryModule(dataProviderProxy, address(live.endpoint()), live.owner()));
        _verify("AssetRecoveryModule", address(live), local);
    }

    function test_verifyBytecode_SafeAssetRecoveryModule() public {
        address local = address(new SafeAssetRecoveryModule(dataProviderProxy));
        _verify("SafeAssetRecoveryModule", _cash("SafeAssetRecoveryModule"), local);
    }

    function test_verifyBytecode_MidasLiquifierModule() public {
        address local = address(new MidasLiquifierModule(debtManagerProxy, dataProviderProxy));
        _verify("MidasLiquifierModule", _getImpl(_cash("MidasLiquifierModule")), local);
    }

    function test_verifyBytecode_CashbackDistributor() public {
        CashbackDistributor live = CashbackDistributor(_cash("CashbackDistributor"));
        address local = address(new CashbackDistributor(live.ethfi(), live.sEthfi(), dataProviderProxy));
        _verify("CashbackDistributor", _getImpl(address(live)), local);
    }

    function test_verifyBytecode_CashLiquidationHelper() public {
        address local = address(new CashLiquidationHelper(debtManagerProxy, _fixture("eUSD")));
        _verify("CashLiquidationHelper", _cash("CashLiquidationHelper"), local);
    }

    function test_verifyBytecode_AaveV4Lens() public {
        address local = address(new AaveV4Lens());
        _verify("AaveV4Lens", _getImpl(_cash("AaveV4Lens")), local);
    }

    function test_verifyBytecode_EtherFiTimelock() public {
        address[] memory none = new address[](0);
        address local = address(new EtherFiTimelock(0, none, none, address(0)));
        _verify("EtherFiTimelock (2 day)", _cash("EtherFiTimelock"), local);
        _verify("EtherFiTimelock (8 hour)", stdJson.readAddress(vm.readFile(string.concat(vm.projectRoot(), "/deployments/mainnet/10/roles.json")), ".governance.operatingTimelock.address"), local);
    }

    /// @dev A library embeds its own address as the first PUSH20 operand, so the local copy is etched at a
    ///      fresh address with that operand patched to it.
    function test_verifyBytecode_SafeErc1271Lib() public {
        bytes memory code = vm.getDeployedCode("SafeErc1271Lib.sol:SafeErc1271Lib");
        address local = makeAddr("SafeErc1271Lib");
        bytes20 self = bytes20(local);
        for (uint256 i = 0; i < 20; ++i) {
            code[1 + i] = self[i];
        }
        vm.etch(local, code);
        _verify("SafeErc1271Lib", _cash("SafeErc1271Lib"), local);
    }

    // ---- Pending upgrade: role re-gating (cash-v3 #356) ----
    // Deployed but not yet behind the proxies or registered on the data provider; the 3CP in
    // scripts/role-regate does that. These check the pinned addresses directly. Once the 3CP executes and
    // deployments.json points at the new modules, the checks above cover them and these can go.

    function test_verifyBytecode_pending_EtherFiDataProvider() public {
        address local = address(new EtherFiDataProvider());
        _verify("pending EtherFiDataProvider", OP_DP_IMPL, local);
    }

    function test_verifyBytecode_pending_LendGateway() public {
        address local = address(new LendGateway(dataProviderProxy, AAVE_SPOKE));
        _verify("pending LendGateway", NEW_GW_IMPL, local);
    }

    function test_verifyBytecode_pending_LiquidUSDLiquifierModule() public {
        address local = address(new LiquidUSDLiquifierOPModule(debtManagerProxy, dataProviderProxy));
        _verify("pending LiquidUSDLiquifierModule", NEW_LIQUIFIER_IMPL, local);
    }

    function test_verifyBytecode_pending_FraxModule() public {
        address local = address(new FraxModule(dataProviderProxy, FRAXUSD, FRAX_CUSTODIAN, FRAX_REMOTE_HOP));
        _verify("pending FraxModule", NEW_FRAX, local);
    }

    function test_verifyBytecode_pending_MidasModule() public {
        (address[] memory tokens, address[] memory deposits, address[] memory redemptions) = _midasArgs();
        address local = address(new MidasModule(dataProviderProxy, tokens, deposits, redemptions));
        _verify("pending MidasModule", NEW_MIDAS, local);
    }

    // ---- Pending upgrade: StockMigrationModule withdraw-to-safe (cash-v3 #376) ----
    // The implementation scripts/xstocks-op/StockMigrationWithdrawFix3CP.s.sol deploys at a pinned CREATE3 address.
    // Skipped until it is deployed. Once the 3CP executes, add a check on the proxy's implementation and drop this.

    address constant PENDING_STOCK_MIGRATION_IMPL = 0xa8f3FF7eeFfd180Ac181c563d08C16dBA3EA7941;

    function test_verifyBytecode_pending_StockMigrationModule() public {
        vm.skip(PENDING_STOCK_MIGRATION_IMPL.code.length == 0);
        address local = address(new StockMigrationModule(dataProviderProxy));
        _verify("pending StockMigrationModule", PENDING_STOCK_MIGRATION_IMPL, local);
    }

    // ---- Pending upgrade: bin sponsor as uint8 (cash-v3 #386) ----
    // scripts/settlement-dispatcher/BinSponsorUint83CP.s.sol deploys these implementations at pinned CREATE3 addresses.
    // Each check is skipped until its implementation is deployed. The live checks above skip while the proxies still run
    // the PRE_386 implementations. Once the 3CP executes, the live checks cover the new code and this section can go.

    address constant PRE_386_CORE_IMPL = 0xD4591B40Af911ED7B06b78A0AeE35255429D58B3;
    address constant PRE_386_SETTERS_IMPL = 0x84ae75c9b2A38dDA378AE89960AD4cba4Cc99636;
    address constant PRE_386_EMITTER_IMPL = 0x07Db0864e7a922fb77342D83671a6C8010f59e30;
    address constant PRE_386_DEBT_MANAGER_IMPL = 0xEC22154811Cd6510F4443438e0DbD04ACfb908a1;
    address constant PRE_386_REAP_IMPL = 0xe98320e0279aD1D2aFF2A01D89DB4276B8e0d681;
    address constant PRE_386_RAIN_IMPL = 0x759fdBf74f34f66e0d1991e6edF55D1b828a4097;
    address constant PRE_386_PIX_IMPL = 0x514C4CFe19c63A4d9ad8d1750a9f8f48C286CF0f;
    address constant PRE_386_CARD_ORDER_IMPL = 0x4bEcc1A98f008934463b7d1159E25a36d98Fea65;

    address constant PENDING_386_CORE_IMPL = 0x894D5895f28bEa8D7ec20818951f1afDF5E3Fa26;
    address constant PENDING_386_SETTERS_IMPL = 0x184107934453A9EFfd8Afb6a1962D87454f946ff;
    address constant PENDING_386_EMITTER_IMPL = 0x85BcC9cC725848ae1e599649252fa8D9a5706F1F;
    address constant PENDING_386_DEBT_MANAGER_IMPL = 0xDd08ea6998b9b1b3BB4D8E93542cB48858dCDD5a;
    address constant PENDING_386_REAP_IMPL = 0xc681E6b2F17CE92849E6060D28D49E2Ee0b7EF47;
    address constant PENDING_386_RAIN_IMPL = 0xE380476F12f8A00B51CbbFb91680b12d84a6c9b1;
    address constant PENDING_386_PIX_IMPL = 0xdc7A04aE046C699cdD64c7881c986689CAF83f60;
    address constant PENDING_386_CARD_ORDER_IMPL = 0xd511123163D70edf29C006220864F023bd19D845;

    function test_verifyBytecode_pending386_CashModuleCore() public {
        vm.skip(PENDING_386_CORE_IMPL.code.length == 0);
        _verify("pending CashModuleCore", PENDING_386_CORE_IMPL, address(new CashModuleCore(dataProviderProxy)));
    }

    function test_verifyBytecode_pending386_CashModuleSetters() public {
        vm.skip(PENDING_386_SETTERS_IMPL.code.length == 0);
        _verify("pending CashModuleSetters", PENDING_386_SETTERS_IMPL, address(new CashModuleSetters(dataProviderProxy)));
    }

    function test_verifyBytecode_pending386_CashEventEmitter() public {
        vm.skip(PENDING_386_EMITTER_IMPL.code.length == 0);
        _verify("pending CashEventEmitter", PENDING_386_EMITTER_IMPL, address(new CashEventEmitter(cashModuleProxy)));
    }

    function test_verifyBytecode_pending386_DebtManagerCore() public {
        vm.skip(PENDING_386_DEBT_MANAGER_IMPL.code.length == 0);
        _verify("pending DebtManagerCore", PENDING_386_DEBT_MANAGER_IMPL, address(new DebtManagerCore(dataProviderProxy)));
    }

    function test_verifyBytecode_pending386_SettlementDispatcherReap() public {
        vm.skip(PENDING_386_REAP_IMPL.code.length == 0);
        _verify("pending SettlementDispatcherReap", PENDING_386_REAP_IMPL, address(new SettlementDispatcherV2(BinSponsor.Reap, dataProviderProxy)));
    }

    function test_verifyBytecode_pending386_SettlementDispatcherRain() public {
        vm.skip(PENDING_386_RAIN_IMPL.code.length == 0);
        _verify("pending SettlementDispatcherRain", PENDING_386_RAIN_IMPL, address(new SettlementDispatcherV2(BinSponsor.Rain, dataProviderProxy)));
    }

    function test_verifyBytecode_pending386_SettlementDispatcherPix() public {
        vm.skip(PENDING_386_PIX_IMPL.code.length == 0);
        _verify("pending SettlementDispatcherPix", PENDING_386_PIX_IMPL, address(new SettlementDispatcherV2(BinSponsor.PIX, dataProviderProxy)));
    }

    function test_verifyBytecode_pending386_SettlementDispatcherCardOrder() public {
        vm.skip(PENDING_386_CARD_ORDER_IMPL.code.length == 0);
        _verify("pending SettlementDispatcherCardOrder", PENDING_386_CARD_ORDER_IMPL, address(new SettlementDispatcherV2(BinSponsor.CardOrder, dataProviderProxy)));
    }

    // ---- Pending: Corporate settlement dispatcher (bin sponsor 4) ----
    // scripts/settlement-dispatcher/CorporateDispatcher3CP.s.sol deploys the implementation at a pinned CREATE3
    // address. Skipped until deployed. Once the 3CP executes, add a live check next to the other dispatchers.

    address constant PENDING_CORPORATE_IMPL = 0xcd68d68c574021E9995ed1bdc36ba5772e2193ea;

    function test_verifyBytecode_pending_SettlementDispatcherCorporate() public {
        vm.skip(PENDING_CORPORATE_IMPL.code.length == 0);
        _verify("pending SettlementDispatcherCorporate", PENDING_CORPORATE_IMPL, address(new SettlementDispatcherV2(BinSponsor.Corporate, dataProviderProxy)));
    }

    // ---- Helpers ----

    function _cash(string memory key) internal view returns (address) {
        return stdJson.readAddress(deployments, string.concat(".addresses.", key));
    }

    function _fixture(string memory name) internal view returns (address) {
        return stdJson.readAddress(fixtures, string.concat(".10.", name));
    }
}

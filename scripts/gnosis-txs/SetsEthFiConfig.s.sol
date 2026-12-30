// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {Test} from "forge-std/Test.sol";

import {IDebtManager} from "../../src/interfaces/IDebtManager.sol";
import {ICashModule} from "../../src/interfaces/ICashModule.sol";
import {EtherFiDataProvider} from "../../src/data-provider/EtherFiDataProvider.sol";
import {EtherFiLiquidModuleWithReferrer} from "../../src/modules/etherfi/EtherFiLiquidModuleWithReferrer.sol";
import { EtherFiLiquidModule } from "../../src/modules/etherfi/EtherFiLiquidModule.sol";
import {PriceProvider, IAggregatorV3} from "../../src/oracle/PriceProvider.sol";
import {GnosisHelpers} from "../utils/GnosisHelpers.sol";
import {Utils} from "../utils/Utils.sol";
import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { IEtherFiDataProvider } from "../../src/interfaces/IEtherFiDataProvider.sol";

interface ISEthFiOracle {
    function latestAnswer() external view returns (int256);
}

contract SetSETHFIConfig is GnosisHelpers, Utils, Test {
    address cashControllerSafe = 0xA6cf33124cb342D1c604cAC87986B965F428AAC4;

    address weth = 0x5300000000000000000000000000000000000004;

    //Todo: Cross check Addresses
    address sETHFI = 0x86B5780b606940Eb59A062aA85a07959518c0161;
    address sEthFiUSDOracle = 0xeA99E12b06C1606FCae968Cc6ceBB1A7A323E0f5;
    address sETHFITeller = 0x35dD2463fA7a335b721400C5Ad8Ba40bD85c179b;
    address sETHFIBoringQueue = 0xF03352da1536F31172A7F7cB092D4717DeDDd3CB;

    address debtManager;
    address priceProvider;
    address cashModule;
    address dataProvider;
    address etherFiLiquidModuleWithReferrer;


    function run() public {
        string memory chainId = vm.toString(block.chainid);
        string memory deployments = readDeploymentFile();

        vm.startBroadcast();

        // Load deployed contract addresses
        priceProvider = stdJson.readAddress(
            deployments,
            string.concat(".", "addresses", ".", "PriceProvider")
        );

        debtManager = stdJson.readAddress(
            deployments,
            string.concat(".", "addresses", ".", "DebtManager")
        );

        dataProvider = stdJson.readAddress(
            deployments,
            string.concat(".", "addresses", ".", "EtherFiDataProvider")
        );

        cashModule = stdJson.readAddress(
            deployments,
            string.concat(".", "addresses", ".", "CashModule")
        );

        // Configure sETHFI price oracle
        PriceProvider.Config memory sEthFiUSDConfig = PriceProvider.Config({
            oracle: sEthFiUSDOracle,
            priceFunctionCalldata: abi.encodeWithSelector(ISEthFiOracle.latestAnswer.selector),
            isChainlinkType: false,
            oraclePriceDecimals: IAggregatorV3(sEthFiUSDOracle).decimals(),
            maxStaleness: 2 days,
            dataType: PriceProvider.ReturnType.Int256,
            isBaseTokenEth: false,
            isStableToken: false,
            isBaseTokenBtc: false
        });

        address[] memory tokens = new address[](1);
        tokens[0] = sETHFI;

        PriceProvider.Config[]
            memory priceProviderConfigs = new PriceProvider.Config[](1);
        priceProviderConfigs[0] = sEthFiUSDConfig;

        // Configure sETHFI as collateral in Debt Manager
        IDebtManager.CollateralTokenConfig memory sETHFIConfig = IDebtManager
            .CollateralTokenConfig({
                ltv: 20e18,
                liquidationThreshold: 50e18,
                liquidationBonus: 5e18
            });

        // Create Gnosis transaction bundle
        string memory txs = _getGnosisHeader(
            chainId,
            addressToHex(cashControllerSafe)
        );

        // Price Provider tx for setting sETHFI oracle
        string memory setsETHFIPriceProviderConfig = iToHex(
            abi.encodeWithSelector(
                PriceProvider.setTokenConfig.selector,
                tokens,
                priceProviderConfigs
            )
        );

        // Debt Manager tx for supporting sETHFI as collateral
        string memory setsETHFIConfig = iToHex(
            abi.encodeWithSelector(
                IDebtManager.supportCollateralToken.selector,
                sETHFI,
                sETHFIConfig
            )
        );

        address[] memory sETHFIArray = new address[](1);
        sETHFIArray[0] = sETHFI;

        bool[] memory enableArray = new bool[](1);
        enableArray[0] = true;

        address[] memory sETHFITellerArray = new address[](1);
        sETHFITellerArray[0] = sETHFITeller;

        etherFiLiquidModuleWithReferrer = address(EtherFiLiquidModuleWithReferrer(address(new UUPSProxy(address(new EtherFiLiquidModuleWithReferrer(dataProvider, weth)), abi.encodeCall(EtherFiLiquidModule.initialize, (address(IEtherFiDataProvider(dataProvider).roleRegistry()), sETHFIArray, sETHFITellerArray))))));

        address[] memory modules = new address[](1);
        modules[0] = address(etherFiLiquidModuleWithReferrer);

        string memory configureDefaultModules = iToHex(
            abi.encodeWithSelector(
                EtherFiDataProvider.configureDefaultModules.selector,
                modules,
                enableArray
            )
        );

        // Cash Module tx for configuring withdraw asset
        string memory setWithdrawableAsset = iToHex(
            abi.encodeWithSelector(
                ICashModule.configureWithdrawAssets.selector,
                sETHFIArray,
                enableArray
            )
        );

        string memory configureModulesCanRequestWithdraw = iToHex(
            abi.encodeWithSelector(
                ICashModule.configureModulesCanRequestWithdraw.selector,
                modules,
                enableArray
            )
        );

        // Liquid Module tx for setting withdraw queue
        string memory sETHFILiquidModuleWithdrawQueueConfig = iToHex(
            abi.encodeWithSelector(
                EtherFiLiquidModuleWithReferrer.setLiquidAssetWithdrawQueue.selector,
                sETHFI,
                sETHFIBoringQueue
            )
        );

        // Added Price Provider transaction to bundle
        txs = string(
            abi.encodePacked(
                txs,
                _getGnosisTransaction(
                    addressToHex(priceProvider),
                    setsETHFIPriceProviderConfig,
                    "0",
                    false
                )
            )
        );

        // Added Debt Manager transaction to bundle
        txs = string(
            abi.encodePacked(
                txs,
                _getGnosisTransaction(
                    addressToHex(debtManager),
                    setsETHFIConfig,
                    "0",
                    false
                )
            )
        );

        // Added Data Provider transaction to bundle
        txs = string(
            abi.encodePacked(
                txs,
                _getGnosisTransaction(
                    addressToHex(dataProvider),
                    configureDefaultModules,
                    "0",
                    false
                )
            )
        );

        // Added Cash Module transaction to bundle
        txs = string(
            abi.encodePacked(
                txs,
                _getGnosisTransaction(
                    addressToHex(cashModule),
                    setWithdrawableAsset,
                    "0",
                    false
                )
            )
        );

        txs = string(
            abi.encodePacked(
                txs,
                _getGnosisTransaction(
                    addressToHex(cashModule),
                    configureModulesCanRequestWithdraw,
                    "0",
                    false
                )
            )
        );

        // Added Liquid Module withdraw queue transaction to bundle
        txs = string(
            abi.encodePacked(
                txs,
                _getGnosisTransaction(
                    addressToHex(etherFiLiquidModuleWithReferrer),
                    sETHFILiquidModuleWithdrawQueueConfig,
                    "0",
                    true
                )
            )
        );

        vm.stopBroadcast();

        vm.createDir("./output", true);
        string memory path = "./output/SetSETHFIConfig.json";
        vm.writeFile(path, txs);

        executeGnosisTransactionBundle(path);

        assert(IDebtManager(debtManager).isCollateralToken(sETHFI) == true);
        assert(PriceProvider(priceProvider).price(sETHFI) != 0);
        assert(address(EtherFiLiquidModuleWithReferrer(etherFiLiquidModuleWithReferrer).liquidAssetToTeller(sETHFI)) == sETHFITeller);
        assert(address(EtherFiLiquidModuleWithReferrer(etherFiLiquidModuleWithReferrer).liquidWithdrawQueue(sETHFI)) == sETHFIBoringQueue);
    }
}

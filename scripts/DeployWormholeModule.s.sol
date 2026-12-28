// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { stdJson } from "forge-std/StdJson.sol";

import { Utils, ChainConfig } from "./utils/Utils.sol";
import { WormholeModule } from "../src/modules/wormhole/WormholeModule.sol";
import { EtherFiDataProvider } from "../src/data-provider/EtherFiDataProvider.sol";
import { ICashModule } from "../src/interfaces/ICashModule.sol";
import { UUPSProxy } from "../src/UUPSProxy.sol";
import { IEtherFiDataProvider } from "../src/interfaces/IEtherFiDataProvider.sol";

contract DeployWormholeModule is Utils {
    WormholeModule wormholeModule;

    address ethfi = 0x056A5FA5da84ceb7f93d36e545C5905607D8bD81;
    address ethfiNttManager = 0x552c09b224ec9146442767C0092C2928b61f62A1;
    uint8 dustDecimals = 10;

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(deployerPrivateKey);

        string memory deployments = readDeploymentFile();
        address dataProvider = stdJson.readAddress(
            deployments, 
            string(abi.encodePacked(".", "addresses", ".", "EtherFiDataProvider"))
        );
        address cashModule = stdJson.readAddress(
            deployments, 
            string(abi.encodePacked(".", "addresses", ".", "CashModule"))
        );

        address[] memory assets = new address[](1);
        assets[0] = address(ethfi);

        WormholeModule.AssetConfig[] memory assetConfigs = new WormholeModule.AssetConfig[](1);
        assetConfigs[0] = WormholeModule.AssetConfig({
            nttManager: ethfiNttManager,
            dustDecimals: dustDecimals
        });

        wormholeModule = WormholeModule(payable(address(new UUPSProxy(address(new WormholeModule(dataProvider)), abi.encodeCall(WormholeModule.initialize, (address(IEtherFiDataProvider(dataProvider).roleRegistry()), assets, assetConfigs))))));

        address[] memory modules = new address[](1);
        modules[0] = address(wormholeModule);

        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;

        EtherFiDataProvider(dataProvider).configureDefaultModules(modules, shouldWhitelist);
        ICashModule(cashModule).configureModulesCanRequestWithdraw(modules, shouldWhitelist);
        vm.stopBroadcast();
    }
}
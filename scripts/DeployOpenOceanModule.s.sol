// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {stdJson} from "forge-std/StdJson.sol";

import { OpenOceanSwapModule } from "../src/modules/openocean-swap/OpenOceanSwapModule.sol";
import {Utils, ChainConfig} from "./utils/Utils.sol";
import {EtherFiDataProvider} from "../src/data-provider/EtherFiDataProvider.sol";
import { UUPSProxy } from "../src/UUPSProxy.sol";
import { IEtherFiDataProvider } from "../src/interfaces/IEtherFiDataProvider.sol";

contract DeployOpenOceanModule is Utils {
    address openOceanSwapRouter = 0x6352a56caadC4F1E25CD6c75970Fa768A3304e64;
    OpenOceanSwapModule openOceanSwapModule;

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        string memory deployments = readDeploymentFile();
        address dataProvider = stdJson.readAddress(
            deployments, 
            string(abi.encodePacked(".", "addresses", ".", "EtherFiDataProvider"))
        );

        openOceanSwapModule = OpenOceanSwapModule(address(new UUPSProxy(address(new OpenOceanSwapModule(openOceanSwapRouter, dataProvider)), abi.encodeCall(OpenOceanSwapModule.initialize, (address(IEtherFiDataProvider(dataProvider).roleRegistry()))))));

        vm.stopBroadcast();
    }
}
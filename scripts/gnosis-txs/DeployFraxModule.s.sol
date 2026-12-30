// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { stdJson } from "forge-std/StdJson.sol";
import { console } from "forge-std/console.sol";

import { FraxModule } from "../../src/modules/frax/FraxModule.sol";
import { Utils } from "../utils/Utils.sol";
import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { IEtherFiDataProvider } from "../../src/interfaces/IEtherFiDataProvider.sol";

contract DeployFraxModule is Utils {
    address fraxusd = 0x397F939C3b91A74C321ea7129396492bA9Cdce82;
    address custodian = 0x05bF905356fbeA7E59500f904b908402dB7A53DD;
    address remoteHop = 0xF6f45CCB5E85D1400067ee66F9e168f83e86124E;

    function run() public {
        string memory deployments = readDeploymentFile();

        address dataProvider = stdJson.readAddress(deployments, string(abi.encodePacked(".", "addresses", ".", "EtherFiDataProvider")));

        vm.startBroadcast();

        // Deploy frax module
        FraxModule fraxModule = FraxModule(address(new UUPSProxy(address(new FraxModule(dataProvider, fraxusd, custodian, remoteHop)), abi.encodeCall(FraxModule.initialize, (address(IEtherFiDataProvider(dataProvider).roleRegistry()))))));

        console.log("FraxModule deployed at:", address(fraxModule));

        vm.stopBroadcast();
    }
}

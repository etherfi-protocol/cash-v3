// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";

import { EnsoSwapExecutor } from "../../src/enso/EnsoSwapExecutor.sol";
import { EnsoSwapModule } from "../../src/enso/EnsoSwapModule.sol";
import { TradingAccountCreate3, TradingAccountProdConfig as C } from "./TradingAccountProdConfig.sol";

/**
 * @notice Deploys the keeper-route `EnsoSwapModule` implementation on Ethereum or Optimism, and on
 *         Optimism the `EnsoSwapExecutor` it binds to. Deploy only: governance upgrades the proxy.
 * @dev The data provider is read off the live proxy, as in `DeployEnsoNativeFeeImplProd`. Ethereum's
 *      trading stack has no CashModule, so no keeper-routed orders, and its executor stays zero.
 *
 * Run once per chain:
 *   source .env && forge script scripts/trading-account/DeployEnsoKeeperRouteImplProd.s.sol \
 *     --rpc-url $OPTIMISM_RPC --broadcast --verify
 *   source .env && forge script scripts/trading-account/DeployEnsoKeeperRouteImplProd.s.sol \
 *     --rpc-url $MAINNET_RPC --broadcast --verify
 */
contract DeployEnsoKeeperRouteImplProd is Script, TradingAccountCreate3 {
    function run() external {
        require(block.chainid == 1 || block.chainid == 10, "unsupported chain");
        require(C.NICKS_FACTORY.code.length > 0, "Nick's factory not deployed");

        address proxy = _predict(C.SALT_ENSO_PROXY);
        require(proxy.code.length > 0, "EnsoSwapModule proxy not deployed");
        address dataProvider = address(EnsoSwapModule(proxy).etherFiDataProvider());
        address tradingSafeFactory = _predict(C.SALT_TRADING_SAFE_FACTORY_PROXY);

        vm.startBroadcast();
        address executor;
        if (block.chainid == 10) executor = _deployCreate3(abi.encodePacked(type(EnsoSwapExecutor).creationCode, abi.encode(dataProvider)), C.SALT_ENSO_EXECUTOR);
        address impl = _deployCreate3(abi.encodePacked(type(EnsoSwapModule).creationCode, abi.encode(dataProvider, tradingSafeFactory, executor)), C.SALT_ENSO_IMPL_KEEPER_ROUTE);
        vm.stopBroadcast();

        require(address(EnsoSwapModule(impl).etherFiDataProvider()) == dataProvider, "data provider mismatch");
        require(EnsoSwapModule(impl).keeperSwapExecutor() == executor, "executor mismatch");
        if (executor != address(0)) require(address(EnsoSwapExecutor(executor).etherFiDataProvider()) == dataProvider, "executor data provider mismatch");

        string memory dir = string.concat("./deployments/mainnet/", vm.toString(block.chainid));
        vm.writeJson(string.concat("\"", vm.toString(impl), "\""), string.concat(dir, "/trading-account.json"), ".EnsoSwapModuleImpl");
        if (executor != address(0)) vm.writeJson(string.concat("\"", vm.toString(executor), "\""), string.concat(dir, "/deployments.json"), ".addresses.EnsoSwapExecutor");

        console2.log("chainId", block.chainid);
        console2.log("EnsoSwapModule proxy", proxy);
        console2.log("trading safe factory", tradingSafeFactory);
        console2.log("EnsoSwapExecutor", executor);
        console2.log("new implementation", impl);
    }
}

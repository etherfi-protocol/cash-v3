// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console2 } from "forge-std/console2.sol";

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import { UUPSProxy } from "../../../src/UUPSProxy.sol";
import { BeaconFactory } from "../../../src/beacon-factory/BeaconFactory.sol";
import { EtherFiDataProvider } from "../../../src/data-provider/EtherFiDataProvider.sol";
import { RoleRegistry } from "../../../src/role-registry/RoleRegistry.sol";
import { AssetRecoveryDispatcher } from "../../../src/top-up/AssetRecoveryDispatcher.sol";
import { TopUpV2 } from "../../../src/top-up/TopUpV2.sol";
import { TradingSafeLiquidDepositModule } from "../../../src/trading-safe/TradingSafeLiquidDepositModule.sol";
import { EtherFiDeployer } from "../../../src/utils/EtherFiDeployer.sol";
import { Utils } from "../../utils/Utils.sol";

/**
 * @notice Brings Ethereum dev onto the code prod runs once 3CP-789 has executed. A read-only audit on 2026-12-09
 *         (dev runtime code against prod's, prod addresses mapped to dev ones) found:
 *           - trading EtherFiDataProvider on the pre-3CP-789 impl: upgraded in place
 *           - TradingSafeLiquidDepositModule on older code: redeployed with the old dev module's tellers and made
 *             a default module next to the old one, which stays enabled until cash-be dev switches
 *           - the top-up beacon on TopUp instead of TopUpV2, and no AssetRecoveryDispatcher: the dispatcher is
 *             deployed behind a UUPS proxy, peered with the OP dev AssetRecoveryModule, and the beacon upgraded to
 *             TopUpV2 pointing at it (what scripts/recovery/dev/DeployRecoveryDevDest did on Base dev)
 *         Not changed: prod has an NTTAdapter that dev lacks, but prod's does not match current source (2239 vs
 *         2262 bytes), so a dev build could not match it.
 *         The OP side of the recovery wiring is a separate Optimism transaction: run
 *         scripts/recovery/dev/WireRecoveryDevOp.s.sol with DEST_EID=30101 and DISPATCHER=<proxy logged below>.
 *
 *         Idempotent: a deploy or call already in its target state is skipped. With PRIVATE_KEY unset the run
 *         impersonates DEV_ADMIN (fork simulation); a real broadcast must supply the dev admin key.
 *
 * Usage (simulate):  ENV=dev forge script scripts/dev/prod-parity/SyncDevWithProdEth.s.sol --rpc-url $MAINNET_RPC
 * Usage (broadcast): ENV=dev PRIVATE_KEY=<dev admin> forge script scripts/dev/prod-parity/SyncDevWithProdEth.s.sol \
 *                      --rpc-url $MAINNET_RPC --broadcast --verify
 */
contract SyncDevWithProdEth is Utils {
    EtherFiDeployer private constant DEPLOYER = EtherFiDeployer(0xFCD957b5913d607BF2222280093421B1e2Af6f30);
    address private constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;
    string private constant SALT_PREFIX = "ProdParity.Dev.v1.ETH.";

    // -- Dev Ethereum trading stack (deployments/dev/1/trading-account.json) --
    address private constant TRADING_DATA_PROVIDER = 0x2e2790AaE33b8f287D6eEB479011bF655D9738D4;
    address private constant TRADING_ROLE_REGISTRY = 0x823a20D7e0586423dD2f99724479C74d8B65794E;
    address private constant OLD_DEPOSIT_MODULE = 0x2c6aF8712c7883fD87C7F0Ae80c64e1A65838e6b;
    address private constant LIQUID_BTC = 0x5f46d540b6eD704C3c8789105F30E075AA900726;

    // -- Dev Ethereum cash top-up side (deployments/dev/1/deployments.json) --
    address private constant CASH_ROLE_REGISTRY = 0xa322a04d1e2Cb44672473740F9F35B057FA29CFB;
    address private constant TOP_UP_FACTORY = 0xDe69649e21DDceeC86738211dCe6f7Bb4DEcd27B;

    // -- Recovery --
    address private constant LZ_ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    uint32 private constant OP_EID = 30_111;
    /// @dev OP dev AssetRecoveryModule (deployments/dev/10/deployments.json), the dispatcher's only peer
    address private constant OP_DEV_RECOVERY_MODULE = 0xD0134F725b025723f9B5C6acDD0fF8BAacC5E2c6;
    address private constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    function run() external {
        require(block.chainid == 1, "must run on Ethereum");
        require(DEPLOYER.isDeployer(DEV_ADMIN), "dev admin is not an EtherFiDeployer deployer");
        require(RoleRegistry(TRADING_ROLE_REGISTRY).owner() == DEV_ADMIN, "dev admin does not own the trading RoleRegistry");
        require(RoleRegistry(CASH_ROLE_REGISTRY).owner() == DEV_ADMIN, "dev admin does not own the cash RoleRegistry");
        require(TOP_UP_FACTORY.code.length > 0, "top-up factory has no code");

        _startBroadcast();
        _syncTrading();
        _syncTopUp();
        vm.stopBroadcast();

        require(RoleRegistry(TRADING_ROLE_REGISTRY).owner() == DEV_ADMIN, "CRITICAL: trading RoleRegistry owner changed");
        require(RoleRegistry(CASH_ROLE_REGISTRY).owner() == DEV_ADMIN, "CRITICAL: cash RoleRegistry owner changed");
        console2.log("=== Ethereum dev synced with prod ===");
    }

    function _syncTrading() internal {
        console2.log("=== Trading stack ===");
        address impl = _deploy("TradingEtherFiDataProviderImpl", type(EtherFiDataProvider).creationCode);
        if (_currentImpl(TRADING_DATA_PROVIDER) != impl) {
            UUPSUpgradeable(TRADING_DATA_PROVIDER).upgradeToAndCall(impl, "");
            require(_currentImpl(TRADING_DATA_PROVIDER) == impl, "trading data provider upgrade did not stick");
            console2.log("  [OK] trading EtherFiDataProvider upgraded to", impl);
        } else {
            console2.log("  [SKIP] trading EtherFiDataProvider already on target impl");
        }

        address[] memory assets = new address[](1);
        address[] memory tellers = new address[](1);
        assets[0] = LIQUID_BTC;
        tellers[0] = address(TradingSafeLiquidDepositModule(OLD_DEPOSIT_MODULE).liquidAssetToTeller(LIQUID_BTC));
        require(tellers[0] != address(0), "old deposit module has no LiquidBTC teller");
        address deposit = _deploy("TradingSafeLiquidDepositModule", abi.encodePacked(type(TradingSafeLiquidDepositModule).creationCode, abi.encode(assets, tellers, TRADING_DATA_PROVIDER)));

        EtherFiDataProvider provider = EtherFiDataProvider(TRADING_DATA_PROVIDER);
        require(provider.isDefaultModule(OLD_DEPOSIT_MODULE), "old deposit module is not a default module");
        if (!provider.isDefaultModule(deposit)) {
            address[] memory m = new address[](1);
            bool[] memory yes = new bool[](1);
            (m[0], yes[0]) = (deposit, true);
            provider.configureDefaultModules(m, yes);
            console2.log("  [OK] new deposit module made default (old one stays default)");
        } else {
            console2.log("  [SKIP] new deposit module already default");
        }
        require(provider.isWhitelistedModule(deposit) && provider.isDefaultModule(deposit), "new deposit module not enabled");
    }

    function _syncTopUp() internal {
        console2.log("=== Top-up recovery ===");
        address dispatcherImpl = _deploy("AssetRecoveryDispatcherImpl", abi.encodePacked(type(AssetRecoveryDispatcher).creationCode, abi.encode(LZ_ENDPOINT, OP_EID, TOP_UP_FACTORY)));
        address dispatcher = _deploy("AssetRecoveryDispatcher", abi.encodePacked(type(UUPSProxy).creationCode, abi.encode(dispatcherImpl, abi.encodeCall(AssetRecoveryDispatcher.initialize, (DEV_ADMIN, CASH_ROLE_REGISTRY)))));
        AssetRecoveryDispatcher d = AssetRecoveryDispatcher(dispatcher);
        bytes32 peer = bytes32(uint256(uint160(OP_DEV_RECOVERY_MODULE)));
        if (d.peers(OP_EID) != peer) {
            d.setPeer(OP_EID, peer);
            console2.log("  [OK] dispatcher peered with the OP dev AssetRecoveryModule");
        } else {
            console2.log("  [SKIP] dispatcher already peered");
        }

        address topUpImpl = _deploy("TopUpV2Impl", abi.encodePacked(type(TopUpV2).creationCode, abi.encode(WETH, dispatcher)));
        if (_beaconImpl(TOP_UP_FACTORY) != topUpImpl) {
            BeaconFactory(TOP_UP_FACTORY).upgradeBeaconImplementation(topUpImpl);
            require(_beaconImpl(TOP_UP_FACTORY) == topUpImpl, "top-up beacon upgrade did not stick");
            console2.log("  [OK] top-up beacon upgraded to TopUpV2", topUpImpl);
        } else {
            console2.log("  [SKIP] top-up beacon already on TopUpV2");
        }

        require(d.owner() == DEV_ADMIN && address(d.endpoint()) == LZ_ENDPOINT, "dispatcher owner or endpoint wrong");
        require(d.SOURCE_EID() == OP_EID && address(d.TOPUP_FACTORY()) == TOP_UP_FACTORY, "dispatcher immutables wrong");
        console2.log("  Next, on Optimism: WireRecoveryDevOp with DEST_EID=30101 and DISPATCHER =", dispatcher);
    }

    function _deploy(string memory name, bytes memory creationCode) internal returns (address deployed) {
        bytes32 salt = getSalt(string.concat(SALT_PREFIX, name));
        deployed = DEPLOYER.getDeterministicAddress(salt);
        if (deployed.code.length > 0) {
            console2.log(string.concat("  [SKIP] ", name, " already deployed at"), deployed);
            return deployed;
        }
        require(DEPLOYER.deploy(salt, creationCode) == deployed, string.concat(name, ": deployed off the predicted address"));
        console2.log(string.concat("  [OK] deployed ", name, " at"), deployed);
    }

    function _currentImpl(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc))));
    }

    function _beaconImpl(address factory) internal view returns (address) {
        (bool ok, bytes memory ret) = BeaconFactory(factory).beacon().staticcall(abi.encodeWithSignature("implementation()"));
        require(ok, "beacon implementation() failed");
        return abi.decode(ret, (address));
    }

    function _startBroadcast() private {
        uint256 privateKey = vm.envOr("PRIVATE_KEY", uint256(0));
        if (privateKey == 0) {
            vm.startBroadcast(DEV_ADMIN);
        } else {
            require(vm.addr(privateKey) == DEV_ADMIN, "PRIVATE_KEY is not the dev admin");
            vm.startBroadcast(privateKey);
        }
    }
}

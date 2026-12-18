// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { stdJson } from "forge-std/StdJson.sol";
import { console2 } from "forge-std/console2.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { ITradingSafeLighterModule } from "../../src/interfaces/ITradingSafeLighterModule.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { TradingSafeLighterModule } from "../../src/trading-safe/TradingSafeLighterModule.sol";
import { EtherFiDeployer } from "../../src/utils/EtherFiDeployer.sol";
import { ContractCodeChecker } from "../utils/ContractCodeChecker.sol";
import { Utils } from "../utils/Utils.sol";

/**
 * @notice Deploys and enables the `TradingSafeLighterModule` on the Ethereum dev trading stack.
 * @dev One broadcast from `DEV_ADMIN`, which owns the dev RoleRegistry: deploy the implementation
 *      and its UUPS proxy, grant the pause and revoke roles, then `configureDefaultModules([module], [true])` so the module is on for every
 *      dev TradingSafe. Safe to re-run: each step is skipped when already in place. With PRIVATE_KEY
 *      unset the run impersonates DEV_ADMIN (fork simulation).
 *
 * Usage (simulate):
 *   op run --env-file=.env -- forge script scripts/trading-account/DeployTradingSafeLighterModuleDev.s.sol \
 *     --rpc-url mainnet
 *
 * Usage (broadcast):
 *   forge script scripts/trading-account/DeployTradingSafeLighterModuleDev.s.sol \
 *     --rpc-url mainnet --account dev-admin --broadcast --slow --verify
 *   `--slow` waits for each transaction, so a failed deploy is never followed by the enable step.
 */
contract DeployTradingSafeLighterModuleDev is Utils, ContractCodeChecker {
    using stdJson for string;

    EtherFiDeployer private constant DEPLOYER = EtherFiDeployer(0xFCD957b5913d607BF2222280093421B1e2Af6f30);
    address private constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;
    /// @dev The dev stack, pinned here so an edited manifest cannot point the broadcast elsewhere.
    address private constant DEV_DATA_PROVIDER = 0x2e2790AaE33b8f287D6eEB479011bF655D9738D4;
    address private constant DEV_FACTORY = 0xE40E4fb2A4686299fb655D9c264746079A648119;
    address private constant DEV_REGISTRY = 0x823a20D7e0586423dD2f99724479C74d8B65794E;

    address private constant ZK_LIGHTER = 0x3B4D794a66304F130a4Db8F2551B0070dfCf5ca7;
    address private constant L1_CORE_MESSAGING = 0x183ef7195d443a3dA7EC1d7003BaCa1ff490757D;
    /// @dev Counter in the revoked key's recipe; see the module's constructor NatSpec.
    string private constant REVOKED_KEY_SEED = "ether.fi revoked Lighter trading key|2|";

    string private constant IMPL_SALT_NAME = "TradingAccount.Dev.v1.TradingSafeLighterModuleImpl";
    string private constant SALT_NAME = "TradingAccount.Dev.v1.TradingSafeLighterModule";
    string private constant MANIFEST_PATH = "/deployments/dev/1/trading-account.json";
    string private constant MANIFEST_KEY = "TradingSafeLighterModule";

    function run() external {
        require(block.chainid == 1, "must run on Ethereum");
        require(DEPLOYER.isDeployer(DEV_ADMIN), "dev admin is not an EtherFiDeployer");
        require(ZK_LIGHTER.code.length > 0 && L1_CORE_MESSAGING.code.length > 0, "Lighter contract has no code");

        string memory manifest = vm.readFile(string.concat(vm.projectRoot(), MANIFEST_PATH));
        address dataProvider = manifest.readAddress(".EtherFiDataProvider");
        require(dataProvider == DEV_DATA_PROVIDER && dataProvider.code.length > 0, "manifest data provider is not the dev one");
        require(manifest.readAddress(".TradingSafeFactory") == DEV_FACTORY && DEV_FACTORY.code.length > 0, "manifest factory is not the dev one");

        EtherFiDataProvider provider = EtherFiDataProvider(dataProvider);
        // onlyEtherFiSafe resolves through this factory, so it must be the TradingSafe one.
        require(provider.getEtherFiSafeFactory() == DEV_FACTORY, "data provider's factory is not the dev TradingSafeFactory");
        require(provider.getCashModule() == address(0), "unexpected cash module on trading stack");

        RoleRegistry registry = RoleRegistry(address(provider.roleRegistry()));
        require(address(registry) == DEV_REGISTRY && manifest.readAddress(".RoleRegistry") == DEV_REGISTRY, "registry is not the dev one");
        require(registry.owner() == DEV_ADMIN, "dev admin does not own the dev RoleRegistry");

        bytes memory revokedKey = _revokedKey();
        bytes32[3] memory roles = [registry.PAUSER(), registry.UNPAUSER(), keccak256("TRADING_SAFE_LIGHTER_REVOKE_ROLE")];
        require(roles[0] == keccak256("PAUSER") && roles[1] == keccak256("UNPAUSER"), "unexpected role hashes");

        address impl = DEPLOYER.getDeterministicAddress(getSalt(IMPL_SALT_NAME));
        address module = DEPLOYER.getDeterministicAddress(getSalt(SALT_NAME));
        bool implWasDeployed = impl.code.length > 0;
        bool wasDeployed = module.code.length > 0;
        // Contracts already at the addresses are reused only if they are this exact build with these arguments.
        if (implWasDeployed || wasDeployed) {
            address localImpl = address(new TradingSafeLighterModule(ZK_LIGHTER, L1_CORE_MESSAGING, revokedKey, dataProvider));
            if (implWasDeployed) requireCodeMatchAllowingAddressEmbeds("TradingSafeLighterModuleImpl", impl, localImpl);
            if (wasDeployed) {
                requireExactCodeMatch("TradingSafeLighterModule", module, address(new UUPSProxy(localImpl, "")));
                require(_implementationOf(module) == impl, "existing module points at another implementation");
                // OpenZeppelin Initializable's storage slot: 1 once `initialize` has run.
                require(uint256(vm.load(module, 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00)) == 1, "existing module is not initialized");
            }
        }
        bool wasDefault = provider.isDefaultModule(module);
        console2.log("predicted module", module);
        console2.log("already deployed", wasDeployed);
        console2.log("already default ", wasDefault);

        _startBroadcast();
        if (!implWasDeployed) {
            bytes memory initCode = abi.encodePacked(type(TradingSafeLighterModule).creationCode, abi.encode(ZK_LIGHTER, L1_CORE_MESSAGING, revokedKey, dataProvider));
            require(DEPLOYER.deploy(getSalt(IMPL_SALT_NAME), initCode) == impl, "implementation deployed off the predicted address");
        }
        if (!wasDeployed) {
            bytes memory initCode = abi.encodePacked(type(UUPSProxy).creationCode, abi.encode(impl, abi.encodeCall(TradingSafeLighterModule.initialize, (DEV_REGISTRY))));
            require(DEPLOYER.deploy(getSalt(SALT_NAME), initCode) == module, "deployed off the predicted address");
        }
        // Pause and revoke are live before the module is.
        for (uint256 i = 0; i < roles.length; ++i) {
            if (!registry.hasRole(roles[i], DEV_ADMIN)) registry.grantRole(roles[i], DEV_ADMIN);
        }
        if (!wasDefault) {
            address[] memory modules = new address[](1);
            modules[0] = module;
            bool[] memory flags = new bool[](1);
            flags[0] = true;
            provider.configureDefaultModules(modules, flags);
        }
        vm.stopBroadcast();

        require(_implementationOf(module) == impl, "module points at another implementation");
        TradingSafeLighterModule deployed = TradingSafeLighterModule(module);
        require(address(deployed.zkLighter()) == ZK_LIGHTER, "module bound to wrong ZkLighter");
        require(address(deployed.l1CoreMessaging()) == L1_CORE_MESSAGING, "module bound to wrong L1CoreMessaging");
        require(address(deployed.etherFiDataProvider()) == dataProvider, "module bound to wrong data provider");
        require(keccak256(deployed.revokedPubKey()) == keccak256(revokedKey), "module holds a different revoked key");
        require(address(deployed.roleRegistry()) == DEV_REGISTRY, "module initialized with wrong role registry");
        require(deployed.TRADING_SAFE_LIGHTER_REVOKE_ROLE() == roles[2], "unexpected revoke role hash");
        require(!deployed.paused(ITradingSafeLighterModule.Action.Deposit) && !deployed.paused(ITradingSafeLighterModule.Action.RegisterKey), "module must be left unpaused");

        require(provider.isWhitelistedModule(module) && provider.isDefaultModule(module), "module not a default module");
        for (uint256 i = 0; i < roles.length; ++i) {
            require(registry.hasRole(roles[i], DEV_ADMIN), "dev admin is missing a role");
        }
        require(registry.owner() == DEV_ADMIN, "CRITICAL: RoleRegistry owner changed!");

        _writeManifest(manifest, module);
        console2.log("TradingSafeLighterModule", module);
    }

    /// @dev Rebuilds the revoked key from its recipe: five limbs, each the first 8 bytes of
    ///      sha256(seed || i).
    function _revokedKey() private pure returns (bytes memory) {
        bytes memory key;
        for (uint256 i = 0; i < 5; ++i) {
            key = abi.encodePacked(key, bytes8(sha256(abi.encodePacked(REVOKED_KEY_SEED, vm.toString(i)))));
        }
        return key;
    }

    /// @dev Reads the implementation address from the proxy's ERC-1967 slot.
    function _implementationOf(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc))));
    }

    /// @dev Rewrites the manifest key-for-key: `vm.writeJson` into a single key can only replace
    ///      one that already exists.
    function _writeManifest(string memory manifest, address module) private {
        string[] memory keys = vm.parseJsonKeys(manifest, "$");
        string memory obj = "trading-account-dev-lighter";
        string memory json;
        for (uint256 i = 0; i < keys.length; ++i) {
            if (isEqualString(keys[i], MANIFEST_KEY)) continue;
            json = vm.serializeAddress(obj, keys[i], manifest.readAddress(string.concat(".", keys[i])));
        }
        json = vm.serializeAddress(obj, MANIFEST_KEY, module);
        vm.writeJson(json, string.concat(".", MANIFEST_PATH));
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

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console2 } from "forge-std/console2.sol";

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import { BeaconFactory } from "../../../src/beacon-factory/BeaconFactory.sol";
import { CashbackDistributor } from "../../../src/cashback-distributor/CashbackDistributor.sol";
import { EtherFiDataProvider } from "../../../src/data-provider/EtherFiDataProvider.sol";
import { ICashModule } from "../../../src/interfaces/ICashModule.sol";
import { CashLens } from "../../../src/modules/cash/CashLens.sol";
import { CashModuleCore } from "../../../src/modules/cash/CashModuleCore.sol";
import { CashModuleSetters } from "../../../src/modules/cash/CashModuleSetters.sol";
import { EtherFiStakeModule } from "../../../src/modules/etherfi/EtherFiStakeModule.sol";
import { LiquidUSDLiquifierOPModule } from "../../../src/modules/etherfi/LiquidUSDLiquifierOP.sol";
import { FraxModule } from "../../../src/modules/frax/FraxModule.sol";
import { LendGateway } from "../../../src/modules/lend-gateway/LendGateway.sol";
import { MidasModule } from "../../../src/modules/midas/MidasModule.sol";
import { OpenOceanSwapModule } from "../../../src/modules/openocean-swap/OpenOceanSwapModule.sol";
import { RoleRegistry } from "../../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafe } from "../../../src/safe/EtherFiSafe.sol";
import { EtherFiDeployer } from "../../../src/utils/EtherFiDeployer.sol";
import { ContractCodeChecker } from "../../utils/ContractCodeChecker.sol";
import { Utils } from "../../utils/Utils.sol";

/**
 * @notice Brings OP dev's cash stack onto the code prod runs once 3CP-789 has executed. A read-only audit on
 *         2026-12-09 (dev runtime code against prod's, prod addresses mapped to dev ones) found these dev
 *         contracts on older code:
 *           proxies:            EtherFiDataProvider, CashModuleSetters, LendGateway, LiquidUSDLiquifierModule,
 *                               CashLens, CashbackDistributor, and the EtherFiSafe beacon impl
 *           immutable modules:  FraxModule, MidasModule, EtherFiStakeModule, OpenOceanSwapModule
 *         The audit also flagged CCTPModule and EtherFiSafeFactory, but there dev already runs current source
 *         (CCTP byte for byte, the factory up to its own embedded address) and prod is the side that differs;
 *         prod's bytecode tests skip both. They are left alone.
 *         Proxies are upgraded in place (no initializer data, as in 3CP-789). Immutable modules are redeployed with
 *         the old dev module's constructor inputs and storage config, and wired in next to the old ones with the
 *         same default, LendGateway-driver and withdraw-requester status. Nothing old is disabled: cash-be dev
 *         has to switch to the new addresses first, then a separate run retires the old ones.
 *
 *         Linked libraries reuse prod's deployed copies (they hold no state and have no owner), so dev's
 *         bytecode can match prod's byte for byte. Every run must pass all six with --libraries; the script
 *         refuses to broadcast if a built impl does not embed the pinned address.
 *
 *         Idempotent: a deploy or wiring call already in its target state is skipped. With PRIVATE_KEY unset the
 *         run impersonates DEV_ADMIN (fork simulation); a real broadcast must supply the dev admin key.
 *
 * Usage (simulate):
 *   ENV=dev forge script scripts/dev/prod-parity/SyncDevWithProdOP.s.sol --rpc-url $OPTIMISM_RPC $LIBS
 * Usage (broadcast):
 *   ENV=dev PRIVATE_KEY=<dev admin> forge script scripts/dev/prod-parity/SyncDevWithProdOP.s.sol \
 *     --rpc-url $OPTIMISM_RPC --broadcast --verify $LIBS
 * where LIBS is
 *   --libraries src/libraries/SafeErc1271Lib.sol:SafeErc1271Lib:0x918f50567b37Bfd24E73FfD3f69BB2d897bd74F7
 *   --libraries src/modules/lend-gateway/LendReserveLib.sol:LendReserveLib:0xd65eCb4E22D578Bc732d51AAa4F0449D225fd723
 *   --libraries src/modules/lend-gateway/LendCapacityLib.sol:LendCapacityLib:0x7e740f69eceb92ab2e071e6742b2c885c549f4da
 *   --libraries src/modules/cash/CashLendLib.sol:CashLendLib:0x4a0396649d189444aecaa776e9768bf459400a67
 *   --libraries src/libraries/LendSourcingLib.sol:LendSourcingLib:0xe6f8059ee67235792f3ee67e7dc599f9b040449e
 *   --libraries src/modules/cash/CashLensLegacyLib.sol:CashLensLegacyLib:0x2a0898bfa895cd85fe483727b1e376ebfbd9560c
 */
contract SyncDevWithProdOP is Utils, ContractCodeChecker {
    EtherFiDeployer private constant DEPLOYER = EtherFiDeployer(0xFCD957b5913d607BF2222280093421B1e2Af6f30);
    address private constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;
    string private constant SALT_PREFIX = "ProdParity.Dev.v1.OP.";

    // -- Dev OP proxies (deployments/dev/10/deployments.json) --
    address private constant DATA_PROVIDER = 0x4a9c44c97BBf6079db37C4769AebE425bBcDD09a;
    address private constant ROLE_REGISTRY = 0xa322a04d1e2Cb44672473740F9F35B057FA29CFB;
    address private constant CASH_MODULE = 0xA4F3A3229FDFBfc7A30FEAC42337d931E85Dc969;
    address private constant LEND_GATEWAY = 0x26ba458CFc67e73dB227AB7BBd71d33d04865695;
    address private constant LIQUIFIER = 0x4f740E62011F582570E6d8d3431aad0046B7f74b;
    address private constant CASH_LENS = 0xdFa3089466fD8Ce1c55E998cA3FdffC3371bc106;
    address private constant CASHBACK_DISTRIBUTOR = 0x07D18D61DC0C697fBDb596f2a939531Fcb8E1696;
    address private constant SAFE_FACTORY = 0xDe69649e21DDceeC86738211dCe6f7Bb4DEcd27B;

    // -- Dev OP immutable modules being replaced (left enabled) --
    address private constant OLD_FRAX = 0xfD96FfD67d3b0c0E431aFd1096205111F19B9e1B;
    address private constant OLD_MIDAS = 0x3b4094d25633d6a79108B5F5178189979c27696F;
    address private constant OLD_STAKE = 0xeA133f9C8A131b3cDbaA5A787693D65FA19dD885;
    address private constant OLD_OPEN_OCEAN = 0x7234eA1E1120CfcC1A73e4B7b0678C824855A9cc;

    // -- Prod OP libraries, linked with --libraries --
    address private constant SAFE_ERC1271_LIB = 0x918f50567b37Bfd24E73FfD3f69BB2d897bd74F7;
    address private constant LEND_RESERVE_LIB = 0xd65eCb4E22D578Bc732d51AAa4F0449D225fd723;
    address private constant LEND_CAPACITY_LIB = 0x7e740F69ecEB92aB2e071e6742b2c885C549f4Da;
    address private constant CASH_LEND_LIB = 0x4a0396649d189444AecAA776e9768bF459400a67;
    address private constant LEND_SOURCING_LIB = 0xe6F8059ee67235792F3Ee67e7Dc599f9b040449e;
    address private constant CASH_LENS_LEGACY_LIB = 0x2a0898bfA895cD85FE483727b1E376ebFBD9560C;

    // -- Inputs read off the old modules --
    // Midas tokens the old dev module has vaults for (liquidRESERVE, weEUR, liquidRWA, and the vault 3CP-789 adds on prod)
    address private constant MIDAS_LIQUID_RESERVE = 0xca5921DF65E2e1b0B98Ae91c0187BA80D4124898;
    address private constant MIDAS_WEEUR = 0xcC476B1a49bcDf5192561e87b6Fb8ea78aa28C13;
    address private constant MIDAS_LIQUID_RWA = 0x17bC8Ffd82b8a36e737Ca1141C025089589B915e;
    address private constant MIDAS_FOURTH = 0x4299b11815F25DB50fC56CD8a1C24cCCDD2AEECe;

    function run() external {
        require(block.chainid == 10, "must run on Optimism");
        require(DEPLOYER.isDeployer(DEV_ADMIN), "dev admin is not an EtherFiDeployer deployer");
        RoleRegistry registry = RoleRegistry(ROLE_REGISTRY);
        require(registry.owner() == DEV_ADMIN, "dev admin does not own the OP dev RoleRegistry");
        require(registry.hasRole(registry.ADMIN_ROLE(), DEV_ADMIN), "dev admin lacks ADMIN_ROLE");
        require(registry.hasRole(registry.ADMIN_TIMELOCK_ROLE(), DEV_ADMIN), "dev admin lacks ADMIN_TIMELOCK_ROLE");
        _checkLibraries();

        _startBroadcast();
        _upgradeProxies();
        (address[] memory oldModules, address[] memory newModules) = _redeployModules();
        _wire(oldModules, newModules);
        vm.stopBroadcast();

        require(registry.owner() == DEV_ADMIN, "CRITICAL: OP dev RoleRegistry owner changed");
        console2.log("=== OP dev synced with prod ===");
    }

    // ------------------------------------------------------------------
    // 1. Proxies
    // ------------------------------------------------------------------

    function _upgradeProxies() internal {
        console2.log("=== Upgrading proxies ===");
        _upgrade("EtherFiDataProvider", DATA_PROVIDER, _deploy("EtherFiDataProviderImpl", type(EtherFiDataProvider).creationCode));

        address setters = _deploy("CashModuleSetters", abi.encodePacked(type(CashModuleSetters).creationCode, abi.encode(DATA_PROVIDER)));
        require(_codeContainsAddress(setters, CASH_LEND_LIB), "CashModuleSetters not linked to prod CashLendLib: pass --libraries");
        if (CashModuleCore(CASH_MODULE).getCashModuleSetters() != setters) {
            ICashModule(CASH_MODULE).setCashModuleSettersAddress(setters);
            console2.log("  [OK] CashModule setters pointer updated");
        } else {
            console2.log("  [SKIP] CashModule setters pointer already set");
        }

        address spoke = address(LendGateway(payable(LEND_GATEWAY)).spoke());
        address gateway = _deploy("LendGatewayImpl", abi.encodePacked(type(LendGateway).creationCode, abi.encode(DATA_PROVIDER, spoke)));
        require(_codeContainsAddress(gateway, LEND_RESERVE_LIB) && _codeContainsAddress(gateway, LEND_CAPACITY_LIB), "LendGateway not linked to prod libraries: pass --libraries");
        _upgrade("LendGateway", LEND_GATEWAY, gateway);

        address debtManager = address(LiquidUSDLiquifierOPModule(LIQUIFIER).debtManager());
        _upgrade("LiquidUSDLiquifierModule", LIQUIFIER, _deploy("LiquidUSDLiquifierOPImpl", abi.encodePacked(type(LiquidUSDLiquifierOPModule).creationCode, abi.encode(debtManager, DATA_PROVIDER))));

        address lens = _deploy("CashLensImpl", abi.encodePacked(type(CashLens).creationCode, abi.encode(CASH_MODULE, DATA_PROVIDER)));
        require(_codeContainsAddress(lens, LEND_SOURCING_LIB) && _codeContainsAddress(lens, CASH_LENS_LEGACY_LIB), "CashLens not linked to prod libraries: pass --libraries");
        _upgrade("CashLens", CASH_LENS, lens);

        CashbackDistributor distributor = CashbackDistributor(CASHBACK_DISTRIBUTOR);
        _upgrade("CashbackDistributor", CASHBACK_DISTRIBUTOR, _deploy("CashbackDistributorImpl", abi.encodePacked(type(CashbackDistributor).creationCode, abi.encode(distributor.ethfi(), distributor.sEthfi(), DATA_PROVIDER))));

        address safeImpl = _deploy("EtherFiSafeImpl", abi.encodePacked(type(EtherFiSafe).creationCode, abi.encode(DATA_PROVIDER)));
        require(_codeContainsAddress(safeImpl, SAFE_ERC1271_LIB), "EtherFiSafe not linked to prod SafeErc1271Lib: pass --libraries");
        if (_beaconImpl(SAFE_FACTORY) != safeImpl) {
            BeaconFactory(SAFE_FACTORY).upgradeBeaconImplementation(safeImpl);
            require(_beaconImpl(SAFE_FACTORY) == safeImpl, "EtherFiSafe beacon upgrade did not stick");
            console2.log("  [OK] EtherFiSafe beacon upgraded");
        } else {
            console2.log("  [SKIP] EtherFiSafe beacon already on target impl");
        }
    }

    // ------------------------------------------------------------------
    // 2. Immutable modules, inputs copied from the old dev ones
    // ------------------------------------------------------------------

    function _redeployModules() internal returns (address[] memory oldModules, address[] memory newModules) {
        console2.log("=== Redeploying immutable modules ===");
        oldModules = new address[](4);
        newModules = new address[](4);

        oldModules[0] = OLD_FRAX;
        FraxModule frax = FraxModule(OLD_FRAX);
        newModules[0] = _deploy("FraxModule", abi.encodePacked(type(FraxModule).creationCode, abi.encode(DATA_PROVIDER, frax.fraxusd(), frax.custodian(), frax.remoteHop())));

        oldModules[1] = OLD_MIDAS;
        newModules[1] = _redeployMidas();

        oldModules[2] = OLD_STAKE;
        EtherFiStakeModule stake = EtherFiStakeModule(OLD_STAKE);
        newModules[2] = _deploy("EtherFiStakeModule", abi.encodePacked(type(EtherFiStakeModule).creationCode, abi.encode(DATA_PROVIDER, address(stake.syncPool()), stake.weth(), stake.weETH())));

        oldModules[3] = OLD_OPEN_OCEAN;
        newModules[3] = _deploy("OpenOceanSwapModule", abi.encodePacked(type(OpenOceanSwapModule).creationCode, abi.encode(OpenOceanSwapModule(OLD_OPEN_OCEAN).swapRouter(), DATA_PROVIDER)));
    }

    function _redeployMidas() internal returns (address module) {
        address[4] memory candidates = [MIDAS_LIQUID_RESERVE, MIDAS_WEEUR, MIDAS_LIQUID_RWA, MIDAS_FOURTH];
        address[] memory tok = new address[](4);
        address[] memory dep = new address[](4);
        address[] memory red = new address[](4);
        uint256 n;
        for (uint256 i = 0; i < 4; ++i) {
            (address d, address r) = MidasModule(OLD_MIDAS).vaults(candidates[i]);
            if (d == address(0)) continue;
            (tok[n], dep[n], red[n]) = (candidates[i], d, r);
            ++n;
        }
        assembly ("memory-safe") {
            mstore(tok, n)
            mstore(dep, n)
            mstore(red, n)
        }
        module = _deploy("MidasModule", abi.encodePacked(type(MidasModule).creationCode, abi.encode(DATA_PROVIDER, tok, dep, red)));
    }

    // ------------------------------------------------------------------
    // 3. Wire each new module exactly like the old one it replaces
    // ------------------------------------------------------------------

    function _wire(address[] memory oldModules, address[] memory newModules) internal {
        console2.log("=== Wiring new modules next to the old ones ===");
        EtherFiDataProvider provider = EtherFiDataProvider(DATA_PROVIDER);
        LendGateway gateway = LendGateway(payable(LEND_GATEWAY));
        address[] memory one = new address[](1);
        bool[] memory yes = new bool[](1);
        yes[0] = true;

        for (uint256 i = 0; i < newModules.length; ++i) {
            address oldM = oldModules[i];
            address newM = newModules[i];
            one[0] = newM;
            if (provider.isDefaultModule(oldM) && !provider.isDefaultModule(newM)) provider.configureDefaultModules(one, yes);
            if (provider.isWhitelistedModule(oldM) && !provider.isWhitelistedModule(newM)) provider.configureModules(one, yes);
            if (gateway.isDriver(oldM) && !gateway.isDriver(newM)) gateway.setDriver(newM, true);
            if (_isWithdrawRequester(oldM) && !_isWithdrawRequester(newM)) ICashModule(CASH_MODULE).configureModulesCanRequestWithdraw(one, yes);

            require(provider.isDefaultModule(newM) == provider.isDefaultModule(oldM), "default status differs from the old module");
            require(provider.isWhitelistedModule(newM) == provider.isWhitelistedModule(oldM), "whitelist status differs from the old module");
            require(gateway.isDriver(newM) == gateway.isDriver(oldM), "driver status differs from the old module");
            require(_isWithdrawRequester(newM) == _isWithdrawRequester(oldM), "withdraw-requester status differs from the old module");
        }
        console2.log("  [OK] each new module has its old module's default, whitelist, driver and requester status");
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    /// @dev Each pinned library must be the build of current source. A deployed library starts with
    ///      PUSH20 <its own address> (the call guard), so bytes 1-20 are skipped. CashLendLib links
    ///      LendSourcingLib, so its artifact is unlinked; it is matched by length, and the post-run
    ///      parity check compares it in full against prod.
    function _checkLibraries() internal view {
        _requireLib("SafeErc1271Lib", SAFE_ERC1271_LIB, "SafeErc1271Lib.sol:SafeErc1271Lib");
        _requireLib("LendReserveLib", LEND_RESERVE_LIB, "LendReserveLib.sol:LendReserveLib");
        _requireLib("LendCapacityLib", LEND_CAPACITY_LIB, "LendCapacityLib.sol:LendCapacityLib");
        _requireLib("LendSourcingLib", LEND_SOURCING_LIB, "LendSourcingLib.sol:LendSourcingLib");
        _requireLib("CashLensLegacyLib", CASH_LENS_LEGACY_LIB, "CashLensLegacyLib.sol:CashLensLegacyLib");
        require(CASH_LEND_LIB.code.length == vm.getDeployedCode("CashLendLib.sol:CashLendLib").length, "CashLendLib length differs from source");
    }

    function _requireLib(string memory label, address lib, string memory artifact) internal view {
        bytes memory onchain = lib.code;
        bytes memory local = vm.getDeployedCode(artifact);
        require(onchain.length == local.length && onchain.length > 21, string.concat(label, ": length differs from source"));
        for (uint256 i = 0; i < onchain.length; ++i) {
            if (i >= 1 && i <= 20) continue;
            require(onchain[i] == local[i], string.concat(label, ": differs from source"));
        }
    }

    function _upgrade(string memory label, address proxy, address newImpl) internal {
        if (_currentImpl(proxy) == newImpl) {
            console2.log(string.concat("  [SKIP] ", label, " already on target impl"));
            return;
        }
        UUPSUpgradeable(proxy).upgradeToAndCall(newImpl, "");
        require(_currentImpl(proxy) == newImpl, string.concat(label, ": upgrade did not stick"));
        console2.log(string.concat("  [OK] ", label, " upgraded to"), newImpl);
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

    function _isWithdrawRequester(address module) internal view returns (bool) {
        address[] memory requesters = ICashModule(CASH_MODULE).getWhitelistedModulesCanRequestWithdraw();
        for (uint256 i = 0; i < requesters.length; ++i) {
            if (requesters[i] == module) return true;
        }
        return false;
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

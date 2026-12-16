// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console2 } from "forge-std/console2.sol";

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import { DebtManagerCore } from "../../../src/debt-manager/DebtManagerCore.sol";
import { ICashModule } from "../../../src/interfaces/ICashModule.sol";
import { CashEventEmitter } from "../../../src/modules/cash/CashEventEmitter.sol";
import { CashModuleCore } from "../../../src/modules/cash/CashModuleCore.sol";
import { CashModuleSetters } from "../../../src/modules/cash/CashModuleSetters.sol";
import { RoleRegistry } from "../../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { ContractCodeChecker } from "../../utils/ContractCodeChecker.sol";
import { EtherFiDeployerHelper } from "../../utils/EtherFiDeployerHelper.sol";

/**
 * @notice Puts OP dev on the 3CP-796 code (cash-v3 #386, bin sponsor as uint8): the dev counterpart of
 *         scripts/settlement-dispatcher/BinSponsorUint83CP.s.sol. Same eight implementations, built with dev's
 *         constructor inputs, and IDs 0-3 copied into the new settlementDispatchers mapping.
 *
 *         Prod runs this as one timelock batch. Dev is an EOA sending separate transactions, so CashModuleCore goes
 *         last: it reads only the mapping, which the new setters fill first. Spends for an ID revert with
 *         InvalidRecipient from the setters switch until that ID is in the mapping (at most four transactions).
 *         Corporate (ID 4) is not set on dev.
 *
 *         Links prod's CashLendLib and LendSourcingLib so dev's bytecode can match prod's; the script refuses to run
 *         without them. Idempotent: a step already done is skipped. With PRIVATE_KEY unset the run impersonates
 *         DEV_ADMIN (fork simulation).
 *
 * Usage: ENV=dev op run --environment <cash-v3> -- forge script \
 *          scripts/dev/prod-parity/UpgradeBinSponsorUint8OPDev.s.sol --rpc-url optimism [--broadcast --verify] \
 *          --libraries src/modules/cash/CashLendLib.sol:CashLendLib:0xAa7972C650d6e4cf6ccBC6E1686e9dc60Fb7FafB \
 *          --libraries src/libraries/LendSourcingLib.sol:LendSourcingLib:0xe6F8059ee67235792F3Ee67e7Dc599f9b040449e
 */
contract UpgradeBinSponsorUint8OPDev is EtherFiDeployerHelper, ContractCodeChecker {
    address private constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;
    string private constant SALT_PREFIX = "BinSponsorUint8.Dev.OP.";
    bytes32 private constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    // -- Dev OP proxies (deployments/dev/10/deployments.json) --
    address private constant DATA_PROVIDER = 0x4a9c44c97BBf6079db37C4769AebE425bBcDD09a;
    address private constant ROLE_REGISTRY = 0xa322a04d1e2Cb44672473740F9F35B057FA29CFB;
    address private constant CASH_MODULE = 0xA4F3A3229FDFBfc7A30FEAC42337d931E85Dc969;
    address private constant CASH_EVENT_EMITTER = 0x357b440CfcD9677A99f2f85D5297c141B8837A9b;
    address private constant DEBT_MANAGER = 0x92adCa2e95Eb9aCcA65a7dBa1A03ad5246d8f4F4;
    address private constant DISPATCHER_REAP = 0xea6e574886797A65eD22CcF2307e48a83C355771;
    address private constant DISPATCHER_RAIN = 0x26d90676C6aeF2a09Cf383af499cc67E9D6ad7CA;
    address private constant DISPATCHER_PIX = 0xe61c5A65d26fDf27260cf34281a691a227C34bA3;
    address private constant DISPATCHER_CARD_ORDER = 0x8e7AB8E9037FBd6C91f3758c6c9E2abf92675Aea;

    /// @dev CashModule setters live before this upgrade (3CP-789 code)
    address private constant PREVIOUS_SETTERS = 0xA8b34168AEeC357b394B715f7ebbE6E63A1dF296;

    // -- Libraries prod's 3CP-796 implementations link --
    address private constant CASH_LEND_LIB = 0xAa7972C650d6e4cf6ccBC6E1686e9dc60Fb7FafB;

    function run() external {
        require(block.chainid == 10, "must run on Optimism");
        require(DEPLOYER.isDeployer(DEV_ADMIN), "dev admin is not an EtherFiDeployer deployer");
        require(RoleRegistry(ROLE_REGISTRY).owner() == DEV_ADMIN, "dev admin does not own the OP dev RoleRegistry");
        for (uint8 id; id < 4; ++id) {
            require(ICashModule(CASH_MODULE).getSettlementDispatcher(id) == _dispatcher(id), "live dispatcher differs from the recorded one");
            require(uint8(SettlementDispatcherV2(payable(_dispatcher(id))).binSponsor()) == id, "dispatcher bin sponsor");
        }

        address liveSetters = CashModuleCore(CASH_MODULE).getCashModuleSetters();
        require(liveSetters == PREVIOUS_SETTERS || liveSetters == _predictAddress(string.concat(SALT_PREFIX, "CashModuleSettersImpl")), "dev is past 3CP-796: this would downgrade it");

        _startBroadcast();

        address core = _deploy("CashModuleCoreImpl", abi.encodePacked(type(CashModuleCore).creationCode, abi.encode(DATA_PROVIDER)));
        address setters = _deploy("CashModuleSettersImpl", abi.encodePacked(type(CashModuleSetters).creationCode, abi.encode(DATA_PROVIDER)));
        address emitter = _deploy("CashEventEmitterImpl", abi.encodePacked(type(CashEventEmitter).creationCode, abi.encode(CASH_MODULE)));
        address debtManager = _deploy("DebtManagerCoreImpl", abi.encodePacked(type(DebtManagerCore).creationCode, abi.encode(DATA_PROVIDER)));
        require(_codeContainsAddress(core, CASH_LEND_LIB) && _codeContainsAddress(setters, CASH_LEND_LIB), "not linked to prod's CashLendLib: pass --libraries");

        _upgrade("CashEventEmitter", CASH_EVENT_EMITTER, emitter);
        _upgrade("DebtManager", DEBT_MANAGER, debtManager);
        for (uint8 id; id < 4; ++id) {
            address impl = _deploy(string.concat("SettlementDispatcher", _name(id), "Impl"), abi.encodePacked(type(SettlementDispatcherV2).creationCode, abi.encode(id, DATA_PROVIDER)));
            _upgrade(string.concat("SettlementDispatcher", _name(id)), _dispatcher(id), impl);
        }

        if (CashModuleCore(CASH_MODULE).getCashModuleSetters() != setters) {
            ICashModule(CASH_MODULE).setCashModuleSettersAddress(setters);
            console2.log("  [OK] CashModule setters pointer updated to", setters);
        }
        if (_implOf(CASH_MODULE) != core) {
            for (uint8 id; id < 4; ++id) {
                ICashModule(CASH_MODULE).setSettlementDispatcher(id, _dispatcher(id));
            }
            _upgrade("CashModule", CASH_MODULE, core);
        }
        vm.stopBroadcast();

        _assertUpgraded(setters);
        console2.log("=== OP dev runs the 3CP-796 code ===");
    }

    /// @dev IDs 0-3 resolve through the mapping to the same dispatchers, and ID 4 is unset
    function _assertUpgraded(address setters) internal view {
        ICashModule cm = ICashModule(CASH_MODULE);
        require(CashModuleCore(CASH_MODULE).getCashModuleSetters() == setters, "setters pointer");
        for (uint8 id; id < 4; ++id) {
            require(cm.getSettlementDispatcher(id) == _dispatcher(id), "dispatcher moved");
            require(cm.isAllowedLendRecipient(_dispatcher(id), false), "dispatcher is not an allowed lend recipient");
            require(SettlementDispatcherV2(payable(_dispatcher(id))).binSponsor() == id, "dispatcher bin sponsor after");
        }
        (bool ok,) = CASH_MODULE.staticcall(abi.encodeCall(ICashModule.getSettlementDispatcher, (4)));
        require(!ok, "ID 4 is set");
        require(RoleRegistry(ROLE_REGISTRY).owner() == DEV_ADMIN, "CRITICAL: OP dev RoleRegistry owner changed");
    }

    function _upgrade(string memory label, address proxy, address newImpl) internal {
        if (_implOf(proxy) == newImpl) {
            console2.log(string.concat("  [SKIP] ", label, " already on target impl"));
            return;
        }
        UUPSUpgradeable(proxy).upgradeToAndCall(newImpl, "");
        require(_implOf(proxy) == newImpl, string.concat(label, ": upgrade did not stick"));
        console2.log(string.concat("  [OK] ", label, " upgraded to"), newImpl);
    }

    function _deploy(string memory name, bytes memory creationCode) internal returns (address deployed) {
        string memory salt = string.concat(SALT_PREFIX, name);
        deployed = _create3(salt, creationCode, "");
        require(deployed == _predictAddress(salt), string.concat(name, ": deployed off the predicted address"));
        console2.log(string.concat("  ", name), deployed);
    }

    function _dispatcher(uint8 id) internal pure returns (address) {
        return [DISPATCHER_REAP, DISPATCHER_RAIN, DISPATCHER_PIX, DISPATCHER_CARD_ORDER][id];
    }

    function _name(uint8 id) internal pure returns (string memory) {
        return ["Reap", "Rain", "Pix", "CardOrder"][id];
    }

    function _implOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPL_SLOT))));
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

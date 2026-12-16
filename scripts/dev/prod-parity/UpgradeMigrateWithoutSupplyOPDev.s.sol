// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console2 } from "forge-std/console2.sol";

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import { DebtManagerCore } from "../../../src/debt-manager/DebtManagerCore.sol";
import { ICashModule } from "../../../src/interfaces/ICashModule.sol";
import { CashModuleCore } from "../../../src/modules/cash/CashModuleCore.sol";
import { CashModuleSetters } from "../../../src/modules/cash/CashModuleSetters.sol";
import { RoleRegistry } from "../../../src/role-registry/RoleRegistry.sol";
import { ContractCodeChecker } from "../../utils/ContractCodeChecker.sol";
import { EtherFiDeployerHelper } from "../../utils/EtherFiDeployerHelper.sol";

/**
 * @notice Puts OP dev on the 3CP-803 code (cash-v3 #389, migrate without supply): new CashModuleSetters and
 *         DebtManagerCore, built with dev's constructor inputs, in the order prod's batch uses. Needs
 *         UpgradeBinSponsorUint8OPDev (3CP-796) to have run.
 *
 *         Links prod's CashLendLib and LendSourcingLib so dev's bytecode can match prod's; the script refuses to run
 *         without them. Idempotent. With PRIVATE_KEY unset the run impersonates DEV_ADMIN (fork simulation).
 *
 * Usage: ENV=dev op run --environment <cash-v3> -- forge script \
 *          scripts/dev/prod-parity/UpgradeMigrateWithoutSupplyOPDev.s.sol --rpc-url optimism [--broadcast --verify] \
 *          --libraries src/modules/cash/CashLendLib.sol:CashLendLib:0xAa7972C650d6e4cf6ccBC6E1686e9dc60Fb7FafB \
 *          --libraries src/libraries/LendSourcingLib.sol:LendSourcingLib:0xe6F8059ee67235792F3Ee67e7Dc599f9b040449e
 */
contract UpgradeMigrateWithoutSupplyOPDev is EtherFiDeployerHelper, ContractCodeChecker {
    address private constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;
    string private constant SALT_SETTERS = "MigrateWithoutSupply.Dev.OP.CashModuleSettersImpl";
    string private constant SALT_DEBT_MANAGER = "MigrateWithoutSupply.Dev.OP.DebtManagerCoreImpl";
    bytes32 private constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    // -- Dev OP proxies (deployments/dev/10/deployments.json) --
    address private constant DATA_PROVIDER = 0x4a9c44c97BBf6079db37C4769AebE425bBcDD09a;
    address private constant ROLE_REGISTRY = 0xa322a04d1e2Cb44672473740F9F35B057FA29CFB;
    address private constant CASH_MODULE = 0xA4F3A3229FDFBfc7A30FEAC42337d931E85Dc969;
    address private constant DEBT_MANAGER = 0x92adCa2e95Eb9aCcA65a7dBa1A03ad5246d8f4F4;

    // -- Dev's 3CP-796 implementations, which this run replaces --
    address private constant PREVIOUS_SETTERS = 0x0A0e9645C1bBC7fA391ff126a1CbEB33eC790B59;
    address private constant PREVIOUS_DEBT_MANAGER = 0x5f38dD4e4A6f22c12ac79f00389DfC118Ff8712C;

    /// @dev Library prod's 3CP-803 setters link, unchanged since 3CP-796
    address private constant CASH_LEND_LIB = 0xAa7972C650d6e4cf6ccBC6E1686e9dc60Fb7FafB;

    function run() external {
        require(block.chainid == 10, "must run on Optimism");
        require(DEPLOYER.isDeployer(DEV_ADMIN), "dev admin is not an EtherFiDeployer deployer");
        require(RoleRegistry(ROLE_REGISTRY).owner() == DEV_ADMIN, "dev admin does not own the OP dev RoleRegistry");

        address liveSetters = CashModuleCore(CASH_MODULE).getCashModuleSetters();
        address liveDebtManager = _implOf(DEBT_MANAGER);
        require(liveSetters == PREVIOUS_SETTERS || liveSetters == _predictAddress(SALT_SETTERS), "CashModuleSetters is not the 3CP-796 one");
        require(liveDebtManager == PREVIOUS_DEBT_MANAGER || liveDebtManager == _predictAddress(SALT_DEBT_MANAGER), "DebtManager is not the 3CP-796 one");

        _startBroadcast();
        address setters = _create3(SALT_SETTERS, type(CashModuleSetters).creationCode, abi.encode(DATA_PROVIDER));
        address debtManager = _create3(SALT_DEBT_MANAGER, type(DebtManagerCore).creationCode, abi.encode(DATA_PROVIDER));
        require(_codeContainsAddress(setters, CASH_LEND_LIB), "not linked to prod's CashLendLib: pass --libraries");
        if (liveSetters != setters) ICashModule(CASH_MODULE).setCashModuleSettersAddress(setters);
        if (liveDebtManager != debtManager) UUPSUpgradeable(DEBT_MANAGER).upgradeToAndCall(debtManager, "");
        vm.stopBroadcast();

        require(CashModuleCore(CASH_MODULE).getCashModuleSetters() == setters, "setters pointer did not stick");
        require(_implOf(DEBT_MANAGER) == debtManager, "DebtManager upgrade did not stick");
        console2.log("CashModuleSetters", setters);
        console2.log("DebtManagerCore  ", debtManager);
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

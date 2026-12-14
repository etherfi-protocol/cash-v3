// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";

import { DebtManagerCore } from "../../src/debt-manager/DebtManagerCore.sol";
import { ICashModule } from "../../src/interfaces/ICashModule.sol";
import { CashEventEmitter } from "../../src/modules/cash/CashEventEmitter.sol";
import { CashLendLib } from "../../src/modules/cash/CashLendLib.sol";
import { CashModuleCore } from "../../src/modules/cash/CashModuleCore.sol";
import { CashModuleSetters } from "../../src/modules/cash/CashModuleSetters.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { ContractCodeChecker } from "../utils/ContractCodeChecker.sol";
import { BinSponsor } from "../utils/BinSponsor.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";

/**
 * @title BinSponsorUint83CP
 * @notice Ships cash-v3 #386 (bin sponsor as uint8, every settlement dispatcher in one mapping) to Optimism.
 *
 *         One timelock, one Safe, one batch: the Upgrade Safe schedules, then 2 days later executes, on the 2-day
 *         upgrade timelock (RoleRegistry owner, the only `onlyUpgrader` and `onlyRoleRegistryOwner`):
 *           1. CashModule              upgradeToAndCall(CashModuleCore impl)
 *           2. CashModule              setCashModuleSettersAddress(CashModuleSetters impl)
 *           3. CashEventEmitter        upgradeToAndCall(impl)
 *           4. DebtManager             upgradeToAndCall(DebtManagerCore impl)
 *           5-8. SettlementDispatcher  upgradeToAndCall(impl) for Reap, Rain, PIX, CardOrder (binSponsor is immutable,
 *                                      so each has its own impl)
 *           9-12. CashModule           setSettlementDispatcher(0..3, current dispatcher)
 *
 *         Calls 9-12 move IDs 0-3 into the new `settlementDispatchers` mapping. They must run in the same batch as
 *         the upgrade: the new CashModuleCore reads only the mapping, so until they run every spend for IDs 0-3
 *         reverts. The old emitter and DebtManagerCore decode the bin sponsor as an enum (0-3 only), so they are
 *         upgraded in the same batch too. Corporate (ID 4) is not set here.
 *
 * Deploy the eight implementations (CREATE3 through the EtherFiDeployer, registered deployer dev-admin; forge
 * deploys and links CashLendLib during the broadcast):
 *   forge script scripts/settlement-dispatcher/BinSponsorUint83CP.s.sol --sig "deploy()" --rpc-url $OPTIMISM_RPC --account dev-admin --broadcast --verify
 *
 * Write the two bundles to ./output and replay them on a fork (no broadcast). Rehearses the deploy when it has not
 * happened yet:
 *   forge script scripts/settlement-dispatcher/BinSponsorUint83CP.s.sol --rpc-url $OPTIMISM_RPC --sender 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E --no-isolate -vvv
 *   (--no-isolate: the replay pranks the Safe, which has code.)
 */
contract BinSponsorUint83CP is EtherFiDeployerHelper, GnosisHelpers, ContractCodeChecker, Test {
    address constant CASH_MODULE = 0x7Ca0b75E67E33c0014325B739A8d019C4FE445F0;
    address constant CASH_EVENT_EMITTER = 0x380B2e96799405be6e3D965f4044099891881acB;
    address constant DEBT_MANAGER = 0x0078C5a459132e279056B2371fE8A8eC973A9553;
    address constant DATA_PROVIDER = 0xDC515Cb479a64552c5A11a57109C314E40A1A778;
    RoleRegistry constant REGISTRY = RoleRegistry(0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B);

    /// @dev Reap, Rain, PIX, CardOrder: bin sponsor ID == index
    address constant DISPATCHER_REAP = 0x9623e86Df854FF3b48F7B4079a516a4F64861Db2;
    address constant DISPATCHER_RAIN = 0x50A233C4a0Bb1d7124b0224880037d35767a501C;
    address constant DISPATCHER_PIX = 0x95aaddD43b6edF838ec486E9f9814787212Bf42D;
    address constant DISPATCHER_CARD_ORDER = 0xb14FDfd7D2cfFb6Cc6953C1b80F1B1d12c2F766a;

    /// @dev Live implementations on 2026-12-14. The run refuses to build bundles if any proxy has moved since.
    address constant CURRENT_CORE_IMPL = 0xD4591B40Af911ED7B06b78A0AeE35255429D58B3;
    address constant CURRENT_SETTERS_IMPL = 0x84ae75c9b2A38dDA378AE89960AD4cba4Cc99636;
    address constant CURRENT_EMITTER_IMPL = 0x07Db0864e7a922fb77342D83671a6C8010f59e30;
    address constant CURRENT_DEBT_MANAGER_IMPL = 0xEC22154811Cd6510F4443438e0DbD04ACfb908a1;
    address constant CURRENT_REAP_IMPL = 0xe98320e0279aD1D2aFF2A01D89DB4276B8e0d681;
    address constant CURRENT_RAIN_IMPL = 0x759fdBf74f34f66e0d1991e6edF55D1b828a4097;
    address constant CURRENT_PIX_IMPL = 0x514C4CFe19c63A4d9ad8d1750a9f8f48C286CF0f;
    address constant CURRENT_CARD_ORDER_IMPL = 0x4bEcc1A98f008934463b7d1159E25a36d98Fea65;

    address constant UPGRADE_SAFE = 0xBAf0E1af05c5ab8Bb709d13e1B6DeDd53b492588;
    address constant UPGRADE_TIMELOCK = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434;
    uint256 constant UPGRADE_DELAY = 2 days;
    address constant REGISTERED_DEPLOYER = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;

    string constant SALT_CORE = "Prod.BinSponsorUint8.CashModuleCoreImpl";
    string constant SALT_SETTERS = "Prod.BinSponsorUint8.CashModuleSettersImpl";
    string constant SALT_EMITTER = "Prod.BinSponsorUint8.CashEventEmitterImpl";
    string constant SALT_DEBT_MANAGER = "Prod.BinSponsorUint8.DebtManagerCoreImpl";
    string constant SALT_REAP = "Prod.BinSponsorUint8.SettlementDispatcherReapImpl";
    string constant SALT_RAIN = "Prod.BinSponsorUint8.SettlementDispatcherRainImpl";
    string constant SALT_PIX = "Prod.BinSponsorUint8.SettlementDispatcherPixImpl";
    string constant SALT_CARD_ORDER = "Prod.BinSponsorUint8.SettlementDispatcherCardOrderImpl";
    bytes32 constant SALT_UPGRADE = keccak256("Prod.BinSponsorUint8.upgrade");
    bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address[] targets;
    bytes[] payloads;
    bytes32[8] stateBefore;

    function deploy() external {
        require(block.chainid == 10, "Optimism only");
        vm.startBroadcast();
        for (uint256 i; i < 8; ++i) {
            _create3(_saltName(i), _creationCode(i), "");
        }
        vm.stopBroadcast();
        for (uint256 i; i < 8; ++i) {
            console.log(_saltName(i), _predictAddress(_saltName(i)));
        }
    }

    function run() external {
        require(block.chainid == 10, "Optimism only");
        _checkPreconditions();

        for (uint256 i; i < 8; ++i) {
            address impl = _predictAddress(_saltName(i));
            if (impl.code.length == 0) {
                vm.prank(REGISTERED_DEPLOYER);
                require(DEPLOYER.deploy(getSalt(_saltName(i)), _creationCode(i)) == impl, "CREATE3 mismatch");
                console.log("[REHEARSAL] not deployed yet, deployed on the fork:", _saltName(i), impl);
            }
            _checkImpl(i, impl);
        }

        _buildBatch();
        string memory schedulePath = _write("upgrade-safe-schedule", _schedule());
        string memory executePath = _write("upgrade-safe-execute", _execute());
        console.log("upgrade operation id");
        console.logBytes32(EtherFiTimelock(payable(UPGRADE_TIMELOCK)).hashOperationBatch(targets, new uint256[](targets.length), payloads, bytes32(0), SALT_UPGRADE));

        _snapshot();
        console.log("fork block", block.number);

        executeGnosisTransactionBundle(schedulePath);

        // The execute reverts until the delay has passed.
        vm.prank(UPGRADE_SAFE);
        (bool early,) = UPGRADE_TIMELOCK.call(_execute());
        assertFalse(early, "upgrade executed before the delay");

        vm.warp(block.timestamp + UPGRADE_DELAY);
        vm.recordLogs();
        executeGnosisTransactionBundle(executePath);

        _assertUpgraded();
        _assertDispatchersMoved(vm.getRecordedLogs());
        _assertPreserved();
        console.log("All checks passed");
    }

    // ── Batch ──────────────────────────────────────────────────────────────────────

    function _buildBatch() internal {
        _push(CASH_MODULE, abi.encodeWithSignature("upgradeToAndCall(address,bytes)", _predictAddress(SALT_CORE), ""));
        _push(CASH_MODULE, abi.encodeCall(ICashModule.setCashModuleSettersAddress, (_predictAddress(SALT_SETTERS))));
        _push(CASH_EVENT_EMITTER, abi.encodeWithSignature("upgradeToAndCall(address,bytes)", _predictAddress(SALT_EMITTER), ""));
        _push(DEBT_MANAGER, abi.encodeWithSignature("upgradeToAndCall(address,bytes)", _predictAddress(SALT_DEBT_MANAGER), ""));
        for (uint8 id; id < 4; ++id) {
            _push(_dispatcher(id), abi.encodeWithSignature("upgradeToAndCall(address,bytes)", _predictAddress(_saltName(4 + id)), ""));
        }
        for (uint8 id; id < 4; ++id) {
            _push(CASH_MODULE, abi.encodeCall(ICashModule.setSettlementDispatcher, (id, _dispatcher(id))));
        }
    }

    function _push(address target, bytes memory data) internal {
        targets.push(target);
        payloads.push(data);
    }

    // ── Checks ─────────────────────────────────────────────────────────────────────

    function _checkPreconditions() internal view {
        require(REGISTRY.owner() == UPGRADE_TIMELOCK, "RoleRegistry owner is not the upgrade timelock");
        EtherFiTimelock tl = EtherFiTimelock(payable(UPGRADE_TIMELOCK));
        require(tl.getMinDelay() == UPGRADE_DELAY, "timelock delay");
        require(tl.hasRole(tl.PROPOSER_ROLE(), UPGRADE_SAFE) && tl.hasRole(tl.EXECUTOR_ROLE(), UPGRADE_SAFE), "Safe is not proposer and executor");

        require(_implOf(CASH_MODULE) == CURRENT_CORE_IMPL, "CashModule moved since this script was written");
        require(CashModuleCore(CASH_MODULE).getCashModuleSetters() == CURRENT_SETTERS_IMPL, "CashModuleSetters moved since this script was written");
        require(_implOf(CASH_EVENT_EMITTER) == CURRENT_EMITTER_IMPL, "CashEventEmitter moved since this script was written");
        require(_implOf(DEBT_MANAGER) == CURRENT_DEBT_MANAGER_IMPL, "DebtManager moved since this script was written");
        address[4] memory currentDispatcherImpls = [CURRENT_REAP_IMPL, CURRENT_RAIN_IMPL, CURRENT_PIX_IMPL, CURRENT_CARD_ORDER_IMPL];
        for (uint8 id; id < 4; ++id) {
            require(_implOf(_dispatcher(id)) == currentDispatcherImpls[id], "dispatcher moved since this script was written");
            require(ICashModule(CASH_MODULE).getSettlementDispatcher(id) == _dispatcher(id), "live bin sponsor does not resolve to the expected dispatcher");
            require(uint8(SettlementDispatcherV2(payable(_dispatcher(id))).binSponsor()) == id, "dispatcher bin sponsor");
        }
    }

    /// @dev Constructor arguments as the live implementations, and the same runtime code as a local build. Linked
    ///      libraries (CashLendLib) are matched by address binding and verified recursively.
    function _checkImpl(uint256 i, address impl) internal {
        if (i == 0) assertEq(address(CashModuleCore(impl).etherFiDataProvider()), DATA_PROVIDER, "core data provider");
        if (i == 1) assertEq(address(CashModuleSetters(impl).etherFiDataProvider()), DATA_PROVIDER, "setters data provider");
        if (i == 2) assertEq(CashEventEmitter(impl).cashModule(), CASH_MODULE, "emitter cash module");
        if (i == 3) assertEq(address(DebtManagerCore(impl).etherFiDataProvider()), DATA_PROVIDER, "debt manager data provider");
        if (i >= 4) {
            assertEq(uint256(SettlementDispatcherV2(payable(impl)).binSponsor()), i - 4, "dispatcher impl bin sponsor");
            assertEq(address(SettlementDispatcherV2(payable(impl)).dataProvider()), DATA_PROVIDER, "dispatcher impl data provider");
        }
        requireCodeMatchAllowingAddressEmbeds(_saltName(i), impl, _deployLocal(i));
        console.log("implementation matches local build:", _saltName(i), impl);
    }

    /// @dev Builds a local copy with plain `new`, so forge links it against the simulation's libraries
    function _deployLocal(uint256 i) internal returns (address) {
        if (i == 0) return address(new CashModuleCore(DATA_PROVIDER));
        if (i == 1) return address(new CashModuleSetters(DATA_PROVIDER));
        if (i == 2) return address(new CashEventEmitter(CASH_MODULE));
        if (i == 3) return address(new DebtManagerCore(DATA_PROVIDER));
        return address(new SettlementDispatcherV2(uint8(i - 4), DATA_PROVIDER));
    }

    function _assertUpgraded() internal view {
        assertEq(_implOf(CASH_MODULE), _predictAddress(SALT_CORE), "CashModule impl");
        assertEq(CashModuleCore(CASH_MODULE).getCashModuleSetters(), _predictAddress(SALT_SETTERS), "CashModuleSetters pointer");
        assertEq(_implOf(CASH_EVENT_EMITTER), _predictAddress(SALT_EMITTER), "CashEventEmitter impl");
        assertEq(_implOf(DEBT_MANAGER), _predictAddress(SALT_DEBT_MANAGER), "DebtManager impl");
        for (uint8 id; id < 4; ++id) {
            assertEq(_implOf(_dispatcher(id)), _predictAddress(_saltName(4 + id)), "dispatcher impl");
        }
    }

    /// @dev Every live bin sponsor resolves to the same dispatcher through the mapping, each stays an allowed lend
    ///      recipient, Corporate is unset, and the batch emitted exactly one update per moved ID with old = 0.
    function _assertDispatchersMoved(Vm.Log[] memory logs) internal {
        ICashModule cashModule = ICashModule(CASH_MODULE);
        for (uint8 id; id < 4; ++id) {
            assertEq(cashModule.getSettlementDispatcher(id), _dispatcher(id), "bin sponsor moved to a different dispatcher");
            assertTrue(cashModule.isAllowedLendRecipient(_dispatcher(id), false), "dispatcher is not an allowed lend recipient");
            assertEq(uint256(SettlementDispatcherV2(payable(_dispatcher(id))).binSponsor()), id, "dispatcher bin sponsor after");
        }
        vm.expectRevert(CashLendLib.SettlementDispatcherNotSetForBinSponsor.selector);
        cashModule.getSettlementDispatcher(BinSponsor.Corporate);

        bytes32 topic = keccak256("SettlementDispatcheUpdated(uint8,address,address)");
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != CASH_EVENT_EMITTER || logs[i].topics[0] != topic) continue;
            (uint8 id, address oldDispatcher, address newDispatcher) = abi.decode(logs[i].data, (uint8, address, address));
            assertEq(uint256(id), seen, "update order");
            assertEq(oldDispatcher, address(0), "old dispatcher in the mapping");
            assertEq(newDispatcher, _dispatcher(id), "new dispatcher");
            ++seen;
        }
        assertEq(seen, 4, "dispatcher update events");
    }

    /// @dev Storage reads the same through the new implementations
    function _snapshot() internal {
        for (uint256 i; i < 8; ++i) {
            stateBefore[i] = _state(i);
        }
    }

    function _assertPreserved() internal view {
        for (uint256 i; i < 8; ++i) {
            assertEq(_state(i), stateBefore[i], string.concat("state changed across the upgrade: ", _saltName(i)));
        }
    }

    /// @dev A hash of the configuration each proxy exposes. CashModule's setters pointer is excluded (it changes).
    function _state(uint256 i) internal view returns (bytes32) {
        if (i == 0 || i == 1) {
            ICashModule cm = ICashModule(CASH_MODULE);
            (uint64 a, uint64 b, uint64 c) = cm.getDelays();
            return keccak256(abi.encode(cm.getLendGateway(), cm.getDebtManager(), a, b, c, cm.getWhitelistedWithdrawAssets(), cm.getWhitelistedModulesCanRequestWithdraw()));
        }
        if (i == 2) return keccak256(abi.encode(CashEventEmitter(CASH_EVENT_EMITTER).roleRegistry()));
        if (i == 3) {
            DebtManagerCore dm = DebtManagerCore(DEBT_MANAGER);
            return keccak256(abi.encode(dm.getDebtManagerAdmin(), dm.getCollateralTokens(), dm.getBorrowTokens()));
        }
        SettlementDispatcherV2 sd = SettlementDispatcherV2(payable(_dispatcher(uint8(i - 4))));
        (address f1, address f2, address f3, address f4) = sd.getFraxConfig();
        (address c1, uint32 c2, uint256 c3, uint32 c4) = sd.getCCTPConfig();
        return keccak256(abi.encode(sd.roleRegistry(), sd.getRefundWallet(), f1, f2, f3, f4, c1, c2, c3, c4));
    }

    // ── Names ──────────────────────────────────────────────────────────────────────

    function _saltName(uint256 i) internal pure returns (string memory) {
        return [SALT_CORE, SALT_SETTERS, SALT_EMITTER, SALT_DEBT_MANAGER, SALT_REAP, SALT_RAIN, SALT_PIX, SALT_CARD_ORDER][i];
    }

    function _creationCode(uint256 i) internal pure returns (bytes memory) {
        if (i == 0) return abi.encodePacked(type(CashModuleCore).creationCode, abi.encode(DATA_PROVIDER));
        if (i == 1) return abi.encodePacked(type(CashModuleSetters).creationCode, abi.encode(DATA_PROVIDER));
        if (i == 2) return abi.encodePacked(type(CashEventEmitter).creationCode, abi.encode(CASH_MODULE));
        if (i == 3) return abi.encodePacked(type(DebtManagerCore).creationCode, abi.encode(DATA_PROVIDER));
        return abi.encodePacked(type(SettlementDispatcherV2).creationCode, abi.encode(uint8(i - 4), DATA_PROVIDER));
    }

    function _dispatcher(uint8 id) internal pure returns (address) {
        return [DISPATCHER_REAP, DISPATCHER_RAIN, DISPATCHER_PIX, DISPATCHER_CARD_ORDER][id];
    }

    // ── Bundle encoding ────────────────────────────────────────────────────────────

    function _schedule() internal view returns (bytes memory) {
        return abi.encodeWithSignature("scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)", targets, new uint256[](targets.length), payloads, bytes32(0), SALT_UPGRADE, UPGRADE_DELAY);
    }

    function _execute() internal view returns (bytes memory) {
        return abi.encodeWithSignature("executeBatch(address[],uint256[],bytes[],bytes32,bytes32)", targets, new uint256[](targets.length), payloads, bytes32(0), SALT_UPGRADE);
    }

    function _write(string memory step, bytes memory data) internal returns (string memory) {
        string memory json = string.concat(_getGnosisHeader("10", addressToHex(UPGRADE_SAFE)), _getGnosisTransaction(addressToHex(UPGRADE_TIMELOCK), iToHex(data), "0", true));
        vm.createDir("./output", true);
        string memory path = string.concat("./output/BinSponsorUint83CP-10-", step, ".json");
        vm.writeFile(path, json);
        console.log("Wrote", path);
        return path;
    }

    function _implOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPL_SLOT))));
    }
}

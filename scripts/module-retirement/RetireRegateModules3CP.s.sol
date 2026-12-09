// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console } from "forge-std/console.sol";
import { Vm } from "forge-std/Vm.sol";

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

import { GnosisHelpers } from "../utils/GnosisHelpers.sol";
import { Utils } from "../utils/Utils.sol";

interface IDataProviderModules {
    function configureModules(address[] calldata modules, bool[] calldata shouldWhitelist) external;
    function isWhitelistedModule(address module) external view returns (bool);
    function isDefaultModule(address module) external view returns (bool);
    function getWhitelistedModules() external view returns (address[] memory);
    function getDefaultModules() external view returns (address[] memory);
}

interface ICashModuleRequesters {
    function configureModulesCanRequestWithdraw(address[] calldata modules, bool[] calldata shouldWhitelist) external;
    function getWhitelistedModulesCanRequestWithdraw() external view returns (address[] memory);
}

interface ILendGatewayDrivers {
    function setDriver(address driver, bool authorized) external;
    function isDriver(address driver) external view returns (bool);
}

/// @title RetireRegateModules3CP
/// @notice Generates and fork-simulates the 3CP bundles that retire the modules 3CP-789 superseded (COR-2057). No
///         broadcast call: it writes Safe Transaction Builder JSONs to ./output and simulates them with prank.
///
///         3CP-789 (cash-v3 #356) enabled new Frax and Midas modules on Optimism and a new TradingSafe Liquid deposit
///         module on Ethereum next to the live ones. Once cash-be and the indexer use the new addresses (COR-2160),
///         this removes the old ones. All calls are ADMIN_TIMELOCK_ROLE calls after the re-gating, so both chains go
///         through the 8 hour operating timelock, signed by the Admin Timelock Safe (proposer and executor there, and on no other timelock).
///
///         Optimism (10), one scheduleBatch + executeBatch, in order:
///           a. LendGateway.setDriver(old Frax, false)
///           b. LendGateway.setDriver(old Midas, false)
///           c. CashModule.configureModulesCanRequestWithdraw([old Frax], [false])   (old Midas is not a requester)
///           d. EtherFiDataProvider.configureModules([old Frax, old Midas], [false, false])
///              (false removes a module from the whitelist and the default set in one call)
///         Ethereum (1), one scheduleBatch + executeBatch:
///           a. trading EtherFiDataProvider.configureModules([old deposit module], [false])
///
///         Preconditions, checked here: the re-gating is live (replayed from REGATE_EXECUTE if the fork predates it),
///         the new modules hold the roles the old ones lose, and the old Frax module has no async withdrawal ever
///         requested (a pending one pays out through the requester role this removes). The old Midas module and the
///         old deposit module have no asynchronous flow. Not checked here: that cash-be has stopped using the old
///         modules; that is an operational precondition for the execute.
///
/// Usage (no broadcast):
///   ENV=mainnet REGATE_EXECUTE=<3CP-789 optimism-14 json> forge script \
///     scripts/module-retirement/RetireRegateModules3CP.s.sol --rpc-url $OPTIMISM_RPC
///   ENV=mainnet REGATE_EXECUTE=<3CP-789 ethereum-3 json> forge script \
///     scripts/module-retirement/RetireRegateModules3CP.s.sol --rpc-url $MAINNET_RPC
///   REGATE_EXECUTE is only needed while the 3CP-789 execute has not happened on chain.
contract RetireRegateModules3CP is GnosisHelpers, Utils {
    address internal constant SAFE = 0x47992A4E7920EE57eb3dD06131C1a086963b240B; // Admin Timelock Safe, both chains
    address internal constant OPERATING_TIMELOCK = 0x9AEb8eaa982084219d1A938D8F7B5040a1d47849; // both chains
    address internal constant UPGRADE_TIMELOCK = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434; // both chains
    uint256 internal constant OPERATING_DELAY = 8 hours;

    bytes32 internal constant TL_PREDECESSOR = bytes32(0);
    bytes32 internal constant TL_SALT_OP = keccak256("RetireRegateModules.OP.v1");
    bytes32 internal constant TL_SALT_ETH = keccak256("RetireRegateModules.ETH.v1");

    // 3CP-789 timelock operations on the upgrade timelock
    bytes32 internal constant REGATE_OP_ID_OP = 0x4cdf82370c73b30493a30751d41523eb65ecd41aedf4d5c13c7d7bb8594ea182;
    bytes32 internal constant REGATE_OP_ID_ETH = 0x014d5c962bad80d3e436198dd48265ac651387f3d9becf3988304c362769f38a;

    // Optimism
    address internal constant DATA_PROVIDER = 0xDC515Cb479a64552c5A11a57109C314E40A1A778;
    address internal constant CASH_MODULE = 0x7Ca0b75E67E33c0014325B739A8d019C4FE445F0;
    address internal constant LEND_GATEWAY = 0x01F8cDFb1694eA8fE4ED6c38a0fD78d1188E03F4;
    address internal constant OLD_FRAX = 0x3C97a4899a92b7e84d92c5032dC7d865E7471EcE;
    address internal constant NEW_FRAX = 0xBf5B06EA58c51D8eC0728d78928B8F38c4102720;
    address internal constant OLD_MIDAS = 0x1052fDcE6CBE3D2AD265050e1426D41E23fc54dc;
    address internal constant NEW_MIDAS = 0x78ae8D275A80AD6635B74e70e2358478E9c3Fd3E;
    // Old Frax was deployed after this block; AsyncWithdrawalRequested is scanned from here
    uint256 internal constant OLD_FRAX_SCAN_FROM = 155_000_000;
    uint256 internal constant SCAN_CHUNK = 2_000_000;

    // Ethereum
    address internal constant TRADING_DATA_PROVIDER = 0xcaC7ec798A9561B00Ff2F3C7505a0C2c1B543d0C;
    address internal constant OLD_DEPOSIT = 0x94c7A5bcC41ccF40e366115eaA9150d4B3ebD815;
    address internal constant NEW_DEPOSIT = 0x68D7207234c9c05d2a206c1A28D86e229F7565dC;

    address[] internal targets;
    bytes[] internal payloads;

    function run() public {
        require(isEqualString(getEnv(), "mainnet"), "prod only: ENV must be mainnet");
        console.log("Fork block:", block.number);
        _checkOperatingTimelock();
        if (block.chainid == 10) _runOptimism();
        else if (block.chainid == 1) _runEthereum();
        else revert("run on Optimism or Ethereum");
    }

    // ═══════════════════════════════ Optimism ═══════════════════════════════

    function _runOptimism() internal {
        _ensureRegateLive(REGATE_OP_ID_OP);
        require(ILendGatewayDrivers(LEND_GATEWAY).isDriver(NEW_FRAX) && ILendGatewayDrivers(LEND_GATEWAY).isDriver(NEW_MIDAS), "new modules are not drivers");
        IDataProviderModules dp = IDataProviderModules(DATA_PROVIDER);
        require(dp.isDefaultModule(NEW_FRAX) && dp.isDefaultModule(NEW_MIDAS), "new modules are not default");
        require(_isRequester(OLD_FRAX), "old Frax is not a requester: batch call c would be a no-op, rebuild");
        require(!_isRequester(OLD_MIDAS), "old Midas is a requester: add it to call c");
        _requireNoAsyncWithdrawals();

        address[] memory oldModules = new address[](2);
        oldModules[0] = OLD_FRAX;
        oldModules[1] = OLD_MIDAS;
        address[] memory oldFrax = new address[](1);
        oldFrax[0] = OLD_FRAX;

        _push(LEND_GATEWAY, abi.encodeCall(ILendGatewayDrivers.setDriver, (OLD_FRAX, false)));
        _push(LEND_GATEWAY, abi.encodeCall(ILendGatewayDrivers.setDriver, (OLD_MIDAS, false)));
        _push(CASH_MODULE, abi.encodeCall(ICashModuleRequesters.configureModulesCanRequestWithdraw, (oldFrax, new bool[](1))));
        _push(DATA_PROVIDER, abi.encodeCall(IDataProviderModules.configureModules, (oldModules, new bool[](2))));

        uint256 wlBefore = dp.getWhitelistedModules().length;
        uint256 defBefore = dp.getDefaultModules().length;
        uint256 reqBefore = ICashModuleRequesters(CASH_MODULE).getWhitelistedModulesCanRequestWithdraw().length;

        _simulate(TL_SALT_OP, "optimism");

        ILendGatewayDrivers gw = ILendGatewayDrivers(LEND_GATEWAY);
        require(!gw.isDriver(OLD_FRAX) && !gw.isDriver(OLD_MIDAS), "old modules still drivers");
        require(!_isRequester(OLD_FRAX), "old Frax still a requester");
        for (uint256 i = 0; i < 2; ++i) {
            require(!dp.isWhitelistedModule(oldModules[i]) && !dp.isDefaultModule(oldModules[i]), "old module still whitelisted or default");
        }
        require(gw.isDriver(NEW_FRAX) && gw.isDriver(NEW_MIDAS), "new modules lost driver");
        require(dp.isDefaultModule(NEW_FRAX) && dp.isDefaultModule(NEW_MIDAS), "new modules lost default");
        require(dp.getWhitelistedModules().length == wlBefore - 2, "whitelist moved by other than 2");
        require(dp.getDefaultModules().length == defBefore - 2, "default set moved by other than 2");
        require(ICashModuleRequesters(CASH_MODULE).getWhitelistedModulesCanRequestWithdraw().length == reqBefore - 1, "requesters moved by other than 1");
        console.log("Optimism end state OK. Whitelisted", wlBefore, "->", wlBefore - 2);
    }

    function _isRequester(address module) internal view returns (bool) {
        address[] memory r = ICashModuleRequesters(CASH_MODULE).getWhitelistedModulesCanRequestWithdraw();
        for (uint256 i = 0; i < r.length; ++i) {
            if (r[i] == module) return true;
        }
        return false;
    }

    function _requireNoAsyncWithdrawals() internal {
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = keccak256("AsyncWithdrawalRequested(address,uint256,uint32,address)");
        uint256 latest = block.number;
        uint256 found;
        for (uint256 from = OLD_FRAX_SCAN_FROM; from <= latest; from += SCAN_CHUNK) {
            uint256 to = from + SCAN_CHUNK - 1;
            if (to > latest) to = latest;
            Vm.EthGetLogs[] memory logs = vm.eth_getLogs(from, to, OLD_FRAX, topics);
            found += logs.length;
        }
        require(found == 0, "old Frax has async withdrawal requests: check each is executed or cancelled");
        console.log("Old Frax async withdrawals ever requested: 0");
    }

    // ═══════════════════════════════ Ethereum ═══════════════════════════════

    function _runEthereum() internal {
        _ensureRegateLive(REGATE_OP_ID_ETH);
        IDataProviderModules dp = IDataProviderModules(TRADING_DATA_PROVIDER);
        require(dp.isDefaultModule(NEW_DEPOSIT), "new deposit module is not default");
        require(dp.isWhitelistedModule(OLD_DEPOSIT), "old deposit module already removed");

        address[] memory oldModules = new address[](1);
        oldModules[0] = OLD_DEPOSIT;
        _push(TRADING_DATA_PROVIDER, abi.encodeCall(IDataProviderModules.configureModules, (oldModules, new bool[](1))));

        uint256 wlBefore = dp.getWhitelistedModules().length;
        uint256 defBefore = dp.getDefaultModules().length;

        _simulate(TL_SALT_ETH, "ethereum");

        require(!dp.isWhitelistedModule(OLD_DEPOSIT) && !dp.isDefaultModule(OLD_DEPOSIT), "old deposit module still whitelisted or default");
        require(dp.isDefaultModule(NEW_DEPOSIT), "new deposit module lost default");
        require(dp.getWhitelistedModules().length == wlBefore - 1, "whitelist moved by other than 1");
        require(dp.getDefaultModules().length == defBefore - 1, "default set moved by other than 1");
        console.log("Ethereum end state OK. Whitelisted", wlBefore, "->", wlBefore - 1);
    }

    // ═══════════════════════════════ shared ═══════════════════════════════

    /// @dev If the 3CP-789 operation has not executed, replays its execute bundle after its ready time
    function _ensureRegateLive(bytes32 regateOpId) internal {
        TimelockController upgradeTl = TimelockController(payable(UPGRADE_TIMELOCK));
        if (upgradeTl.isOperationDone(regateOpId)) {
            console.log("3CP-789 already executed on chain");
            return;
        }
        require(upgradeTl.isOperation(regateOpId), "3CP-789 is not scheduled on chain");
        // The 3CP-secure file: one transaction, the Safe in meta.createdFromSafeAddress
        string memory path = vm.envString("REGATE_EXECUTE");
        string memory json = vm.readFile(path);
        require(vm.parseJsonUint(json, ".chainId") == block.chainid, "REGATE_EXECUTE is for another chain");
        address safe = vm.parseJsonAddress(json, ".meta.createdFromSafeAddress");
        address to = vm.parseJsonAddress(json, ".transactions[0].to");
        bytes memory data = vm.parseJsonBytes(json, ".transactions[0].data");
        require(!vm.keyExistsJson(json, ".transactions[1]"), "REGATE_EXECUTE has more than one transaction");
        uint256 ready = upgradeTl.getTimestamp(regateOpId);
        if (block.timestamp < ready) vm.warp(ready + 1);
        vm.prank(safe);
        (bool ok,) = to.call(data);
        require(ok, "REGATE_EXECUTE reverted");
        require(upgradeTl.isOperationDone(regateOpId), "REGATE_EXECUTE did not execute the 3CP-789 operation");
        console.log("Replayed 3CP-789 execute:", path);
    }

    function _checkOperatingTimelock() internal view {
        TimelockController tl = TimelockController(payable(OPERATING_TIMELOCK));
        require(tl.getMinDelay() == OPERATING_DELAY, "operating timelock: unexpected delay");
        require(tl.hasRole(tl.PROPOSER_ROLE(), SAFE) && tl.hasRole(tl.EXECUTOR_ROLE(), SAFE), "Safe is not proposer and executor");
    }

    function _push(address target, bytes memory payload) internal {
        targets.push(target);
        payloads.push(payload);
    }

    function _simulate(bytes32 salt, string memory label) internal {
        TimelockController tl = TimelockController(payable(OPERATING_TIMELOCK));
        uint256[] memory values = new uint256[](targets.length);
        bytes memory scheduleData = abi.encodeCall(TimelockController.scheduleBatch, (targets, values, payloads, TL_PREDECESSOR, salt, OPERATING_DELAY));
        bytes memory executeData = abi.encodeCall(TimelockController.executeBatch, (targets, values, payloads, TL_PREDECESSOR, salt));
        bytes32 id = tl.hashOperationBatch(targets, values, payloads, TL_PREDECESSOR, salt);
        require(!tl.isOperation(id), "operation already exists on chain");
        console.log("Operation id:");
        console.logBytes32(id);

        string memory prefix = string.concat("./output/RetireRegateModules-", label, "-");
        _writeBundle(string.concat(prefix, "schedule.json"), scheduleData);
        _writeBundle(string.concat(prefix, "execute.json"), executeData);

        vm.prank(SAFE);
        (bool ok,) = OPERATING_TIMELOCK.call(scheduleData);
        require(ok, "schedule failed");

        vm.prank(SAFE);
        (ok,) = OPERATING_TIMELOCK.call(executeData);
        require(!ok, "execute before the delay did not revert");

        vm.warp(block.timestamp + OPERATING_DELAY + 1);
        vm.prank(SAFE);
        (ok,) = OPERATING_TIMELOCK.call(executeData);
        require(ok, "execute failed");
        require(tl.isOperationDone(id), "operation not done");
        console.log("Schedule, early-execute revert and execute after 8 hours: OK");
    }

    function _writeBundle(string memory path, bytes memory data) internal {
        string memory header = _getGnosisHeader(vm.toString(block.chainid), addressToHex(SAFE));
        vm.writeFile(path, string.concat(header, _getGnosisTransaction(addressToHex(OPERATING_TIMELOCK), iToHex(data), "0", true)));
        console.log("Wrote", path);
    }
}

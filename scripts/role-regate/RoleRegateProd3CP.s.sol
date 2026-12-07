// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console } from "forge-std/console.sol";

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { ICashModule } from "../../src/interfaces/ICashModule.sol";
import { CashModuleCore } from "../../src/modules/cash/CashModuleCore.sol";
import { CashModuleSetters } from "../../src/modules/cash/CashModuleSetters.sol";
import { LiquidUSDLiquifierOPModule } from "../../src/modules/etherfi/LiquidUSDLiquifierOP.sol";
import { FraxModule } from "../../src/modules/frax/FraxModule.sol";
import { LendGateway } from "../../src/modules/lend-gateway/LendGateway.sol";
import { MidasModule } from "../../src/modules/midas/MidasModule.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { TradingSafeLiquidDepositModule } from "../../src/trading-safe/TradingSafeLiquidDepositModule.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";
import { ContractCodeChecker } from "../utils/ContractCodeChecker.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";
import { RoleRegateProdConfig } from "./RoleRegateProdConfig.sol";

/// @title RoleRegateProd3CP
/// @notice Generates and fork-simulates the 3CP bundles that roll out cash-v3 #356 on prod: the COR-1794 re-gating,
///         the COR-1792 on-chain invariants, and the Certora Item 27 fixes. No broadcast call: it writes Safe
///         Transaction Builder JSONs to ./output and simulates them with prank.
///
///         The new Frax, Midas and TradingSafe Liquid deposit modules are enabled NEXT TO the live ones, with the live
///         constructor config. Their signature digests bind the module address, so cash-be must switch to the new
///         addresses; retiring the old modules is a later 3CP.
///
///         Optimism (10), two batches:
///           Upgrade batch, Upgrade Safe 0xBAf0...2588 on the 2-day upgrade timelock (owner of the cash RoleRegistry):
///             schedule  upgradeTimelock.scheduleBatch
///             execute   upgradeTimelock.executeBatch (not before 2 days after the schedule executes)
///             a. EtherFiDataProvider.upgradeToAndCall(new impl)
///             b. CashModule.setCashModuleSettersAddress(new CashModuleSetters)
///             c. LendGateway.upgradeToAndCall(new impl)
///             d. LiquidUSDLiquifierOP.upgradeToAndCall(new impl)
///             e. EtherFiDataProvider.configureDefaultModules([new Frax, new Midas], [true, true])  (also whitelists)
///             f. LendGateway.setDriver(new Frax, true)    (needs the RoleRegistry owner after c, audit I-03)
///             g. LendGateway.setDriver(new Midas, true)
///           Operating batch, Admin Timelock Safe 0x4799...240B on the 8-hour operating timelock (ADMIN_TIMELOCK_ROLE):
///             schedule  operatingTimelock.scheduleBatch
///             execute   operatingTimelock.executeBatch (not before 8 hours after the schedule executes)
///             a. new MidasModule.addMidasVaults(vaults listed on the live module after the new one was deployed:
///                liquidDeFi from 3CP-740). The live module's other vaults are constructor args of the new one.
///
///         The new Frax module is NOT made a CashModule withdraw requester, unlike the live one. Only its async
///         withdrawal (exit to Ethereum through the Frax remote hop) needs it, and the remote hop is paused with
///         fraxUSD not an approved OFT, so that path is unusable. Sync deposit and withdraw do not need it.
///
///         Ethereum (1), governance Safe on the 2-day upgrade timelock (owner of the trading RoleRegistry):
///             schedule  upgradeTimelock.scheduleBatch
///             execute   upgradeTimelock.executeBatch (not before 2 days after the schedule executes)
///             a. trading EtherFiDataProvider.upgradeToAndCall(new impl)
///             b. trading EtherFiDataProvider.configureDefaultModules([new deposit module], [true])
///
///         Nonces are not assigned here: Safe Transaction Builder files carry none, so each is set when the bundle is
///         created in the Safe UI, from the queue at that time. Each schedule must run before its execute.
///
///         3CP-740 (liquidDeFi on the live MidasModule) and this 3CP can execute in either order: each adds the same
///         vault pair to a different module, and the end-state check compares the two modules whenever the live one
///         already has it. Replay 740's Admin Safe bundles with PRIOR_BUNDLES or BETWEEN_BUNDLES to simulate both.
///
///         Precondition (Optimism): 3CP-788 executes first. The live xStocks StockMigrationModule withdraws a safe's
///         supplied stand-in to itself, which the new LendGateway rejects; 3CP-788 (cash-v3 #376) upgrades it to
///         withdraw to the safe. Both go through the Upgrade Safe: 3CP-788 schedules at nonce 11 and executes at 13,
///         this upgrade batch schedules at 12 and executes at 14. Right before this execute the run requires the
///         module on the fixed implementation, replaying 3CP-788 on the fork if it has not executed (its implementation
///         must be deployed, or built from a tree that has cash-v3 #376). With no stand-in left supplied the fix is not
///         needed and the run passes without it. After the executes, the keeper migrates one supplied position per
///         stand-in through the new LendGateway (MIGRATION_SAMPLE_SAFES overrides the sample safes).
///
///         If the contracts are not deployed yet (DeployRoleRegateProd.s.sol), the simulation deploys them on the
///         fork with the same salts and args; the real deploy is still a precondition for signing.
///
///         Bundles queued at other nonces on the same Safes can be replayed with PRIOR_BUNDLES (before this 3CP's
///         schedules) and BETWEEN_BUNDLES (after the delays, right before the executes). Each is a comma-separated
///         list of Transaction Builder files run in order; the entry WARP moves the fork 2 days ahead.
///
/// Usage (no broadcast). The Optimism run must link LendGateway to the pinned LendReserveLib:
///   ENV=mainnet forge script scripts/role-regate/RoleRegateProd3CP.s.sol --rpc-url $OPTIMISM_RPC \
///     --libraries src/modules/lend-gateway/LendReserveLib.sol:LendReserveLib:0xd65eCb4E22D578Bc732d51AAa4F0449D225fd723
///   ENV=mainnet forge script scripts/role-regate/RoleRegateProd3CP.s.sol --rpc-url $MAINNET_RPC
contract RoleRegateProd3CP is EtherFiDeployerHelper, GnosisHelpers, ContractCodeChecker, RoleRegateProdConfig {
    bytes32 internal constant TL_PREDECESSOR = bytes32(0);
    bytes32 internal constant TL_SALT_OP_UPGRADE = keccak256("RoleRegate.OP.Upgrade.v1");
    bytes32 internal constant TL_SALT_OP_OPERATING = keccak256("RoleRegate.OP.Operating.v1");
    bytes32 internal constant TL_SALT_ETH_UPGRADE = keccak256("RoleRegate.ETH.Upgrade.v1");

    address[] internal targets;
    bytes[] internal payloads;
    address[] internal opTargets;
    bytes[] internal opPayloads;

    // Counts read right before the executes, so changes from bundles replayed in between are not attributed here
    uint256 internal whitelistedBefore;
    uint256 internal defaultsBefore;
    uint256 internal requestersBefore;

    function run() public {
        require(isEqualString(getEnv(), "mainnet"), "prod only: ENV must be mainnet");
        console.log("Fork block:", block.number);
        _replayBundles("PRIOR_BUNDLES");
        if (block.chainid == 10) _runOptimism();
        else if (block.chainid == 1) _runEthereum();
        else revert("run on Optimism or Ethereum");
    }

    // ═══════════════════════════════ Optimism ═══════════════════════════════

    function _runOptimism() internal {
        RoleRegistry registry = RoleRegistry(OP_ROLE_REGISTRY);
        EtherFiDataProvider dp = EtherFiDataProvider(OP_DATA_PROVIDER);
        LendGateway gw = LendGateway(OP_LEND_GATEWAY);
        ICashModule cash = ICashModule(CASH_MODULE);

        // Governance preconditions
        _checkTimelock(UPGRADE_TIMELOCK, UPGRADE_DELAY);
        _checkTimelock(OPERATING_TIMELOCK, OPERATING_DELAY);
        _requireProposerExecutor(UPGRADE_TIMELOCK, UPGRADE_SAFE);
        _requireProposerExecutor(OPERATING_TIMELOCK, ADMIN_TIMELOCK_SAFE);
        require(registry.owner() == UPGRADE_TIMELOCK, "cash RoleRegistry owner is not the upgrade timelock");
        address[] memory atl = registry.roleHolders(registry.ADMIN_TIMELOCK_ROLE());
        require(atl.length == 1 && atl[0] == OPERATING_TIMELOCK, "ADMIN_TIMELOCK_ROLE is not held by exactly the operating timelock");

        // Live state this 3CP was written against
        require(_impl(OP_DATA_PROVIDER) == OLD_OP_DP_IMPL, "data provider not on the expected live impl");
        require(_impl(OP_LEND_GATEWAY) == OLD_GW_IMPL, "lend gateway not on the expected live impl");
        require(_impl(OP_LIQUIFIER) == OLD_LIQUIFIER_IMPL, "liquifier not on the expected live impl");
        require(CashModuleCore(CASH_MODULE).getCashModuleSetters() == OLD_SETTERS, "CashModule not on the expected live setters");
        require(dp.isDefaultModule(OLD_FRAX) && dp.isDefaultModule(OLD_MIDAS), "old modules are not default modules");
        require(gw.isDriver(OLD_FRAX) && gw.isDriver(OLD_MIDAS) && gw.isDriver(OP_LIQUIFIER), "old drivers changed");

        _ensureOptimismContracts();
        require(!dp.isWhitelistedModule(NEW_FRAX) && !dp.isWhitelistedModule(NEW_MIDAS), "new module already whitelisted");
        require(!gw.isDriver(NEW_FRAX) && !gw.isDriver(NEW_MIDAS), "new module already a driver");
        _checkMidasAdds();
        _scheduleStockMigrationFix();

        _buildOptimismBatches();
        TimelockController up = TimelockController(payable(UPGRADE_TIMELOCK));
        TimelockController op = TimelockController(payable(OPERATING_TIMELOCK));
        bytes32 upId = up.hashOperationBatch(targets, new uint256[](targets.length), payloads, TL_PREDECESSOR, TL_SALT_OP_UPGRADE);
        bytes32 opId = op.hashOperationBatch(opTargets, new uint256[](opTargets.length), opPayloads, TL_PREDECESSOR, TL_SALT_OP_OPERATING);
        require(!up.isOperation(upId) && !op.isOperation(opId), "operation already scheduled");

        (string memory upSchedule, string memory upExecute) = _writeBundles(UPGRADE_SAFE, UPGRADE_TIMELOCK, targets, payloads, UPGRADE_DELAY, TL_SALT_OP_UPGRADE, "op-upgrade");
        (string memory opSchedule, string memory opExecute) = _writeBundles(ADMIN_TIMELOCK_SAFE, OPERATING_TIMELOCK, opTargets, opPayloads, OPERATING_DELAY, TL_SALT_OP_OPERATING, "op-operating");

        // Neither Safe can do any of it directly
        _expectRevert(UPGRADE_SAFE, OP_DATA_PROVIDER, payloads[0], "Upgrade Safe upgraded the data provider directly");
        _expectRevert(UPGRADE_SAFE, CASH_MODULE, payloads[1], "Upgrade Safe swapped the setters directly");
        _expectRevert(ADMIN_TIMELOCK_SAFE, NEW_MIDAS, opPayloads[0], "Admin Timelock Safe added a Midas vault directly");

        console.log("=== Simulating schedules (Upgrade Safe, Admin Timelock Safe) ===");
        executeGnosisTransactionBundle(upSchedule);
        executeGnosisTransactionBundle(opSchedule);
        require(up.isOperationPending(upId) && !up.isOperationReady(upId), "upgrade batch not pending after schedule");
        require(op.isOperationPending(opId) && !op.isOperationReady(opId), "operating batch not pending after schedule");

        vm.warp(block.timestamp + OPERATING_DELAY + 1);
        require(op.isOperationReady(opId), "operating batch not ready after 8 hours");
        _expectRevert(UPGRADE_SAFE, UPGRADE_TIMELOCK, _executeData(targets, payloads, TL_SALT_OP_UPGRADE), "upgrade batch executed after only 8 hours");

        vm.warp(block.timestamp + UPGRADE_DELAY);
        require(up.isOperationReady(upId), "upgrade batch not ready after 2 days");
        _replayBundles("BETWEEN_BUNDLES");
        bool stockMigrationFixed = _requireStockMigrationFix();

        whitelistedBefore = dp.getWhitelistedModules().length;
        defaultsBefore = dp.getDefaultModules().length;
        requestersBefore = cash.getWhitelistedModulesCanRequestWithdraw().length;

        console.log("=== Simulating execute (Upgrade Safe, upgrade batch) ===");
        executeGnosisTransactionBundle(upExecute);
        require(up.isOperationDone(upId), "upgrade batch not done after execute");
        console.log("=== Simulating execute (Admin Timelock Safe, operating batch) ===");
        executeGnosisTransactionBundle(opExecute);
        require(op.isOperationDone(opId), "operating batch not done after execute");

        _assertOptimismEndState();
        _probeOptimismBehaviour();
        if (stockMigrationFixed) _probeStandInMigration();

        console.log("");
        console.log("  [OK] data provider, CashModuleSetters, LendGateway and LiquidUSDLiquifierOP upgraded");
        console.log("  [OK] new FraxModule enabled next to the live one:", NEW_FRAX);
        console.log("  [OK] new MidasModule enabled next to the live one:", NEW_MIDAS);
        console.log("2-day operation id:");
        console.logBytes32(upId);
        console.log("8h operation id:");
        console.logBytes32(opId);
    }

    function _buildOptimismBatches() internal {
        address[] memory mods = new address[](2);
        mods[0] = NEW_FRAX;
        mods[1] = NEW_MIDAS;
        bool[] memory yes2 = new bool[](2);
        yes2[0] = true;
        yes2[1] = true;

        targets.push(OP_DATA_PROVIDER);
        payloads.push(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (OP_DP_IMPL, "")));
        targets.push(CASH_MODULE);
        payloads.push(abi.encodeCall(CashModuleCore.setCashModuleSettersAddress, (NEW_SETTERS)));
        targets.push(OP_LEND_GATEWAY);
        payloads.push(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (NEW_GW_IMPL, "")));
        targets.push(OP_LIQUIFIER);
        payloads.push(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (NEW_LIQUIFIER_IMPL, "")));
        targets.push(OP_DATA_PROVIDER);
        payloads.push(abi.encodeCall(EtherFiDataProvider.configureDefaultModules, (mods, yes2)));
        targets.push(OP_LEND_GATEWAY);
        payloads.push(abi.encodeCall(LendGateway.setDriver, (NEW_FRAX, true)));
        targets.push(OP_LEND_GATEWAY);
        payloads.push(abi.encodeCall(LendGateway.setDriver, (NEW_MIDAS, true)));

        (address[] memory addTokens, address[] memory addDeposits, address[] memory addRedemptions) = _midasAddedArgs();
        opTargets.push(NEW_MIDAS);
        opPayloads.push(abi.encodeCall(MidasModule.addMidasVaults, (addTokens, addDeposits, addRedemptions)));
    }

    /// @dev The new LendGateway only pays a withdrawal to the safe, a settlement dispatcher or (borrows) the DebtManager.
    ///      The live StockMigrationModule withdraws a safe's supplied stand-in to itself, so this upgrade has to execute
    ///      after 3CP-788 moves the module to the implementation that withdraws to the safe. On chain 3CP-788 schedules
    ///      first (Upgrade Safe nonce 11, this batch 12). If it is not scheduled on the fork, this schedules it as the
    ///      Upgrade Safe before this 3CP's schedules, deploying its implementation on the fork if it is not on chain.
    function _scheduleStockMigrationFix() internal {
        if (_impl(STOCK_MIGRATION_MODULE) == STOCK_MIGRATION_FIXED_IMPL || _suppliedStandIns() == 0) return;
        _ensureStockMigrationFixedImpl();
        TimelockController up = TimelockController(payable(UPGRADE_TIMELOCK));
        (address[] memory t, uint256[] memory v, bytes[] memory p) = _stockMigrationFixBatch();
        require(up.hashOperationBatch(t, v, p, TL_PREDECESSOR, STOCK_MIGRATION_FIX_SALT) == STOCK_MIGRATION_FIX_OP_ID, "3CP-788 operation id moved");
        if (up.isOperation(STOCK_MIGRATION_FIX_OP_ID)) return;
        vm.prank(UPGRADE_SAFE);
        up.scheduleBatch(t, v, p, TL_PREDECESSOR, STOCK_MIGRATION_FIX_SALT, UPGRADE_DELAY);
        console.log("  scheduled 3CP-788 on the fork (Upgrade Safe), ahead of this 3CP");
    }

    /// @dev Called right before this execute. Requires StockMigrationModule on the fixed implementation, executing
    ///      3CP-788 on the fork first if it is scheduled and has not run (on chain it is Upgrade Safe nonce 13, this
    ///      execute 14). Returns whether the module is on the fixed implementation; with no stand-in supplied on the
    ///      Spoke the fix is not needed and it passes either way.
    function _requireStockMigrationFix() internal returns (bool) {
        if (_impl(STOCK_MIGRATION_MODULE) == STOCK_MIGRATION_FIXED_IMPL) {
            console.log("  [OK] StockMigrationModule on the withdraw-to-safe implementation (3CP-788 executed)");
            return true;
        }
        if (_suppliedStandIns() == 0) {
            console.log("  [OK] no stand-in left supplied on the Spoke; 3CP-788 not needed for this upgrade");
            return false;
        }
        TimelockController up = TimelockController(payable(UPGRADE_TIMELOCK));
        require(up.isOperationReady(STOCK_MIGRATION_FIX_OP_ID), "stand-ins still supplied and 3CP-788 is not ready to execute: it must execute before this");
        (address[] memory t, uint256[] memory v, bytes[] memory p) = _stockMigrationFixBatch();
        vm.prank(UPGRADE_SAFE);
        up.executeBatch(t, v, p, TL_PREDECESSOR, STOCK_MIGRATION_FIX_SALT);
        require(_impl(STOCK_MIGRATION_MODULE) == STOCK_MIGRATION_FIXED_IMPL, "3CP-788 did not upgrade StockMigrationModule");
        console.log("  [OK] executed 3CP-788 on the fork: StockMigrationModule upgraded before this execute");
        return true;
    }

    /// @dev 3CP-788's upgrade-timelock batch: StockMigrationModule.upgradeToAndCall(fixed impl, "")
    function _stockMigrationFixBatch() internal pure returns (address[] memory t, uint256[] memory v, bytes[] memory p) {
        t = new address[](1);
        t[0] = STOCK_MIGRATION_MODULE;
        v = new uint256[](1);
        p = new bytes[](1);
        p[0] = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (STOCK_MIGRATION_FIXED_IMPL, ""));
    }

    /// @dev 3CP-788's implementation must be deployed before it can execute. If it is not on chain yet, deploys it on the
    ///      fork only, from this tree's StockMigrationModule (present once cash-v3 #376 is merged in).
    function _ensureStockMigrationFixedImpl() internal {
        if (STOCK_MIGRATION_FIXED_IMPL.code.length != 0) return;
        bytes memory code;
        try vm.getCode("StockMigrationModule.sol:StockMigrationModule") returns (bytes memory c) {
            code = c;
        } catch {
            revert("3CP-788 implementation not deployed, and this tree has no StockMigrationModule (cash-v3 #376) to deploy it on the fork");
        }
        console.log("WARNING: 3CP-788 implementation not deployed on-chain yet; deploying it on the fork only");
        vm.startPrank(DEPLOYER.getDeployers()[0]);
        _create3(STOCK_MIGRATION_FIXED_IMPL_SALT, code, abi.encode(OP_DATA_PROVIDER));
        vm.stopPrank();
        require(STOCK_MIGRATION_FIXED_IMPL.code.length != 0, "3CP-788 implementation salt does not land on the pin");
    }

    /// @dev After both upgrades a supplied stand-in still migrates: for each stand-in the keeper migrates the first
    ///      sample safe that still supplies it, and the new LendGateway pays that withdrawal to the safe.
    function _probeStandInMigration() internal {
        (address[] memory tokens,) = _standIns();
        (, bytes memory roleRet) = STOCK_MIGRATION_MODULE.staticcall(abi.encodeWithSignature("ETHER_FI_WALLET_ROLE()"));
        address keeper = RoleRegistry(OP_ROLE_REGISTRY).roleHolders(abi.decode(roleRet, (bytes32)))[0];
        address[] memory safes = _migrationSampleSafes();
        for (uint256 i = 0; i < tokens.length; ++i) {
            bool done;
            for (uint256 j = 0; j < safes.length && !done; ++j) {
                done = _migrateOne(keeper, safes[j], tokens[i]);
            }
            require(done, "no sample safe still supplies this stand-in; set MIGRATION_SAMPLE_SAFES");
        }
        console.log("  [OK] supplied stand-ins migrate through the new LendGateway, withdrawn to the safe");
    }

    function _migrateOne(address keeper, address safe, address standIn) internal returns (bool) {
        LendGateway gw = LendGateway(OP_LEND_GATEWAY);
        uint256 supplied = gw.suppliedOf(safe, standIn);
        if (supplied == 0) return false;
        vm.expectCall(OP_LEND_GATEWAY, abi.encodeCall(LendGateway.withdraw, (safe, standIn, supplied, safe)));
        vm.prank(keeper);
        (bool ok,) = STOCK_MIGRATION_MODULE.call(abi.encodeWithSignature("migrate(address,address)", safe, standIn));
        require(ok, "StockMigrationModule.migrate reverted after the upgrade");
        require(gw.suppliedOf(safe, standIn) <= 1, "stand-in still supplied after migrate");
        console.log("  migrated", safe, standIn, supplied);
        return true;
    }

    /// @dev The largest supplied stand-in positions on 2026-12-07 (the same safes 3CP-788's script samples).
    ///      MIGRATION_SAMPLE_SAFES replaces the list.
    function _migrationSampleSafes() internal view returns (address[] memory safes) {
        safes = vm.envOr("MIGRATION_SAMPLE_SAFES", ",", new address[](0));
        if (safes.length != 0) return safes;
        safes = new address[](6);
        safes[0] = 0x217eE52Ad096D5e8b04D83993621020eA3ab1eE1; // iwSPYx
        safes[1] = 0x068aa75bA1955B2D69C63A8dE6Df4fEfFc406883; // iwSPYx
        safes[2] = 0x366DEb3f5845d219c351a8200fd2c77A3Ae08bD5; // iwQQQx
        safes[3] = 0x59186BF96CBb926213acbFE13D877E81fbcf4E26; // iwQQQx
        safes[4] = 0x40BFfD725c7f7a9C396fcBa09A689c307559BB04; // iwTBLLx
        safes[5] = 0x46879ed203aF5784133aDd0149FeaDeB00c6dd05; // iwTBLLx
    }

    /// @dev Total stand-in supplied on the Spoke across the stand-ins with a StockMigrationModule swap pair
    function _suppliedStandIns() internal view returns (uint256 total) {
        (address[] memory tokens, uint256[] memory ids) = _standIns();
        for (uint256 i = 0; i < tokens.length; ++i) {
            (bool okHub, bytes memory hubRet) = AAVE_HUB.staticcall(abi.encodeWithSignature("getAssetUnderlyingAndDecimals(uint256)", ids[i]));
            require(okHub && abi.decode(hubRet, (address)) == tokens[i], "stand-in reserve id does not match the Hub asset");
            (bool okPair, bytes memory pairRet) = STOCK_MIGRATION_MODULE.staticcall(abi.encodeWithSignature("swapPairFor(address)", tokens[i]));
            require(okPair && abi.decode(pairRet, (address)) != address(0), "stand-in has no StockMigrationModule swap pair");
            (bool okSup, bytes memory supRet) = AAVE_SPOKE.staticcall(abi.encodeWithSignature("getReserveSuppliedAssets(uint256)", ids[i]));
            require(okSup, "Spoke supplied read failed");
            uint256 supplied = abi.decode(supRet, (uint256));
            if (supplied != 0) console.log("  stand-in still supplied (wei):", tokens[i], supplied);
            total += supplied;
        }
    }

    /// @dev The operating timelock can only add a token the new module has never had, and only a vault pair whose
    ///      mToken() is that token. If the live module already lists it (3CP-740 executed), the pairs must match.
    function _checkMidasAdds() internal view {
        (address[] memory tokens, address[] memory deposits, address[] memory redemptions) = _midasAddedArgs();
        for (uint256 i = 0; i < tokens.length; ++i) {
            require(!MidasModule(NEW_MIDAS).everConfigured(tokens[i]), "new Midas already has an added token");
            (address d0, address r0) = MidasModule(OLD_MIDAS).vaults(tokens[i]);
            require(d0 == address(0) || (d0 == deposits[i] && r0 == redemptions[i]), "live Midas lists the added token with other vaults");
        }
    }

    function _assertOptimismEndState() internal view {
        EtherFiDataProvider dp = EtherFiDataProvider(OP_DATA_PROVIDER);
        LendGateway gw = LendGateway(OP_LEND_GATEWAY);
        ICashModule cash = ICashModule(CASH_MODULE);

        require(_impl(OP_DATA_PROVIDER) == OP_DP_IMPL, "data provider not on the new impl");
        require(_impl(OP_LEND_GATEWAY) == NEW_GW_IMPL, "lend gateway not on the new impl");
        require(_impl(OP_LIQUIFIER) == NEW_LIQUIFIER_IMPL, "liquifier not on the new impl");
        require(CashModuleCore(CASH_MODULE).getCashModuleSetters() == NEW_SETTERS, "CashModule not on the new setters");

        require(dp.isWhitelistedModule(NEW_FRAX) && dp.isDefaultModule(NEW_FRAX), "new Frax not whitelisted and default");
        require(dp.isWhitelistedModule(NEW_MIDAS) && dp.isDefaultModule(NEW_MIDAS), "new Midas not whitelisted and default");
        require(dp.getWhitelistedModules().length == whitelistedBefore + 2, "whitelist changed by more than the new modules");
        require(dp.getDefaultModules().length == defaultsBefore + 2, "default set changed by more than the new modules");
        require(dp.isDefaultModule(OLD_FRAX) && dp.isDefaultModule(OLD_MIDAS), "an old module was disabled");

        require(gw.isDriver(NEW_FRAX) && gw.isDriver(NEW_MIDAS), "new modules are not gateway drivers");
        require(gw.isDriver(OLD_FRAX) && gw.isDriver(OLD_MIDAS) && gw.isDriver(OP_LIQUIFIER), "an existing driver was revoked");
        require(address(gw.spoke()) == AAVE_SPOKE, "gateway spoke changed across the upgrade");

        require(!_isRequester(NEW_FRAX), "new Frax became a withdraw requester; its async exit is unusable");
        require(!_isRequester(NEW_MIDAS), "new Midas became a withdraw requester; the live one is not");
        require(cash.getWhitelistedModulesCanRequestWithdraw().length == requestersBefore, "withdraw requesters changed");

        (address[] memory tokens,,) = _midasArgs();
        for (uint256 i = 0; i < tokens.length; ++i) {
            (address d1, address r1) = MidasModule(NEW_MIDAS).vaults(tokens[i]);
            (address d0, address r0) = MidasModule(OLD_MIDAS).vaults(tokens[i]);
            require(d1 == d0 && r1 == r0, "new Midas vaults differ from the live module");
            require(MidasModule(NEW_MIDAS).everConfigured(tokens[i]), "new Midas token not marked configured");
        }
        (address[] memory added, address[] memory addedDeposits, address[] memory addedRedemptions) = _midasAddedArgs();
        for (uint256 i = 0; i < added.length; ++i) {
            (address d1, address r1) = MidasModule(NEW_MIDAS).vaults(added[i]);
            require(d1 == addedDeposits[i] && r1 == addedRedemptions[i], "new Midas is missing an added vault");
            (address d0, address r0) = MidasModule(OLD_MIDAS).vaults(added[i]);
            require(d0 == address(0) || (d0 == d1 && r0 == r1), "added vault differs from the live module");
        }
        FraxModule f = FraxModule(NEW_FRAX);
        require(f.fraxusd() == FRAXUSD && f.custodian() == FRAX_CUSTODIAN && f.remoteHop() == FRAX_REMOTE_HOP, "new Frax args differ");
        require(cash.getWithdrawalDelayForModule(NEW_FRAX) == cash.getWithdrawalDelayForModule(OLD_FRAX), "new Frax withdrawal delay differs");
        require(cash.getWithdrawalDelayForModule(NEW_MIDAS) == cash.getWithdrawalDelayForModule(OLD_MIDAS), "new Midas withdrawal delay differs");

        _logParity("whitelisted module", dp.isWhitelistedModule(OLD_FRAX), dp.isWhitelistedModule(NEW_FRAX), dp.isWhitelistedModule(OLD_MIDAS), dp.isWhitelistedModule(NEW_MIDAS));
        _logParity("default module", dp.isDefaultModule(OLD_FRAX), dp.isDefaultModule(NEW_FRAX), dp.isDefaultModule(OLD_MIDAS), dp.isDefaultModule(NEW_MIDAS));
        _logParity("LendGateway driver", gw.isDriver(OLD_FRAX), gw.isDriver(NEW_FRAX), gw.isDriver(OLD_MIDAS), gw.isDriver(NEW_MIDAS));
        _logParity("withdraw requester", _isRequester(OLD_FRAX), _isRequester(NEW_FRAX), _isRequester(OLD_MIDAS), _isRequester(NEW_MIDAS));
        console.log("  withdrawal delay (s), Frax live/new:", cash.getWithdrawalDelayForModule(OLD_FRAX), cash.getWithdrawalDelayForModule(NEW_FRAX));
        console.log("  withdrawal delay (s), Midas live/new:", cash.getWithdrawalDelayForModule(OLD_MIDAS), cash.getWithdrawalDelayForModule(NEW_MIDAS));
        for (uint256 i = 0; i < tokens.length; ++i) _logMidasParity(tokens[i]);
        for (uint256 i = 0; i < added.length; ++i) _logMidasParity(added[i]);

        require(RoleRegistry(OP_ROLE_REGISTRY).owner() == UPGRADE_TIMELOCK, "cash RoleRegistry owner changed");
    }

    /// @dev Checks the re-gates on the upgraded contracts, then restores what it changed
    function _probeOptimismBehaviour() internal {
        LendGateway gw = LendGateway(OP_LEND_GATEWAY);
        address probe = address(0xD71BE5);

        // I-03: authorizing a driver needs the RoleRegistry owner, ADMIN_TIMELOCK_ROLE can still revoke
        vm.prank(OPERATING_TIMELOCK);
        vm.expectRevert(UpgradeableProxy.OnlyRoleRegistryOwner.selector);
        gw.setDriver(probe, true);
        vm.prank(UPGRADE_TIMELOCK);
        gw.setDriver(probe, true);
        vm.prank(OPERATING_TIMELOCK);
        gw.setDriver(probe, false);
        require(!gw.isDriver(probe), "driver probe left authorized");

        // COR-1792: the gateway only pays the safe, a settlement dispatcher or (borrow) the DebtManager
        ICashModule cash = ICashModule(CASH_MODULE);
        require(!cash.isAllowedLendRecipient(probe, true), "an arbitrary address is an allowed lend recipient");
        require(cash.isAllowedLendRecipient(DEBT_MANAGER, true) && !cash.isAllowedLendRecipient(DEBT_MANAGER, false), "DebtManager recipient rule wrong");

        // L-01: re-registering a configured Midas token needs the RoleRegistry owner, removal does not reopen it
        (address[] memory tokens, address[] memory deposits, address[] memory redemptions) = _midasArgs();
        address[] memory one = new address[](1);
        one[0] = tokens[0];
        address[] memory d = new address[](1);
        d[0] = deposits[0];
        address[] memory r = new address[](1);
        r[0] = redemptions[0];
        vm.prank(OPERATING_TIMELOCK);
        vm.expectRevert(MidasModule.Unauthorized.selector);
        MidasModule(NEW_MIDAS).addMidasVaults(one, d, r);
    }

    /// @dev Deploys on the fork whatever the real deploy has not placed yet, then checks code against this source tree
    function _ensureOptimismContracts() internal {
        if (LEND_RESERVE_LIB.code.length == 0 || NEW_FRAX.code.length == 0) {
            console.log("WARNING: Optimism contracts not all deployed on-chain yet; deploying the missing ones on the fork only");
        }
        address deployer = DEPLOYER.getDeployers()[0];
        vm.startPrank(deployer);
        _create3(LIB_SALT, vm.getCode("LendReserveLib.sol:LendReserveLib"), "");
        _create3(OP_DP_IMPL_SALT, type(EtherFiDataProvider).creationCode, "");
        _create3(SETTERS_SALT, type(CashModuleSetters).creationCode, abi.encode(OP_DATA_PROVIDER));
        _create3(GW_IMPL_SALT, type(LendGateway).creationCode, abi.encode(OP_DATA_PROVIDER, AAVE_SPOKE));
        _create3(LIQUIFIER_IMPL_SALT, type(LiquidUSDLiquifierOPModule).creationCode, abi.encode(DEBT_MANAGER, OP_DATA_PROVIDER));
        _create3(FRAX_SALT, type(FraxModule).creationCode, abi.encode(OP_DATA_PROVIDER, FRAXUSD, FRAX_CUSTODIAN, FRAX_REMOTE_HOP));
        (address[] memory tokens, address[] memory deposits, address[] memory redemptions) = _midasArgs();
        _create3(MIDAS_SALT, type(MidasModule).creationCode, abi.encode(OP_DATA_PROVIDER, tokens, deposits, redemptions));
        vm.stopPrank();

        require(_predictAddress(LIB_SALT) == LEND_RESERVE_LIB && _predictAddress(GW_IMPL_SALT) == NEW_GW_IMPL, "salt pins moved");
        require(_codeContainsAddress(NEW_GW_IMPL, LEND_RESERVE_LIB), "LendGateway impl is not linked to the pinned LendReserveLib: pass --libraries");
        requireCodeMatchAllowingAddressEmbeds("EtherFiDataProviderImpl", OP_DP_IMPL, address(new EtherFiDataProvider()));
        requireCodeMatchAllowingAddressEmbeds("CashModuleSetters", NEW_SETTERS, address(new CashModuleSetters(OP_DATA_PROVIDER)));
        requireCodeMatchAllowingAddressEmbeds("LendGatewayImpl", NEW_GW_IMPL, address(new LendGateway(OP_DATA_PROVIDER, AAVE_SPOKE)));
        requireCodeMatchAllowingAddressEmbeds("LiquidUSDLiquifierOPImpl", NEW_LIQUIFIER_IMPL, address(new LiquidUSDLiquifierOPModule(DEBT_MANAGER, OP_DATA_PROVIDER)));
        requireExactCodeMatch("FraxModule", NEW_FRAX, address(new FraxModule(OP_DATA_PROVIDER, FRAXUSD, FRAX_CUSTODIAN, FRAX_REMOTE_HOP)));
        requireExactCodeMatch("MidasModule", NEW_MIDAS, address(new MidasModule(OP_DATA_PROVIDER, tokens, deposits, redemptions)));
    }

    function _logParity(string memory what, bool oldFrax, bool newFrax, bool oldMidas, bool newMidas) internal pure {
        console.log(string.concat("  ", what, ": Frax live/new ", oldFrax ? "true" : "false", "/", newFrax ? "true" : "false", ", Midas live/new ", string.concat(oldMidas ? "true" : "false", "/", newMidas ? "true" : "false")));
    }

    function _logMidasParity(address token) internal view {
        (address d0, address r0) = MidasModule(OLD_MIDAS).vaults(token);
        (address d1, address r1) = MidasModule(NEW_MIDAS).vaults(token);
        console.log("  Midas token", token);
        console.log("    live deposit/redemption:", d0, r0);
        console.log("    new  deposit/redemption:", d1, r1);
    }

    function _isRequester(address module) internal view returns (bool) {
        address[] memory list = ICashModule(CASH_MODULE).getWhitelistedModulesCanRequestWithdraw();
        for (uint256 i = 0; i < list.length; ++i) {
            if (list[i] == module) return true;
        }
        return false;
    }

    // ═══════════════════════════════ Ethereum ═══════════════════════════════

    function _runEthereum() internal {
        RoleRegistry registry = RoleRegistry(ETH_ROLE_REGISTRY);
        EtherFiDataProvider dp = EtherFiDataProvider(ETH_DATA_PROVIDER);

        _checkTimelock(UPGRADE_TIMELOCK, UPGRADE_DELAY);
        _requireProposerExecutor(UPGRADE_TIMELOCK, GOVERNANCE_SAFE);
        require(registry.owner() == UPGRADE_TIMELOCK, "trading RoleRegistry owner is not the upgrade timelock");
        require(_impl(ETH_DATA_PROVIDER) == OLD_ETH_DP_IMPL, "trading data provider not on the expected live impl");
        require(dp.isDefaultModule(OLD_DEPOSIT_MODULE), "old deposit module is not a default module");

        _ensureEthereumContracts();
        require(!dp.isWhitelistedModule(NEW_DEPOSIT_MODULE), "new deposit module already whitelisted");

        address[] memory mods = new address[](1);
        mods[0] = NEW_DEPOSIT_MODULE;
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        targets.push(ETH_DATA_PROVIDER);
        payloads.push(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (ETH_DP_IMPL, "")));
        targets.push(ETH_DATA_PROVIDER);
        payloads.push(abi.encodeCall(EtherFiDataProvider.configureDefaultModules, (mods, yes)));

        TimelockController tl = TimelockController(payable(UPGRADE_TIMELOCK));
        bytes32 id = tl.hashOperationBatch(targets, new uint256[](targets.length), payloads, TL_PREDECESSOR, TL_SALT_ETH_UPGRADE);
        require(!tl.isOperation(id), "operation already scheduled");
        (string memory schedulePath, string memory executePath) = _writeBundles(GOVERNANCE_SAFE, UPGRADE_TIMELOCK, targets, payloads, UPGRADE_DELAY, TL_SALT_ETH_UPGRADE, "eth-upgrade");

        _expectRevert(GOVERNANCE_SAFE, ETH_DATA_PROVIDER, payloads[0], "governance Safe upgraded the trading data provider directly");

        console.log("=== Simulating schedule (governance Safe) ===");
        executeGnosisTransactionBundle(schedulePath);
        require(tl.isOperationPending(id) && !tl.isOperationReady(id), "operation not pending after schedule");
        vm.warp(block.timestamp + OPERATING_DELAY + 1);
        _expectRevert(GOVERNANCE_SAFE, UPGRADE_TIMELOCK, _executeData(targets, payloads, TL_SALT_ETH_UPGRADE), "executeBatch succeeded after only 8 hours");
        vm.warp(block.timestamp + UPGRADE_DELAY);
        require(tl.isOperationReady(id), "operation not ready after 2 days");
        _replayBundles("BETWEEN_BUNDLES");

        whitelistedBefore = dp.getWhitelistedModules().length;
        defaultsBefore = dp.getDefaultModules().length;

        console.log("=== Simulating execute (governance Safe) ===");
        executeGnosisTransactionBundle(executePath);
        require(tl.isOperationDone(id), "operation not done after execute");

        require(_impl(ETH_DATA_PROVIDER) == ETH_DP_IMPL, "trading data provider not on the new impl");
        require(dp.isWhitelistedModule(NEW_DEPOSIT_MODULE) && dp.isDefaultModule(NEW_DEPOSIT_MODULE), "new deposit module not whitelisted and default");
        require(dp.getWhitelistedModules().length == whitelistedBefore + 1, "whitelist changed by more than the new module");
        require(dp.getDefaultModules().length == defaultsBefore + 1, "default set changed by more than the new module");
        require(dp.isDefaultModule(OLD_DEPOSIT_MODULE), "old deposit module was disabled");
        require(address(TradingSafeLiquidDepositModule(NEW_DEPOSIT_MODULE).liquidAssetToTeller(LIQUID_BTC)) == LIQUID_BTC_TELLER, "new deposit module teller differs");
        require(registry.owner() == UPGRADE_TIMELOCK, "trading RoleRegistry owner changed");

        console.log("");
        console.log("  [OK] trading EtherFiDataProvider upgraded to", ETH_DP_IMPL);
        console.log("  [OK] new TradingSafeLiquidDepositModule enabled next to the live one:", NEW_DEPOSIT_MODULE);
        console.log("2-day operation id:");
        console.logBytes32(id);
    }

    function _ensureEthereumContracts() internal {
        if (NEW_DEPOSIT_MODULE.code.length == 0 || ETH_DP_IMPL.code.length == 0) {
            console.log("WARNING: Ethereum contracts not all deployed on-chain yet; deploying the missing ones on the fork only");
        }
        (address[] memory assets, address[] memory tellers) = _depositArgs();
        vm.startPrank(DEPLOYER.getDeployers()[0]);
        _create3(ETH_DP_IMPL_SALT, type(EtherFiDataProvider).creationCode, "");
        _create3(DEPOSIT_SALT, type(TradingSafeLiquidDepositModule).creationCode, abi.encode(assets, tellers, ETH_DATA_PROVIDER));
        vm.stopPrank();
        require(_predictAddress(DEPOSIT_SALT) == NEW_DEPOSIT_MODULE && _predictAddress(ETH_DP_IMPL_SALT) == ETH_DP_IMPL, "salt pins moved");
        requireCodeMatchAllowingAddressEmbeds("TradingEtherFiDataProviderImpl", ETH_DP_IMPL, address(new EtherFiDataProvider()));
        requireExactCodeMatch("TradingSafeLiquidDepositModule", NEW_DEPOSIT_MODULE, address(new TradingSafeLiquidDepositModule(assets, tellers, ETH_DATA_PROVIDER)));
    }

    // ═══════════════════════════════ shared ═══════════════════════════════

    function _impl(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPL_SLOT))));
    }

    function _replayBundles(string memory envKey) internal {
        string[] memory entries = vm.envOr(envKey, ",", new string[](0));
        for (uint256 i = 0; i < entries.length; ++i) {
            if (isEqualString(entries[i], "WARP")) {
                vm.warp(block.timestamp + UPGRADE_DELAY + 1);
                console.log(envKey, ": warped 2 days");
                continue;
            }
            require(vm.parseJsonUint(vm.readFile(entries[i]), ".chainId") == block.chainid, "replayed bundle is for another chain");
            executeGnosisTransactionBundle(entries[i]);
            console.log(envKey, "replayed:", entries[i]);
        }
    }

    function _checkTimelock(address timelock, uint256 delay) internal view {
        require(keccak256(timelock.code) == keccak256(type(EtherFiTimelock).runtimeCode), "timelock bytecode != local build");
        EtherFiTimelock tl = EtherFiTimelock(payable(timelock));
        require(tl.getMinDelay() == delay, "timelock: unexpected delay");
        require(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), timelock), "timelock is not its own admin");
    }

    function _requireProposerExecutor(address timelock, address safe) internal view {
        EtherFiTimelock tl = EtherFiTimelock(payable(timelock));
        require(tl.hasRole(tl.PROPOSER_ROLE(), safe) && tl.hasRole(tl.EXECUTOR_ROLE(), safe), "Safe is not a proposer and executor on the timelock");
    }

    function _scheduleData(address[] storage t, bytes[] storage p, uint256 delay, bytes32 salt) internal view returns (bytes memory) {
        return abi.encodeCall(TimelockController.scheduleBatch, (t, new uint256[](t.length), p, TL_PREDECESSOR, salt, delay));
    }

    function _executeData(address[] storage t, bytes[] storage p, bytes32 salt) internal view returns (bytes memory) {
        return abi.encodeCall(TimelockController.executeBatch, (t, new uint256[](t.length), p, TL_PREDECESSOR, salt));
    }

    function _writeBundles(address safe, address timelock, address[] storage t, bytes[] storage p, uint256 delay, bytes32 salt, string memory label) internal returns (string memory schedulePath, string memory executePath) {
        string memory prefix = string.concat("./output/RoleRegate-", label, "-", vm.toString(block.chainid), "-");
        schedulePath = string.concat(prefix, "schedule.json");
        executePath = string.concat(prefix, "execute.json");
        _writeBundle(schedulePath, safe, timelock, _scheduleData(t, p, delay, salt));
        _writeBundle(executePath, safe, timelock, _executeData(t, p, salt));
    }

    function _writeBundle(string memory path, address safe, address timelock, bytes memory data) internal {
        string memory header = _getGnosisHeader(vm.toString(block.chainid), addressToHex(safe));
        vm.writeFile(path, string.concat(header, _getGnosisTransaction(addressToHex(timelock), iToHex(data), "0", true)));
        console.log("Wrote", path);
    }

    function _expectRevert(address from, address to, bytes memory data, string memory err) internal {
        vm.prank(from);
        (bool ok,) = to.call(data);
        require(!ok, err);
    }
}

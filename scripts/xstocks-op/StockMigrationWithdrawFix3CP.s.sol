// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";

import { StockMigrationModule } from "../../src/migration/StockMigrationModule.sol";
import { LendGateway } from "../../src/modules/lend-gateway/LendGateway.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";

/**
 * @title StockMigrationWithdrawFix3CP
 * @notice Upgrades the Optimism StockMigrationModule proxy to the implementation from cash-v3 #376, which withdraws a
 *         safe's supplied stand-in to the safe instead of to the module. The re-gated LendGateway in #356 pays a
 *         withdrawal only to the safe or a settlement dispatcher, so this upgrade must execute before the #359
 *         governance batch upgrades the LendGateway. The new implementation also works with the live gateway.
 *
 *         One timelock, one Safe: the Upgrade Safe schedules, then 2 days later executes,
 *         `upgradeToAndCall(impl, "")` on the 2-day upgrade timelock (RoleRegistry owner, the only `onlyUpgrader`).
 *         Storage is unchanged: swap pairs, roles, seed and pause state carry over.
 *
 * Deploy the implementation (CREATE3 through the EtherFiDeployer, registered deployer dev-admin):
 *   forge script scripts/xstocks-op/StockMigrationWithdrawFix3CP.s.sol --sig "deploy()" --rpc-url $OPTIMISM_RPC --account dev-admin --broadcast --verify
 *
 * Write the two bundles to ./output and replay them on a fork (no broadcast). Rehearses the deploy when it has not
 * happened yet, then migrates the sample safes after the upgrade:
 *   forge script scripts/xstocks-op/StockMigrationWithdrawFix3CP.s.sol --rpc-url $OPTIMISM_RPC --sender 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E --no-isolate -vvv
 *   (--no-isolate: the replay pranks the Safe, which has code. MIGRATION_SAMPLE_SAFES overrides the sample safes
 *   with a comma-separated list; each is tried against every stand-in.)
 */
contract StockMigrationWithdrawFix3CP is EtherFiDeployerHelper, GnosisHelpers, Test {
    StockMigrationModule constant MODULE = StockMigrationModule(0x15A90D4548bEB6D0f7140c17497F632e329e14dD);
    address constant CURRENT_IMPL = 0xc68A24E4E5fB97C78a7Ea0d0d08B2650712D98fC;
    address constant DATA_PROVIDER = 0xDC515Cb479a64552c5A11a57109C314E40A1A778;
    LendGateway constant GATEWAY = LendGateway(0x01F8cDFb1694eA8fE4ED6c38a0fD78d1188E03F4);
    RoleRegistry constant REGISTRY = RoleRegistry(0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B);

    address constant UPGRADE_SAFE = 0xBAf0E1af05c5ab8Bb709d13e1B6DeDd53b492588;
    address constant UPGRADE_TIMELOCK = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434;
    uint256 constant UPGRADE_DELAY = 2 days;
    address constant REGISTERED_DEPLOYER = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;

    address constant IW_SPYX = 0xc1e636Aae7d6B46229FC2C362d562610519e8D7c;
    address constant IW_QQQX = 0x3c99d3a81b27583B2E26dbd387C10411f2763516;
    address constant IW_TBLLX = 0x5F8b2D2b97aD4d63188f44965778F6004D5bc387;

    string constant SALT_IMPL = "Prod.StockMigrationModule.WithdrawToSafeImpl";
    bytes32 constant SALT_UPGRADE = keccak256("Prod.StockMigrationModule.withdrawToSafeUpgrade");
    bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address impl;
    address keeper;
    address[] standIns;
    address[] wrappers;
    uint256[] seeds;
    address[] targets;
    bytes[] payloads;

    function deploy() external {
        require(block.chainid == 10, "Optimism only");
        vm.startBroadcast();
        impl = _create3(SALT_IMPL, type(StockMigrationModule).creationCode, abi.encode(DATA_PROVIDER));
        vm.stopBroadcast();
        _checkArgs();
        console.log("StockMigrationModule withdraw-to-safe implementation:", impl);
    }

    function run() external {
        require(block.chainid == 10, "Optimism only");
        _checkPreconditions();

        impl = _predictAddress(SALT_IMPL);
        if (impl.code.length == 0) {
            vm.prank(REGISTERED_DEPLOYER);
            require(DEPLOYER.deploy(getSalt(SALT_IMPL), abi.encodePacked(type(StockMigrationModule).creationCode, abi.encode(DATA_PROVIDER))) == impl, "CREATE3 mismatch");
            console.log("[REHEARSAL] implementation not deployed yet, deployed on the fork at", impl);
        }
        _checkImpl();
        console.log("implementation", impl);

        targets.push(address(MODULE));
        payloads.push(abi.encodeWithSignature("upgradeToAndCall(address,bytes)", impl, ""));

        string memory schedulePath = _write("upgrade-safe-schedule", _schedule());
        string memory executePath = _write("upgrade-safe-execute", _execute());
        console.log("upgrade operation id");
        console.logBytes32(EtherFiTimelock(payable(UPGRADE_TIMELOCK)).hashOperationBatch(targets, new uint256[](1), payloads, bytes32(0), SALT_UPGRADE));

        _snapshot();
        console.log("fork block", block.number);

        executeGnosisTransactionBundle(schedulePath);

        // The execute reverts until the delay has passed.
        vm.prank(UPGRADE_SAFE);
        (bool early,) = UPGRADE_TIMELOCK.call(_execute());
        assertFalse(early, "upgrade executed before the delay");

        vm.warp(block.timestamp + UPGRADE_DELAY);
        executeGnosisTransactionBundle(executePath);

        assertEq(_implOf(), impl, "implementation slot");
        _assertPreserved();
        uint256 migrated = _assertMigrations();
        console.log("All checks passed. Safes migrated on the fork:", migrated);
    }

    // ── Checks ─────────────────────────────────────────────────────────────────────

    function _checkPreconditions() internal view {
        require(_implOf() == CURRENT_IMPL, "proxy is not on the pre-fix implementation");
        require(address(MODULE.roleRegistry()) == address(REGISTRY), "role registry");
        require(REGISTRY.owner() == UPGRADE_TIMELOCK, "RoleRegistry owner is not the upgrade timelock");
        EtherFiTimelock tl = EtherFiTimelock(payable(UPGRADE_TIMELOCK));
        require(tl.getMinDelay() == UPGRADE_DELAY, "timelock delay");
        require(tl.hasRole(tl.PROPOSER_ROLE(), UPGRADE_SAFE) && tl.hasRole(tl.EXECUTOR_ROLE(), UPGRADE_SAFE), "Safe is not proposer and executor");
        require(address(MODULE.gateway()) == address(GATEWAY), "gateway");
        require(GATEWAY.isDriver(address(MODULE)), "module is not a gateway driver");
        require(!MODULE.paused(), "StockMigrationModule is paused");
    }

    /// @dev Same constructor argument as the live implementation
    function _checkArgs() internal view {
        require(address(StockMigrationModule(impl).etherFiDataProvider()) == DATA_PROVIDER, "data provider");
        require(address(StockMigrationModule(CURRENT_IMPL).etherFiDataProvider()) == DATA_PROVIDER, "live data provider");
    }

    /// @dev Constructor argument as above, and the same runtime code as a local build. Not usable under broadcast.
    function _checkImpl() internal {
        _checkArgs();
        address local = address(new StockMigrationModule(DATA_PROVIDER));
        require(keccak256(_blankSelf(impl.code, impl)) == keccak256(_blankSelf(local.code, local)), "deployed code != local build");
        console.log("implementation codehash");
        console.logBytes32(impl.codehash);
    }

    /// @dev Role registry, pause state, driver status, swap pairs and seed read the same as before the upgrade
    function _assertPreserved() internal view {
        assertEq(address(MODULE.roleRegistry()), address(REGISTRY), "role registry after");
        assertFalse(MODULE.paused(), "paused after");
        assertTrue(GATEWAY.isDriver(address(MODULE)), "driver after");
        for (uint256 i; i < standIns.length; ++i) {
            assertEq(MODULE.swapPairFor(standIns[i]), wrappers[i], "swap pair after");
            assertEq(IERC20(wrappers[i]).balanceOf(address(MODULE)), seeds[i], "seed after");
        }
    }

    /// @dev Migrates every sample safe that still has a stand-in supplied. The gateway withdraw must name the safe as
    ///      recipient, so the same call passes the #356 recipient check; the supplied stand-in becomes supplied
    ///      wrapper and the module collects exactly the stand-in that left the position.
    function _assertMigrations() internal returns (uint256 migrated) {
        address[] memory safes = _sampleSafes();
        bool[] memory covered = new bool[](standIns.length);
        for (uint256 s; s < safes.length; ++s) {
            for (uint256 i; i < standIns.length; ++i) {
                if (_migrateOne(safes[s], standIns[i], wrappers[i])) {
                    covered[i] = true;
                    ++migrated;
                }
            }
        }
        for (uint256 i; i < standIns.length; ++i) {
            require(covered[i], "no sample safe still supplies this stand-in; set MIGRATION_SAMPLE_SAFES");
        }
    }

    /// @dev Migrates one safe's stand-in and checks the result; false when the safe has none supplied
    function _migrateOne(address safe, address standIn, address wrapper) internal returns (bool) {
        uint256 supplied = GATEWAY.suppliedOf(safe, standIn);
        if (supplied == 0) return false;

        uint256 wrapperSupplied = GATEWAY.suppliedOf(safe, wrapper);
        uint256 collected = IERC20(standIn).balanceOf(address(MODULE));
        uint256 loose = IERC20(standIn).balanceOf(safe);

        vm.expectCall(address(GATEWAY), abi.encodeCall(GATEWAY.withdraw, (safe, standIn, supplied, safe)));
        vm.prank(keeper);
        (uint256 swappedSupplied, uint256 swappedLoose) = MODULE.migrate(safe, standIn);

        assertEq(swappedSupplied, supplied, "supplied swapped");
        assertEq(swappedLoose, loose, "loose swapped");
        assertApproxEqAbs(GATEWAY.suppliedOf(safe, standIn), 0, 1, "stand-in still supplied");
        assertApproxEqAbs(GATEWAY.suppliedOf(safe, wrapper), wrapperSupplied + supplied + loose, 2, "wrapper not supplied");
        assertApproxEqAbs(IERC20(standIn).balanceOf(address(MODULE)), collected + supplied + loose, 1, "stand-in not collected");
        assertEq(IERC20(standIn).balanceOf(safe), 0, "stand-in left in the safe");
        console.log("migrated", safe, standIn, supplied);
        return true;
    }

    // ── Live state ─────────────────────────────────────────────────────────────────

    function _snapshot() internal {
        keeper = REGISTRY.roleHolders(uint256(MODULE.ETHER_FI_WALLET_ROLE()))[0];
        standIns.push(IW_SPYX);
        standIns.push(IW_QQQX);
        standIns.push(IW_TBLLX);
        for (uint256 i; i < standIns.length; ++i) {
            address wrapper = MODULE.swapPairFor(standIns[i]);
            require(wrapper != address(0), "stand-in has no swap pair");
            wrappers.push(wrapper);
            seeds.push(IERC20(wrapper).balanceOf(address(MODULE)));
        }
    }

    /// @dev Two of the largest supplied positions per stand-in on 2026-12-07, with no pending withdrawal and no lend
    ///      opt-out. A safe migrated since is skipped; MIGRATION_SAMPLE_SAFES replaces the list.
    function _sampleSafes() internal view returns (address[] memory safes) {
        address[] memory none = new address[](0);
        safes = vm.envOr("MIGRATION_SAMPLE_SAFES", ",", none);
        if (safes.length != 0) return safes;
        safes = new address[](6);
        safes[0] = 0x217eE52Ad096D5e8b04D83993621020eA3ab1eE1; // iwSPYx
        safes[1] = 0x068aa75bA1955B2D69C63A8dE6Df4fEfFc406883; // iwSPYx
        safes[2] = 0x366DEb3f5845d219c351a8200fd2c77A3Ae08bD5; // iwQQQx
        safes[3] = 0x59186BF96CBb926213acbFE13D877E81fbcf4E26; // iwQQQx
        safes[4] = 0x40BFfD725c7f7a9C396fcBa09A689c307559BB04; // iwTBLLx
        safes[5] = 0x46879ed203aF5784133aDd0149FeaDeB00c6dd05; // iwTBLLx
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
        string memory path = string.concat("./output/StockMigrationWithdrawFix3CP-10-", step, ".json");
        vm.writeFile(path, json);
        console.log("Wrote", path);
        return path;
    }

    function _implOf() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(MODULE), IMPL_SLOT))));
    }

    /// @dev UUPSUpgradeable bakes `address(this)` into an implementation; blank it before comparing builds
    function _blankSelf(bytes memory code, address self) internal pure returns (bytes memory) {
        bytes20 needle = bytes20(self);
        for (uint256 i; i + 20 <= code.length; ++i) {
            bool hit = true;
            for (uint256 j; j < 20 && hit; ++j) {
                hit = code[i + j] == needle[j];
            }
            if (hit) {
                for (uint256 j; j < 20; ++j) {
                    code[i + j] = 0;
                }
                i += 19;
            }
        }
        return code;
    }
}

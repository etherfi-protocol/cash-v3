// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console } from "forge-std/console.sol";

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { SettlementGateConfig } from "../settlement-gate/SettlementGateConfig.sol";

/**
 * @title SettlementGateRolloutOP3CP
 * @author ether.fi
 * @notice Builds the two Safe bundles for steps 1 to 3 of the settlement gate rollout on
 *         Optimism, simulates them on the current fork through the real Safe, and asserts the
 *         step 4 end state. Nothing is broadcast.
 *
 *           Bundle 1 (day 0), three Safe calls:
 *             UPGRADE_TIMELOCK.scheduleBatch(step 1)     upgrade Reap, Rain, PIX, CardOrder (flag stays false)
 *             OPERATING_TIMELOCK.scheduleBatch(step 2)   allow USDC, USDT, EURC, ZCHF on all four (never USDT0)
 *             UPGRADE_TIMELOCK.scheduleBatch(step 3)     grant SETTLEMENT_DISPATCHER_TIMELOCK_ROLE to the
 *                                                        SettlementTimelock, flag on for Rain and Reap
 *
 *           Bundle 2 (>= 48h later), the three matching executeBatch calls in that order.
 *
 *         Bundle 2 must run as ONE Safe transaction (the Transaction Builder sends a multi-call
 *         bundle through MultiSendCallOnly as one transaction). Between the upgrade and the seed
 *         every refund transfer reverts, because the new allowlist starts empty, so step 1 must
 *         never execute on its own. The simulation runs bundle 2 that way and checks that it
 *         reverts before 48h.
 *
 *         Deploy the bridger from cash-settlement-bridging-go PR 61 before bundle 2 executes.
 *
 * Prerequisites:
 *   - the four impls are deployed (scripts/settlement-gate/DeploySettlementGateImpls.s.sol)
 *   - the SettlementTimelock is deployed (scripts/settlement-timelock/DeploySettlementTimelock.s.sol)
 *
 * Usage (no broadcast; writes ./output/SettlementGateRolloutOP3CP-10-*.json and simulates them):
 *   ENV=mainnet forge script scripts/gnosis-txs/SettlementGateRolloutOP3CP.s.sol --rpc-url $OPTIMISM_RPC -vvv
 *
 * Re-checking bundle 2 after bundle 1 has executed on chain:
 *   A rerun against the live chain refuses ("step 1 already scheduled"), by design. Instead,
 *   copy the day-0 JSON files out of ./output (the rerun overwrites them), then rerun on a fork
 *   pinned to a block before the bundle 1 transaction, with the same inputs:
 *     ENV=mainnet forge script scripts/gnosis-txs/SettlementGateRolloutOP3CP.s.sol \
 *       --fork-url $OPTIMISM_RPC --fork-block-number <a block before the bundle 1 tx> -vvv
 *   The outputs are deterministic, so the regenerated step2-execute JSON must match the day-0
 *   copy byte for byte (e.g. `cmp`). Sign bundle 2 only if it does.
 */
contract SettlementGateRolloutOP3CP is SettlementGateConfig {
    /// @notice Paths of the bundles written by the last `run()`
    string public schedulePath;
    string public executePath;

    function run() public {
        require(block.chainid == OPTIMISM_CHAIN_ID, "SettlementGateRollout: Optimism only");
        require(isEqualString(_env(), "mainnet"), "prod script: ENV must be mainnet (or unset)");

        _checkPreconditions();
        (schedulePath, executePath) = _writeBundles();
        _logOperationIds();
        _simulate();
    }

    /// @dev The deployment environment, from ENV. Virtual for script tests.
    function _env() internal view virtual returns (string memory) {
        return getEnv();
    }

    // ── Preconditions ─────────────────────────────────────────────────────────────

    function _checkPreconditions() internal {
        _requireGovernance();
        _requireSettlementTimelock();

        address[4] memory proxies = _proxies();
        address[4] memory impls = _expectedImpls();
        uint8[4] memory sponsors = _sponsors();
        for (uint256 i = 0; i < 4; i++) {
            _requireImplBuilt(impls[i], sponsors[i]);
            require(proxies[i].code.length > 0, "dispatcher proxy has no code");
            require(_implOf(proxies[i]) != impls[i], "dispatcher already upgraded - rollout already done?");
            require(address(uint160(uint256(vm.load(proxies[i], ROLE_REGISTRY_SLOT)))) == ROLE_REGISTRY, "dispatcher proxy bound to another RoleRegistry");
            require(SettlementDispatcherV2(payable(proxies[i])).binSponsor() == sponsors[i], "dispatcher proxy bin sponsor mismatch");
        }

        require(RoleRegistry(ROLE_REGISTRY).roleHolders(_settlementTimelockRole()).length == 0, "SETTLEMENT_DISPATCHER_TIMELOCK_ROLE already has holders");

        require(!TimelockController(payable(UPGRADE_TIMELOCK)).isOperation(_step1Id()), "step 1 already scheduled");
        require(!TimelockController(payable(OPERATING_TIMELOCK)).isOperation(_step2Id()), "step 2 already scheduled");
        require(!TimelockController(payable(UPGRADE_TIMELOCK)).isOperation(_step3Id()), "step 3 already scheduled");
    }

    // ── Bundles ───────────────────────────────────────────────────────────────────

    function _writeBundles() internal returns (string memory schedule, string memory execute) {
        (address[] memory t1, uint256[] memory v1, bytes[] memory p1) = _step1UpgradeBatch();
        (address[] memory t2, uint256[] memory v2, bytes[] memory p2) = _step2SeedBatch();
        (address[] memory t3, uint256[] memory v3, bytes[] memory p3) = _step3RoleBatch();
        string memory header = _getGnosisHeader(vm.toString(block.chainid), addressToHex(OPS_SAFE));

        string memory txs = header;
        txs = string.concat(txs, _scheduleBatchTx(UPGRADE_TIMELOCK, t1, v1, p1, STEP1_UPGRADE_SALT, UPGRADE_TIMELOCK_DELAY, false));
        txs = string.concat(txs, _scheduleBatchTx(OPERATING_TIMELOCK, t2, v2, p2, STEP2_SEED_SALT, OPERATING_TIMELOCK_DELAY, false));
        txs = string.concat(txs, _scheduleBatchTx(UPGRADE_TIMELOCK, t3, v3, p3, STEP3_ROLE_SALT, UPGRADE_TIMELOCK_DELAY, true));
        schedule = _writeBundle("SettlementGateRolloutOP3CP-10-step1-schedule", txs);

        txs = header;
        txs = string.concat(txs, _executeBatchTx(UPGRADE_TIMELOCK, t1, v1, p1, STEP1_UPGRADE_SALT, false));
        txs = string.concat(txs, _executeBatchTx(OPERATING_TIMELOCK, t2, v2, p2, STEP2_SEED_SALT, false));
        txs = string.concat(txs, _executeBatchTx(UPGRADE_TIMELOCK, t3, v3, p3, STEP3_ROLE_SALT, true));
        execute = _writeBundle("SettlementGateRolloutOP3CP-10-step2-execute", txs);

        console.log("Wrote", schedule);
        console.log("Wrote", execute);
    }

    function _logOperationIds() internal pure {
        console.log("Step 1 operation id (upgrade timelock):");
        console.logBytes32(_step1Id());
        console.log("Step 2 operation id (operating timelock):");
        console.logBytes32(_step2Id());
        console.log("Step 3 operation id (upgrade timelock):");
        console.logBytes32(_step3Id());
    }

    // ── Fork simulation ───────────────────────────────────────────────────────────

    function _simulate() internal {
        address[] memory tokens = new address[](3);
        tokens[0] = USDC;
        tokens[1] = USDT;
        tokens[2] = USDT0;
        address[4] memory proxies = _proxies();
        address[3][4] memory recipientsBefore;
        for (uint256 d = 0; d < 4; d++) {
            for (uint256 i = 0; i < 3; i++) {
                recipientsBefore[d][i] = SettlementDispatcherV2(payable(proxies[d])).getSettlementRecipient(tokens[i]);
            }
        }

        console.log("");
        console.log("=== Bundle 1: schedule steps 1 to 3 ===");
        _execBundleAsSafe(schedulePath);
        require(TimelockController(payable(UPGRADE_TIMELOCK)).isOperationPending(_step1Id()), "SIM FAILED: step 1 not scheduled");
        require(TimelockController(payable(OPERATING_TIMELOCK)).isOperationPending(_step2Id()), "SIM FAILED: step 2 not scheduled");
        require(TimelockController(payable(UPGRADE_TIMELOCK)).isOperationPending(_step3Id()), "SIM FAILED: step 3 not scheduled");
        require(_implOf(RAIN_PROXY) != EXPECTED_RAIN_IMPL, "SIM FAILED: nothing may apply before execute");

        console.log("=== Bundle 2 before 48h must revert ===");
        vm.warp(block.timestamp + OPERATING_TIMELOCK_DELAY + 1);
        require(_bundleReverts(executePath), "SIM FAILED: bundle 2 executed before the 48h delay");

        console.log("=== Warp 48h, bundle 2: execute steps 1 to 3 in one Safe transaction ===");
        vm.warp(block.timestamp + UPGRADE_TIMELOCK_DELAY);
        _execBundleAsSafe(executePath);

        console.log("=== Step 4 asserts ===");
        _assertStep4();
        for (uint256 d = 0; d < 4; d++) {
            for (uint256 i = 0; i < 3; i++) {
                require(SettlementDispatcherV2(payable(proxies[d])).getSettlementRecipient(tokens[i]) == recipientsBefore[d][i], "SIM FAILED: settlement recipient changed");
            }
        }
        console.log("  [OK] four dispatchers on the pinned impls, bin sponsors and settlement recipients unchanged");
        console.log("  [OK] USDC, USDT, EURC, ZCHF allowed for refund transfers on all four; USDT0 not allowed");
        console.log("  [OK] flag true on Rain and Reap, false on PIX and CardOrder");
        console.log("  [OK] SETTLEMENT_DISPATCHER_TIMELOCK_ROLE held only by the SettlementTimelock:", SETTLEMENT_TIMELOCK);
        console.log("  [OK] RoleRegistry owner unchanged:", RoleRegistry(ROLE_REGISTRY).owner());
        console.log("SettlementGateRolloutOP3CP simulation passed.");
    }
}

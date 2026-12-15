// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console } from "forge-std/console.sol";

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { SettlementGateConfig } from "../settlement-gate/SettlementGateConfig.sol";

/**
 * @title SettlementCutoverOP3CP
 * @author ether.fi
 * @notice Step 5 of the settlement gate rollout, the Credit Coop cutover: one SettlementTimelock
 *         operation that, on Rain and Reap,
 *
 *           1. removes USDC and USDT from the refund transfer allowlist, and
 *           2. sets the settlement recipient of USDC and USDT to the Credit Coop Spigot.
 *
 *         EURC and ZCHF stay allowed. USDT0 was never allowed (step 2 does not seed it) and its
 *         settlement recipient is not touched. PIX and CardOrder are not touched. The Credit Coop
 *         guarantee starts when this operation executes, 48h after it is scheduled.
 *
 *         Writes two Safe bundles (Safe -> SETTLEMENT_TIMELOCK.scheduleBatch, then executeBatch
 *         after 48h) and an operation file, prints the operation id that Credit Coop needs to
 *         cancel, and simulates on the current fork: schedule, an early execute that must revert,
 *         a cancel by the Credit Coop canceller (rolled back), then execute after 48h and the end
 *         state. Nothing is broadcast.
 *
 * Spigot: pinned as CREDIT_COOP_SPIGOT in SettlementGateConfig.sol and changed only through a
 *         reviewed commit. The script refuses to run while the pinned address is zero.
 *
 * Env:
 *   SETTLEMENT_TIMELOCK_CANCELLER  required: Credit Coop's canceller; must hold only the canceller role
 *   CREDIT_COOP_SPIGOT             optional: the Spigot address Credit Coop gave you; the script
 *                                  refuses to run if it differs from the pinned Spigot
 *
 * Prerequisite: steps 1 to 4 have executed (SettlementGateRolloutOP3CP.s.sol).
 *
 * Usage (no broadcast; writes ./output/SettlementCutoverOP3CP-10-*.json):
 *   ENV=mainnet SETTLEMENT_TIMELOCK_CANCELLER=<address> [CREDIT_COOP_SPIGOT=<address>] \
 *     forge script scripts/gnosis-txs/SettlementCutoverOP3CP.s.sol --rpc-url $OPTIMISM_RPC -vvv
 *
 * Re-checking the execute bundle after the schedule bundle has executed on chain:
 *   A rerun against the live chain refuses ("cutover operation already scheduled or done"), by
 *   design. Instead, copy the day-0 JSON files out of ./output (the rerun overwrites them), then
 *   rerun on a fork pinned to a block before the schedule transaction, with the same inputs:
 *     ENV=mainnet SETTLEMENT_TIMELOCK_CANCELLER=<address> [CREDIT_COOP_SPIGOT=<address>] \
 *       forge script scripts/gnosis-txs/SettlementCutoverOP3CP.s.sol \
 *       --fork-url $OPTIMISM_RPC --fork-block-number <a block before the schedule tx> -vvv
 *   The outputs are deterministic, so the printed operation id must equal the day-0 id, and the
 *   regenerated step2-execute JSON and operation JSON must match the day-0 copies byte for byte
 *   (e.g. `cmp`). Sign the execute bundle only if they do.
 */
contract SettlementCutoverOP3CP is SettlementGateConfig {
    /// @dev Specific to the cutover so its operation id is unique; a cancelled id can be scheduled again
    bytes32 internal constant CUTOVER_SALT = keccak256("SettlementGate.Optimism.Step5.CreditCoopCutover.v1");

    address internal spigot;
    address internal canceller;
    address[] internal cutoverTokens;
    address[] internal targets;
    bytes[] internal payloads;

    /// @notice Outputs of the last `run()`
    string public schedulePath;
    string public executePath;
    string public operationPath;
    bytes32 public operationId;

    function run() public {
        require(block.chainid == OPTIMISM_CHAIN_ID, "SettlementCutover: Optimism only");
        require(isEqualString(_env(), "mainnet"), "prod script: ENV must be mainnet (or unset)");

        _loadInputs();
        _checkPreconditions();
        _buildBatch();
        _writeOutputs();
        _simulate();
    }

    // ── Inputs ────────────────────────────────────────────────────────────────────

    /// @dev The deployment environment, from ENV. Virtual for script tests.
    function _env() internal view virtual returns (string memory) {
        return getEnv();
    }

    /// @dev The pinned Spigot. Virtual for script tests.
    function _pinnedSpigot() internal view virtual returns (address) {
        return CREDIT_COOP_SPIGOT;
    }

    /// @dev CREDIT_COOP_SPIGOT from the env, zero when unset. Virtual for script tests.
    function _spigotInput() internal view virtual returns (address) {
        return vm.envOr("CREDIT_COOP_SPIGOT", address(0));
    }

    /// @dev SETTLEMENT_TIMELOCK_CANCELLER. Virtual for script tests.
    function _cancellerInput() internal view virtual returns (address) {
        return vm.envOr("SETTLEMENT_TIMELOCK_CANCELLER", address(0));
    }

    function _loadInputs() internal {
        delete cutoverTokens;
        cutoverTokens.push(USDC);
        cutoverTokens.push(USDT);

        spigot = _pinnedSpigot();
        require(spigot != address(0), "CREDIT_COOP_SPIGOT is not pinned in SettlementGateConfig");
        address spigotInput = _spigotInput();
        require(spigotInput == address(0) || spigotInput == spigot, "CREDIT_COOP_SPIGOT env differs from the pinned Spigot");
        canceller = _cancellerInput();
        require(canceller != address(0), "SETTLEMENT_TIMELOCK_CANCELLER is unset or zero");
    }

    // ── Preconditions ─────────────────────────────────────────────────────────────

    function _checkPreconditions() internal view {
        _requireGovernance();
        _requireSettlementTimelock();
        _assertStep4();

        // The canceller can cancel this operation and nothing more
        TimelockController stl = TimelockController(payable(SETTLEMENT_TIMELOCK));
        require(canceller != OPS_SAFE, "canceller must not be the admin Safe");
        require(stl.hasRole(stl.CANCELLER_ROLE(), canceller), "canceller lacks CANCELLER_ROLE on the SettlementTimelock");
        require(!stl.hasRole(stl.PROPOSER_ROLE(), canceller), "canceller must not be a proposer");
        require(!stl.hasRole(stl.EXECUTOR_ROLE(), canceller), "canceller must not be an executor");
        require(!stl.hasRole(stl.DEFAULT_ADMIN_ROLE(), canceller), "canceller must not be an admin");

        // The Spigot is a deployed contract and not one of ours or the canceller
        require(spigot.code.length > 0, "CREDIT_COOP_SPIGOT has no code on this chain");
        require(spigot != canceller, "Spigot must not be the canceller");
        require(spigot != OPS_SAFE && spigot != UPGRADE_TIMELOCK && spigot != OPERATING_TIMELOCK && spigot != SETTLEMENT_TIMELOCK, "Spigot must not be a governance address");
        address[4] memory proxies = _proxies();
        for (uint256 i = 0; i < 4; i++) {
            require(spigot != proxies[i], "Spigot must not be a settlement dispatcher");
        }

        // Not applied yet
        for (uint256 i = 0; i < cutoverTokens.length; i++) {
            require(SettlementDispatcherV2(payable(RAIN_PROXY)).isRefundTransferAllowed(cutoverTokens[i]), "a cutover token is already off Rain's allowlist - cutover already done?");
            require(SettlementDispatcherV2(payable(REAP_PROXY)).isRefundTransferAllowed(cutoverTokens[i]), "a cutover token is already off Reap's allowlist - cutover already done?");
        }
    }

    // ── Batch ─────────────────────────────────────────────────────────────────────

    function _buildBatch() internal {
        address[] memory tokens = cutoverTokens;
        bool[] memory notAllowed = new bool[](tokens.length);
        address[] memory recipients = new address[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            recipients[i] = spigot;
        }

        delete targets;
        delete payloads;
        targets.push(RAIN_PROXY);
        payloads.push(abi.encodeCall(SettlementDispatcherV2.setRefundTransferAllowed, (tokens, notAllowed)));
        targets.push(REAP_PROXY);
        payloads.push(abi.encodeCall(SettlementDispatcherV2.setRefundTransferAllowed, (tokens, notAllowed)));
        targets.push(RAIN_PROXY);
        payloads.push(abi.encodeCall(SettlementDispatcherV2.setSettlementRecipients, (tokens, recipients)));
        targets.push(REAP_PROXY);
        payloads.push(abi.encodeCall(SettlementDispatcherV2.setSettlementRecipients, (tokens, recipients)));

        operationId = _hashBatch(targets, _values(), payloads, CUTOVER_SALT);
        require(operationId == TimelockController(payable(SETTLEMENT_TIMELOCK)).hashOperationBatch(targets, _values(), payloads, NO_PREDECESSOR, CUTOVER_SALT), "operation id mismatch");
        require(!TimelockController(payable(SETTLEMENT_TIMELOCK)).isOperation(operationId), "cutover operation already scheduled or done");
    }

    function _values() internal view returns (uint256[] memory) {
        return new uint256[](targets.length);
    }

    // ── Outputs ───────────────────────────────────────────────────────────────────

    function _writeOutputs() internal {
        string memory name = "SettlementCutoverOP3CP-10";
        string memory header = _getGnosisHeader(vm.toString(block.chainid), addressToHex(OPS_SAFE));
        schedulePath = _writeBundle(string.concat(name, "-step1-schedule"), string.concat(header, _scheduleBatchTx(SETTLEMENT_TIMELOCK, targets, _values(), payloads, CUTOVER_SALT, SETTLEMENT_TIMELOCK_DELAY, true)));
        executePath = _writeBundle(string.concat(name, "-step2-execute"), string.concat(header, _executeBatchTx(SETTLEMENT_TIMELOCK, targets, _values(), payloads, CUTOVER_SALT, true)));

        // What Credit Coop needs to check and cancel the operation
        string memory o = "cutover";
        vm.serializeAddress(o, "timelock", SETTLEMENT_TIMELOCK);
        vm.serializeBytes32(o, "operationId", operationId);
        vm.serializeBytes(o, "cancelCalldata", abi.encodeCall(TimelockController.cancel, (operationId)));
        vm.serializeAddress(o, "canceller", canceller);
        vm.serializeAddress(o, "spigot", spigot);
        vm.serializeAddress(o, "tokens", cutoverTokens);
        vm.serializeAddress(o, "targets", targets);
        vm.serializeBytes(o, "payloads", payloads);
        vm.serializeBytes32(o, "predecessor", NO_PREDECESSOR);
        vm.serializeBytes32(o, "salt", CUTOVER_SALT);
        string memory json = vm.serializeUint(o, "delaySeconds", SETTLEMENT_TIMELOCK_DELAY);
        vm.createDir(_outputDir(), true);
        operationPath = string.concat(_outputDir(), "/", name, "-operation.json");
        vm.writeJson(json, operationPath);

        console.log("Wrote", schedulePath);
        console.log("Wrote", executePath);
        console.log("Wrote", operationPath);
        console.log("");
        console.log("Tokens removed and settled to the Spigot: USDC, USDT");
        console.log("Spigot:", spigot);
        console.log("Credit Coop canceller:", canceller);
        console.log("SettlementTimelock:", SETTLEMENT_TIMELOCK);
        console.log("Cutover operation id (Credit Coop cancels with SettlementTimelock.cancel(id)):");
        console.logBytes32(operationId);
    }

    // ── Fork simulation ───────────────────────────────────────────────────────────

    function _simulate() internal {
        TimelockController stl = TimelockController(payable(SETTLEMENT_TIMELOCK));
        address[2] memory usdt0RecipientsBefore = [SettlementDispatcherV2(payable(RAIN_PROXY)).getSettlementRecipient(USDT0), SettlementDispatcherV2(payable(REAP_PROXY)).getSettlementRecipient(USDT0)];

        console.log("");
        console.log("=== Schedule the cutover on the SettlementTimelock ===");
        _execBundleAsSafe(schedulePath);
        require(stl.isOperationPending(operationId), "SIM FAILED: cutover not scheduled");
        require(stl.getTimestamp(operationId) == block.timestamp + SETTLEMENT_TIMELOCK_DELAY, "SIM FAILED: unexpected ready time");

        console.log("=== Execute before 48h must revert ===");
        vm.warp(block.timestamp + SETTLEMENT_TIMELOCK_DELAY - 1);
        require(_bundleReverts(executePath), "SIM FAILED: cutover executed before the 48h delay");

        console.log("=== The Credit Coop canceller can cancel (rolled back) ===");
        uint256 snapshot = vm.snapshotState();
        vm.prank(canceller);
        stl.cancel(operationId);
        require(!stl.isOperation(operationId), "SIM FAILED: cancel did not remove the operation");
        vm.warp(block.timestamp + 2);
        require(_bundleReverts(executePath), "SIM FAILED: a cancelled cutover still executes");
        vm.revertToState(snapshot);

        console.log("=== Warp to 48h, execute ===");
        vm.warp(block.timestamp + 1);
        _execBundleAsSafe(executePath);
        require(stl.isOperationDone(operationId), "SIM FAILED: cutover not done");

        _assertCutover(usdt0RecipientsBefore);
        console.log("SettlementCutoverOP3CP simulation passed.");
    }

    function _assertCutover(address[2] memory usdt0RecipientsBefore) internal view {
        address[2] memory gated = [RAIN_PROXY, REAP_PROXY];
        for (uint256 d = 0; d < 2; d++) {
            SettlementDispatcherV2 sd = SettlementDispatcherV2(payable(gated[d]));
            for (uint256 i = 0; i < cutoverTokens.length; i++) {
                require(!sd.isRefundTransferAllowed(cutoverTokens[i]), "SIM FAILED: cutover token still allowed");
                require(sd.getSettlementRecipient(cutoverTokens[i]) == spigot, "SIM FAILED: settlement recipient is not the Spigot");
            }
            require(!sd.isRefundTransferAllowed(USDT0), "SIM FAILED: USDT0 allowed");
            require(sd.getSettlementRecipient(USDT0) == usdt0RecipientsBefore[d], "SIM FAILED: USDT0 settlement recipient changed");
            require(sd.isRefundTransferAllowed(EURC), "SIM FAILED: EURC removed");
            require(sd.isRefundTransferAllowed(ZCHF), "SIM FAILED: ZCHF removed");
            require(sd.useSettlementDispatcherTimelock(), "SIM FAILED: flag changed");
        }

        // PIX and CardOrder keep the four seed tokens
        address[] memory seeded = _seedTokens();
        for (uint256 i = 0; i < seeded.length; i++) {
            require(SettlementDispatcherV2(payable(PIX_PROXY)).isRefundTransferAllowed(seeded[i]), "SIM FAILED: PIX allowlist changed");
            require(SettlementDispatcherV2(payable(CARD_ORDER_PROXY)).isRefundTransferAllowed(seeded[i]), "SIM FAILED: CardOrder allowlist changed");
        }
        require(RoleRegistry(ROLE_REGISTRY).owner() == UPGRADE_TIMELOCK, "SIM FAILED: CRITICAL: RoleRegistry owner changed");

        console.log("  [OK] Rain and Reap: USDC and USDT removed from the refund allowlist and settling to the Spigot");
        console.log("  [OK] still allowed on Rain and Reap: EURC, ZCHF; USDT0 still not allowed, its settlement recipient unchanged");
        console.log("  [OK] PIX and CardOrder unchanged; RoleRegistry owner unchanged");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";

import { SettlementTimelock } from "../../src/timelock/SettlementTimelock.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";

/**
 * @title DeploySettlementTimelock
 * @author ether.fi
 * @notice CREATE3-deploys the SettlementTimelock on Optimism through the on-chain EtherFiDeployer:
 *         48-hour minimum delay, the ops Safe as proposer, executor and canceller, one external
 *         canceller with the canceller role only, and no admin besides the timelock itself.
 *
 *         Deploying changes no live state. Granting the timelock its role on the settlement
 *         dispatchers is a separate change.
 *
 *         A CREATE3 address does not commit to bytecode or constructor arguments, so the script
 *         refuses to run if the pinned address already has code instead of reusing it. After the
 *         deploy it checks the runtime code against this build and asserts the full configuration.
 *         It also records the deploy's logs and requires the timelock's RoleGranted events to be
 *         exactly the expected grants, which proves nobody else holds a role, including
 *         DEFAULT_ADMIN_ROLE.
 *
 * Env:
 *   ENV                            must be "mainnet" (an unset ENV counts as "mainnet")
 *   PRIVATE_KEY                    a registered EtherFiDeployer deployer
 *   SETTLEMENT_TIMELOCK_CANCELLER  the external canceller; the script refuses to run if unset or zero
 *
 * Simulation (nothing is broadcast):
 *   ENV=mainnet SETTLEMENT_TIMELOCK_CANCELLER=<address> forge script scripts/settlement-timelock/DeploySettlementTimelock.s.sol --rpc-url $OPTIMISM_RPC
 *
 * Real deployment (only once approved):
 *   ENV=mainnet SETTLEMENT_TIMELOCK_CANCELLER=<address> forge script scripts/settlement-timelock/DeploySettlementTimelock.s.sol --rpc-url $OPTIMISM_RPC --broadcast --verify
 *
 *   A CREATE3 address does not commit to constructor arguments, so verify the contract: Credit Coop
 *   and reviewers can then confirm the canceller constructor argument on Optimistic Etherscan.
 */
contract DeploySettlementTimelock is EtherFiDeployerHelper {
    string internal constant SALT_NAME = "Prod.SettlementTimelock";
    address internal constant EXPECTED_TIMELOCK = 0x16Ba6741CE9D04F31d396cA5eb77BA968E2511D2;

    uint256 internal constant MIN_DELAY = 48 hours;

    /// @dev Ops Safe: proposer, executor and canceller
    address internal constant OPS_SAFE = 0xA6cf33124cb342D1c604cAC87986B965F428AAC4;

    string internal constant CANCELLER_ENV = "SETTLEMENT_TIMELOCK_CANCELLER";

    function run() public returns (address timelock) {
        require(isEqualString(_env(), "mainnet"), "prod only: ENV must be mainnet");
        require(block.chainid == 10, "run on Optimism (chain id 10)");

        address canceller = _canceller();
        require(canceller != address(0), "SETTLEMENT_TIMELOCK_CANCELLER is unset or zero");
        require(canceller != OPS_SAFE, "canceller must not be the ops Safe");

        uint256 deployerPk = _deployerKey();
        address broadcaster = vm.addr(deployerPk);
        require(canceller != broadcaster, "canceller must not be the broadcaster");
        require(DEPLOYER.isDeployer(broadcaster), "broadcaster is not an EtherFiDeployer deployer");

        require(OPS_SAFE.code.length > 0, "ops Safe has no code on this chain");
        require(_predictAddress(SALT_NAME) == EXPECTED_TIMELOCK, "salt does not resolve to the pinned timelock address");
        require(EXPECTED_TIMELOCK.code.length == 0, "code already exists at the pinned timelock address - refusing to reuse it");

        address[] memory safeOnly = new address[](1);
        safeOnly[0] = OPS_SAFE;
        address[] memory cancellers = new address[](1);
        cancellers[0] = canceller;

        vm.recordLogs();
        vm.startBroadcast(deployerPk);
        timelock = _create3(SALT_NAME, type(SettlementTimelock).creationCode, abi.encode(MIN_DELAY, safeOnly, safeOnly, cancellers));
        vm.stopBroadcast();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        require(timelock == EXPECTED_TIMELOCK, "timelock did not land at the pinned address");
        _assertRoleGrants(logs, timelock, canceller);
        _assertDeployment(timelock, canceller, broadcaster);

        console.log("SettlementTimelock:", timelock);
        console.log("Min delay (seconds):", SettlementTimelock(payable(timelock)).getMinDelay());
        console.log("Ops Safe (proposer, executor, canceller):", OPS_SAFE);
        console.log("Canceller (canceller only):", canceller);
    }

    /// @dev The external canceller, from SETTLEMENT_TIMELOCK_CANCELLER. Virtual for script tests.
    function _canceller() internal view virtual returns (address) {
        return vm.envOr(CANCELLER_ENV, address(0));
    }

    /// @dev The broadcaster's key, from PRIVATE_KEY. Virtual for script tests.
    function _deployerKey() internal view virtual returns (uint256) {
        return vm.envUint("PRIVATE_KEY");
    }

    /// @dev The deployment environment, from ENV. Virtual for script tests.
    function _env() internal view virtual returns (string memory) {
        return getEnv();
    }

    /**
     * @dev Requires the RoleGranted events that `timelock` emitted in `logs` to be exactly, in order:
     *      admin to the timelock, then proposer, canceller and executor to the ops Safe, then
     *      canceller to `canceller`. AccessControl is not enumerable, so these events are what
     *      prove that nobody else holds a role. Logs from other emitters are ignored.
     */
    function _assertRoleGrants(Vm.Log[] memory logs, address timelock, address canceller) internal view {
        SettlementTimelock tl = SettlementTimelock(payable(timelock));
        bytes32[5] memory roles = [tl.DEFAULT_ADMIN_ROLE(), tl.PROPOSER_ROLE(), tl.CANCELLER_ROLE(), tl.EXECUTOR_ROLE(), tl.CANCELLER_ROLE()];
        address[5] memory accounts = [timelock, OPS_SAFE, OPS_SAFE, OPS_SAFE, canceller];

        uint256 granted;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != timelock || logs[i].topics.length == 0 || logs[i].topics[0] != IAccessControl.RoleGranted.selector) continue;
            require(granted < roles.length, "unexpected RoleGranted event");
            require(logs[i].topics[1] == roles[granted], "RoleGranted role mismatch");
            require(address(uint160(uint256(logs[i].topics[2]))) == accounts[granted], "RoleGranted account mismatch");
            granted++;
        }
        require(granted == roles.length, "missing RoleGranted event");
    }

    /**
     * @dev Asserts the deployed timelock runs this build's code and has the expected configuration.
     *      The runtime code alone does not prove which constructor ran, because it is the same as
     *      EtherFiTimelock's. That nobody else holds a role is proven separately by
     *      `_assertRoleGrants` from the deploy's recorded RoleGranted events.
     */
    function _assertDeployment(address timelock, address canceller, address broadcaster) internal view {
        // SettlementTimelock has no immutables, so its runtime code is the exact expected code
        require(keccak256(timelock.code) == keccak256(type(SettlementTimelock).runtimeCode), "deployed bytecode != local SettlementTimelock build");

        SettlementTimelock tl = SettlementTimelock(payable(timelock));
        bytes32 adminRole = tl.DEFAULT_ADMIN_ROLE();
        bytes32 proposerRole = tl.PROPOSER_ROLE();
        bytes32 executorRole = tl.EXECUTOR_ROLE();
        bytes32 cancellerRole = tl.CANCELLER_ROLE();

        require(tl.getMinDelay() == MIN_DELAY, "delay != 48 hours");

        require(tl.hasRole(proposerRole, OPS_SAFE), "ops Safe is not proposer");
        require(tl.hasRole(executorRole, OPS_SAFE), "ops Safe is not executor");
        require(tl.hasRole(cancellerRole, OPS_SAFE), "ops Safe is not canceller");

        require(tl.hasRole(cancellerRole, canceller), "canceller is not canceller");
        require(!tl.hasRole(proposerRole, canceller), "canceller must not be proposer");
        require(!tl.hasRole(executorRole, canceller), "canceller must not be executor");

        require(!tl.hasRole(executorRole, address(0)), "executor role is open to anyone");

        require(tl.hasRole(adminRole, timelock), "timelock is not its own admin");
        require(!tl.hasRole(adminRole, OPS_SAFE), "ops Safe must not be admin");
        require(!tl.hasRole(adminRole, canceller), "canceller must not be admin");
        require(!tl.hasRole(adminRole, broadcaster), "broadcaster must not be admin");

        require(!tl.hasRole(proposerRole, broadcaster), "broadcaster must not be proposer");
        require(!tl.hasRole(executorRole, broadcaster), "broadcaster must not be executor");
        require(!tl.hasRole(cancellerRole, broadcaster), "broadcaster must not be canceller");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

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
 *
 * Env:
 *   PRIVATE_KEY                    a registered EtherFiDeployer deployer
 *   SETTLEMENT_TIMELOCK_CANCELLER  the external canceller; the script refuses to run if unset or zero
 *
 * Run (simulation; add --broadcast only for a real, approved deployment):
 *   SETTLEMENT_TIMELOCK_CANCELLER=<address> forge script scripts/settlement-timelock/DeploySettlementTimelock.s.sol --rpc-url $OPTIMISM_RPC
 */
contract DeploySettlementTimelock is EtherFiDeployerHelper {
    string internal constant SALT_NAME = "Prod.SettlementTimelock";
    address internal constant EXPECTED_TIMELOCK = 0x16Ba6741CE9D04F31d396cA5eb77BA968E2511D2;

    uint256 internal constant MIN_DELAY = 48 hours;

    /// @dev Ops Safe: proposer, executor and canceller
    address internal constant OPS_SAFE = 0xA6cf33124cb342D1c604cAC87986B965F428AAC4;

    string internal constant CANCELLER_ENV = "SETTLEMENT_TIMELOCK_CANCELLER";

    function run() public returns (address timelock) {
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

        vm.startBroadcast(deployerPk);
        timelock = _create3(SALT_NAME, type(SettlementTimelock).creationCode, abi.encode(MIN_DELAY, safeOnly, safeOnly, cancellers));
        vm.stopBroadcast();

        require(timelock == EXPECTED_TIMELOCK, "timelock did not land at the pinned address");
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

    /**
     * @dev Asserts the deployed timelock runs this build's code and has the expected configuration.
     *      AccessControl is not enumerable, so "nobody else holds a role" cannot be read on-chain.
     *      It rests on `run` deploying this build's init code to an empty address in this run:
     *      the constructor grants only the roles passed to it. The runtime code alone does not
     *      prove that, because it is the same as EtherFiTimelock's.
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

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console } from "forge-std/console.sol";

import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { SettlementGateConfig } from "./SettlementGateConfig.sol";

/**
 * @title DeploySettlementGateImpls
 * @author ether.fi
 * @notice Rollout step 0 for the settlement gate: CREATE3-deploys the four SettlementDispatcherV2
 *         implementations (Reap, Rain, PIX, CardOrder) on Optimism through the EtherFiDeployer,
 *         at the addresses pinned in SettlementGateConfig. Deploying changes no live state; the
 *         upgrade is step 1 (scripts/gnosis-txs/SettlementGateRolloutOP3CP.s.sol).
 *
 *         Re-running is safe: an impl that already exists at its pinned address is checked and
 *         reused only if its code is exactly this build's. Every impl is checked the same way
 *         after the deploy.
 *
 * Env:
 *   ENV          must be "mainnet" (an unset ENV counts as "mainnet")
 *   PRIVATE_KEY  a registered EtherFiDeployer deployer
 *
 * Simulation (nothing is broadcast):
 *   ENV=mainnet forge script scripts/settlement-gate/DeploySettlementGateImpls.s.sol --rpc-url $OPTIMISM_RPC
 *
 * Real deployment (only once approved):
 *   ENV=mainnet forge script scripts/settlement-gate/DeploySettlementGateImpls.s.sol --rpc-url $OPTIMISM_RPC --broadcast --verify
 */
contract DeploySettlementGateImpls is SettlementGateConfig {
    function run() public returns (address[4] memory impls) {
        require(isEqualString(_env(), "mainnet"), "prod only: ENV must be mainnet");
        require(block.chainid == OPTIMISM_CHAIN_ID, "run on Optimism (chain id 10)");

        uint256 deployerPk = _deployerKey();
        require(DEPLOYER.isDeployer(vm.addr(deployerPk)), "broadcaster is not an EtherFiDeployer deployer");

        string[4] memory salts = _implSalts();
        address[4] memory expected = _expectedImpls();
        uint8[4] memory sponsors = _sponsors();
        for (uint256 i = 0; i < 4; i++) {
            require(_predictAddress(salts[i]) == expected[i], "salt does not resolve to the pinned impl address");
        }

        bool[4] memory existed;
        for (uint256 i = 0; i < 4; i++) {
            existed[i] = expected[i].code.length > 0;
        }

        vm.startBroadcast(deployerPk);
        for (uint256 i = 0; i < 4; i++) {
            impls[i] = _create3(salts[i], type(SettlementDispatcherV2).creationCode, abi.encode(sponsors[i], DATA_PROVIDER));
        }
        vm.stopBroadcast();

        string[4] memory names = ["Reap", "Rain", "PIX", "CardOrder"];
        for (uint256 i = 0; i < 4; i++) {
            require(impls[i] == expected[i], "impl did not land at the pinned address");
            if (existed[i]) {
                // Someone else's deploy: prove the code is this build's
                _requireImplBuilt(impls[i], sponsors[i]);
                console.log(string.concat(names[i], " impl (already deployed, code matches this build):"), impls[i]);
            } else {
                // Deployed just now from this build's creation code; check the immutables
                _requireImplImmutables(impls[i], sponsors[i]);
                console.log(string.concat(names[i], " impl:"), impls[i]);
            }
        }
    }

    /// @dev The broadcaster's key, from PRIVATE_KEY. Virtual for script tests.
    function _deployerKey() internal view virtual returns (uint256) {
        return vm.envUint("PRIVATE_KEY");
    }

    /// @dev The deployment environment, from ENV. Virtual for script tests.
    function _env() internal view virtual returns (string memory) {
        return getEnv();
    }
}

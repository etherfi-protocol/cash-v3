// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console } from "forge-std/console.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { RefundDispatcher } from "../../src/refund-dispatcher/RefundDispatcher.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";

/**
 * @title DeployRefundDispatcher
 * @author ether.fi
 * @notice Deploys RefundDispatcher (implementation and proxy) on Ethereum through the EtherFiDeployer.
 *         The proxy is initialised in its deploy transaction, so `initialize` cannot be front-run.
 *
 * Env: PRIVATE_KEY (a registered EtherFiDeployer deployer), MAINNET_RPC
 *
 * Run through `op run` (see README.md). Without --broadcast it only simulates:
 *   forge script scripts/refund-dispatcher/DeployRefundDispatcher.s.sol --rpc-url $MAINNET_RPC
 */
contract DeployRefundDispatcher is EtherFiDeployerHelper {
    string internal constant SALT_IMPL = "Prod.RefundDispatcher.RefundDispatcherImpl";
    string internal constant SALT_PROXY = "Prod.RefundDispatcher.RefundDispatcherProxy";

    /// @notice Prod RoleRegistry on Ethereum (deployments/mainnet/1/deployments.json).
    address internal constant ROLE_REGISTRY = 0x55963de88267Aa3D1D995c359e8068D0Df34BEBb;
    /// @notice Upgrade timelock (2-day delay), owner of ROLE_REGISTRY.
    address internal constant OWNER = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434;
    /// @notice Refund wallet that receives the USDC on Optimism.
    address internal constant REFUND_WALLET = 0xF6B3422e3CC70fa9fce4fAb9A706ED2497c7bb9e;

    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function run() public returns (address impl, address proxy) {
        require(block.chainid == 1, "This script must be run on Ethereum (chain ID 1)");
        require(RoleRegistry(ROLE_REGISTRY).owner() == OWNER, "OWNER is not the RoleRegistry owner");

        uint256 deployerPk = vm.envUint("PRIVATE_KEY");
        require(DEPLOYER.isDeployer(vm.addr(deployerPk)), "broadcaster is not an EtherFiDeployer deployer");
        // CREATE3 addresses do not commit to bytecode, so never reuse code that is already there.
        require(_predictAddress(SALT_IMPL).code.length == 0, "implementation address already has code");
        require(_predictAddress(SALT_PROXY).code.length == 0, "proxy address already has code");

        bytes memory initData = abi.encodeCall(RefundDispatcher.initialize, (OWNER, REFUND_WALLET));

        vm.startBroadcast(deployerPk);
        impl = _create3(SALT_IMPL, type(RefundDispatcher).creationCode, "");
        proxy = _create3(SALT_PROXY, type(UUPSProxy).creationCode, abi.encode(impl, initData));
        vm.stopBroadcast();

        require(address(uint160(uint256(vm.load(proxy, IMPL_SLOT)))) == impl, "proxy implementation mismatch");
        require(RefundDispatcher(proxy).owner() == OWNER, "owner mismatch");
        require(RefundDispatcher(proxy).refundWalletOnOptimism() == REFUND_WALLET, "refund wallet mismatch");

        console.log("RefundDispatcher impl: ", impl);
        console.log("RefundDispatcher proxy:", proxy);
    }
}

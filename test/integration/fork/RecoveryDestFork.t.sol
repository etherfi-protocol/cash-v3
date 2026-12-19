// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { IOAppCore } from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppCore.sol";
import { Origin } from "@layerzerolabs/oapp-evm-upgradeable/contracts/oapp/OAppReceiverUpgradeable.sol";

import { UUPSProxy } from "../../../src/UUPSProxy.sol";
import { IRoleRegistry } from "../../../src/interfaces/IRoleRegistry.sol";
import { RecoveryMessageLib } from "../../../src/libraries/RecoveryMessageLib.sol";
import { MockERC20 } from "../../../src/mocks/MockERC20.sol";
import { RoleRegistry } from "../../../src/role-registry/RoleRegistry.sol";
import { AssetRecoveryDispatcher } from "../../../src/top-up/AssetRecoveryDispatcher.sol";
import { TopUp } from "../../../src/top-up/TopUp.sol";
import { BeaconFactory, TopUpFactory } from "../../../src/top-up/TopUpFactory.sol";
import { TopUpV2 } from "../../../src/top-up/TopUpV2.sol";
import { RecoveryDeployConfig, RecoveryDeployHelper } from "../../../scripts/recovery/RecoveryDeployConfig.sol";
import { RecoverySetConfigLib } from "../../../scripts/recovery/RecoverySetConfigLib.sol";

interface IUUPSProxy {
    function upgradeToAndCall(address newImplementation, bytes calldata data) external payable;
}

interface IOwner {
    function owner() external view returns (address);
}

interface IUlnView {
    function getUlnConfig(address oapp, uint32 remoteEid) external view returns (RecoverySetConfigLib.UlnConfig memory);
}

/// @dev Same change as the audited #136 branch (audit/topup-factory-reinitializer), applied on top of
///      this tree's TopUpFactory. Stands in for the throwaway reinit impl that the Avalanche dest 3CP
///      upgrades through, so the test exercises the same A -> B upgrade sequence as the bundle.
contract TopUpFactoryWithReinit is TopUpFactory {
    function reinitialize(address _topUpImpl) external reinitializer(2) {
        __BeaconFactory_initialize(address(roleRegistry()), _topUpImpl);
    }
}

/**
 * @title RecoveryDestForkBase
 * @notice Destination-side fork tests for new Asset Recovery chains. Each test forks the destination
 *         chain, performs the deploys the runbook lists, applies the same calls the dest 3CP bundle
 *         carries (`RecoveryDestChain3CP.s.sol`), then delivers a recovery message as the LZ endpoint
 *         and checks the token reaches the recipient.
 *
 *         What this proves: the canonical addresses, the upgrade/wiring calls and the sweep work
 *         against real chain state. What it cannot prove: that the DVNs verify a real message. That
 *         needs the dev round-trip.
 *
 *         These tests need an RPC for the destination chain and skip when its env var is unset.
 *
 * Run:  AVALANCHE_RPC=<url> ROBINHOOD_RPC=<url> forge test --match-path test/integration/fork/RecoveryDestFork.t.sol -vvv
 */
abstract contract RecoveryDestForkBase is Test, RecoveryDeployHelper {
    bytes32 internal constant PAUSER = keccak256("PAUSER");
    bytes32 internal constant UNPAUSER = keccak256("UNPAUSER");

    address internal constant OPERATING_SAFE = RecoveryDeployConfig.OPERATING_SAFE;
    address internal constant RECOVERY_MODULE_OP = 0x431d271D544aC67fAfFa8a9FfabAabCB14563102;
    address internal constant CANONICAL_FACTORY = 0xF4e147Db314947fC1275a8CbB6Cde48c510cd8CF;
    address internal constant CANONICAL_DISPATCHER = 0x418e0af7c750Ba5cbffC5C2a8398591755926A29;
    uint32 internal constant OP_EID = RecoveryDeployConfig.OP_EID;

    bool internal skipped;
    address internal roleRegistry;
    AssetRecoveryDispatcher internal dispatcher;
    TopUpFactory internal factory = TopUpFactory(payable(CANONICAL_FACTORY));

    modifier forked() {
        if (skipped) {
            vm.skip(true);
            return;
        }
        _;
    }

    function _fork(string memory envVar, uint256 expectedChainId) internal {
        string memory rpc = vm.envOr(envVar, string(""));
        if (bytes(rpc).length == 0) {
            skipped = true;
            return;
        }
        vm.createSelectFork(rpc);
        require(block.chainid == expectedChainId, "wrong chain for this fork test");
    }

    /// Dispatcher proxy via CREATE3 with the production salt, as DeployAssetRecoveryDispatcher does.
    function _deployDispatcher(address lzEndpoint) internal {
        address impl = address(new AssetRecoveryDispatcher(lzEndpoint, OP_EID, CANONICAL_FACTORY));
        bytes memory proxyCode = abi.encodePacked(
            type(UUPSProxy).creationCode,
            abi.encode(impl, abi.encodeWithSelector(AssetRecoveryDispatcher.initialize.selector, OPERATING_SAFE, roleRegistry))
        );
        address proxy = _deployCreate3(proxyCode, RecoveryDeployConfig.SALT_RECOVERY_DISPATCHER_PROXY);
        assertEq(proxy, CANONICAL_DISPATCHER, "dispatcher did not land at the canonical address");
        dispatcher = AssetRecoveryDispatcher(proxy);
    }

    /// The four calls every dest bundle carries, sent as the operating safe.
    function _applyStandardBundle(address wrappedNative) internal {
        address topUpV2Impl = address(new TopUpV2(wrappedNative, address(dispatcher)));

        vm.startPrank(OPERATING_SAFE);
        IRoleRegistry(roleRegistry).grantRole(PAUSER, OPERATING_SAFE);
        IRoleRegistry(roleRegistry).grantRole(UNPAUSER, OPERATING_SAFE);
        BeaconFactory(address(factory)).upgradeBeaconImplementation(topUpV2Impl);
        IOAppCore(address(dispatcher)).setPeer(OP_EID, _toBytes32(RECOVERY_MODULE_OP));
        vm.stopPrank();
    }

    /// Deliver a recovery message the way EndpointV2 does once the DVNs have verified it.
    function _deliver(address safe, address token, address recipient, bytes32 salt, uint64 nonce) internal {
        bytes memory message = RecoveryMessageLib.encode(RecoveryMessageLib.Payload({ safe: safe, token: token, recipient: recipient, salt: salt }));
        Origin memory origin = Origin({ srcEid: OP_EID, sender: _toBytes32(RECOVERY_MODULE_OP), nonce: nonce });
        vm.prank(address(dispatcher.endpoint()));
        dispatcher.lzReceive(origin, bytes32(uint256(nonce)), message, address(0), "");
    }

    /// First recovery deploys the member's TopUp, second one reuses it.
    function _assertRecoversTwice(address tokenA, uint256 amountA, address tokenB, uint256 amountB) internal {
        bytes32 salt = keccak256("recovery-dest-fork-member");
        address member = factory.getDeterministicAddress(salt);
        address recipient = makeAddr("recipient");
        assertEq(member.code.length, 0, "member TopUp should not exist yet");

        deal(tokenA, member, amountA);
        _deliver(member, tokenA, recipient, salt, 1);
        assertGt(member.code.length, 0, "TopUp was not deployed on first recovery");
        assertEq(IERC20(tokenA).balanceOf(recipient), amountA, "first recovery did not reach the recipient");
        assertEq(IERC20(tokenA).balanceOf(member), 0, "first recovery left a balance behind");

        deal(tokenB, member, amountB);
        _deliver(member, tokenB, recipient, salt, 2);
        assertEq(IERC20(tokenB).balanceOf(recipient), amountB, "second recovery did not reach the recipient");
        assertEq(IERC20(tokenB).balanceOf(member), 0, "second recovery left a balance behind");
    }

    function _toBytes32(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }
}

/**
 * @notice Avalanche C-Chain (43114, EID 30106). The canonical factory slot is a reserved
 *         EtherFiPlaceholder, so the bundle starts with the two factory upgrades (Polygon path).
 *         The OP<->Avalanche default pathway already carries the 4-DVN quorum, so no setConfig.
 */
contract RecoveryDestForkAvalanche is RecoveryDestForkBase {
    address internal constant LZ_ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    address internal constant RECEIVE_ULN = 0xbf3521d309642FA9B1c91A08609505BA09752c61;
    address internal constant ROLE_REGISTRY = 0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B;
    address internal constant WAVAX = 0xB31f66AA3C1e785363F0875A1B74E27b85FD66c7;
    address internal constant USDC = 0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E;
    address internal constant USDT = 0x9702230A8Ea53601f5cD2dc00fDBc13d4dF4A8c7;

    function setUp() public {
        _fork("AVALANCHE_RPC", 43114);
        roleRegistry = ROLE_REGISTRY;
    }

    function test_preState_factorySlotIsReservedPlaceholder() public forked {
        bytes32 initState = vm.load(CANONICAL_FACTORY, RecoveryDeployConfig.OZ_INIT_SLOT);
        assertEq(uint256(initState) & 0xFF, 1, "expected _initialized == 1");
        assertEq(address(factory.roleRegistry()), ROLE_REGISTRY, "placeholder not wired to the RoleRegistry");
        assertEq(IOwner(ROLE_REGISTRY).owner(), OPERATING_SAFE, "RoleRegistry owner is not the operating safe");

        (bool ok,) = CANONICAL_FACTORY.staticcall(abi.encodeWithSignature("beacon()"));
        assertFalse(ok, "beacon() should revert before the upgrade");
    }

    function test_defaultReceivePathwayHasFourDvns() public forked {
        RecoverySetConfigLib.UlnConfig memory cfg = IUlnView(RECEIVE_ULN).getUlnConfig(CANONICAL_DISPATCHER, OP_EID);
        assertEq(cfg.requiredDVNCount, 4, "default OP->Avalanche receive config no longer has 4 required DVNs");
    }

    function test_bundleThenRecoverUsdcAndUsdt() public forked {
        // Deploys: throwaway reinit impl, upgrade-back impl, base TopUp(WAVAX).
        address reinitImpl = address(new TopUpFactoryWithReinit());
        address masterImpl = address(new TopUpFactory());
        address topUpImpl = address(new TopUp(WAVAX));

        // Bundle calls A and B: placeholder -> reinit impl (wires the beacon) -> master impl.
        vm.startPrank(OPERATING_SAFE);
        IUUPSProxy(CANONICAL_FACTORY).upgradeToAndCall(reinitImpl, abi.encodeWithSignature("reinitialize(address)", topUpImpl));
        IUUPSProxy(CANONICAL_FACTORY).upgradeToAndCall(masterImpl, "");
        vm.stopPrank();

        bytes32 initState = vm.load(CANONICAL_FACTORY, RecoveryDeployConfig.OZ_INIT_SLOT);
        assertEq(uint256(initState) & 0xFF, 2, "expected _initialized == 2 after reinit");
        assertEq(address(factory.roleRegistry()), ROLE_REGISTRY, "RoleRegistry not preserved across the upgrade");
        assertTrue(factory.beacon() != address(0), "beacon not wired");
        address storedImpl = address(uint160(uint256(vm.load(CANONICAL_FACTORY, RecoveryDeployConfig.EIP1967_IMPL_SLOT))));
        assertEq(storedImpl, masterImpl, "factory proxy does not end on the master impl");

        _deployDispatcher(LZ_ENDPOINT);
        _applyStandardBundle(WAVAX);

        assertFalse(factory.isTokenSupported(USDC), "USDC must be unsupported here for recovery to apply");
        _assertRecoversTwice(USDC, 25_099_940_000, USDT, 10_000_000_000);
    }
}

/**
 * @notice Robinhood Chain (4663, EID 30416). Nothing of ours exists there, so this is the fresh path
 *         (opBNB path): recovery RoleRegistry, factory at the canonical address, dispatcher. The
 *         default pathway is LZDeadDVN, so the bundle ends with the receive-ULN setConfig. The
 *         EndpointV2 address differs from the common one.
 */
contract RecoveryDestForkRobinhood is RecoveryDestForkBase {
    address internal constant LZ_ENDPOINT = RecoverySetConfigLib.ROBINHOOD_ENDPOINT;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    // Recorded in deployments/mainnet/4663/deployments.json before the deploy.
    address internal constant PREDICTED_ROLE_REGISTRY = 0x2D604F9B049CB2722844d81C4002aC37324d2A76;

    // Salts copied from DeployRecoveryRoleRegistry.s.sol and DeployRecoveryTopUpFactory.s.sol.
    bytes32 internal constant SALT_RR_IMPL = keccak256("etherfi.recovery.RoleRegistryImpl.v1");
    bytes32 internal constant SALT_RR_PROXY = keccak256("etherfi.recovery.RoleRegistryProxy.v1");
    bytes32 internal constant SALT_TOPUP_IMPL = 0xff29656f33cc018695c4dadfbd883155f1ef30d667ca50827a9b9c56a50fe803;
    bytes32 internal constant SALT_FACTORY_IMPL = 0x89a0cb186faf1ec3240a4a2bdefe0124bd4fac7547ef1d07ad0d1f1a9f30cafe;
    bytes32 internal constant SALT_FACTORY_PROXY = 0x4039d84c2c2b96cb1babbf2ca5c0b7be213be8ad0110e70d6e2d570741ef168b;

    function setUp() public {
        _fork("ROBINHOOD_RPC", 4663);
    }

    function test_preState_nothingDeployedAndDefaultIsDeadDvn() public forked {
        assertEq(CANONICAL_FACTORY.code.length, 0, "factory slot is no longer empty");
        assertEq(CANONICAL_DISPATCHER.code.length, 0, "dispatcher already deployed");
        assertGt(RecoveryDeployConfig.NICKS_FACTORY.code.length, 0, "deterministic deployer missing");
        assertGt(WETH.code.length, 0, "WETH has no code");

        RecoverySetConfigLib.UlnConfig memory cfg = IUlnView(RecoverySetConfigLib.ROBINHOOD_RECEIVE_ULN).getUlnConfig(CANONICAL_DISPATCHER, OP_EID);
        assertEq(cfg.requiredDVNCount, 1, "default OP->Robinhood receive config changed");
        assertEq(cfg.requiredDVNs[0], 0x6788f52439ACA6BFF597d3eeC2DC9a44B8FEE842, "default is no longer LZDeadDVN, re-check whether setConfig is still needed");
    }

    function test_deployBundleThenRecover() public forked {
        // Recovery RoleRegistry, owner = operating safe (DeployRecoveryRoleRegistry).
        address rrImpl = _deployCreate3(abi.encodePacked(type(RoleRegistry).creationCode, abi.encode(address(0))), SALT_RR_IMPL);
        roleRegistry = _deployCreate3(
            abi.encodePacked(type(UUPSProxy).creationCode, abi.encode(rrImpl, abi.encodeCall(RoleRegistry.initialize, (OPERATING_SAFE)))),
            SALT_RR_PROXY
        );
        assertEq(roleRegistry, PREDICTED_ROLE_REGISTRY, "RoleRegistry did not land at the address recorded in deployments.json");
        assertEq(RoleRegistry(roleRegistry).owner(), OPERATING_SAFE, "RoleRegistry owner is not the operating safe");

        // Factory at the canonical address through the audited initialize (DeployRecoveryTopUpFactory).
        address factoryImpl = _deployCreate3(abi.encodePacked(type(TopUpFactory).creationCode), SALT_FACTORY_IMPL);
        address topUpImpl = _deployCreate3(abi.encodePacked(type(TopUp).creationCode, abi.encode(WETH)), SALT_TOPUP_IMPL);
        address factoryProxy = _deployCreate3(
            abi.encodePacked(type(UUPSProxy).creationCode, abi.encode(factoryImpl, abi.encodeCall(TopUpFactory.initialize, (roleRegistry, topUpImpl)))),
            SALT_FACTORY_PROXY
        );
        assertEq(factoryProxy, CANONICAL_FACTORY, "factory did not land at the canonical address");

        _deployDispatcher(LZ_ENDPOINT);
        assertEq(address(dispatcher.endpoint()), LZ_ENDPOINT, "dispatcher endpoint mismatch");
        _applyStandardBundle(WETH);

        // Bundle call 5: receive-ULN setConfig from the lib, sent as the dispatcher's LZ delegate.
        (address target, bytes memory data) = RecoverySetConfigLib.destReceiveConfig(address(dispatcher), block.chainid);
        assertEq(target, LZ_ENDPOINT, "setConfig must target the Robinhood Chain endpoint");
        vm.prank(OPERATING_SAFE);
        (bool ok,) = target.call(data);
        assertTrue(ok, "receive setConfig reverted");

        RecoverySetConfigLib.UlnConfig memory cfg = IUlnView(RecoverySetConfigLib.ROBINHOOD_RECEIVE_ULN).getUlnConfig(address(dispatcher), OP_EID);
        assertEq(cfg.requiredDVNCount, 4, "receive config does not have 4 required DVNs");
        assertEq(cfg.confirmations, RecoverySetConfigLib.CONFIRMATIONS, "receive confirmations mismatch");

        address tokenA = address(new MockERC20("Stray A", "STRAYA", 6));
        address tokenB = address(new MockERC20("Stray B", "STRAYB", 18));
        _assertRecoversTwice(tokenA, 1_000e6, tokenB, 5 ether);
    }
}

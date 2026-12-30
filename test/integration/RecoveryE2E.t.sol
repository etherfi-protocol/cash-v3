// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Origin } from "@layerzerolabs/oapp-evm-upgradeable/contracts/oapp/OAppReceiverUpgradeable.sol";

import { SafeTestSetup } from "../safe/SafeTestSetup.t.sol";
import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { AssetRecoveryModule } from "../../src/modules/recovery/AssetRecoveryModule.sol";
import { AssetRecoveryDispatcher } from "../../src/top-up/AssetRecoveryDispatcher.sol";
import { TopUpV2 } from "../../src/top-up/TopUpV2.sol";
import { RecoveryMessageLib } from "../../src/libraries/RecoveryMessageLib.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { LZEndpointMock } from "../mocks/LZEndpointMock.sol";

/**
 * @title RecoveryE2E
 * @notice Stitches the full recovery flow in a single EVM: Safe owners sign the recovery
 *         request on the OP side, the LayerZero send is captured by the source endpoint mock,
 *         and the captured message is then hand-delivered to the dispatcher's `lzReceive` on
 *         the destination side. Asserts that funds at the destination-side TopUpV2 (etched
 *         onto the Safe's CREATE3-parity address) are transferred to the user's recipient.
 * @dev This is not a real dual-fork test — the LZ message bus is simulated via our mock
 *      endpoint's `lastSendArgs`. The parts this covers that the unit tests don't:
 *      (1) the payload encoding produced by `recover` decodes cleanly on the dispatcher,
 *      (2) the dispatcher's forwarding call lands on a TopUpV2 with matching `DISPATCHER`,
 *      (3) a real Safe multisig signs the request digest end-to-end.
 */
contract RecoveryE2ETest is SafeTestSetup {
    AssetRecoveryModule public module;
    AssetRecoveryDispatcher public dispatcher;
    LZEndpointMock public srcEndpoint; // OP
    LZEndpointMock public dstEndpoint; // destination (e.g. Arbitrum)
    MockERC20 public token;

    uint32 public constant OP_EID = 30_111;
    uint32 public constant ARB_EID = 30_110;
    bytes32 public constant SAFE_SALT = bytes32(uint256(0xC0DE));
    address public recipient = makeAddr("recipient");
    address public weth = makeAddr("weth"); // unused by executeRecovery, but TopUp needs one
    address public topUpFactoryStub = makeAddr("topUpFactory");

    function setUp() public override {
        super.setUp();

        // ── Source (OP) wiring ────────────────────────────────────────────────────────────
        srcEndpoint = new LZEndpointMock();

        vm.startPrank(owner);
        module = AssetRecoveryModule(address(new UUPSProxy(address(new AssetRecoveryModule(address(dataProvider), address(srcEndpoint))), abi.encodeCall(AssetRecoveryModule.initialize, (owner, address(roleRegistry))))));

        // whitelist + attach the module to the Safe
        address[] memory modules = new address[](1);
        modules[0] = address(module);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;
        dataProvider.configureModules(modules, shouldWhitelist);
        bytes[] memory moduleSetupData = new bytes[](1);
        moduleSetupData[0] = "";
        _configureModules(modules, shouldWhitelist, moduleSetupData);

        // ── Destination (Arb) wiring ──────────────────────────────────────────────────────
        dstEndpoint = new LZEndpointMock();
        // E2E happy path: TopUp is already deployed at the Safe address (etched below in
        // Phase 2), so the dispatcher's lazy-deploy branch is skipped and the factory is
        // never called. We pass a placeholder address whose immutable would only be touched
        // if that branch ran. The dispatcher unit test exercises lazy-deploy directly.
        address dispatcherImpl = address(new AssetRecoveryDispatcher(
            address(dstEndpoint),
            OP_EID,
            topUpFactoryStub
        ));
        dispatcher = AssetRecoveryDispatcher(address(new UUPSProxy(
            dispatcherImpl,
            abi.encodeWithSelector(AssetRecoveryDispatcher.initialize.selector, owner, address(roleRegistry))
        )));

        // ── Peer both sides ──────────────────────────────────────────────────────────────
        module.setPeer(ARB_EID, bytes32(uint256(uint160(address(dispatcher)))));
        dispatcher.setPeer(OP_EID, bytes32(uint256(uint160(address(module)))));

        vm.stopPrank();

        token = new MockERC20("Mock", "MOCK", 18);
    }

    function test_e2e_opToArb_happyPath() public {
        // Recovery sweeps whatever is on the destination at delivery time.
        uint256 amount = 100e18;

        // ── Phase 1: source side — single call submits + dispatches LZ ──────────────────
        uint256 nonce = module.getNonce(address(safe));
        bytes memory lzOptions = "";
        bytes32 digest = keccak256(abi.encode(
            block.chainid,
            address(module),
            nonce,
            address(safe),
            address(token),
            recipient,
            SAFE_SALT,
            ARB_EID,
            keccak256(lzOptions)
        ));
        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;
        bytes[] memory sigs = new bytes[](2);
        sigs[0] = _sign(owner1Pk, digest);
        sigs[1] = _sign(owner2Pk, digest);

        vm.deal(owner1, 1 ether);
        vm.prank(owner1);
        module.recover{value: 1e15}(address(safe), address(token), recipient, SAFE_SALT, ARB_EID, lzOptions, signers, sigs);

        (uint32 dstEid, bytes memory message) = srcEndpoint.lastSendArgs();
        assertEq(uint256(dstEid), uint256(ARB_EID), "dstEid mismatch");

        // ── Phase 2: destination side ────────────────────────────────────────────────────
        // Etch TopUpV2 runtime (DISPATCHER immutable baked in) onto the Safe's address so
        // `p.safe` resolves to a real TopUpV2 on the destination, preserving CREATE3 parity.
        TopUpV2 topUpImpl = new TopUpV2(weth, address(dispatcher));
        vm.etch(address(safe), address(topUpImpl).code);
        token.mint(address(safe), amount);

        // Plant a controlled TopUpFactory in the Solady owner slot and stub
        // `isTokenSupported` to false so `executeRecovery`'s unsupported-token gate is happy
        // (in prod the owner is the local TopUpFactory, set by `TopUpFactory.deployTopUpContract`).
        bytes32 ownerSlot = 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffff74873927;
        address fakeFactory = makeAddr("topUpFactory");
        vm.store(address(safe), ownerSlot, bytes32(uint256(uint160(fakeFactory))));
        vm.mockCall(
            fakeFactory,
            abi.encodeWithSignature("isTokenSupported(address)", address(token)),
            abi.encode(false)
        );

        Origin memory origin = Origin({
            srcEid: OP_EID,
            sender: bytes32(uint256(uint160(address(module)))),
            nonce: 1
        });

        vm.prank(address(dstEndpoint));
        dispatcher.lzReceive(origin, bytes32(uint256(1)), message, address(0), "");

        assertEq(token.balanceOf(recipient), amount, "recipient balance mismatch");
        assertEq(token.balanceOf(address(safe)), 0, "topup should be drained");
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { stdJson } from "forge-std/StdJson.sol";

import { ILayerZeroEndpointV2, MessagingParams, MessagingFee } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

import { AssetRecoveryModule } from "../../../src/modules/recovery/AssetRecoveryModule.sol";
import { RecoveryMessageLib } from "../../../src/libraries/RecoveryMessageLib.sol";
import { RecoverySetConfigLib } from "../../../scripts/recovery/RecoverySetConfigLib.sol";

interface IUlnView {
    function getUlnConfig(address oapp, uint32 remoteEid) external view returns (RecoverySetConfigLib.UlnConfig memory);
}

/**
 * @title RecoverySourceForkRobinhood
 * @notice Source-side (Optimism) fork test for adding Robinhood Chain (4663, EID 30416) as a recovery
 *         destination.
 *
 *         The OP->Robinhood default send config is a single LZDeadDVN, which never verifies, so the
 *         OP-side 3CP pins the 4-DVN quorum with `RecoverySetConfigLib.opSendConfig`. This test
 *         applies that exact calldata as the module's LZ delegate and checks the route quotes under
 *         the backend fee cap.
 *
 * Run:  OPTIMISM_RPC=<url> forge test --match-contract RecoverySourceForkRobinhood -vvv
 *       FORK_BLOCK=0 forks at latest (use a non-archival public RPC for a quick check).
 */
contract RecoverySourceForkRobinhood is Test {
    using stdJson for string;

    uint32 internal constant ROBINHOOD_EID = 30416;
    // Singleton dispatcher, same CREATE3 address on every destination chain.
    address internal constant DISPATCHER = 0x418e0af7c750Ba5cbffC5C2a8398591755926A29;
    address internal constant OP_LZ_DEAD_DVN = 0xEbc3065003e67CaaC747836dA272d9E5271A37e1;
    // Dest gas the backend requests for a first recovery (deploys the TopUp, then sweeps).
    uint128 internal constant DEST_GAS_WITH_DEPLOY = 700_000;

    AssetRecoveryModule internal module;

    function setUp() public {
        uint256 pin = vm.envOr("FORK_BLOCK", uint256(0));
        if (pin == 0) vm.createSelectFork("optimism");
        else vm.createSelectFork("optimism", pin);

        require(block.chainid == 10, "not Optimism");
        string memory path = string.concat(vm.projectRoot(), "/deployments/mainnet/10/deployments.json");
        string memory json = vm.readFile(path);
        module = AssetRecoveryModule(json.readAddress(".addresses.AssetRecoveryModule"));
        assertTrue(address(module).code.length > 0, "AssetRecoveryModule not deployed on OP");
    }

    /// Documents why setConfig is required: the default send config is LZDeadDVN.
    function test_defaultSendConfigIsDeadDvn() public view {
        RecoverySetConfigLib.UlnConfig memory cfg = IUlnView(RecoverySetConfigLib.OP_SEND_ULN).getUlnConfig(address(module), ROBINHOOD_EID);
        assertEq(cfg.requiredDVNCount, 1, "default OP->Robinhood send config changed");
        assertEq(cfg.requiredDVNs[0], OP_LZ_DEAD_DVN, "default is no longer LZDeadDVN, re-check whether setConfig is still needed");
    }

    /// The production 3CP calldata makes the route quotable with the 4-DVN quorum.
    function test_opToRobinhood_quotableAfterSetConfig() public {
        (address target, bytes memory data) = RecoverySetConfigLib.opSendConfig(address(module), ROBINHOOD_EID);
        vm.prank(module.owner()); // operating safe, the module's LZ delegate
        (bool ok,) = target.call(data);
        assertTrue(ok, "opSendConfig setConfig reverted");

        RecoverySetConfigLib.UlnConfig memory cfg = IUlnView(RecoverySetConfigLib.OP_SEND_ULN).getUlnConfig(address(module), ROBINHOOD_EID);
        assertEq(cfg.requiredDVNCount, 4, "send config does not have 4 required DVNs");
        assertEq(cfg.confirmations, RecoverySetConfigLib.CONFIRMATIONS, "send confirmations mismatch");

        bytes memory message = RecoveryMessageLib.encode(RecoveryMessageLib.Payload({
            safe: address(0xA11CE), token: address(0xB0B), recipient: address(0xCAFE), salt: bytes32(uint256(1))
        }));
        // LZ v2 type-3 options: one executor lzReceive option.
        bytes memory options = abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), DEST_GAS_WITH_DEPLOY);
        MessagingParams memory params = MessagingParams({
            dstEid: ROBINHOOD_EID,
            receiver: _toBytes32(DISPATCHER),
            message: message,
            options: options,
            payInLzToken: false
        });

        ILayerZeroEndpointV2 endpoint = module.endpoint();
        MessagingFee memory fee = endpoint.quote(params, address(module));
        assertGt(fee.nativeFee, 0, "OP->Robinhood: quote returned zero native fee");
        // The backend rejects a recovery whose LZ fee is above 0.005 ETH (RECOVERY_LZ_FEE_CAP).
        assertLt(fee.nativeFee, 0.005 ether, "OP->Robinhood: quote is above the backend fee cap");
    }

    /// setPeer (owner-gated) opens the recover() destEid gate.
    function test_setPeer() public {
        assertEq(module.peers(ROBINHOOD_EID), bytes32(0), "Robinhood peer already set?");

        vm.prank(module.owner()); // operating safe
        module.setPeer(ROBINHOOD_EID, _toBytes32(DISPATCHER));

        assertEq(module.peers(ROBINHOOD_EID), _toBytes32(DISPATCHER), "Robinhood peer not set");
    }

    function _toBytes32(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }
}

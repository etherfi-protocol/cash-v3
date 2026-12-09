// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { stdJson } from "forge-std/StdJson.sol";

import { ILayerZeroEndpointV2, MessagingParams, MessagingFee } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

import { AssetRecoveryModule } from "../../../src/modules/recovery/AssetRecoveryModule.sol";
import { RecoveryMessageLib } from "../../../src/libraries/RecoveryMessageLib.sol";

/**
 * @title RecoverySourceForkAvalanche
 * @notice Source-side (Optimism) fork test for adding Avalanche C-Chain (43114, EID 30106) as a
 *         recovery destination.
 *
 *         Unlike opBNB and Robinhood Chain, the OP->Avalanche default pathway already carries a
 *         4-DVN quorum, so the module can quote the route with no setConfig. The OP-side 3CP for
 *         Avalanche is therefore a single setPeer.
 *
 * Run:  OPTIMISM_RPC=<url> forge test --match-contract RecoverySourceForkAvalanche -vvv
 *       FORK_BLOCK=0 forks at latest (use a non-archival public RPC for a quick check).
 */
contract RecoverySourceForkAvalanche is Test {
    using stdJson for string;

    uint32 internal constant AVALANCHE_EID = 30106;
    // Singleton dispatcher, same CREATE3 address on every destination chain.
    address internal constant DISPATCHER = 0x418e0af7c750Ba5cbffC5C2a8398591755926A29;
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

    /// The default pathway prices OP->Avalanche, so no endpoint.setConfig is needed for this chain.
    function test_opToAvalanche_defaultPathwayIsQuotable() public view {
        bytes memory message = RecoveryMessageLib.encode(RecoveryMessageLib.Payload({
            safe: address(0xA11CE), token: address(0xB0B), recipient: address(0xCAFE), salt: bytes32(uint256(1))
        }));
        // LZ v2 type-3 options: one executor lzReceive option.
        bytes memory options = abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), DEST_GAS_WITH_DEPLOY);

        MessagingParams memory params = MessagingParams({
            dstEid: AVALANCHE_EID,
            receiver: _toBytes32(DISPATCHER),
            message: message,
            options: options,
            payInLzToken: false
        });

        ILayerZeroEndpointV2 endpoint = module.endpoint();
        MessagingFee memory fee = endpoint.quote(params, address(module));
        assertGt(fee.nativeFee, 0, "OP->Avalanche: quote returned zero native fee");
        // The backend rejects a recovery whose LZ fee is above 0.005 ETH (RECOVERY_LZ_FEE_CAP).
        assertLt(fee.nativeFee, 0.005 ether, "OP->Avalanche: quote is above the backend fee cap");
    }

    /// setPeer (owner-gated) opens the recover() destEid gate.
    function test_setPeer() public {
        assertEq(module.peers(AVALANCHE_EID), bytes32(0), "Avalanche peer already set?");

        vm.prank(module.owner()); // operating safe
        module.setPeer(AVALANCHE_EID, _toBytes32(DISPATCHER));

        assertEq(module.peers(AVALANCHE_EID), _toBytes32(DISPATCHER), "Avalanche peer not set");
    }

    function _toBytes32(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }
}

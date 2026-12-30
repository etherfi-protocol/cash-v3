// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { OAppSenderUpgradeable, MessagingFee, MessagingReceipt } from "@layerzerolabs/oapp-evm-upgradeable/contracts/oapp/OAppSenderUpgradeable.sol";
import { OAppCoreUpgradeable } from "@layerzerolabs/oapp-evm-upgradeable/contracts/oapp/OAppCoreUpgradeable.sol";

import { IEtherFiSafe } from "../../interfaces/IEtherFiSafe.sol";
import { IAssetRecoveryModule } from "../../interfaces/IAssetRecoveryModule.sol";
import { RecoveryMessageLib } from "../../libraries/RecoveryMessageLib.sol";
import { UpgradeableProxy } from "../../utils/UpgradeableProxy.sol";
import { ModuleBase } from "../ModuleBase.sol";

/**
 * @title AssetRecoveryModule
 * @author ether.fi
 * @notice Safe module on Optimism for recovering ERC20 funds stuck in a wrong-chain TopUp.
 * @dev Owners sign and dispatch the LayerZero v2 message in a single call. Amount is not signed;
 *      the destination sweeps whatever balance is present at delivery.
 */
contract AssetRecoveryModule is IAssetRecoveryModule, ModuleBase, OAppSenderUpgradeable, UpgradeableProxy {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _dataProvider, address _endpoint) ModuleBase(_dataProvider) OAppCoreUpgradeable(_endpoint) {
        _disableInitializers();
    }

    /// @notice Initialize the proxy. `_delegate` is the OApp owner.
    function initialize(address _delegate, address _roleRegistry) external initializer {
        __Ownable_init(_delegate);
        __OAppCore_init(_delegate);
        __UpgradeableProxy_init(_roleRegistry);
    }

    function setupModule(bytes calldata) external override {}

    /**
     * @notice Submit and dispatch a cross-chain ERC20 recovery in a single call.
     * @param safeSalt CREATE3 salt that produced this safe (and the matching TopUp on dest).
     *                 Bound into the signed digest and forwarded over LZ so the dispatcher
     *                 can lazily deploy TopUp on the dest chain if it isn't there yet.
     * @param lzOptions LayerZero v2 options (executor/gas). Bound into the signed digest to
     *                  prevent gas-grief replays with cheaper options. Must be sized for the
     *                  worst case (deploy TopUp + sweep), since the sender doesn't know which
     *                  branch will run on the dest.
     * @return lzGuid LayerZero v2 message GUID for delivery tracking.
     */
    function recover(
        address safe,
        address token,
        address recipient,
        bytes32 safeSalt,
        uint32 destEid,
        bytes calldata lzOptions,
        address[] calldata signers,
        bytes[] calldata signatures
    ) external payable whenNotPaused onlyEtherFiSafe(safe) returns (bytes32 lzGuid) {
        if (recipient == address(0)) revert InvalidRecipient();
        if (token == address(0)) revert InvalidToken();
        if (peers(destEid) == bytes32(0)) revert InvalidDestEid();

        _verifyRecoverySignatures(safe, token, recipient, safeSalt, destEid, lzOptions, signers, signatures);

        lzGuid = _dispatchRecovery(safe, token, recipient, safeSalt, destEid, lzOptions);

        emit RecoverySent(safe, lzGuid, token, recipient, destEid);
    }

    /// @dev Extracted from `recover` to dodge stack-too-deep. Excess msg.value is refunded
    ///      via the overridden `_payNative`.
    function _dispatchRecovery(
        address safe,
        address token,
        address recipient,
        bytes32 safeSalt,
        uint32 destEid,
        bytes calldata lzOptions
    ) internal returns (bytes32) {
        bytes memory message = RecoveryMessageLib.encode(RecoveryMessageLib.Payload({
            safe: safe,
            token: token,
            recipient: recipient,
            salt: safeSalt
        }));

        MessagingFee memory fee = _quote(destEid, message, lzOptions, false);

        MessagingReceipt memory receipt = _lzSend(
            destEid,
            message,
            lzOptions,
            fee,
            payable(msg.sender)
        );

        return receipt.guid;
    }

    /// @dev Refunds excess msg.value over the quoted fee. Base impl requires strict equality;
    ///      we relax it so callers can over-fund to absorb gas-price drift.
    function _payNative(uint256 _nativeFee) internal override returns (uint256 nativeFee) {
        if (msg.value < _nativeFee) revert NotEnoughNative(msg.value);
        if (msg.value > _nativeFee) {
            (bool ok, ) = payable(msg.sender).call{ value: msg.value - _nativeFee }("");
            if (!ok) revert RefundFailed();
        }
        return _nativeFee;
    }

    /// @dev Extracted from `recover` to dodge stack-too-deep.
    function _verifyRecoverySignatures(
        address safe,
        address token,
        address recipient,
        bytes32 safeSalt,
        uint32 destEid,
        bytes calldata lzOptions,
        address[] calldata signers,
        bytes[] calldata signatures
    ) internal {
        bytes32 digest = keccak256(abi.encode(
            block.chainid,
            address(this),
            _useNonce(safe),
            safe,
            token,
            recipient,
            safeSalt,
            destEid,
            keccak256(lzOptions)
        ));
        if (!IEtherFiSafe(safe).checkSignatures(digest, signers, signatures)) revert InvalidSignature();
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { IEtherFiSafe } from "../interfaces/IEtherFiSafe.sol";
import { IL1CoreMessaging, IZkLighter } from "../interfaces/ILighter.sol";
import { IRoleRegistry } from "../interfaces/IRoleRegistry.sol";
import { ITradingSafeLighterModule } from "../interfaces/ITradingSafeLighterModule.sol";
import { ModuleBase } from "../modules/ModuleBase.sol";

/**
 * @title TradingSafeLighterModule
 * @author ether.fi
 * @notice Safe module on Ethereum mainnet through which a TradingSafe operates the Lighter perps
 *         account it owns: register the trading key, deposit USDC, and request a withdrawal.
 * @dev Every call the safe makes is encoded here: fixed Lighter contracts, USDC, the perps route,
 *      one key slot, and the account index Lighter records for the safe. Nothing is caller-supplied
 *      beyond the key, the amount and the deadline, all of which the owner quorum signs.
 * @dev The relayer is untrusted, so owner-signed functions are permissionless. Replay protection is
 *      the safe nonce. Pausing stops `registerKey` and `deposit` only; `forceWithdraw` and
 *      `emergencyRevoke` stay available.
 */
contract TradingSafeLighterModule is ITradingSafeLighterModule, ModuleBase, Pausable {
    using MessageHashUtils for bytes32;

    /// @notice Role allowed to cut off a safe's trading key.
    bytes32 public constant TRADING_SAFE_LIGHTER_REVOKE_ROLE = keccak256("TRADING_SAFE_LIGHTER_REVOKE_ROLE");

    uint16 public constant USDC_ASSET_INDEX = 3;
    uint8 public constant ROUTE_PERPS = 0;
    /// @notice The one Lighter key slot this module writes.
    uint8 public constant API_KEY_INDEX = 4;
    uint256 private constant PUB_KEY_LENGTH = 40;
    uint64 private constant GOLDILOCKS_MODULUS = 0xffffffff00000001;

    IZkLighter public immutable zkLighter;
    IL1CoreMessaging public immutable l1CoreMessaging;
    address public immutable usdc;

    // The unusable key, split because a 40-byte value does not fit one immutable.
    bytes32 private immutable revokedKeyHead;
    bytes8 private immutable revokedKeyTail;

    /// @notice Incremented on every revoke and bound into the registration digest, so a registration
    ///         signed for the current epoch cannot be submitted after a revoke.
    mapping(address safe => uint256 epoch) public keyEpoch;

    bytes32 private constant REGISTER_KEY_SIG = keccak256("TradingSafeLighterModule.registerKey");
    bytes32 private constant DEPOSIT_SIG = keccak256("TradingSafeLighterModule.deposit");
    bytes32 private constant FORCE_WITHDRAW_SIG = keccak256("TradingSafeLighterModule.forceWithdraw");

    /**
     * @param _zkLighter Lighter's collateral contract.
     * @param _l1CoreMessaging Lighter's messaging contract.
     * @param _revokedPubKey 40-byte Lighter public key nobody holds the private key for.
     * @param _dataProvider EtherFi data provider (resolves the safe factory and role registry).
     */
    constructor(address _zkLighter, address _l1CoreMessaging, bytes memory _revokedPubKey, address _dataProvider) ModuleBase(_dataProvider) {
        if (_zkLighter == address(0) || _l1CoreMessaging == address(0) || _revokedPubKey.length != PUB_KEY_LENGTH) revert InvalidConfiguration();

        _checkPubKey(_revokedPubKey);

        (address token,,,,,) = IZkLighter(_zkLighter).assetConfigs(USDC_ASSET_INDEX);
        if (token == address(0)) revert InvalidConfiguration();

        zkLighter = IZkLighter(_zkLighter);
        l1CoreMessaging = IL1CoreMessaging(_l1CoreMessaging);
        usdc = token;

        bytes32 head;
        bytes8 tail;
        assembly {
            head := mload(add(_revokedPubKey, 0x20))
            tail := mload(add(_revokedPubKey, 0x40))
        }
        revokedKeyHead = head;
        revokedKeyTail = tail;
    }

    function setupModule(bytes calldata) external override { }

    /// @notice The key `emergencyRevoke` writes into the trading-key slot.
    function revokedPubKey() public view returns (bytes memory) {
        return abi.encodePacked(revokedKeyHead, revokedKeyTail);
    }

    /// @inheritdoc ITradingSafeLighterModule
    function registerKey(address safe, bytes calldata pubKey, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external whenNotPaused onlyEtherFiSafe(safe) {
        uint48 accountIndex = _accountIndex(safe);
        _verifySignatures(safe, REGISTER_KEY_SIG, keccak256(abi.encode(keccak256(pubKey), keyEpoch[safe])), deadline, signers, signatures);

        _exec(safe, address(l1CoreMessaging), abi.encodeCall(IL1CoreMessaging.changePubKey, (accountIndex, API_KEY_INDEX, pubKey)));

        emit KeyRegistrationRequested(safe, accountIndex, pubKey);
    }

    /// @inheritdoc ITradingSafeLighterModule
    function deposit(address safe, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external whenNotPaused onlyEtherFiSafe(safe) {
        if (amount == 0) revert InvalidAmount();
        _verifySignatures(safe, DEPOSIT_SIG, bytes32(amount), deadline, signers, signatures);

        uint256 balanceBefore = IERC20(usdc).balanceOf(safe);
        if (balanceBefore < amount) revert InsufficientBalance();

        address[] memory to = new address[](4);
        uint256[] memory values = new uint256[](4);
        bytes[] memory data = new bytes[](4);

        to[0] = usdc;
        data[0] = abi.encodeCall(IERC20.approve, (address(zkLighter), 0));
        to[1] = usdc;
        data[1] = abi.encodeCall(IERC20.approve, (address(zkLighter), amount));
        to[2] = address(zkLighter);
        data[2] = abi.encodeCall(IZkLighter.deposit, (safe, USDC_ASSET_INDEX, ROUTE_PERPS, amount));
        to[3] = usdc;
        data[3] = abi.encodeCall(IERC20.approve, (address(zkLighter), 0));

        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);

        if (balanceBefore - IERC20(usdc).balanceOf(safe) != amount) revert DepositTransferFailed();

        emit Deposited(safe, amount);
    }

    /// @inheritdoc ITradingSafeLighterModule
    function forceWithdraw(address safe, uint64 baseAmount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external onlyEtherFiSafe(safe) {
        if (baseAmount == 0) revert InvalidAmount();
        uint48 accountIndex = _accountIndex(safe);
        _verifySignatures(safe, FORCE_WITHDRAW_SIG, bytes32(uint256(baseAmount)), deadline, signers, signatures);

        _exec(safe, address(l1CoreMessaging), abi.encodeCall(IL1CoreMessaging.withdraw, (accountIndex, USDC_ASSET_INDEX, ROUTE_PERPS, baseAmount)));

        emit WithdrawRequested(safe, accountIndex, baseAmount);
    }

    /// @inheritdoc ITradingSafeLighterModule
    function emergencyRevoke(address safe) external onlyEtherFiSafe(safe) {
        if (!_roleRegistry().hasRole(TRADING_SAFE_LIGHTER_REVOKE_ROLE, msg.sender)) revert OnlyRevokeRole();
        uint48 accountIndex = _accountIndex(safe);
        uint256 epoch = ++keyEpoch[safe];

        address[] memory to = new address[](2);
        uint256[] memory values = new uint256[](2);
        bytes[] memory data = new bytes[](2);

        to[0] = address(l1CoreMessaging);
        data[0] = abi.encodeCall(IL1CoreMessaging.changePubKey, (accountIndex, API_KEY_INDEX, revokedPubKey()));
        to[1] = address(l1CoreMessaging);
        data[1] = abi.encodeCall(IL1CoreMessaging.cancelAllOrders, (accountIndex));

        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);

        emit KeyRevocationRequested(safe, accountIndex, epoch);
    }

    /// @notice Pause key registration and deposits. PAUSER role only.
    function pause() external {
        _roleRegistry().onlyPauser(msg.sender);
        _pause();
    }

    /// @notice Unpause key registration and deposits. UNPAUSER role only.
    function unpause() external {
        _roleRegistry().onlyUnpauser(msg.sender);
        _unpause();
    }

    /// @dev Lighter's own key checks: not all zeros, and each of the five little-endian 8-byte limbs
    ///      below the field modulus. A key failing them would make every revoke revert.
    function _checkPubKey(bytes memory pubKey) private pure {
        bool nonZero;
        for (uint256 i = 0; i < PUB_KEY_LENGTH; i += 8) {
            uint64 limb;
            for (uint256 j = 8; j > 0; --j) {
                limb = (limb << 8) | uint8(pubKey[i + j - 1]);
            }
            if (limb >= GOLDILOCKS_MODULUS) revert InvalidConfiguration();
            if (limb != 0) nonZero = true;
        }
        if (!nonZero) revert InvalidConfiguration();
    }

    /// @dev Read from Lighter rather than taken as input: Lighter does not check that an account
    ///      index passed to it belongs to the caller.
    function _accountIndex(address safe) private view returns (uint48) {
        uint48 accountIndex = zkLighter.addressToAccountIndex(safe);
        if (accountIndex == 0) revert NoLighterAccount();
        return accountIndex;
    }

    function _exec(address safe, address target, bytes memory callData) private {
        address[] memory to = new address[](1);
        uint256[] memory values = new uint256[](1);
        bytes[] memory data = new bytes[](1);
        to[0] = target;
        data[0] = callData;
        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);
    }

    /// @dev Verifies the owner quorum and consumes a safe nonce. The digest binds the action, chain,
    ///      module, safe, the action's own arguments and the deadline.
    function _verifySignatures(address safe, bytes32 actionSig, bytes32 requestHash, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) private {
        if (block.timestamp > deadline) revert RequestExpired();
        bytes32 digest = keccak256(abi.encodePacked(actionSig, block.chainid, address(this), IEtherFiSafe(safe).useNonce(), safe, requestHash, deadline)).toEthSignedMessageHash();
        if (!IEtherFiSafe(safe).checkSignatures(digest, signers, signatures)) revert InvalidSignature();
    }

    function _roleRegistry() private view returns (IRoleRegistry) {
        return IRoleRegistry(etherFiDataProvider.roleRegistry());
    }
}

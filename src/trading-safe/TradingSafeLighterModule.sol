// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import { IEtherFiSafe } from "../interfaces/IEtherFiSafe.sol";
import { IL1CoreMessaging, IZkLighter } from "../interfaces/ILighter.sol";
import { ITradingSafeLighterModule } from "../interfaces/ITradingSafeLighterModule.sol";
import { ModuleBase } from "../modules/ModuleBase.sol";
import { UpgradeableProxy } from "../utils/UpgradeableProxy.sol";

/**
 * @title TradingSafeLighterModule
 * @author ether.fi
 * @notice Safe module on Ethereum mainnet through which a TradingSafe operates the Lighter accounts
 *         it owns: register the trading key, deposit any asset Lighter lists, and request
 *         withdrawals and public pool share burns through Lighter's Ethereum contracts.
 * @dev Every call the safe makes is encoded here against fixed Lighter contracts and one key slot.
 *      Deposits always credit the safe itself. The owner quorum signs every other input.
 * @dev The relayer is untrusted, so owner-signed functions are permissionless. Replay protection is
 *      the safe nonce.
 * @dev Deposits and key registration each have their own pause. A problem at Lighter calls for
 *      stopping deposits while owners can still set a key to manage open positions; a problem with
 *      key registration calls for the reverse. The whole-module `pause()` stops both.
 *      `forceWithdraw`, `forceBurnShares` and `emergencyRevoke` cannot be paused.
 * @dev Runs behind a UUPS proxy that the RoleRegistry owner can upgrade. The proxy holds the key
 *      epochs and pause flags; the Lighter addresses and the revoked key are immutables of the
 *      implementation.
 */
contract TradingSafeLighterModule is ITradingSafeLighterModule, ModuleBase, UpgradeableProxy {
    using MessageHashUtils for bytes32;
    using SafeCast for uint256;

    /// @notice Role allowed to cut off a safe's trading key.
    bytes32 public constant TRADING_SAFE_LIGHTER_REVOKE_ROLE = keccak256("TRADING_SAFE_LIGHTER_REVOKE_ROLE");

    /// @notice Lighter's asset index for ETH, the one asset deposited as call value.
    uint16 public constant NATIVE_ASSET_INDEX = 1;
    /// @notice The one Lighter key slot this module writes.
    uint8 public constant API_KEY_INDEX = 4;
    /// @notice Highest Lighter master account index; sub-accounts and pools are numbered above it.
    uint48 public constant MAX_MASTER_ACCOUNT_INDEX = 2 ** 47 - 1;
    /// @dev Byte length of a Lighter public key: five 8-byte limbs.
    uint256 private constant PUB_KEY_LENGTH = 40;
    /// @dev keccak256 of the one revoked key this module accepts at deploy.
    bytes32 private constant REVOKED_KEY_HASH = 0x51f7fd1f61aa549faf854e44eb955e727ef416c84498c65a9780bf6ea8dd0060;

    /// @notice Lighter's collateral contract: deposits, asset configs and the owner-to-account lookup.
    IZkLighter public immutable zkLighter;
    /// @notice Lighter's messaging contract: key changes, order cancels and forced exits.
    IL1CoreMessaging public immutable l1CoreMessaging;

    // The unusable key, split because a 40-byte value does not fit one immutable.
    bytes32 private immutable revokedKeyHead;
    bytes8 private immutable revokedKeyTail;

    /// @custom:storage-location erc7201:etherfi.storage.TradingSafeLighterModule
    struct TradingSafeLighterModuleStorage {
        /// @notice Number of revokes per safe
        mapping(address safe => uint256 epoch) keyEpoch;
        /// @notice Each action's own pause switch
        mapping(Action action => bool isPaused) paused;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.TradingSafeLighterModule")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant TradingSafeLighterModuleStorageLocation = 0xc12186a3c98b791eb6a24a972b4e3a7df6641bcb45ea7e97d69e248f00df0f00;

    /// @dev Per-action tags bound into the signed digest, so a signature for one action cannot be
    ///      used for another.
    bytes32 private constant REGISTER_KEY_SIG = keccak256("TradingSafeLighterModule.registerKey");
    bytes32 private constant DEPOSIT_SIG = keccak256("TradingSafeLighterModule.deposit");
    bytes32 private constant FORCE_WITHDRAW_SIG = keccak256("TradingSafeLighterModule.forceWithdraw");
    bytes32 private constant FORCE_BURN_SHARES_SIG = keccak256("TradingSafeLighterModule.forceBurnShares");

    /// @dev Reverts with `ActionPaused` while `action` is paused.
    modifier whenActionNotPaused(Action action) {
        if (paused(action)) revert ActionPaused(action);
        _;
    }

    /**
     * @param _zkLighter Lighter's collateral contract.
     * @param _l1CoreMessaging Lighter's messaging contract.
     * @param _revokedPubKey 40-byte Lighter public key nobody holds the private key for. It is
     *        derived from a hash, not from a private key: limb i (0 to 4) is the first 8 bytes of
     *        sha256("ether.fi revoked Lighter trading key|<counter>|<i>"), stored unchanged. Lighter
     *        reads each limb as a little-endian number. The counter is the lowest from 0 whose five
     *        limbs are below the field modulus and decode to a point on Lighter's curve. That is 2.
     * @param _dataProvider EtherFi data provider (resolves the safe factory).
     * @custom:oz-upgrades-unsafe-allow constructor
     */
    constructor(address _zkLighter, address _l1CoreMessaging, bytes memory _revokedPubKey, address _dataProvider) ModuleBase(_dataProvider) {
        if (_zkLighter == address(0) || _l1CoreMessaging == address(0) || keccak256(_revokedPubKey) != REVOKED_KEY_HASH) revert InvalidConfiguration();

        zkLighter = IZkLighter(_zkLighter);
        l1CoreMessaging = IL1CoreMessaging(_l1CoreMessaging);

        uint64 tail;
        for (uint256 i = 32; i < PUB_KEY_LENGTH; ++i) {
            tail = (tail << 8) | uint8(_revokedPubKey[i]);
        }
        revokedKeyHead = bytes32(_revokedPubKey);
        revokedKeyTail = bytes8(tail);
        _disableInitializers();
    }

    /**
     * @notice Initializes the proxy.
     * @param _roleRegistry Role registry behind the upgrade, pause and revoke checks. Must be the
     *        data provider's.
     */
    function initialize(address _roleRegistry) external initializer {
        if (_roleRegistry != address(etherFiDataProvider.roleRegistry())) revert InvalidConfiguration();
        __UpgradeableProxy_init(_roleRegistry);
    }

    /// @notice No per-safe setup. Present because `ModuleBase` requires it.
    function setupModule(bytes calldata) external override { }

    /// @notice The key `emergencyRevoke` writes into the trading-key slot.
    function revokedPubKey() public view returns (bytes memory) {
        return abi.encodePacked(revokedKeyHead, revokedKeyTail);
    }

    /// @notice Incremented on every revoke and bound into the registration and deposit digests, so
    ///         one signed for the current epoch cannot be submitted after a revoke.
    function keyEpoch(address safe) public view returns (uint256) {
        return _getTradingSafeLighterModuleStorage().keyEpoch[safe];
    }

    /// @notice Whether an action is paused, by its own switch or by the whole-module pause. Only
    ///         deposits and key registration can be.
    function paused(Action action) public view returns (bool) {
        return paused() || _getTradingSafeLighterModuleStorage().paused[action];
    }

    /**
     * @notice Registers `pubKey` in the trading-key slot of the safe's Lighter master account.
     * @param safe TradingSafe that owns the Lighter account.
     * @param pubKey 40-byte Lighter public key.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the registration digest.
     */
    function registerKey(address safe, bytes calldata pubKey, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external whenActionNotPaused(Action.RegisterKey) onlyEtherFiSafe(safe) {
        _verifySignatures(safe, REGISTER_KEY_SIG, keccak256(abi.encode(keccak256(pubKey), keyEpoch(safe))), deadline, signers, signatures);
        uint48 accountIndex = _masterAccountIndex(safe);

        _exec(safe, address(l1CoreMessaging), 0, abi.encodeCall(IL1CoreMessaging.changePubKey, (accountIndex, API_KEY_INDEX, pubKey)));

        emit KeyRegistrationRequested(safe, accountIndex, pubKey);
    }

    /**
     * @notice Deposits exactly `amount` of a Lighter asset from the safe into its own Lighter account.
     * @param safe TradingSafe to debit and to credit on Lighter.
     * @param assetIndex Lighter asset index. Index 1 is ETH.
     * @param routeType Lighter balance to credit: 0 perps, 1 spot.
     * @param amount Amount in token units.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the deposit digest.
     */
    function deposit(address safe, uint16 assetIndex, uint8 routeType, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external whenActionNotPaused(Action.Deposit) onlyEtherFiSafe(safe) {
        if (amount == 0) revert InvalidAmount();
        _verifySignatures(safe, DEPOSIT_SIG, _depositHash(safe, assetIndex, routeType, amount), deadline, signers, signatures);

        bytes memory depositCall = abi.encodeCall(IZkLighter.deposit, (safe, assetIndex, routeType, amount));
        if (assetIndex == NATIVE_ASSET_INDEX) {
            _depositNative(safe, amount, depositCall);
        } else {
            _depositToken(safe, assetIndex, amount, depositCall);
        }

        emit Deposited(safe, assetIndex, routeType, amount);
    }

    /**
     * @notice Requests a withdrawal from one of the safe's Lighter accounts through Lighter's
     *         Ethereum contract. Lighter pays withdrawals to the owner of the master account,
     *         which is the safe.
     * @dev Lighter credits a processed withdrawal to a pending balance on its collateral contract.
     *      Anyone can call `withdrawPendingBalance` there, and it pays the safe.
     * @param safe TradingSafe that owns the Lighter account.
     * @param accountIndex The safe's master account or one of its sub-accounts.
     * @param assetIndex Lighter asset index.
     * @param routeType Lighter balance to debit: 0 perps, 1 spot.
     * @param amount Amount in token units; a whole number of the asset's Lighter ticks.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the withdrawal digest.
     */
    function forceWithdraw(address safe, uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external onlyEtherFiSafe(safe) {
        _checkAccountIndex(safe, accountIndex);
        _verifySignatures(safe, FORCE_WITHDRAW_SIG, keccak256(abi.encode(accountIndex, assetIndex, routeType, amount)), deadline, signers, signatures);

        uint64 baseAmount = _toTicks(assetIndex, amount);
        _exec(safe, address(l1CoreMessaging), 0, abi.encodeCall(IL1CoreMessaging.withdraw, (accountIndex, assetIndex, routeType, baseAmount)));

        emit WithdrawRequested(safe, accountIndex, assetIndex, routeType, amount);
    }

    /**
     * @notice Requests a burn of public pool shares held by one of the safe's Lighter accounts
     *         through Lighter's Ethereum contract.
     * @param safe TradingSafe that owns the Lighter account.
     * @param accountIndex The safe's master account or one of its sub-accounts.
     * @param publicPoolIndex Lighter account index of the public pool.
     * @param shareAmount Number of shares to burn.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the burn digest.
     */
    function forceBurnShares(address safe, uint48 accountIndex, uint48 publicPoolIndex, uint64 shareAmount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external onlyEtherFiSafe(safe) {
        if (shareAmount == 0) revert InvalidAmount();
        _checkAccountIndex(safe, accountIndex);
        bytes32 requestHash = keccak256(abi.encode(accountIndex, publicPoolIndex, shareAmount));
        _verifySignatures(safe, FORCE_BURN_SHARES_SIG, requestHash, deadline, signers, signatures);

        _exec(safe, address(l1CoreMessaging), 0, abi.encodeCall(IL1CoreMessaging.burnShares, (accountIndex, publicPoolIndex, shareAmount)));

        emit BurnSharesRequested(safe, accountIndex, publicPoolIndex, shareAmount);
    }

    /**
     * @notice Voids key registrations and deposits signed for the current key epoch, then replaces
     *         the trading key of the safe's master account with the fixed unusable key and cancels
     *         its open orders. Sub-accounts hold no key this module can set.
     * @dev Protects against a compromised trading key, not a compromised owner quorum: owners can
     *      sign a new `registerKey` afterwards. Pausing `RegisterKey` blocks that, for every safe.
     * @param safe TradingSafe whose trading key is cut off.
     */
    function emergencyRevoke(address safe) external onlyEtherFiSafe(safe) {
        if (!roleRegistry().hasRole(TRADING_SAFE_LIGHTER_REVOKE_ROLE, msg.sender)) revert OnlyRevokeRole();

        // Raised even when there is no Lighter account yet, so anything signed so far cannot
        // register a key once the account opens.
        uint256 epoch = ++_getTradingSafeLighterModuleStorage().keyEpoch[safe];
        uint48 accountIndex = zkLighter.addressToAccountIndex(safe);
        emit KeyRevocationRequested(safe, accountIndex, epoch);
        if (accountIndex == 0) return;

        address[] memory to = new address[](2);
        uint256[] memory values = new uint256[](2);
        bytes[] memory data = new bytes[](2);

        to[0] = address(l1CoreMessaging);
        data[0] = abi.encodeCall(IL1CoreMessaging.changePubKey, (accountIndex, API_KEY_INDEX, revokedPubKey()));
        to[1] = address(l1CoreMessaging);
        data[1] = abi.encodeCall(IL1CoreMessaging.cancelAllOrders, (accountIndex));

        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);
    }

    /// @notice Pause deposits or key registration. PAUSER role only.
    function pause(Action action) external {
        roleRegistry().onlyPauser(msg.sender);
        _getTradingSafeLighterModuleStorage().paused[action] = true;
        emit Paused(action);
    }

    /// @notice Clear an action's own pause. The whole-module pause is separate. UNPAUSER role only.
    function unpause(Action action) external {
        roleRegistry().onlyUnpauser(msg.sender);
        _getTradingSafeLighterModuleStorage().paused[action] = false;
        emit Unpaused(action);
    }

    /// @dev The deposit arguments the owners sign, with the current key epoch so a revoke voids them.
    function _depositHash(address safe, uint16 assetIndex, uint8 routeType, uint256 amount) private view returns (bytes32) {
        return keccak256(abi.encode(assetIndex, routeType, amount, keyEpoch(safe)));
    }

    /// @dev Sends `amount` of ETH from the safe with Lighter's deposit call, then checks the safe's
    ///      balance fell by exactly `amount`.
    function _depositNative(address safe, uint256 amount, bytes memory depositCall) private {
        uint256 balanceBefore = safe.balance;
        if (balanceBefore < amount) revert InsufficientBalance();

        _exec(safe, address(zkLighter), amount, depositCall);

        if (balanceBefore - safe.balance != amount) revert DepositTransferFailed();
    }

    /// @dev Looks up the token for `assetIndex`, approves Lighter for exactly `amount`, deposits, clears
    ///      the approval, then checks the safe's balance fell by exactly `amount`.
    function _depositToken(address safe, uint16 assetIndex, uint256 amount, bytes memory depositCall) private {
        (address token,,,,,) = zkLighter.assetConfigs(assetIndex);
        if (token == address(0)) revert InvalidAsset();

        uint256 balanceBefore = IERC20(token).balanceOf(safe);
        if (balanceBefore < amount) revert InsufficientBalance();

        address[] memory to = new address[](4);
        uint256[] memory values = new uint256[](4);
        bytes[] memory data = new bytes[](4);

        to[0] = token;
        data[0] = abi.encodeCall(IERC20.approve, (address(zkLighter), 0));
        to[1] = token;
        data[1] = abi.encodeCall(IERC20.approve, (address(zkLighter), amount));
        to[2] = address(zkLighter);
        data[2] = depositCall;
        to[3] = token;
        data[3] = abi.encodeCall(IERC20.approve, (address(zkLighter), 0));

        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);

        if (balanceBefore - IERC20(token).balanceOf(safe) != amount) revert DepositTransferFailed();
    }

    /// @dev Lighter's withdraw takes the amount in the asset's ticks; owners sign token units.
    function _toTicks(uint16 assetIndex, uint256 amount) private view returns (uint64) {
        (,,, uint128 tickSize,,) = zkLighter.assetConfigs(assetIndex);
        if (tickSize == 0) revert InvalidAsset();
        if (amount == 0 || amount % tickSize != 0) revert InvalidAmount();
        return (amount / tickSize).toUint64();
    }

    /// @dev The safe's Lighter master account index. Reverts with `NoLighterAccount` when Lighter has
    ///      none for the safe, which is the case until its first deposit is processed.
    function _masterAccountIndex(address safe) private view returns (uint48) {
        uint48 accountIndex = zkLighter.addressToAccountIndex(safe);
        if (accountIndex == 0) revert NoLighterAccount();
        return accountIndex;
    }

    /// @dev A master-range index must be the safe's own. Sub-account ownership is not readable on
    ///      Ethereum; Lighter drops a request that names a sub-account of another master.
    function _checkAccountIndex(address safe, uint48 accountIndex) private view {
        uint48 master = _masterAccountIndex(safe);
        if (accountIndex <= MAX_MASTER_ACCOUNT_INDEX && accountIndex != master) revert InvalidAccountIndex();
    }

    /// @dev Makes the safe call `target` with `value` and `callData`.
    function _exec(address safe, address target, uint256 value, bytes memory callData) private {
        address[] memory to = new address[](1);
        uint256[] memory values = new uint256[](1);
        bytes[] memory data = new bytes[](1);
        to[0] = target;
        values[0] = value;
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

    /// @dev Returns the storage struct from the ERC-7201 namespaced slot.
    function _getTradingSafeLighterModuleStorage() private pure returns (TradingSafeLighterModuleStorage storage $) {
        assembly {
            $.slot := TradingSafeLighterModuleStorageLocation
        }
    }
}

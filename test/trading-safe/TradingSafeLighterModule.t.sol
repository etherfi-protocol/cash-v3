// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { ITradingSafeLighterModule } from "../../src/interfaces/ITradingSafeLighterModule.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { TradingSafe } from "../../src/trading-safe/TradingSafe.sol";
import { TradingSafeFactory } from "../../src/trading-safe/TradingSafeFactory.sol";
import { TradingSafeLighterModule } from "../../src/trading-safe/TradingSafeLighterModule.sol";
import { TradingSafeTestBase } from "./TradingSafeTestBase.t.sol";

/// @dev Stand-in for Lighter's collateral contract: records the account index per owner and pulls
///      the deposit from the caller. `pullOverride` models a deposit that debits a different amount.
contract MockZkLighter {
    address public usdc;
    mapping(address => uint48) public addressToAccountIndex;
    mapping(address => uint256) public credited;
    uint256 public pullOverride;
    bool public usePullOverride;

    constructor(address _usdc) {
        usdc = _usdc;
    }

    function setAccountIndex(address owner, uint48 index) external {
        addressToAccountIndex[owner] = index;
    }

    function setUsdc(address _usdc) external {
        usdc = _usdc;
    }

    function setPullOverride(uint256 v) external {
        pullOverride = v;
        usePullOverride = true;
    }

    function assetConfigs(uint16 assetIndex) external view returns (address, uint8, uint56, uint128, uint64, uint64) {
        return (assetIndex == 3 ? usdc : address(0), 1, 1, 1, type(uint64).max, 1);
    }

    function deposit(address to, uint16 assetIndex, uint8 routeType, uint256 amount) external payable {
        require(assetIndex == 3 && routeType == 0, "asset/route");
        IERC20(usdc).transferFrom(msg.sender, address(this), usePullOverride ? pullOverride : amount);
        credited[to] += amount;
    }
}

/// @dev Stand-in for Lighter's messaging contract: records each request with its caller.
contract MockL1CoreMessaging {
    struct KeyChange {
        address caller;
        uint48 accountIndex;
        uint8 apiKeyIndex;
        bytes pubKey;
    }

    KeyChange[] public keyChanges;
    address public lastWithdrawCaller;
    uint48 public lastWithdrawAccount;
    uint64 public lastWithdrawAmount;
    uint16 public lastWithdrawAsset;
    uint8 public lastWithdrawRoute;
    address public lastCancelCaller;
    uint48 public lastCancelAccount;

    function changePubKey(uint48 accountIndex, uint8 apiKeyIndex, bytes calldata pubKey) external {
        keyChanges.push(KeyChange(msg.sender, accountIndex, apiKeyIndex, pubKey));
    }

    function withdraw(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint64 baseAmount) external {
        (lastWithdrawCaller, lastWithdrawAccount, lastWithdrawAsset, lastWithdrawRoute, lastWithdrawAmount) = (msg.sender, accountIndex, assetIndex, routeType, baseAmount);
    }

    function cancelAllOrders(uint48 accountIndex) external {
        (lastCancelCaller, lastCancelAccount) = (msg.sender, accountIndex);
    }

    function keyChangeCount() external view returns (uint256) {
        return keyChanges.length;
    }
}

contract TradingSafeLighterModuleTest is TradingSafeTestBase {
    using MessageHashUtils for bytes32;

    TradingSafeFactory internal factory;
    TradingSafeLighterModule internal module;
    TradingSafe internal safe;
    MockERC20 internal usdc;
    MockZkLighter internal zkLighter;
    MockL1CoreMessaging internal messaging;

    address internal safeAddr;
    address internal relayer = makeAddr("relayer");
    address internal revoker = makeAddr("revoker");
    address internal pauser = makeAddr("pauser");
    address internal unpauser = makeAddr("unpauser");

    address internal owner1;
    uint256 internal owner1Pk;
    address internal owner2;
    uint256 internal owner2Pk;

    uint256 internal constant DEADLINE = type(uint256).max;
    uint48 internal constant ACCOUNT_INDEX = 773_287;
    bytes internal constant TRADING_KEY = hex"0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728";
    bytes internal constant REVOKED_KEY = hex"9a0bcdcf74177cd0b5cb7d03fe04d3ab679c4a632eee21ea70bc5e007276e7a08a07254215061a5d";

    bytes32 internal constant REGISTER_KEY_SIG = keccak256("TradingSafeLighterModule.registerKey");
    bytes32 internal constant DEPOSIT_SIG = keccak256("TradingSafeLighterModule.deposit");
    bytes32 internal constant FORCE_WITHDRAW_SIG = keccak256("TradingSafeLighterModule.forceWithdraw");

    function setUp() public {
        (owner1, owner1Pk) = makeAddrAndKey("owner1");
        (owner2, owner2Pk) = makeAddrAndKey("owner2");

        _setupCore();

        vm.startPrank(owner);
        factory = _deployFactory();
        _initDataProvider(address(factory));

        roleRegistry.grantRole(factory.TRADING_SAFE_FACTORY_ADMIN_ROLE(), owner);
        roleRegistry.grantRole(roleRegistry.ADMIN_TIMELOCK_ROLE(), owner);
        roleRegistry.grantRole(roleRegistry.PAUSER(), pauser);
        roleRegistry.grantRole(roleRegistry.UNPAUSER(), unpauser);

        usdc = new MockERC20("USD Coin", "USDC", 6);
        zkLighter = new MockZkLighter(address(usdc));
        messaging = new MockL1CoreMessaging();
        module = new TradingSafeLighterModule(address(zkLighter), address(messaging), REVOKED_KEY, address(dataProvider));
        roleRegistry.grantRole(module.TRADING_SAFE_LIGHTER_REVOKE_ROLE(), revoker);

        address[] memory mods = new address[](1);
        mods[0] = address(module);
        bool[] memory flags = new bool[](1);
        flags[0] = true;
        dataProvider.configureDefaultModules(mods, flags);

        address[] memory initialOwners = new address[](2);
        initialOwners[0] = owner1;
        initialOwners[1] = owner2;
        safe = _deployTradingSafe(factory, makeAddr("sourceSafe"), initialOwners, 2);
        safeAddr = address(safe);
        vm.stopPrank();

        zkLighter.setAccountIndex(safeAddr, ACCOUNT_INDEX);
    }

    // ---- Constructor ----

    function test_constructor_setsConfig() public view {
        assertEq(module.usdc(), address(usdc));
        assertEq(module.revokedPubKey(), REVOKED_KEY);
    }

    function test_constructor_revertsOnBadConfig() public {
        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(0), address(messaging), REVOKED_KEY, address(dataProvider));

        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(zkLighter), address(0), REVOKED_KEY, address(dataProvider));

        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(zkLighter), address(messaging), hex"0102", address(dataProvider));

        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(zkLighter), address(messaging), new bytes(40), address(dataProvider));

        // Second limb is 2^64 - 1, above the field modulus.
        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(zkLighter), address(messaging), hex"0102030405060708ffffffffffffffff1112131415161718191a1b1c1d1e1f202122232425262728", address(dataProvider));

        zkLighter.setUsdc(address(0));
        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(zkLighter), address(messaging), REVOKED_KEY, address(dataProvider));
    }

    // ---- registerKey ----

    function test_registerKey_setsKeyOnTheSafesOwnAccount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);

        vm.prank(relayer);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);

        (address caller, uint48 accountIndex, uint8 slot, bytes memory key) = messaging.keyChanges(0);
        assertEq(caller, safeAddr);
        assertEq(accountIndex, ACCOUNT_INDEX);
        assertEq(slot, module.API_KEY_INDEX());
        assertEq(key, TRADING_KEY);
    }

    function test_registerKey_revertsWithoutLighterAccount() public {
        zkLighter.setAccountIndex(safeAddr, 0);
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.NoLighterAccount.selector);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);
    }

    function test_registerKey_revertsForDifferentKeyThanSigned() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.registerKey(safeAddr, REVOKED_KEY, DEADLINE, signers, sigs);
    }

    function test_registerKey_revertsOnReplay() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);
    }

    function test_registerKey_revertsAfterDeadline() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), block.timestamp);
        vm.warp(block.timestamp + 1);

        vm.expectRevert(ITradingSafeLighterModule.RequestExpired.selector);
        module.registerKey(safeAddr, TRADING_KEY, block.timestamp - 1, signers, sigs);
    }

    function test_registerKey_revertsWhenPaused() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);
        vm.prank(pauser);
        module.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);
    }

    function test_registerKey_revertsForNonSafe() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);

        vm.expectRevert(ModuleBase.OnlyEtherFiSafe.selector);
        module.registerKey(makeAddr("notSafe"), TRADING_KEY, DEADLINE, signers, sigs);
    }

    // ---- deposit ----

    function test_deposit_movesExactUsdcAndLeavesNoAllowance() public {
        usdc.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(uint256(40e6)), DEADLINE);

        vm.prank(relayer);
        module.deposit(safeAddr, 40e6, DEADLINE, signers, sigs);

        assertEq(usdc.balanceOf(safeAddr), 60e6);
        assertEq(zkLighter.credited(safeAddr), 40e6);
        assertEq(usdc.allowance(safeAddr, address(zkLighter)), 0);
    }

    function test_deposit_revertsForDifferentAmountThanSigned() public {
        usdc.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(uint256(40e6)), DEADLINE);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.deposit(safeAddr, 100e6, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsOnZeroAmount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(0), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InvalidAmount.selector);
        module.deposit(safeAddr, 0, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsOnInsufficientBalance() public {
        usdc.mint(safeAddr, 10e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(uint256(40e6)), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InsufficientBalance.selector);
        module.deposit(safeAddr, 40e6, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsWhenDebitDiffersFromAmount() public {
        usdc.mint(safeAddr, 100e6);
        zkLighter.setPullOverride(39e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(uint256(40e6)), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.DepositTransferFailed.selector);
        module.deposit(safeAddr, 40e6, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsWhenPaused() public {
        usdc.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(uint256(40e6)), DEADLINE);
        vm.prank(pauser);
        module.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        module.deposit(safeAddr, 40e6, DEADLINE, signers, sigs);
    }

    // ---- forceWithdraw ----

    function test_forceWithdraw_requestsUsdcFromTheSafesOwnAccount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, bytes32(uint256(25e6)), DEADLINE);

        vm.prank(relayer);
        module.forceWithdraw(safeAddr, 25e6, DEADLINE, signers, sigs);

        assertEq(messaging.lastWithdrawCaller(), safeAddr);
        assertEq(messaging.lastWithdrawAccount(), ACCOUNT_INDEX);
        assertEq(messaging.lastWithdrawAsset(), module.USDC_ASSET_INDEX());
        assertEq(messaging.lastWithdrawRoute(), module.ROUTE_PERPS());
        assertEq(messaging.lastWithdrawAmount(), 25e6);
    }

    function test_forceWithdraw_worksWhilePaused() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, bytes32(uint256(25e6)), DEADLINE);
        vm.prank(pauser);
        module.pause();

        module.forceWithdraw(safeAddr, 25e6, DEADLINE, signers, sigs);

        assertEq(messaging.lastWithdrawAmount(), 25e6);
    }

    function test_forceWithdraw_revertsWithDepositSignature() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(uint256(25e6)), DEADLINE);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.forceWithdraw(safeAddr, 25e6, DEADLINE, signers, sigs);
    }

    function test_forceWithdraw_revertsOnZeroAmount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, bytes32(0), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InvalidAmount.selector);
        module.forceWithdraw(safeAddr, 0, DEADLINE, signers, sigs);
    }

    // ---- emergencyRevoke ----

    function test_emergencyRevoke_writesRevokedKeyAndCancelsOrders() public {
        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        (address caller, uint48 accountIndex, uint8 slot, bytes memory key) = messaging.keyChanges(0);
        assertEq(caller, safeAddr);
        assertEq(accountIndex, ACCOUNT_INDEX);
        assertEq(slot, module.API_KEY_INDEX());
        assertEq(key, REVOKED_KEY);
        assertEq(messaging.lastCancelCaller(), safeAddr);
        assertEq(messaging.lastCancelAccount(), ACCOUNT_INDEX);
        assertEq(module.keyEpoch(safeAddr), 1);
    }

    function test_emergencyRevoke_revertsWithoutRole() public {
        vm.prank(relayer);
        vm.expectRevert(ITradingSafeLighterModule.OnlyRevokeRole.selector);
        module.emergencyRevoke(safeAddr);
    }

    function test_emergencyRevoke_worksWhilePaused() public {
        vm.prank(pauser);
        module.pause();

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        assertEq(messaging.keyChangeCount(), 1);
    }

    function test_emergencyRevoke_doesNotConsumeSafeNonce() public {
        usdc.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, bytes32(uint256(40e6)), DEADLINE);

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        module.deposit(safeAddr, 40e6, DEADLINE, signers, sigs);
        assertEq(zkLighter.credited(safeAddr), 40e6);
    }

    function test_emergencyRevoke_voidsRegistrationSignedBeforeIt() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);
    }

    function test_registerKey_worksAgainAfterRevokeWithFreshSignature() public {
        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);

        (,,, bytes memory key) = messaging.keyChanges(1);
        assertEq(key, TRADING_KEY);
    }

    // ---- Pause roles ----

    function test_pause_onlyPauserAndUnpauser() public {
        vm.prank(relayer);
        vm.expectRevert();
        module.pause();

        vm.prank(pauser);
        module.pause();

        vm.prank(relayer);
        vm.expectRevert();
        module.unpause();

        vm.prank(unpauser);
        module.unpause();
        assertFalse(module.paused());
    }

    // ---- Helpers ----

    function _registerHash(bytes memory pubKey) internal view returns (bytes32) {
        return keccak256(abi.encode(keccak256(pubKey), module.keyEpoch(safeAddr)));
    }

    function _sign(bytes32 actionSig, bytes32 requestHash, uint256 deadline) internal view returns (address[] memory, bytes[] memory) {
        bytes32 digest = keccak256(abi.encodePacked(actionSig, block.chainid, address(module), safe.nonce(), safeAddr, requestHash, deadline)).toEthSignedMessageHash();

        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;
        bytes[] memory sigs = new bytes[](2);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(owner1Pk, digest);
        sigs[0] = abi.encodePacked(r, s, v);
        (v, r, s) = vm.sign(owner2Pk, digest);
        sigs[1] = abi.encodePacked(r, s, v);
        return (signers, sigs);
    }
}

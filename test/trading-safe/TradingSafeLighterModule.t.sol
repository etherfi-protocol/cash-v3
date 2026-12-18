// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { ITradingSafeLighterModule } from "../../src/interfaces/ITradingSafeLighterModule.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { TradingSafe } from "../../src/trading-safe/TradingSafe.sol";
import { TradingSafeFactory } from "../../src/trading-safe/TradingSafeFactory.sol";
import { TradingSafeLighterModule } from "../../src/trading-safe/TradingSafeLighterModule.sol";
import { TradingSafeTestBase } from "./TradingSafeTestBase.t.sol";

/// @dev Stand-in for Lighter's collateral contract: holds an asset list, records the account index
///      per owner and takes the deposit from the caller. `pullOverride` models a deposit that
///      debits a different amount.
contract MockZkLighter {
    struct Asset {
        address token;
        uint128 tickSize;
    }

    mapping(uint16 => Asset) public assets;
    mapping(address => uint48) public addressToAccountIndex;
    mapping(address => mapping(uint16 => mapping(uint8 => uint256))) public credited;
    uint256 public pullOverride;
    bool public usePullOverride;

    function setAsset(uint16 assetIndex, address token, uint128 tickSize) external {
        assets[assetIndex] = Asset(token, tickSize);
    }

    function setAccountIndex(address owner, uint48 index) external {
        addressToAccountIndex[owner] = index;
    }

    function setPullOverride(uint256 v) external {
        pullOverride = v;
        usePullOverride = true;
    }

    function assetConfigs(uint16 assetIndex) external view returns (address, uint8, uint56, uint128, uint64, uint64) {
        return (assets[assetIndex].token, 1, 1, assets[assetIndex].tickSize, type(uint64).max, 1);
    }

    function deposit(address to, uint16 assetIndex, uint8 routeType, uint256 amount) external payable {
        if (assetIndex == 1) {
            require(msg.value == amount, "value");
        } else {
            require(msg.value == 0, "value");
            IERC20(assets[assetIndex].token).transferFrom(msg.sender, address(this), usePullOverride ? pullOverride : amount);
        }
        credited[to][assetIndex][routeType] += amount;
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
    address public lastBurnCaller;
    uint48 public lastBurnAccount;
    uint48 public lastBurnPool;
    uint64 public lastBurnShares;

    function changePubKey(uint48 accountIndex, uint8 apiKeyIndex, bytes calldata pubKey) external {
        keyChanges.push(KeyChange(msg.sender, accountIndex, apiKeyIndex, pubKey));
    }

    function withdraw(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint64 baseAmount) external {
        (lastWithdrawCaller, lastWithdrawAccount, lastWithdrawAsset, lastWithdrawRoute, lastWithdrawAmount) = (msg.sender, accountIndex, assetIndex, routeType, baseAmount);
    }

    function cancelAllOrders(uint48 accountIndex) external {
        (lastCancelCaller, lastCancelAccount) = (msg.sender, accountIndex);
    }

    function burnShares(uint48 accountIndex, uint48 publicPoolIndex, uint64 shareAmount) external {
        (lastBurnCaller, lastBurnAccount, lastBurnPool, lastBurnShares) = (msg.sender, accountIndex, publicPoolIndex, shareAmount);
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
    MockERC20 internal weEth;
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
    uint48 internal constant SUB_ACCOUNT_INDEX = 281_474_976_000_001;
    uint48 internal constant POOL_INDEX = 281_474_976_710_654;
    uint16 internal constant USDC_ASSET = 3;
    uint16 internal constant WEETH_ASSET = 14;
    uint16 internal constant ETH_ASSET = 1;
    uint8 internal constant PERPS = 0;
    uint8 internal constant SPOT = 1;
    uint128 internal constant WEETH_TICK = 1e10;
    bytes internal constant TRADING_KEY = hex"0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728";
    bytes internal constant REVOKED_KEY = hex"9a0bcdcf74177cd0b5cb7d03fe04d3ab679c4a632eee21ea70bc5e007276e7a08a07254215061a5d";

    bytes32 internal constant REGISTER_KEY_SIG = keccak256("TradingSafeLighterModule.registerKey");
    bytes32 internal constant DEPOSIT_SIG = keccak256("TradingSafeLighterModule.deposit");
    bytes32 internal constant FORCE_WITHDRAW_SIG = keccak256("TradingSafeLighterModule.forceWithdraw");
    bytes32 internal constant FORCE_BURN_SHARES_SIG = keccak256("TradingSafeLighterModule.forceBurnShares");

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
        weEth = new MockERC20("Wrapped eETH", "weETH", 18);
        zkLighter = new MockZkLighter();
        zkLighter.setAsset(USDC_ASSET, address(usdc), 1);
        zkLighter.setAsset(WEETH_ASSET, address(weEth), WEETH_TICK);
        zkLighter.setAsset(ETH_ASSET, address(0), WEETH_TICK);
        messaging = new MockL1CoreMessaging();
        module = TradingSafeLighterModule(address(new UUPSProxy(address(new TradingSafeLighterModule(address(zkLighter), address(messaging), REVOKED_KEY, address(dataProvider))), abi.encodeCall(TradingSafeLighterModule.initialize, (address(roleRegistry))))));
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

    function test_constructor_storesTheRevokedKeyUnchanged() public view {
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

        // Well-formed 40-byte key that is not the revoked key.
        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(zkLighter), address(messaging), TRADING_KEY, address(dataProvider));

        // Second limb is 2^64 - 1, above the field modulus.
        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new TradingSafeLighterModule(address(zkLighter), address(messaging), hex"0102030405060708ffffffffffffffff1112131415161718191a1b1c1d1e1f202122232425262728", address(dataProvider));
    }

    // ---- registerKey ----

    function test_registerKey_setsKeyOnTheSafesMasterAccount() public {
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

    function test_registerKey_revertsWhenPausedAndWorksWhileDepositsArePaused() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);
        _pause(ITradingSafeLighterModule.Action.RegisterKey);

        vm.expectRevert(abi.encodeWithSelector(ITradingSafeLighterModule.ActionPaused.selector, ITradingSafeLighterModule.Action.RegisterKey));
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);

        vm.prank(unpauser);
        module.unpause(ITradingSafeLighterModule.Action.RegisterKey);
        _pause(ITradingSafeLighterModule.Action.Deposit);

        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);
        assertEq(messaging.keyChangeCount(), 1);
    }

    function test_registerKey_revertsForNonSafe() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);

        vm.expectRevert(ModuleBase.OnlyEtherFiSafe.selector);
        module.registerKey(makeAddr("notSafe"), TRADING_KEY, DEADLINE, signers, sigs);
    }

    // ---- deposit ----

    function test_deposit_movesExactUsdcToPerpsAndLeavesNoAllowance() public {
        usdc.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 40e6), DEADLINE);

        vm.prank(relayer);
        module.deposit(safeAddr, USDC_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);

        assertEq(usdc.balanceOf(safeAddr), 60e6);
        assertEq(zkLighter.credited(safeAddr, USDC_ASSET, PERPS), 40e6);
        assertEq(usdc.allowance(safeAddr, address(zkLighter)), 0);
    }

    function test_deposit_movesAnotherListedTokenToSpot() public {
        weEth.mint(safeAddr, 5 ether);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(WEETH_ASSET, SPOT, 2 ether), DEADLINE);

        module.deposit(safeAddr, WEETH_ASSET, SPOT, 2 ether, DEADLINE, signers, sigs);

        assertEq(weEth.balanceOf(safeAddr), 3 ether);
        assertEq(zkLighter.credited(safeAddr, WEETH_ASSET, SPOT), 2 ether);
        assertEq(weEth.allowance(safeAddr, address(zkLighter)), 0);
    }

    function test_deposit_sendsEthAsValue() public {
        vm.deal(safeAddr, 5 ether);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(ETH_ASSET, SPOT, 2 ether), DEADLINE);

        module.deposit(safeAddr, ETH_ASSET, SPOT, 2 ether, DEADLINE, signers, sigs);

        assertEq(safeAddr.balance, 3 ether);
        assertEq(address(zkLighter).balance, 2 ether);
        assertEq(zkLighter.credited(safeAddr, ETH_ASSET, SPOT), 2 ether);
    }

    function test_deposit_revertsForDifferentInputsThanSigned() public {
        usdc.mint(safeAddr, 100e6);
        weEth.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 40e6), DEADLINE);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.deposit(safeAddr, USDC_ASSET, PERPS, 100e6, DEADLINE, signers, sigs);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.deposit(safeAddr, WEETH_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.deposit(safeAddr, USDC_ASSET, SPOT, 40e6, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsOnZeroAmount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 0), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InvalidAmount.selector);
        module.deposit(safeAddr, USDC_ASSET, PERPS, 0, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsForAssetLighterDoesNotList() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(40, PERPS, 1e6), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InvalidAsset.selector);
        module.deposit(safeAddr, 40, PERPS, 1e6, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsOnInsufficientBalance() public {
        usdc.mint(safeAddr, 10e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 40e6), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InsufficientBalance.selector);
        module.deposit(safeAddr, USDC_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);

        vm.deal(safeAddr, 1 ether);
        (signers, sigs) = _sign(DEPOSIT_SIG, _depositHash(ETH_ASSET, SPOT, 2 ether), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InsufficientBalance.selector);
        module.deposit(safeAddr, ETH_ASSET, SPOT, 2 ether, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsWhenDebitDiffersFromAmount() public {
        usdc.mint(safeAddr, 100e6);
        zkLighter.setPullOverride(39e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 40e6), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.DepositTransferFailed.selector);
        module.deposit(safeAddr, USDC_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsWhenPausedAndWorksWhileKeyRegistrationIsPaused() public {
        usdc.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 40e6), DEADLINE);
        _pause(ITradingSafeLighterModule.Action.Deposit);

        vm.expectRevert(abi.encodeWithSelector(ITradingSafeLighterModule.ActionPaused.selector, ITradingSafeLighterModule.Action.Deposit));
        module.deposit(safeAddr, USDC_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);

        vm.prank(unpauser);
        module.unpause(ITradingSafeLighterModule.Action.Deposit);
        _pause(ITradingSafeLighterModule.Action.RegisterKey);

        module.deposit(safeAddr, USDC_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);
        assertEq(zkLighter.credited(safeAddr, USDC_ASSET, PERPS), 40e6);
    }

    // ---- forceWithdraw ----

    function test_forceWithdraw_convertsTokenUnitsToLighterTicks() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, WEETH_ASSET, SPOT, 2 ether), DEADLINE);

        vm.prank(relayer);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, WEETH_ASSET, SPOT, 2 ether, DEADLINE, signers, sigs);

        assertEq(messaging.lastWithdrawCaller(), safeAddr);
        assertEq(messaging.lastWithdrawAccount(), ACCOUNT_INDEX);
        assertEq(messaging.lastWithdrawAsset(), WEETH_ASSET);
        assertEq(messaging.lastWithdrawRoute(), SPOT);
        assertEq(messaging.lastWithdrawAmount(), 2 ether / WEETH_TICK);
    }

    function test_forceWithdraw_namesASubAccountWhileBothActionsArePaused() public {
        _pause(ITradingSafeLighterModule.Action.Deposit);
        _pause(ITradingSafeLighterModule.Action.RegisterKey);
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(SUB_ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6), DEADLINE);

        module.forceWithdraw(safeAddr, SUB_ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);

        assertEq(messaging.lastWithdrawAccount(), SUB_ACCOUNT_INDEX);
        assertEq(messaging.lastWithdrawAmount(), 25e6);
    }

    function test_forceWithdraw_revertsForDifferentInputsThanSigned() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6), DEADLINE);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.forceWithdraw(safeAddr, SUB_ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, USDC_ASSET, SPOT, 25e6, DEADLINE, signers, sigs);

        (signers, sigs) = _sign(DEPOSIT_SIG, _withdrawHash(ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6), DEADLINE);
        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);
    }

    function test_forceWithdraw_revertsOnAmountThatIsNotWholeTicks() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, USDC_ASSET, PERPS, 0), DEADLINE);
        vm.expectRevert(ITradingSafeLighterModule.InvalidAmount.selector);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, USDC_ASSET, PERPS, 0, DEADLINE, signers, sigs);

        (signers, sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, WEETH_ASSET, SPOT, WEETH_TICK + 1), DEADLINE);
        vm.expectRevert(ITradingSafeLighterModule.InvalidAmount.selector);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, WEETH_ASSET, SPOT, WEETH_TICK + 1, DEADLINE, signers, sigs);
    }

    function test_forceWithdraw_revertsOnAmountAboveLightersRange() public {
        uint256 amount = uint256(type(uint64).max) + 1;
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, USDC_ASSET, PERPS, amount), DEADLINE);

        vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflowedUintDowncast.selector, 64, amount));
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, USDC_ASSET, PERPS, amount, DEADLINE, signers, sigs);
    }

    function test_forceWithdraw_revertsForAssetLighterDoesNotList() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, 40, PERPS, 1e6), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InvalidAsset.selector);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, 40, PERPS, 1e6, DEADLINE, signers, sigs);
    }

    function test_forceWithdraw_revertsWithoutLighterAccount() public {
        zkLighter.setAccountIndex(safeAddr, 0);
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.NoLighterAccount.selector);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);
    }

    function test_forceWithdraw_revertsForAnotherMasterAccount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX + 1, USDC_ASSET, PERPS, 25e6), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InvalidAccountIndex.selector);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX + 1, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);
    }

    // ---- forceBurnShares ----

    function test_forceBurnShares_revertsForAnotherMasterAccount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_BURN_SHARES_SIG, _burnHash(0, POOL_INDEX, 500), DEADLINE);

        vm.expectRevert(ITradingSafeLighterModule.InvalidAccountIndex.selector);
        module.forceBurnShares(safeAddr, 0, POOL_INDEX, 500, DEADLINE, signers, sigs);
    }

    function test_forceBurnShares_requestsTheBurnWhileBothActionsArePaused() public {
        _pause(ITradingSafeLighterModule.Action.Deposit);
        _pause(ITradingSafeLighterModule.Action.RegisterKey);
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_BURN_SHARES_SIG, _burnHash(SUB_ACCOUNT_INDEX, POOL_INDEX, 500), DEADLINE);

        vm.prank(relayer);
        module.forceBurnShares(safeAddr, SUB_ACCOUNT_INDEX, POOL_INDEX, 500, DEADLINE, signers, sigs);

        assertEq(messaging.lastBurnCaller(), safeAddr);
        assertEq(messaging.lastBurnAccount(), SUB_ACCOUNT_INDEX);
        assertEq(messaging.lastBurnPool(), POOL_INDEX);
        assertEq(messaging.lastBurnShares(), 500);
    }

    function test_forceBurnShares_revertsForDifferentInputsThanSigned() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_BURN_SHARES_SIG, _burnHash(ACCOUNT_INDEX, POOL_INDEX, 500), DEADLINE);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.forceBurnShares(safeAddr, ACCOUNT_INDEX, POOL_INDEX, 501, DEADLINE, signers, sigs);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.forceBurnShares(safeAddr, ACCOUNT_INDEX, POOL_INDEX - 1, 500, DEADLINE, signers, sigs);
    }

    function test_forceBurnShares_revertsOnZeroSharesAndWithoutLighterAccount() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_BURN_SHARES_SIG, _burnHash(ACCOUNT_INDEX, POOL_INDEX, 0), DEADLINE);
        vm.expectRevert(ITradingSafeLighterModule.InvalidAmount.selector);
        module.forceBurnShares(safeAddr, ACCOUNT_INDEX, POOL_INDEX, 0, DEADLINE, signers, sigs);

        zkLighter.setAccountIndex(safeAddr, 0);
        (signers, sigs) = _sign(FORCE_BURN_SHARES_SIG, _burnHash(ACCOUNT_INDEX, POOL_INDEX, 500), DEADLINE);
        vm.expectRevert(ITradingSafeLighterModule.NoLighterAccount.selector);
        module.forceBurnShares(safeAddr, ACCOUNT_INDEX, POOL_INDEX, 500, DEADLINE, signers, sigs);
    }

    // ---- emergencyRevoke ----

    function test_emergencyRevoke_writesRevokedKeyAndCancelsOrdersOnTheMasterAccount() public {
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

    function test_emergencyRevoke_worksWhileBothActionsArePaused() public {
        _pause(ITradingSafeLighterModule.Action.Deposit);
        _pause(ITradingSafeLighterModule.Action.RegisterKey);

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        assertEq(messaging.keyChangeCount(), 1);
    }

    function test_emergencyRevoke_beforeTheAccountExistsVoidsWhatWasSigned() public {
        zkLighter.setAccountIndex(safeAddr, 0);
        (address[] memory signers, bytes[] memory sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);

        vm.expectEmit(true, true, false, true);
        emit ITradingSafeLighterModule.KeyRevocationRequested(safeAddr, 0, 1);
        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        assertEq(module.keyEpoch(safeAddr), 1);
        assertEq(messaging.keyChangeCount(), 0);
        assertEq(messaging.lastCancelCaller(), address(0));

        zkLighter.setAccountIndex(safeAddr, ACCOUNT_INDEX);
        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);
    }

    function test_emergencyRevoke_voidsRegistrationAndDepositSignedBeforeIt() public {
        usdc.mint(safeAddr, 100e6);
        (address[] memory keySigners, bytes[] memory keySigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 40e6), DEADLINE);

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, keySigners, keySigs);

        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.deposit(safeAddr, USDC_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);
    }

    function test_emergencyRevoke_leavesAWithdrawalSignedBeforeItUsable() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6), DEADLINE);

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);
        assertEq(messaging.lastWithdrawAmount(), 25e6);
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

    function test_pause_onlyPauserAndUnpauserPerAction() public {
        vm.prank(relayer);
        vm.expectRevert();
        module.pause(ITradingSafeLighterModule.Action.Deposit);

        _pause(ITradingSafeLighterModule.Action.Deposit);
        assertTrue(module.paused(ITradingSafeLighterModule.Action.Deposit));
        assertFalse(module.paused(ITradingSafeLighterModule.Action.RegisterKey));

        vm.prank(relayer);
        vm.expectRevert();
        module.unpause(ITradingSafeLighterModule.Action.Deposit);

        vm.prank(unpauser);
        module.unpause(ITradingSafeLighterModule.Action.Deposit);
        assertFalse(module.paused(ITradingSafeLighterModule.Action.Deposit));
    }

    function test_pause_wholeModuleStopsDepositAndRegisterKeyButNotExitsOrRevoke() public {
        vm.prank(relayer);
        vm.expectRevert();
        module.pause();

        vm.prank(pauser);
        module.pause();
        assertTrue(module.paused(ITradingSafeLighterModule.Action.Deposit));
        assertTrue(module.paused(ITradingSafeLighterModule.Action.RegisterKey));

        usdc.mint(safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign(DEPOSIT_SIG, _depositHash(USDC_ASSET, PERPS, 100e6), DEADLINE);
        vm.expectRevert(abi.encodeWithSelector(ITradingSafeLighterModule.ActionPaused.selector, ITradingSafeLighterModule.Action.Deposit));
        module.deposit(safeAddr, USDC_ASSET, PERPS, 100e6, DEADLINE, signers, sigs);

        (signers, sigs) = _sign(REGISTER_KEY_SIG, _registerHash(TRADING_KEY), DEADLINE);
        vm.expectRevert(abi.encodeWithSelector(ITradingSafeLighterModule.ActionPaused.selector, ITradingSafeLighterModule.Action.RegisterKey));
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);

        (signers, sigs) = _sign(FORCE_WITHDRAW_SIG, _withdrawHash(ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6), DEADLINE);
        module.forceWithdraw(safeAddr, ACCOUNT_INDEX, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);
        (signers, sigs) = _sign(FORCE_BURN_SHARES_SIG, _burnHash(SUB_ACCOUNT_INDEX, POOL_INDEX, 500), DEADLINE);
        module.forceBurnShares(safeAddr, SUB_ACCOUNT_INDEX, POOL_INDEX, 500, DEADLINE, signers, sigs);
        assertEq(messaging.lastBurnShares(), 500);
        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);
        assertEq(module.keyEpoch(safeAddr), 1);

        // An action's own pause survives the whole-module unpause.
        _pause(ITradingSafeLighterModule.Action.Deposit);
        vm.prank(relayer);
        vm.expectRevert();
        module.unpause();
        vm.prank(unpauser);
        module.unpause();
        assertTrue(module.paused(ITradingSafeLighterModule.Action.Deposit));
        assertFalse(module.paused(ITradingSafeLighterModule.Action.RegisterKey));
    }

    function test_initialize_cannotRunAgainOrOnTheImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        module.initialize(address(roleRegistry));

        TradingSafeLighterModule impl = new TradingSafeLighterModule(address(zkLighter), address(messaging), REVOKED_KEY, address(dataProvider));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(roleRegistry));
        assertEq(address(module.roleRegistry()), address(roleRegistry));
    }

    function test_initialize_revertsForARegistryThatIsNotTheDataProviders() public {
        address impl = address(new TradingSafeLighterModule(address(zkLighter), address(messaging), REVOKED_KEY, address(dataProvider)));

        vm.expectRevert(ITradingSafeLighterModule.InvalidConfiguration.selector);
        new UUPSProxy(impl, abi.encodeCall(TradingSafeLighterModule.initialize, (makeAddr("otherRegistry"))));
    }

    // ---- Upgrade ----

    function test_upgrade_onlyRoleRegistryOwnerAndKeepsState() public {
        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);
        _pause(ITradingSafeLighterModule.Action.Deposit);
        vm.prank(pauser);
        module.pause();
        address newImpl = address(new TradingSafeLighterModule(address(zkLighter), address(messaging), REVOKED_KEY, address(dataProvider)));

        vm.prank(relayer);
        vm.expectRevert(RoleRegistry.OnlyUpgrader.selector);
        module.upgradeToAndCall(newImpl, "");

        vm.prank(owner);
        module.upgradeToAndCall(newImpl, "");
        assertEq(address(uint160(uint256(vm.load(address(module), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)))), newImpl);
        assertEq(module.keyEpoch(safeAddr), 1);
        assertTrue(module.paused());
        assertEq(address(module.roleRegistry()), address(roleRegistry));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        module.initialize(address(roleRegistry));

        // The action's own pause is still set once the whole-module pause is lifted.
        vm.prank(unpauser);
        module.unpause();
        assertTrue(module.paused(ITradingSafeLighterModule.Action.Deposit));
        assertFalse(module.paused(ITradingSafeLighterModule.Action.RegisterKey));
    }

    // ---- Helpers ----

    function _pause(ITradingSafeLighterModule.Action action) internal {
        vm.prank(pauser);
        module.pause(action);
    }

    function _registerHash(bytes memory pubKey) internal view returns (bytes32) {
        return keccak256(abi.encode(keccak256(pubKey), module.keyEpoch(safeAddr)));
    }

    function _depositHash(uint16 assetIndex, uint8 routeType, uint256 amount) internal view returns (bytes32) {
        return keccak256(abi.encode(assetIndex, routeType, amount, module.keyEpoch(safeAddr)));
    }

    function _withdrawHash(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint256 amount) internal pure returns (bytes32) {
        return keccak256(abi.encode(accountIndex, assetIndex, routeType, amount));
    }

    function _burnHash(uint48 accountIndex, uint48 publicPoolIndex, uint64 shareAmount) internal pure returns (bytes32) {
        return keccak256(abi.encode(accountIndex, publicPoolIndex, shareAmount));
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

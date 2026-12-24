// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { StdStorage, stdStorage } from "forge-std/Test.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { IZkLighter } from "../../src/interfaces/ILighter.sol";
import { ITradingSafeLighterModule } from "../../src/interfaces/ITradingSafeLighterModule.sol";
import { TradingSafe } from "../../src/trading-safe/TradingSafe.sol";
import { TradingSafeFactory } from "../../src/trading-safe/TradingSafeFactory.sol";
import { TradingSafeLighterModule } from "../../src/trading-safe/TradingSafeLighterModule.sol";
import { TradingSafeTestBase } from "./TradingSafeTestBase.t.sol";

interface IZkLighterFork is IZkLighter {
    function openPriorityRequestCount() external view returns (uint64);
    function getPendingBalance(address owner, uint16 assetIndex) external view returns (uint128);
    function withdrawPendingBalance(address owner, uint16 assetIndex, uint128 baseAmount) external;
}

/// @dev Runs the module against Lighter's live contracts on an Ethereum mainnet fork. Lighter assigns
///      the safe its account index during its first deposit.
contract TradingSafeLighterModuleForkTest is TradingSafeTestBase {
    using MessageHashUtils for bytes32;
    using stdStorage for StdStorage;

    IZkLighterFork internal constant ZK_LIGHTER = IZkLighterFork(0x3B4D794a66304F130a4Db8F2551B0070dfCf5ca7);
    address internal constant L1_CORE_MESSAGING = 0x183ef7195d443a3dA7EC1d7003BaCa1ff490757D;
    IERC20 internal constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 internal constant WEETH = IERC20(0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee);

    uint16 internal constant USDC_ASSET = 3;
    uint16 internal constant WEETH_ASSET = 14;
    uint16 internal constant ETH_ASSET = 1;
    uint8 internal constant PERPS = 0;
    uint8 internal constant SPOT = 1;

    bytes internal constant REVOKED_KEY = hex"9a0bcdcf74177cd0b5cb7d03fe04d3ab679c4a632eee21ea70bc5e007276e7a08a07254215061a5d";
    bytes internal constant TRADING_KEY = hex"0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728";
    uint48 internal accountIndex;
    uint48 internal constant POOL_INDEX = 281_474_976_710_654;
    uint256 internal constant DEADLINE = type(uint256).max;

    TradingSafeFactory internal factory;
    TradingSafeLighterModule internal module;
    TradingSafe internal safe;
    address internal safeAddr;
    address internal revoker = makeAddr("revoker");
    address internal pauser = makeAddr("pauser");

    address internal owner1;
    uint256 internal owner1Pk;
    address internal owner2;
    uint256 internal owner2Pk;

    function setUp() public {
        vm.createSelectFork(vm.envOr("MAINNET_RPC", string("https://ethereum-rpc.publicnode.com")));

        (owner1, owner1Pk) = makeAddrAndKey("owner1");
        (owner2, owner2Pk) = makeAddrAndKey("owner2");

        _setupCore();

        vm.startPrank(owner);
        factory = _deployFactory();
        _initDataProvider(address(factory));

        roleRegistry.grantRole(factory.TRADING_SAFE_FACTORY_ADMIN_ROLE(), owner);
        roleRegistry.grantRole(roleRegistry.ADMIN_TIMELOCK_ROLE(), owner);
        roleRegistry.grantRole(roleRegistry.PAUSER(), pauser);

        module = TradingSafeLighterModule(address(new UUPSProxy(address(new TradingSafeLighterModule(address(ZK_LIGHTER), L1_CORE_MESSAGING, REVOKED_KEY, address(dataProvider))), abi.encodeCall(TradingSafeLighterModule.initialize, (address(roleRegistry))))));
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
    }

    function test_fork_assetConfigsMatchWhatTheTestsAssume() public view {
        (address token, uint8 withdrawalsEnabled,, uint128 tickSize,,) = ZK_LIGHTER.assetConfigs(USDC_ASSET);
        assertEq(token, address(USDC));
        assertEq(withdrawalsEnabled, 1);
        assertEq(tickSize, 1);

        (token, withdrawalsEnabled,, tickSize,,) = ZK_LIGHTER.assetConfigs(WEETH_ASSET);
        assertEq(token, address(WEETH));
        assertEq(withdrawalsEnabled, 1);
        assertEq(tickSize, 1e10);

        (token,,, tickSize,,) = ZK_LIGHTER.assetConfigs(module.NATIVE_ASSET_INDEX());
        assertEq(token, address(0));
        assertEq(tickSize, 1e10);
    }

    function test_fork_deposit_usdcToPerps() public {
        deal(address(USDC), safeAddr, 100e6);
        uint256 lighterBefore = USDC.balanceOf(address(ZK_LIGHTER));
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("deposit", _depositHash(USDC_ASSET, PERPS, 40e6));

        module.deposit(safeAddr, USDC_ASSET, PERPS, 40e6, DEADLINE, signers, sigs);

        assertEq(USDC.balanceOf(safeAddr), 60e6);
        assertEq(USDC.balanceOf(address(ZK_LIGHTER)) - lighterBefore, 40e6);
        assertEq(USDC.allowance(safeAddr, address(ZK_LIGHTER)), 0);
        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_deposit_weEthToSpot() public {
        deal(address(WEETH), safeAddr, 1 ether);
        uint256 lighterBefore = WEETH.balanceOf(address(ZK_LIGHTER));
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("deposit", _depositHash(WEETH_ASSET, SPOT, 0.4 ether));

        module.deposit(safeAddr, WEETH_ASSET, SPOT, 0.4 ether, DEADLINE, signers, sigs);

        assertEq(WEETH.balanceOf(safeAddr), 0.6 ether);
        assertEq(WEETH.balanceOf(address(ZK_LIGHTER)) - lighterBefore, 0.4 ether);
        assertEq(WEETH.allowance(safeAddr, address(ZK_LIGHTER)), 0);
        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_deposit_ethToSpot() public {
        vm.deal(safeAddr, 1 ether);
        uint256 lighterBefore = address(ZK_LIGHTER).balance;
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("deposit", _depositHash(ETH_ASSET, SPOT, 0.4 ether));

        module.deposit(safeAddr, ETH_ASSET, SPOT, 0.4 ether, DEADLINE, signers, sigs);

        assertEq(safeAddr.balance, 0.6 ether);
        assertEq(address(ZK_LIGHTER).balance - lighterBefore, 0.4 ether);
        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_deposit_revertsBelowLightersMinimum() public {
        deal(address(USDC), safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign("deposit", _depositHash(USDC_ASSET, PERPS, 0.5e6));

        vm.expectRevert();
        module.deposit(safeAddr, USDC_ASSET, PERPS, 0.5e6, DEADLINE, signers, sigs);
    }

    function test_fork_registerKey_revertsBeforeLighterAccountExists() public {
        (address[] memory signers, bytes[] memory sigs) = _sign("registerKey", keccak256(abi.encode(keccak256(TRADING_KEY), uint256(0))));

        vm.expectRevert(ITradingSafeLighterModule.NoLighterAccount.selector);
        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);
    }

    function test_fork_registerKey() public {
        _giveLighterAccount();
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("registerKey", keccak256(abi.encode(keccak256(TRADING_KEY), uint256(0))));

        module.registerKey(safeAddr, TRADING_KEY, DEADLINE, signers, sigs);

        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_forceWithdraw_usdcWhileBothActionsArePaused() public {
        _giveLighterAccount();
        vm.startPrank(pauser);
        module.pause(ITradingSafeLighterModule.Action.Deposit);
        module.pause(ITradingSafeLighterModule.Action.RegisterKey);
        vm.stopPrank();
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("forceWithdraw", keccak256(abi.encode(accountIndex, USDC_ASSET, PERPS, uint256(25e6))));

        module.forceWithdraw(safeAddr, accountIndex, USDC_ASSET, PERPS, 25e6, DEADLINE, signers, sigs);

        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_forceWithdraw_weEthFromSpot() public {
        _giveLighterAccount();
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("forceWithdraw", keccak256(abi.encode(accountIndex, WEETH_ASSET, SPOT, uint256(0.4 ether))));

        vm.expectEmit(address(L1_CORE_MESSAGING));
        emit Withdraw(accountIndex, WEETH_ASSET, SPOT, uint64(0.4 ether / 1e10));
        module.forceWithdraw(safeAddr, accountIndex, WEETH_ASSET, SPOT, 0.4 ether, DEADLINE, signers, sigs);

        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_pendingWithdrawalIsClaimableByAnyoneAndPaysTheSafe() public {
        _giveLighterAccount();
        // Stands in for Lighter processing a withdrawal, which credits the safe's pending balance.
        stdstore.enable_packed_slots().target(address(ZK_LIGHTER)).sig("getPendingBalance(address,uint16)").with_key(safeAddr).with_key(uint256(USDC_ASSET)).checked_write(uint256(25e6));
        uint256 balanceBefore = USDC.balanceOf(safeAddr);

        vm.prank(makeAddr("stranger"));
        ZK_LIGHTER.withdrawPendingBalance(safeAddr, USDC_ASSET, 25e6);

        assertEq(USDC.balanceOf(safeAddr) - balanceBefore, 25e6);
        assertEq(ZK_LIGHTER.getPendingBalance(safeAddr, USDC_ASSET), 0);
    }

    function test_fork_forceBurnShares() public {
        _giveLighterAccount();
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("forceBurnShares", keccak256(abi.encode(accountIndex, POOL_INDEX, uint64(1000))));

        module.forceBurnShares(safeAddr, accountIndex, POOL_INDEX, 1000, DEADLINE, signers, sigs);

        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_emergencyRevoke_sendsKeyChangeAndCancel() public {
        _giveLighterAccount();
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();

        vm.expectEmit(address(L1_CORE_MESSAGING));
        emit ChangePubKey(accountIndex, module.API_KEY_INDEX(), REVOKED_KEY);
        vm.expectEmit(address(L1_CORE_MESSAGING));
        emit CancelAllOrders(accountIndex);
        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 2);
        assertEq(module.keyEpoch(safeAddr), 1);
    }

    function test_fork_emergencyRevoke_beforeLighterAccountExists() public {
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        assertEq(ZK_LIGHTER.openPriorityRequestCount(), requestsBefore);
        assertEq(module.keyEpoch(safeAddr), 1);
    }

    event Withdraw(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint64 baseAmount);
    event ChangePubKey(uint48 accountIndex, uint8 apiKeyIndex, bytes pubKey);
    event CancelAllOrders(uint48 accountIndex);

    function _depositHash(uint16 assetIndex, uint8 routeType, uint256 amount) internal view returns (bytes32) {
        return keccak256(abi.encode(assetIndex, routeType, amount, module.keyEpoch(safeAddr)));
    }

    function _giveLighterAccount() internal {
        deal(address(USDC), safeAddr, 10e6);
        (address[] memory signers, bytes[] memory sigs) = _sign("deposit", _depositHash(USDC_ASSET, PERPS, 10e6));
        module.deposit(safeAddr, USDC_ASSET, PERPS, 10e6, DEADLINE, signers, sigs);

        accountIndex = ZK_LIGHTER.addressToAccountIndex(safeAddr);
        assertGt(accountIndex, 0);
        assertLe(accountIndex, module.MAX_MASTER_ACCOUNT_INDEX());
    }

    function _sign(string memory action, bytes32 requestHash) internal view returns (address[] memory, bytes[] memory) {
        bytes32 actionSig = keccak256(abi.encodePacked("TradingSafeLighterModule.", action));
        bytes32 digest = keccak256(abi.encodePacked(actionSig, block.chainid, address(module), safe.nonce(), safeAddr, requestHash, DEADLINE)).toEthSignedMessageHash();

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

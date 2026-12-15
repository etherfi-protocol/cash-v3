// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { StdStorage, stdStorage } from "forge-std/Test.sol";

import { IZkLighter } from "../../src/interfaces/ILighter.sol";
import { ITradingSafeLighterModule } from "../../src/interfaces/ITradingSafeLighterModule.sol";
import { TradingSafe } from "../../src/trading-safe/TradingSafe.sol";
import { TradingSafeFactory } from "../../src/trading-safe/TradingSafeFactory.sol";
import { TradingSafeLighterModule } from "../../src/trading-safe/TradingSafeLighterModule.sol";
import { TradingSafeTestBase } from "./TradingSafeTestBase.t.sol";

interface IZkLighterFork is IZkLighter {
    function openPriorityRequestCount() external view returns (uint64);
}

/// @dev Runs the module against Lighter's live contracts on an Ethereum mainnet fork. Lighter only
///      assigns an account index once its operator processes the first deposit, which a fork cannot
///      do, so the index is written into Lighter's storage for the test safe.
contract TradingSafeLighterModuleForkTest is TradingSafeTestBase {
    using MessageHashUtils for bytes32;
    using stdStorage for StdStorage;

    IZkLighterFork internal constant ZK_LIGHTER = IZkLighterFork(0x3B4D794a66304F130a4Db8F2551B0070dfCf5ca7);
    address internal constant L1_CORE_MESSAGING = 0x183ef7195d443a3dA7EC1d7003BaCa1ff490757D;
    IERC20 internal constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);

    bytes internal constant REVOKED_KEY = hex"9a0bcdcf74177cd0b5cb7d03fe04d3ab679c4a632eee21ea70bc5e007276e7a08a07254215061a5d";
    bytes internal constant TRADING_KEY = hex"0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728";
    uint48 internal constant ACCOUNT_INDEX = 281_474_976_000_000;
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

        module = new TradingSafeLighterModule(address(ZK_LIGHTER), L1_CORE_MESSAGING, REVOKED_KEY, address(dataProvider));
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

    function test_fork_configMatchesLighter() public view {
        (address token, uint8 withdrawalsEnabled,, uint128 tickSize,,) = ZK_LIGHTER.assetConfigs(module.USDC_ASSET_INDEX());
        assertEq(token, address(USDC));
        assertEq(module.usdc(), address(USDC));
        assertEq(withdrawalsEnabled, 1);
        // forceWithdraw takes Lighter ticks; one tick must stay one USDC unit for clients to pass token units.
        assertEq(tickSize, 1);
    }

    function test_fork_deposit() public {
        deal(address(USDC), safeAddr, 100e6);
        uint256 lighterBefore = USDC.balanceOf(address(ZK_LIGHTER));
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("deposit", bytes32(uint256(40e6)));

        module.deposit(safeAddr, 40e6, DEADLINE, signers, sigs);

        assertEq(USDC.balanceOf(safeAddr), 60e6);
        assertEq(USDC.balanceOf(address(ZK_LIGHTER)) - lighterBefore, 40e6);
        assertEq(USDC.allowance(safeAddr, address(ZK_LIGHTER)), 0);
        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_deposit_revertsBelowLightersMinimum() public {
        deal(address(USDC), safeAddr, 100e6);
        (address[] memory signers, bytes[] memory sigs) = _sign("deposit", bytes32(uint256(0.5e6)));

        vm.expectRevert();
        module.deposit(safeAddr, 0.5e6, DEADLINE, signers, sigs);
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

    function test_fork_forceWithdraw_whilePaused() public {
        _giveLighterAccount();
        vm.prank(pauser);
        module.pause();
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();
        (address[] memory signers, bytes[] memory sigs) = _sign("forceWithdraw", bytes32(uint256(25e6)));

        module.forceWithdraw(safeAddr, 25e6, DEADLINE, signers, sigs);

        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 1);
    }

    function test_fork_emergencyRevoke_sendsKeyChangeAndCancel() public {
        _giveLighterAccount();
        uint64 requestsBefore = ZK_LIGHTER.openPriorityRequestCount();

        vm.prank(revoker);
        module.emergencyRevoke(safeAddr);

        assertEq(ZK_LIGHTER.openPriorityRequestCount() - requestsBefore, 2);
        assertEq(module.keyEpoch(safeAddr), 1);
    }

    function _giveLighterAccount() internal {
        stdstore.target(address(ZK_LIGHTER)).sig("addressToAccountIndex(address)").with_key(safeAddr).checked_write(uint256(ACCOUNT_INDEX));
        assertEq(ZK_LIGHTER.addressToAccountIndex(safeAddr), ACCOUNT_INDEX);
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

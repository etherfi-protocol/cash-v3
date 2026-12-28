// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { Test } from "forge-std/Test.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";

contract PausableHarness is UpgradeableProxy {
    uint256 public calls;

    constructor() {
        _disableInitializers();
    }

    function initialize(address _roleRegistry) external initializer {
        __UpgradeableProxy_init(_roleRegistry);
    }

    function guarded() external whenNotPaused {
        ++calls;
    }
}

/// @notice Timed and indefinite pauses on UpgradeableProxy, and the roles that gate them
contract UpgradeableProxyPauseTest is Test {
    RoleRegistry roleRegistry;
    PausableHarness target;

    address owner = makeAddr("owner");
    address timedPauser = makeAddr("timedPauser");
    address pauseAdmin = makeAddr("pauseAdmin");
    address legacyPauser = makeAddr("legacyPauser");
    address stranger = makeAddr("stranger");

    address adminTimelock = makeAddr("adminTimelock");

    uint256 constant MIN = 8 hours;
    uint256 constant MAX = 30 days;
    bytes32 constant PAUSABLE_SLOT = 0xcd5ed15c6e187e77e9aee88184c21f4f2182ab5827cb3b7e07fbedcd63f03300;

    function setUp() public {
        vm.warp(1_800_000_000);

        vm.startPrank(owner);
        address rrImpl = address(new RoleRegistry(makeAddr("dataProvider")));
        roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeCall(RoleRegistry.initialize, (owner)))));
        target = PausableHarness(address(new UUPSProxy(address(new PausableHarness()), abi.encodeCall(PausableHarness.initialize, (address(roleRegistry))))));

        roleRegistry.grantRole(roleRegistry.TIMED_PAUSER(), timedPauser);
        roleRegistry.grantRole(roleRegistry.PAUSE_ADMIN(), pauseAdmin);
        roleRegistry.grantRole(roleRegistry.PAUSER(), legacyPauser);
        roleRegistry.grantRole(roleRegistry.ADMIN_TIMELOCK_ROLE(), adminTimelock);
        vm.stopPrank();
    }

    // ---- setPauseUntilDuration ----

    function test_setPauseUntilDuration_revertsBelowMinimum() public {
        vm.prank(adminTimelock);
        vm.expectRevert(UpgradeableProxy.InvalidPauseUntilDuration.selector);
        target.setPauseUntilDuration(MIN - 1);
    }

    function test_setPauseUntilDuration_revertsAboveMaximum() public {
        vm.prank(adminTimelock);
        vm.expectRevert(UpgradeableProxy.InvalidPauseUntilDuration.selector);
        target.setPauseUntilDuration(MAX + 1);
    }

    function testFuzz_setPauseUntilDuration_bounds(uint256 duration) public {
        vm.prank(adminTimelock);
        if (duration < MIN || duration > MAX) {
            vm.expectRevert(UpgradeableProxy.InvalidPauseUntilDuration.selector);
            target.setPauseUntilDuration(duration);
            assertEq(target.pauseUntilDuration(), 0);
        } else {
            vm.expectEmit(address(target));
            emit UpgradeableProxy.PauseUntilDurationSet(duration);
            target.setPauseUntilDuration(duration);
            assertEq(target.pauseUntilDuration(), duration);
        }
        assertFalse(target.paused());
    }

    function test_setPauseUntilDuration_onlyAdminTimelock() public {
        address[4] memory callers = [timedPauser, pauseAdmin, legacyPauser, stranger];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
            target.setPauseUntilDuration(MIN);
        }
    }

    function test_setPauseUntilDuration_keepsPauseInForce() public {
        vm.prank(timedPauser);
        target.pauseUntil();
        vm.prank(pauseAdmin);
        target.pause();
        uint256 until = target.pausedUntil();

        vm.prank(adminTimelock);
        target.setPauseUntilDuration(MAX);

        assertEq(target.pausedUntil(), until);
        assertEq(vm.load(address(target), PAUSABLE_SLOT) & bytes32(uint256(0xff)), bytes32(uint256(1)));
    }

    // ---- pauseUntil ----

    function test_pauseUntil_appliesMinimumWhenDurationUnset() public {
        vm.expectEmit(address(target));
        emit UpgradeableProxy.PausedUntil(block.timestamp + MIN);
        vm.prank(timedPauser);
        target.pauseUntil();

        assertEq(target.pausedUntil(), block.timestamp + MIN);
        assertTrue(target.paused());
    }

    function test_pauseUntil_appliesConfiguredDuration() public {
        vm.prank(adminTimelock);
        target.setPauseUntilDuration(3 days);

        vm.prank(timedPauser);
        target.pauseUntil();

        assertEq(target.pausedUntil(), block.timestamp + 3 days);
        assertEq(target.pauseUntilDuration(), 3 days);
    }

    function test_pauseUntil_blocksGuardedCallsAndLiftsByItself() public {
        uint256 start = block.timestamp;
        vm.prank(timedPauser);
        target.pauseUntil();

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.guarded();

        // Still paused at the timestamp itself, as on the Stake contracts
        vm.warp(start + MIN);
        assertTrue(target.paused());
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.guarded();

        vm.warp(start + MIN + 1);
        assertFalse(target.paused());
        target.guarded();
        assertEq(target.calls(), 1);
    }

    function test_pauseUntil_revertsWhileTimedPauseInForce() public {
        vm.prank(timedPauser);
        target.pauseUntil();
        uint256 until = target.pausedUntil();

        vm.warp(block.timestamp + 1 hours);
        vm.prank(timedPauser);
        vm.expectRevert(abi.encodeWithSelector(UpgradeableProxy.ContractPausedUntil.selector, until));
        target.pauseUntil();
        assertEq(target.pausedUntil(), until);
    }

    function test_pauseUntil_canPauseAgainRightAfterItLifts() public {
        vm.prank(timedPauser);
        target.pauseUntil();

        vm.warp(block.timestamp + MIN + 1);
        vm.prank(timedPauser);
        target.pauseUntil();
        assertTrue(target.paused());
        assertEq(target.pausedUntil(), block.timestamp + MIN);
    }

    function test_pauseUntil_canPauseAgainRightAfterUnpauseUntil() public {
        vm.prank(timedPauser);
        target.pauseUntil();
        vm.prank(pauseAdmin);
        target.unpauseUntil();

        vm.prank(timedPauser);
        target.pauseUntil();
        assertTrue(target.paused());
    }

    function test_pauseUntil_worksWhilePausedIndefinitely() public {
        vm.prank(pauseAdmin);
        target.pause();
        vm.prank(timedPauser);
        target.pauseUntil();

        assertEq(target.pausedUntil(), block.timestamp + MIN);

        // The indefinite pause outlasts the timed one
        vm.warp(block.timestamp + MIN + 1);
        assertTrue(target.paused());
    }

    function test_pauseUntil_onlyTimedPauser() public {
        address[4] memory callers = [pauseAdmin, legacyPauser, adminTimelock, stranger];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyTimedPauser.selector);
            target.pauseUntil();
        }
        assertFalse(target.paused());
    }

    // ---- unpauseUntil ----

    function test_unpauseUntil_liftsTimedPause() public {
        vm.prank(timedPauser);
        target.pauseUntil();

        vm.expectEmit(address(target));
        emit UpgradeableProxy.UnpausedUntil();
        vm.prank(pauseAdmin);
        target.unpauseUntil();

        assertFalse(target.paused());
        assertEq(target.pausedUntil(), 0);
        target.guarded();
    }

    function test_unpauseUntil_keepsIndefinitePauseAndDuration() public {
        vm.prank(adminTimelock);
        target.setPauseUntilDuration(2 days);
        vm.prank(pauseAdmin);
        target.pause();
        vm.prank(timedPauser);
        target.pauseUntil();

        vm.prank(pauseAdmin);
        target.unpauseUntil();

        assertTrue(target.paused());
        assertEq(target.pauseUntilDuration(), 2 days);
    }

    function test_unpauseUntil_revertsWhenNoTimedPause() public {
        vm.prank(pauseAdmin);
        vm.expectRevert(UpgradeableProxy.ContractNotPausedUntil.selector);
        target.unpauseUntil();

        // An indefinite pause is not a timed pause
        vm.prank(pauseAdmin);
        target.pause();
        vm.prank(pauseAdmin);
        vm.expectRevert(UpgradeableProxy.ContractNotPausedUntil.selector);
        target.unpauseUntil();
    }

    function test_unpauseUntil_revertsAfterTimedPauseLifted() public {
        vm.prank(timedPauser);
        target.pauseUntil();
        vm.warp(block.timestamp + MIN + 1);

        vm.prank(pauseAdmin);
        vm.expectRevert(UpgradeableProxy.ContractNotPausedUntil.selector);
        target.unpauseUntil();
    }

    function test_unpauseUntil_onlyPauseAdmin() public {
        vm.prank(timedPauser);
        target.pauseUntil();

        address[4] memory callers = [timedPauser, legacyPauser, adminTimelock, stranger];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
            target.unpauseUntil();
        }
        assertTrue(target.paused());
    }

    // ---- pause and unpause ----

    function test_pause_onlyPauseAdmin() public {
        address[4] memory callers = [timedPauser, legacyPauser, adminTimelock, stranger];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
            target.pause();
        }
        assertFalse(target.paused());
    }

    function test_unpause_onlyPauseAdmin() public {
        vm.prank(pauseAdmin);
        target.pause();

        address[4] memory callers = [timedPauser, legacyPauser, adminTimelock, stranger];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
            target.unpause();
        }
        assertTrue(target.paused());
    }

    function test_pause_doesNotExpire() public {
        vm.expectEmit(address(target));
        emit PausableUpgradeable.Paused(pauseAdmin);
        vm.prank(pauseAdmin);
        target.pause();

        vm.warp(block.timestamp + 365 days);
        assertTrue(target.paused());
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.guarded();
    }

    function test_pause_revertsWhenAlreadyPausedIndefinitely() public {
        vm.prank(pauseAdmin);
        target.pause();
        vm.prank(pauseAdmin);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.pause();
    }

    function test_pause_keepsTimedPauseAndDuration() public {
        vm.prank(adminTimelock);
        target.setPauseUntilDuration(2 days);
        vm.prank(timedPauser);
        target.pauseUntil();
        uint256 until = target.pausedUntil();

        vm.prank(pauseAdmin);
        target.pause();

        assertEq(target.pausedUntil(), until);
        assertEq(target.pauseUntilDuration(), 2 days);
    }

    function test_unpause_liftsIndefinitePause() public {
        vm.prank(pauseAdmin);
        target.pause();

        vm.expectEmit(address(target));
        emit PausableUpgradeable.Unpaused(pauseAdmin);
        vm.prank(pauseAdmin);
        target.unpause();

        assertFalse(target.paused());
        target.guarded();
    }

    function test_unpause_doesNotLiftTimedPause() public {
        vm.prank(pauseAdmin);
        target.pause();
        vm.prank(timedPauser);
        target.pauseUntil();
        uint256 until = target.pausedUntil();

        vm.prank(pauseAdmin);
        target.unpause();

        assertTrue(target.paused());
        assertEq(target.pausedUntil(), until);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.guarded();
    }

    function test_unpause_revertsWhenNotPausedIndefinitely() public {
        vm.prank(pauseAdmin);
        vm.expectRevert(PausableUpgradeable.ExpectedPause.selector);
        target.unpause();

        // A timed pause is not an indefinite pause
        vm.prank(timedPauser);
        target.pauseUntil();
        vm.prank(pauseAdmin);
        vm.expectRevert(PausableUpgradeable.ExpectedPause.selector);
        target.unpause();
    }

    // ---- storage and failure modes ----

    /// A contract that was paused by the implementation from before pauseUntil stays paused after the upgrade
    function test_indefiniteFlagUsesOpenZeppelinLayout() public {
        vm.store(address(target), PAUSABLE_SLOT, bytes32(uint256(1)));
        assertTrue(target.paused());
        assertEq(target.pausedUntil(), 0);
        assertEq(target.pauseUntilDuration(), 0);

        vm.prank(pauseAdmin);
        target.unpause();
        assertFalse(target.paused());
        assertEq(vm.load(address(target), PAUSABLE_SLOT), bytes32(0));
    }

    /// An implementation whose role registry was never set fails closed
    function test_pauseCallsRevertOnUninitializedImplementation() public {
        PausableHarness impl = new PausableHarness();

        vm.expectRevert();
        impl.pause();
        vm.expectRevert();
        impl.pauseUntil();
        vm.expectRevert();
        impl.unpause();
        vm.expectRevert();
        impl.unpauseUntil();
        vm.expectRevert();
        impl.setPauseUntilDuration(MIN);
        assertFalse(impl.paused());
    }

    /// The role helpers shared by every inheriting contract fail closed without a registry
    function test_upgradeRevertsOnUninitializedRegistryAndForStranger() public {
        address newImpl = address(new PausableHarness());

        vm.prank(stranger);
        vm.expectRevert(RoleRegistry.OnlyUpgrader.selector);
        target.upgradeToAndCall(newImpl, "");

        vm.prank(owner);
        target.upgradeToAndCall(newImpl, "");
    }
}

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

    /// @dev Expiry of the timed pause, kept above the indefinite flag in OpenZeppelin's Pausable slot
    function pauseExpiry() external view returns (uint256 expiry) {
        assembly {
            expiry := shr(8, sload(0xcd5ed15c6e187e77e9aee88184c21f4f2182ab5827cb3b7e07fbedcd63f03300))
        }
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

    uint256 constant MIN = 4 hours;
    uint256 constant MAX = 1 days;

    function setUp() public {
        vm.warp(1_800_000_000);

        vm.startPrank(owner);
        address rrImpl = address(new RoleRegistry(makeAddr("dataProvider")));
        roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeCall(RoleRegistry.initialize, (owner)))));
        target = PausableHarness(address(new UUPSProxy(address(new PausableHarness()), abi.encodeCall(PausableHarness.initialize, (address(roleRegistry))))));

        roleRegistry.grantRole(roleRegistry.TIMED_PAUSER(), timedPauser);
        roleRegistry.grantRole(roleRegistry.PAUSE_ADMIN(), pauseAdmin);
        roleRegistry.grantRole(roleRegistry.PAUSER(), legacyPauser);
        vm.stopPrank();
    }

    // ---- pauseUntil: duration bounds ----

    function test_pauseUntil_revertsBelowMinimum() public {
        vm.prank(timedPauser);
        vm.expectRevert(UpgradeableProxy.InvalidPauseDuration.selector);
        target.pauseUntil(MIN - 1);
    }

    function test_pauseUntil_revertsAboveMaximum() public {
        vm.prank(timedPauser);
        vm.expectRevert(UpgradeableProxy.InvalidPauseDuration.selector);
        target.pauseUntil(MAX + 1);
    }

    function test_pauseUntil_acceptsBothBounds() public {
        vm.prank(timedPauser);
        target.pauseUntil(MIN);
        assertEq(target.pauseExpiry(), block.timestamp + MIN);

        vm.prank(timedPauser);
        target.pauseUntil(MAX);
        assertEq(target.pauseExpiry(), block.timestamp + MAX);
    }

    function testFuzz_pauseUntil_durationBounds(uint256 duration) public {
        vm.prank(timedPauser);
        if (duration < MIN || duration > MAX) {
            vm.expectRevert(UpgradeableProxy.InvalidPauseDuration.selector);
            target.pauseUntil(duration);
        } else {
            target.pauseUntil(duration);
            assertTrue(target.paused());
        }
    }

    // ---- pauseUntil: lifts by itself ----

    function test_pauseUntil_pausesAndLiftsAfterDuration() public {
        uint256 until = block.timestamp + MIN;

        vm.expectEmit(true, true, true, true);
        emit UpgradeableProxy.PausedUntil(timedPauser, until);
        vm.prank(timedPauser);
        target.pauseUntil(MIN);

        assertTrue(target.paused());
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.guarded();

        vm.warp(until - 1);
        assertTrue(target.paused());

        // No transaction lifts the pause: the expiry passing is enough
        vm.warp(until);
        assertFalse(target.paused());
        target.guarded();
        assertEq(target.calls(), 1);
    }

    function test_pauseUntil_canPauseAgainRightAfterItLifts() public {
        vm.prank(timedPauser);
        target.pauseUntil(MIN);
        vm.warp(block.timestamp + MIN);
        assertFalse(target.paused());

        vm.prank(timedPauser);
        target.pauseUntil(MIN);
        assertTrue(target.paused());
        assertEq(target.pauseExpiry(), block.timestamp + MIN);
    }

    function test_pauseUntil_canPauseAgainRightAfterUnpause() public {
        vm.prank(timedPauser);
        target.pauseUntil(MAX);
        vm.prank(pauseAdmin);
        target.unpause();

        vm.prank(timedPauser);
        target.pauseUntil(MIN);
        assertTrue(target.paused());
    }

    function test_pauseUntil_duringTimedPauseOnlyMovesExpiryLater() public {
        vm.prank(timedPauser);
        target.pauseUntil(MAX);
        uint256 first = target.pauseExpiry();

        // A shorter pause does not shorten the one in force
        vm.prank(timedPauser);
        target.pauseUntil(MIN);
        assertEq(target.pauseExpiry(), first);

        vm.warp(block.timestamp + 1 hours);
        vm.prank(timedPauser);
        target.pauseUntil(MAX);
        assertEq(target.pauseExpiry(), first + 1 hours);
    }

    function test_pauseUntil_revertsWhilePausedIndefinitely() public {
        vm.prank(pauseAdmin);
        target.pause();

        vm.prank(timedPauser);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.pauseUntil(MIN);
    }

    // ---- roles ----

    function test_pauseUntil_onlyTimedPauser() public {
        address[3] memory callers = [stranger, pauseAdmin, legacyPauser];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyTimedPauser.selector);
            target.pauseUntil(MIN);
        }
    }

    function test_pause_onlyPauseAdmin() public {
        address[3] memory callers = [stranger, timedPauser, legacyPauser];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
            target.pause();
        }

        vm.prank(pauseAdmin);
        target.pause();
        assertTrue(target.paused());
    }

    function test_unpause_onlyPauseAdmin() public {
        vm.prank(timedPauser);
        target.pauseUntil(MIN);

        address[3] memory callers = [stranger, timedPauser, legacyPauser];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
            target.unpause();
        }
        assertTrue(target.paused());
    }

    // ---- pause / unpause ----

    function test_pause_doesNotExpire() public {
        vm.prank(pauseAdmin);
        target.pause();

        vm.warp(block.timestamp + 365 days);
        assertTrue(target.paused());
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.guarded();
    }

    function test_unpause_liftsIndefinitePause() public {
        vm.prank(pauseAdmin);
        target.pause();

        vm.expectEmit(true, true, true, true);
        emit PausableUpgradeable.Unpaused(pauseAdmin);
        vm.prank(pauseAdmin);
        target.unpause();

        assertFalse(target.paused());
        target.guarded();
    }

    function test_unpause_liftsTimedPause() public {
        vm.prank(timedPauser);
        target.pauseUntil(MAX);

        vm.expectEmit(true, true, true, true);
        emit PausableUpgradeable.Unpaused(pauseAdmin);
        vm.prank(pauseAdmin);
        target.unpause();

        assertFalse(target.paused());
        assertEq(target.pauseExpiry(), 0);
        target.guarded();
    }

    function test_unpause_revertsWhenNotPaused() public {
        vm.prank(pauseAdmin);
        vm.expectRevert(PausableUpgradeable.ExpectedPause.selector);
        target.unpause();
    }

    function test_unpause_revertsAfterTimedPauseLifted() public {
        vm.prank(timedPauser);
        target.pauseUntil(MIN);
        vm.warp(block.timestamp + MIN);

        vm.prank(pauseAdmin);
        vm.expectRevert(PausableUpgradeable.ExpectedPause.selector);
        target.unpause();
    }

    function test_pause_replacesTimedPause() public {
        vm.prank(timedPauser);
        target.pauseUntil(MIN);

        vm.prank(pauseAdmin);
        target.pause();
        assertEq(target.pauseExpiry(), 0);

        // The timed pause's expiry no longer lifts anything
        vm.warp(block.timestamp + MIN + 1);
        assertTrue(target.paused());

        vm.prank(pauseAdmin);
        target.unpause();
        assertFalse(target.paused());
    }

    function test_pause_revertsWhenAlreadyPausedIndefinitely() public {
        vm.prank(pauseAdmin);
        target.pause();

        vm.prank(pauseAdmin);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        target.pause();
    }

    /// A contract that was paused by the implementation from before pauseUntil stays paused after the upgrade
    function test_indefiniteFlagUsesOpenZeppelinLayout() public {
        vm.store(address(target), 0xcd5ed15c6e187e77e9aee88184c21f4f2182ab5827cb3b7e07fbedcd63f03300, bytes32(uint256(1)));
        assertTrue(target.paused());

        vm.prank(pauseAdmin);
        target.unpause();
        assertFalse(target.paused());
        assertEq(vm.load(address(target), 0xcd5ed15c6e187e77e9aee88184c21f4f2182ab5827cb3b7e07fbedcd63f03300), bytes32(0));
    }

    /// An implementation whose role registry was never set fails closed
    function test_pauseCallsRevertOnUninitializedImplementation() public {
        PausableHarness impl = new PausableHarness();

        vm.expectRevert();
        impl.pause();
        vm.expectRevert();
        impl.pauseUntil(MIN);
        vm.expectRevert();
        impl.unpause();
        assertFalse(impl.paused());
    }
}

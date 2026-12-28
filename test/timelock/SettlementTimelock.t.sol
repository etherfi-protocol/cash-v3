// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { SettlementTimelock } from "../../src/timelock/SettlementTimelock.sol";

/// @dev Stand-in for a contract the timelock governs: one setter callable only by the timelock.
contract TimelockTarget {
    address public immutable timelock;
    uint256 public value;

    error NotTimelock();

    constructor(address _timelock) {
        timelock = _timelock;
    }

    function setValue(uint256 newValue) external {
        if (msg.sender != timelock) revert NotTimelock();
        value = newValue;
    }
}

contract SettlementTimelockTest is Test {
    uint256 internal constant DELAY = 48 hours;
    bytes32 internal constant NO_PREDECESSOR = bytes32(0);
    bytes32 internal constant SALT = bytes32(0);

    SettlementTimelock internal timelock;
    TimelockTarget internal target;

    address internal safe = makeAddr("opsSafe");
    address internal creditCoop = makeAddr("creditCoop");
    address internal alice = makeAddr("alice");

    bytes32 internal adminRole;
    bytes32 internal proposerRole;
    bytes32 internal executorRole;
    bytes32 internal cancellerRole;

    function setUp() public {
        timelock = _deploy(_one(creditCoop));
        target = new TimelockTarget(address(timelock));

        adminRole = timelock.DEFAULT_ADMIN_ROLE();
        proposerRole = timelock.PROPOSER_ROLE();
        executorRole = timelock.EXECUTOR_ROLE();
        cancellerRole = timelock.CANCELLER_ROLE();
    }

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    function test_constructor_setsDelayAndRoles() public view {
        assertEq(timelock.getMinDelay(), DELAY);

        assertTrue(timelock.hasRole(proposerRole, safe));
        assertTrue(timelock.hasRole(executorRole, safe));
        assertTrue(timelock.hasRole(cancellerRole, safe));
        assertFalse(timelock.hasRole(adminRole, safe));

        assertTrue(timelock.hasRole(cancellerRole, creditCoop));
        assertFalse(timelock.hasRole(proposerRole, creditCoop));
        assertFalse(timelock.hasRole(executorRole, creditCoop));
        assertFalse(timelock.hasRole(adminRole, creditCoop));

        // No external admin: only the timelock administers its own roles
        assertTrue(timelock.hasRole(adminRole, address(timelock)));
        assertFalse(timelock.hasRole(adminRole, address(this)));
        assertFalse(timelock.hasRole(proposerRole, address(this)));
        assertFalse(timelock.hasRole(executorRole, address(this)));
        assertFalse(timelock.hasRole(cancellerRole, address(this)));

        // Execution is not open to everyone
        assertFalse(timelock.hasRole(executorRole, address(0)));
    }

    function test_constructor_grantsExactlyTheExpectedRoles() public {
        // AccessControl is not enumerable, so prove "nobody else" from the RoleGranted events
        vm.recordLogs();
        SettlementTimelock fresh = _deploy(_one(creditCoop));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32[5] memory expectedRoles = [adminRole, proposerRole, cancellerRole, executorRole, cancellerRole];
        address[5] memory expectedAccounts = [address(fresh), safe, safe, safe, creditCoop];

        uint256 granted;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] != IAccessControl.RoleGranted.selector) continue;
            assertLt(granted, expectedRoles.length, "unexpected extra role grant");
            assertEq(logs[i].topics[1], expectedRoles[granted], "role");
            assertEq(address(uint160(uint256(logs[i].topics[2]))), expectedAccounts[granted], "account");
            granted++;
        }
        assertEq(granted, expectedRoles.length, "missing role grant");
    }

    function test_constructor_grantsEveryCanceller() public {
        address[] memory cancellers = new address[](2);
        cancellers[0] = creditCoop;
        cancellers[1] = alice;
        SettlementTimelock tl = _deploy(cancellers);

        assertTrue(tl.hasRole(cancellerRole, creditCoop));
        assertTrue(tl.hasRole(cancellerRole, alice));
        assertFalse(tl.hasRole(proposerRole, alice));
        assertFalse(tl.hasRole(executorRole, alice));
    }

    function test_constructor_acceptsNoExtraCancellers() public {
        SettlementTimelock tl = _deploy(new address[](0));
        assertTrue(tl.hasRole(cancellerRole, safe));
        assertFalse(tl.hasRole(cancellerRole, creditCoop));
    }

    function test_constructor_reverts_whenCancellerIsZero() public {
        vm.expectRevert(SettlementTimelock.InvalidCanceller.selector);
        _deploy(_one(address(0)));

        address[] memory cancellers = new address[](2);
        cancellers[0] = creditCoop;
        cancellers[1] = address(0);
        vm.expectRevert(SettlementTimelock.InvalidCanceller.selector);
        _deploy(cancellers);
    }

    // ---------------------------------------------------------------------
    // Credit Coop: cancel only
    // ---------------------------------------------------------------------

    function test_creditCoop_canCancelScheduledOperation() public {
        bytes memory data = _scheduleSetValue(42);
        bytes32 id = timelock.hashOperation(address(target), 0, data, NO_PREDECESSOR, SALT);
        assertTrue(timelock.isOperationPending(id));

        vm.prank(creditCoop);
        timelock.cancel(id);
        assertFalse(timelock.isOperation(id));

        vm.warp(block.timestamp + DELAY);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnexpectedOperationState.selector, id, _readyState()));
        timelock.execute(address(target), 0, data, NO_PREDECESSOR, SALT);
        assertEq(target.value(), 0);
    }

    function test_creditCoop_canCancelScheduledBatch() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(7);
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, NO_PREDECESSOR, SALT, DELAY);
        bytes32 id = timelock.hashOperationBatch(targets, values, payloads, NO_PREDECESSOR, SALT);

        vm.prank(creditCoop);
        timelock.cancel(id);
        assertFalse(timelock.isOperation(id));
    }

    function test_creditCoop_cannotSchedule() public {
        bytes memory data = abi.encodeCall(TimelockTarget.setValue, (1));
        vm.prank(creditCoop);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, creditCoop, proposerRole));
        timelock.schedule(address(target), 0, data, NO_PREDECESSOR, SALT, DELAY);
    }

    function test_creditCoop_cannotScheduleBatch() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(1);
        vm.prank(creditCoop);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, creditCoop, proposerRole));
        timelock.scheduleBatch(targets, values, payloads, NO_PREDECESSOR, SALT, DELAY);
    }

    function test_creditCoop_cannotExecute() public {
        bytes memory data = _scheduleSetValue(1);
        vm.warp(block.timestamp + DELAY);

        vm.prank(creditCoop);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, creditCoop, executorRole));
        timelock.execute(address(target), 0, data, NO_PREDECESSOR, SALT);
    }

    function test_creditCoop_cannotExecuteBatch() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(1);
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, NO_PREDECESSOR, SALT, DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(creditCoop);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, creditCoop, executorRole));
        timelock.executeBatch(targets, values, payloads, NO_PREDECESSOR, SALT);
    }

    // ---------------------------------------------------------------------
    // Ops Safe: propose, execute after the delay, cancel
    // ---------------------------------------------------------------------

    function test_safe_schedulesAndExecutesAfterDelay() public {
        bytes memory data = _scheduleSetValue(42);

        vm.warp(block.timestamp + DELAY);
        vm.prank(safe);
        timelock.execute(address(target), 0, data, NO_PREDECESSOR, SALT);

        assertEq(target.value(), 42);
    }

    function test_safe_schedulesAndExecutesBatchAfterDelay() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = _batch(9);
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, payloads, NO_PREDECESSOR, SALT, DELAY);

        vm.warp(block.timestamp + DELAY);
        vm.prank(safe);
        timelock.executeBatch(targets, values, payloads, NO_PREDECESSOR, SALT);

        assertEq(target.value(), 9);
    }

    function test_safe_canCancel() public {
        bytes memory data = _scheduleSetValue(42);
        bytes32 id = timelock.hashOperation(address(target), 0, data, NO_PREDECESSOR, SALT);

        vm.prank(safe);
        timelock.cancel(id);

        assertFalse(timelock.isOperation(id));
    }

    function test_execute_reverts_beforeDelayElapsed() public {
        bytes memory data = _scheduleSetValue(42);
        bytes32 id = timelock.hashOperation(address(target), 0, data, NO_PREDECESSOR, SALT);

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnexpectedOperationState.selector, id, _readyState()));
        timelock.execute(address(target), 0, data, NO_PREDECESSOR, SALT);
    }

    function test_schedule_reverts_whenDelayBelowMinimum() public {
        bytes memory data = abi.encodeCall(TimelockTarget.setValue, (1));
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockInsufficientDelay.selector, DELAY - 1, DELAY));
        timelock.schedule(address(target), 0, data, NO_PREDECESSOR, SALT, DELAY - 1);
    }

    function test_cancel_reverts_whenNotCanceller() public {
        bytes memory data = _scheduleSetValue(42);
        bytes32 id = timelock.hashOperation(address(target), 0, data, NO_PREDECESSOR, SALT);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, cancellerRole));
        timelock.cancel(id);
    }

    // ---------------------------------------------------------------------
    // Self-administration only through the delay
    // ---------------------------------------------------------------------

    function test_grantAndRevokeRole_reverts_forDeployerCreditCoopAndSafe() public {
        address[3] memory callers = [address(this), creditCoop, safe];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, callers[i], adminRole));
            timelock.grantRole(proposerRole, alice);

            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, callers[i], adminRole));
            timelock.revokeRole(cancellerRole, creditCoop);
        }
    }

    function test_updateDelay_reverts_whenCalledDirectly() public {
        address[3] memory callers = [address(this), creditCoop, safe];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnauthorizedCaller.selector, callers[i]));
            timelock.updateDelay(1 hours);
        }
    }

    function test_selfScheduledUpdateDelay_runsOnlyAfterDelay() public {
        bytes memory data = _scheduleSelf(abi.encodeCall(TimelockController.updateDelay, (72 hours)));
        bytes32 id = timelock.hashOperation(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnexpectedOperationState.selector, id, _readyState()));
        timelock.execute(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        vm.warp(block.timestamp + 1);
        vm.prank(safe);
        timelock.execute(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        assertEq(timelock.getMinDelay(), 72 hours);
    }

    function test_selfScheduledGrantRole_runsOnlyAfterDelay() public {
        bytes memory data = _scheduleSelf(abi.encodeCall(IAccessControl.grantRole, (proposerRole, alice)));
        bytes32 id = timelock.hashOperation(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnexpectedOperationState.selector, id, _readyState()));
        timelock.execute(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        vm.warp(block.timestamp + 1);
        vm.prank(safe);
        timelock.execute(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        assertTrue(timelock.hasRole(proposerRole, alice));
    }

    function test_creditCoop_canCancelSelfScheduledUpdateDelay() public {
        bytes memory data = _scheduleSelf(abi.encodeCall(TimelockController.updateDelay, (0)));
        bytes32 id = timelock.hashOperation(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        vm.prank(creditCoop);
        timelock.cancel(id);

        vm.warp(block.timestamp + DELAY);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnexpectedOperationState.selector, id, _readyState()));
        timelock.execute(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        assertEq(timelock.getMinDelay(), DELAY);
    }

    function test_creditCoop_canCancelSelfScheduledRoleRevocation() public {
        // The Safe tries to strip Credit Coop's canceller role; Credit Coop cancels it in the window
        bytes memory data = _scheduleSelf(abi.encodeCall(IAccessControl.revokeRole, (cancellerRole, creditCoop)));
        bytes32 id = timelock.hashOperation(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        vm.prank(creditCoop);
        timelock.cancel(id);

        vm.warp(block.timestamp + DELAY);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnexpectedOperationState.selector, id, _readyState()));
        timelock.execute(address(timelock), 0, data, NO_PREDECESSOR, SALT);

        assertTrue(timelock.hasRole(cancellerRole, creditCoop));
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _deploy(address[] memory cancellers) internal returns (SettlementTimelock) {
        return new SettlementTimelock(DELAY, _one(safe), _one(safe), cancellers);
    }

    function _one(address account) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = account;
    }

    function _scheduleSetValue(uint256 newValue) internal returns (bytes memory data) {
        data = abi.encodeCall(TimelockTarget.setValue, (newValue));
        vm.prank(safe);
        timelock.schedule(address(target), 0, data, NO_PREDECESSOR, SALT, DELAY);
    }

    function _scheduleSelf(bytes memory data) internal returns (bytes memory) {
        vm.prank(safe);
        timelock.schedule(address(timelock), 0, data, NO_PREDECESSOR, SALT, DELAY);
        return data;
    }

    function _batch(uint256 newValue) internal view returns (address[] memory targets, uint256[] memory values, bytes[] memory payloads) {
        targets = new address[](1);
        targets[0] = address(target);
        values = new uint256[](1);
        payloads = new bytes[](1);
        payloads[0] = abi.encodeCall(TimelockTarget.setValue, (newValue));
    }

    function _readyState() internal pure returns (bytes32) {
        return bytes32(1 << uint8(TimelockController.OperationState.Ready));
    }
}

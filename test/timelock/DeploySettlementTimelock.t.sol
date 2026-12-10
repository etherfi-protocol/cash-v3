// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { CREATE3 } from "solady/utils/CREATE3.sol";

import { DeploySettlementTimelock } from "../../scripts/settlement-timelock/DeploySettlementTimelock.s.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { SettlementTimelock } from "../../src/timelock/SettlementTimelock.sol";
import { EtherFiDeployer } from "../../src/utils/EtherFiDeployer.sol";

/// @dev The real deploy script with its environment inputs pinned per instance
///      (overriding the virtual hooks instead of vm.setEnv, which would leak into parallel suites).
contract DeploySettlementTimelockHarness is DeploySettlementTimelock {
    uint256 internal key_;
    address internal canceller_;
    bool internal pinCanceller_;

    constructor(uint256 key__, address canceller__, bool pinCanceller__) {
        key_ = key__;
        canceller_ = canceller__;
        pinCanceller_ = pinCanceller__;
    }

    function _deployerKey() internal view override returns (uint256) {
        return key_;
    }

    function _canceller() internal view override returns (address) {
        return pinCanceller_ ? canceller_ : super._canceller();
    }

    function assertDeployment(address timelock, address canceller, address broadcaster) external view {
        _assertDeployment(timelock, canceller, broadcaster);
    }
}

/// @dev Shared expectations, written out independently of the script's own constants.
abstract contract SettlementTimelockDeployBase is Test {
    EtherFiDeployer internal constant DEPLOYER = EtherFiDeployer(0xFCD957b5913d607BF2222280093421B1e2Af6f30);
    address internal constant OPS_SAFE = 0xA6cf33124cb342D1c604cAC87986B965F428AAC4;
    address internal constant PINNED_TIMELOCK = 0x16Ba6741CE9D04F31d396cA5eb77BA968E2511D2;
    string internal constant SALT_NAME = "Prod.SettlementTimelock";
    string internal constant CANCELLER_ENV = "SETTLEMENT_TIMELOCK_CANCELLER";
    uint256 internal constant DELAY = 48 hours;

    address internal creditCoop = makeAddr("creditCoop");
    address internal deployerAddr;
    uint256 internal deployerPk;

    function _harness(address canceller) internal returns (DeploySettlementTimelockHarness) {
        return new DeploySettlementTimelockHarness(deployerPk, canceller, true);
    }

    function _assertLiveConfig(SettlementTimelock tl) internal view {
        assertEq(address(tl), PINNED_TIMELOCK);
        assertEq(keccak256(address(tl).code), keccak256(type(SettlementTimelock).runtimeCode));
        assertEq(tl.getMinDelay(), DELAY);

        assertTrue(tl.hasRole(tl.PROPOSER_ROLE(), OPS_SAFE));
        assertTrue(tl.hasRole(tl.EXECUTOR_ROLE(), OPS_SAFE));
        assertTrue(tl.hasRole(tl.CANCELLER_ROLE(), OPS_SAFE));

        assertTrue(tl.hasRole(tl.CANCELLER_ROLE(), creditCoop));
        assertFalse(tl.hasRole(tl.PROPOSER_ROLE(), creditCoop));
        assertFalse(tl.hasRole(tl.EXECUTOR_ROLE(), creditCoop));

        assertTrue(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), address(tl)));
        assertFalse(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), OPS_SAFE));
        assertFalse(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), creditCoop));
        assertFalse(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), deployerAddr));
        assertFalse(tl.hasRole(tl.PROPOSER_ROLE(), deployerAddr));
        assertFalse(tl.hasRole(tl.EXECUTOR_ROLE(), deployerAddr));
        assertFalse(tl.hasRole(tl.CANCELLER_ROLE(), deployerAddr));
    }
}

/**
 * @notice Runs DeploySettlementTimelock against a local EtherFiDeployer placed at its real address,
 *         covering every refusal and every post-deploy assertion. Nothing is broadcast.
 */
contract DeploySettlementTimelockTest is SettlementTimelockDeployBase {
    address internal alice = makeAddr("alice");

    function setUp() public {
        vm.chainId(10);
        (deployerAddr, deployerPk) = makeAddrAndKey("settlementTimelockDeployer");

        address[] memory deployers = new address[](1);
        deployers[0] = deployerAddr;
        deployCodeTo("EtherFiDeployer.sol:EtherFiDeployer", abi.encode(makeAddr("deployerOwner"), deployers), address(DEPLOYER));

        // The ops Safe is a contract on Optimism; any code stands in for it here
        vm.etch(OPS_SAFE, hex"00");
    }

    function test_pinnedAddress_matchesSaltAndDeployer() public pure {
        assertEq(CREATE3.predictDeterministicAddress(keccak256(bytes(SALT_NAME)), address(DEPLOYER)), PINNED_TIMELOCK);
    }

    function test_run_deploysAtPinnedAddressWithExpectedConfig() public {
        address tl = _harness(creditCoop).run();
        _assertLiveConfig(SettlementTimelock(payable(tl)));
    }

    function test_run_reverts_whenCancellerEnvUnset() public {
        // Reads the real env var; only meaningful when the test process does not set it
        if (vm.envOr(CANCELLER_ENV, address(0)) != address(0)) vm.skip(true);

        DeploySettlementTimelockHarness h = new DeploySettlementTimelockHarness(deployerPk, address(0), false);
        vm.expectRevert(bytes("SETTLEMENT_TIMELOCK_CANCELLER is unset or zero"));
        h.run();
    }

    function test_run_reverts_whenCancellerIsZero() public {
        DeploySettlementTimelockHarness h = _harness(address(0));
        vm.expectRevert(bytes("SETTLEMENT_TIMELOCK_CANCELLER is unset or zero"));
        h.run();
    }

    function test_run_reverts_whenCancellerIsOpsSafe() public {
        DeploySettlementTimelockHarness h = _harness(OPS_SAFE);
        vm.expectRevert(bytes("canceller must not be the ops Safe"));
        h.run();
    }

    function test_run_reverts_whenCancellerIsBroadcaster() public {
        DeploySettlementTimelockHarness h = _harness(deployerAddr);
        vm.expectRevert(bytes("canceller must not be the broadcaster"));
        h.run();
    }

    function test_run_reverts_whenNotOptimism() public {
        DeploySettlementTimelockHarness h = _harness(creditCoop);
        vm.chainId(1);
        vm.expectRevert(bytes("run on Optimism (chain id 10)"));
        h.run();
    }

    function test_run_reverts_whenBroadcasterNotRegistered() public {
        (, uint256 otherPk) = makeAddrAndKey("unregistered");
        DeploySettlementTimelockHarness h = new DeploySettlementTimelockHarness(otherPk, creditCoop, true);
        vm.expectRevert(bytes("broadcaster is not an EtherFiDeployer deployer"));
        h.run();
    }

    function test_run_reverts_whenOpsSafeHasNoCode() public {
        vm.etch(OPS_SAFE, "");
        DeploySettlementTimelockHarness h = _harness(creditCoop);
        vm.expectRevert(bytes("ops Safe has no code on this chain"));
        h.run();
    }

    function test_run_reverts_whenPinnedAddressAlreadyHasCode() public {
        vm.etch(PINNED_TIMELOCK, hex"00");
        DeploySettlementTimelockHarness h = _harness(creditCoop);
        vm.expectRevert(bytes("code already exists at the pinned timelock address - refusing to reuse it"));
        h.run();
    }

    // ---- Post-deploy assertions reject every misconfiguration ----

    function test_assertDeployment_acceptsExpectedConfig() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _list(OPS_SAFE), _list(creditCoop), DELAY);
        _harness(creditCoop).assertDeployment(address(tl), creditCoop, deployerAddr);
    }

    function test_assertDeployment_rejectsOtherBytecode() public {
        address other = makeAddr("otherCode");
        vm.etch(other, address(DEPLOYER).code);
        _expectAssertRevert(other, "deployed bytecode != local SettlementTimelock build");
    }

    function test_runtimeCode_matchesEtherFiTimelock() public pure {
        // The cancellers list only changes the constructor, so the runtime code is the same as
        // EtherFiTimelock's. The bytecode check proves a TimelockController, not which
        // constructor ran; the role assertions and the refusal to reuse an address cover that.
        assertEq(keccak256(type(SettlementTimelock).runtimeCode), keccak256(type(EtherFiTimelock).runtimeCode));
    }

    function test_assertDeployment_rejectsWrongDelay() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _list(OPS_SAFE), _list(creditCoop), 24 hours);
        _expectAssertRevert(address(tl), "delay != 48 hours");
    }

    function test_assertDeployment_rejectsSafeNotProposer() public {
        SettlementTimelock tl = _timelock(_list(alice), _list(OPS_SAFE), _list(creditCoop), DELAY);
        _expectAssertRevert(address(tl), "ops Safe is not proposer");
    }

    function test_assertDeployment_rejectsSafeNotExecutor() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _list(alice), _list(creditCoop), DELAY);
        _expectAssertRevert(address(tl), "ops Safe is not executor");
    }

    function test_assertDeployment_rejectsSafeNotCanceller() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _list(OPS_SAFE), _list(creditCoop), DELAY);
        bytes32 role = tl.CANCELLER_ROLE();
        vm.prank(address(tl));
        tl.revokeRole(role, OPS_SAFE);
        _expectAssertRevert(address(tl), "ops Safe is not canceller");
    }

    function test_assertDeployment_rejectsMissingCanceller() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _list(OPS_SAFE), _list(alice), DELAY);
        _expectAssertRevert(address(tl), "canceller is not canceller");
    }

    function test_assertDeployment_rejectsCancellerAsProposer() public {
        SettlementTimelock tl = _timelock(_pair(OPS_SAFE, creditCoop), _list(OPS_SAFE), _list(creditCoop), DELAY);
        _expectAssertRevert(address(tl), "canceller must not be proposer");
    }

    function test_assertDeployment_rejectsCancellerAsExecutor() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _pair(OPS_SAFE, creditCoop), _list(creditCoop), DELAY);
        _expectAssertRevert(address(tl), "canceller must not be executor");
    }

    function test_assertDeployment_rejectsOpenExecutor() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _pair(OPS_SAFE, address(0)), _list(creditCoop), DELAY);
        _expectAssertRevert(address(tl), "executor role is open to anyone");
    }

    function test_assertDeployment_rejectsTimelockNotOwnAdmin() public {
        SettlementTimelock tl = _timelock(_list(OPS_SAFE), _list(OPS_SAFE), _list(creditCoop), DELAY);
        bytes32 role = tl.DEFAULT_ADMIN_ROLE();
        vm.prank(address(tl));
        tl.renounceRole(role, address(tl));
        _expectAssertRevert(address(tl), "timelock is not its own admin");
    }

    function test_assertDeployment_rejectsExternalAdmins() public {
        address[3] memory admins = [OPS_SAFE, creditCoop, deployerAddr];
        string[3] memory reasons = ["ops Safe must not be admin", "canceller must not be admin", "broadcaster must not be admin"];
        for (uint256 i = 0; i < admins.length; i++) {
            SettlementTimelock tl = _timelock(_list(OPS_SAFE), _list(OPS_SAFE), _list(creditCoop), DELAY);
            bytes32 role = tl.DEFAULT_ADMIN_ROLE();
            vm.prank(address(tl));
            tl.grantRole(role, admins[i]);
            _expectAssertRevert(address(tl), reasons[i]);
        }
    }

    function test_assertDeployment_rejectsBroadcasterRoles() public {
        SettlementTimelock tl = _timelock(_pair(OPS_SAFE, deployerAddr), _list(OPS_SAFE), _list(creditCoop), DELAY);
        _expectAssertRevert(address(tl), "broadcaster must not be proposer");

        tl = _timelock(_list(OPS_SAFE), _pair(OPS_SAFE, deployerAddr), _list(creditCoop), DELAY);
        _expectAssertRevert(address(tl), "broadcaster must not be executor");

        tl = _timelock(_list(OPS_SAFE), _list(OPS_SAFE), _pair(creditCoop, deployerAddr), DELAY);
        _expectAssertRevert(address(tl), "broadcaster must not be canceller");
    }

    function _expectAssertRevert(address tl, string memory reason) internal {
        DeploySettlementTimelockHarness h = _harness(creditCoop);
        vm.expectRevert(bytes(reason));
        h.assertDeployment(tl, creditCoop, deployerAddr);
    }

    function _timelock(address[] memory proposers, address[] memory executors, address[] memory cancellers, uint256 delay) internal returns (SettlementTimelock) {
        return new SettlementTimelock(delay, proposers, executors, cancellers);
    }

    function _list(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    function _pair(address a, address b) internal pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = a;
        list[1] = b;
    }
}

/**
 * @notice Simulates DeploySettlementTimelock on an Optimism fork against the real EtherFiDeployer and
 *         ops Safe, with a test key registered as a deployer by pranking the EtherFiDeployer owner.
 *         Nothing is broadcast.
 * @dev Needs an Optimism RPC: TEST_RPC (as in CI), falling back to the public endpoint.
 */
contract DeploySettlementTimelockForkTest is SettlementTimelockDeployBase {
    /// @dev A recent Optimism block where the pinned timelock address is still empty.
    uint256 internal constant FORK_BLOCK = 160_671_759;

    function setUp() public {
        vm.createSelectFork(vm.envOr("TEST_RPC", string("https://mainnet.optimism.io")), FORK_BLOCK);
        require(block.chainid == 10, "DeploySettlementTimelockForkTest needs an Optimism RPC");

        (deployerAddr, deployerPk) = makeAddrAndKey("settlementTimelockDeployer");
        address[] memory deployers = new address[](1);
        deployers[0] = deployerAddr;
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        vm.prank(DEPLOYER.owner());
        DEPLOYER.configureDeployers(deployers, yes);
    }

    function test_fork_run_deploysAtPinnedAddressWithExpectedConfig() public {
        assertEq(PINNED_TIMELOCK.code.length, 0);
        address tl = _harness(creditCoop).run();
        _assertLiveConfig(SettlementTimelock(payable(tl)));
    }

    function test_fork_run_reverts_whenCancellerIsZero() public {
        DeploySettlementTimelockHarness h = _harness(address(0));
        vm.expectRevert(bytes("SETTLEMENT_TIMELOCK_CANCELLER is unset or zero"));
        h.run();
    }
}

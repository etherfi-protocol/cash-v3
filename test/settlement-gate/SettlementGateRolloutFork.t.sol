// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";

import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { SettlementCutoverOP3CP } from "../../scripts/gnosis-txs/SettlementCutoverOP3CP.s.sol";
import { SettlementGateRolloutOP3CP } from "../../scripts/gnosis-txs/SettlementGateRolloutOP3CP.s.sol";
import { DeploySettlementGateImpls } from "../../scripts/settlement-gate/DeploySettlementGateImpls.s.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { EtherFiDeployer } from "../../src/utils/EtherFiDeployer.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";
import { DeploySettlementTimelockHarness } from "../timelock/DeploySettlementTimelock.t.sol";

// Harnesses: the real scripts with their environment inputs pinned per instance (overriding the
// virtual hooks instead of vm.setEnv, which would leak into parallel suites) and their bundles
// written to a per-test directory under the ignored cache/ folder.

contract DeploySettlementGateImplsHarness is DeploySettlementGateImpls {
    uint256 internal key_;

    constructor(uint256 key__) {
        key_ = key__;
    }

    function _deployerKey() internal view override returns (uint256) {
        return key_;
    }

    function _env() internal pure override returns (string memory) {
        return "mainnet";
    }
}

contract SettlementGateRolloutHarness is SettlementGateRolloutOP3CP {
    string internal dir_;

    constructor(string memory dir__) {
        dir_ = dir__;
    }

    function _outputDir() internal view override returns (string memory) {
        return dir_;
    }

    function _env() internal pure override returns (string memory) {
        return "mainnet";
    }

    /// @dev Runs a written bundle through the real Safe, as the Safe UI would
    function execAsSafe(string memory path) external {
        _execBundleAsSafe(path);
    }
}

contract SettlementCutoverHarness is SettlementCutoverOP3CP {
    string internal dir_;
    string internal tokenSet_;
    address internal pinnedSpigot_;
    address internal spigot_;
    address internal canceller_;

    constructor(string memory dir__, string memory tokenSet__, address pinnedSpigot__, address spigot__, address canceller__) {
        dir_ = dir__;
        tokenSet_ = tokenSet__;
        pinnedSpigot_ = pinnedSpigot__;
        spigot_ = spigot__;
        canceller_ = canceller__;
    }

    function _outputDir() internal view override returns (string memory) {
        return dir_;
    }

    function _env() internal pure override returns (string memory) {
        return "mainnet";
    }

    function _tokenSetInput() internal view override returns (string memory) {
        return tokenSet_;
    }

    function _pinnedSpigot() internal view override returns (address) {
        return pinnedSpigot_;
    }

    function _spigotInput() internal view override returns (address) {
        return spigot_;
    }

    function _cancellerInput() internal view override returns (address) {
        return canceller_;
    }

    function execAsSafe(string memory path) external {
        _execBundleAsSafe(path);
    }
}

/**
 * @notice Runs the whole settlement gate rollout on an Optimism fork, the way it will run in
 *         production: deploy the SettlementTimelock (PR 383's script) and the four dispatcher
 *         impls, steps 1 to 3 through the Safe bundles, the step 4 end state, then the step 5
 *         Credit Coop cutover in both token-set variants, an early execute and a cancel.
 *         Expected values are written out here, independently of the scripts' own constants.
 * @dev Needs an Optimism archive RPC: OPTIMISM_RPC, falling back to the public endpoint when it
 *      is unset or empty. Nothing is broadcast.
 */
contract SettlementGateRolloutForkTest is Test {
    /// @dev Optimism block from the s74 cutover run: the SettlementTimelock and the new impls are not deployed yet
    uint256 internal constant FORK_BLOCK = 160_884_400;

    EtherFiDeployer internal constant DEPLOYER = EtherFiDeployer(0xFCD957b5913d607BF2222280093421B1e2Af6f30);
    address internal constant SAFE = 0xA6cf33124cb342D1c604cAC87986B965F428AAC4;
    address internal constant UPGRADE_TL = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434;
    address internal constant OPERATING_TL = 0x9AEb8eaa982084219d1A938D8F7B5040a1d47849;
    address internal constant STL = 0x16Ba6741CE9D04F31d396cA5eb77BA968E2511D2;
    RoleRegistry internal constant RR = RoleRegistry(0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B);
    address internal constant BRIDGER = 0x23ddE38BA34e378D28c667bC26b44310c7CA0997;

    address internal constant REAP = 0x9623e86Df854FF3b48F7B4079a516a4F64861Db2;
    address internal constant RAIN = 0x50A233C4a0Bb1d7124b0224880037d35767a501C;
    address internal constant PIX = 0x95aaddD43b6edF838ec486E9f9814787212Bf42D;
    address internal constant PCO = 0xb14FDfd7D2cfFb6Cc6953C1b80F1B1d12c2F766a;

    address internal constant REAP_IMPL = 0x6523F1C2e4Bf514dfCdf6950A0615C55B1cA32CA;
    address internal constant RAIN_IMPL = 0x6CfCe92948546308702c76BeD57b47e29E7FC6BC;
    address internal constant PIX_IMPL = 0x3cAc14899901D9d53E69Cbf0c9F3C596689c26A4;
    address internal constant PCO_IMPL = 0x2bab47D647CA2F49bd2E06AF7a739A2B26E7Af2b;

    address internal constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address internal constant USDT = 0x94b008aA00579c1307B0EF2c499aD98a8ce58e58;
    address internal constant USDT0 = 0x01bFF41798a0BcF287b996046Ca68b395DbC1071;
    address internal constant EURC = 0xDCB612005417Dc906fF72c87DF732e5a90D49e11;
    address internal constant ZCHF = 0xD4dD9e2F021BB459D5A5f6c24C12fE09c5D45553;

    /// @dev Live settlement recipients at FORK_BLOCK
    address internal constant RAIN_REAP_RECIPIENT = 0xe04031f03DeB0aD7010C5AD0D70e9f1611Aa85DD;
    address internal constant PIX_USDT_RECIPIENT = 0x4358f4940283E6357128941a5c508e5F314D79CB;
    address internal constant RAIN_REAP_REFUND_WALLET = 0xF6B3422e3CC70fa9fce4fAb9A706ED2497c7bb9e;

    bytes32 internal constant EIP1967_IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant TIMELOCK_ROLE = keccak256("SETTLEMENT_DISPATCHER_TIMELOCK_ROLE");

    address internal creditCoop = makeAddr("creditCoopCanceller");
    address internal spigot = makeAddr("creditCoopSpigot");
    uint256 internal deployerPk;
    string internal dir;

    function setUp() public {
        // CI sets unset secrets to "", which must also fall back
        string memory rpc = vm.envOr("OPTIMISM_RPC", string(""));
        vm.createSelectFork(bytes(rpc).length > 0 ? rpc : "https://mainnet.optimism.io", FORK_BLOCK);
        require(block.chainid == 10, "SettlementGateRolloutForkTest needs an Optimism RPC");

        address deployerAddr;
        (deployerAddr, deployerPk) = makeAddrAndKey("settlementGateDeployer");
        address[] memory deployers = new address[](1);
        deployers[0] = deployerAddr;
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        vm.prank(DEPLOYER.owner());
        DEPLOYER.configureDeployers(deployers, yes);

        // The Spigot is a contract; its code does not matter here
        vm.etch(spigot, hex"00");

        // Step 0: the SettlementTimelock (PR 383's script) and the four impls
        assertEq(STL.code.length, 0);
        assertEq(new DeploySettlementTimelockHarness(deployerPk, creditCoop, true).run(), STL);
        new DeploySettlementGateImplsHarness(deployerPk).run();
    }

    // ── Steps 1 to 4 ─────────────────────────────────────────────────────────────

    function test_fork_rollout_steps1to4_endState() public {
        _rollout("rollout-end-state");

        // Proxies on the pinned impls, bin sponsors kept
        address[4] memory ds = [REAP, RAIN, PIX, PCO];
        address[4] memory impls = [REAP_IMPL, RAIN_IMPL, PIX_IMPL, PCO_IMPL];
        for (uint256 i = 0; i < 4; i++) {
            assertEq(address(uint160(uint256(vm.load(ds[i], EIP1967_IMPL_SLOT)))), impls[i], "impl slot");
            assertEq(SettlementDispatcherV2(payable(ds[i])).binSponsor(), i, "bin sponsor");
        }
        _assertStep4State();

        // Settlement recipients and refund wallets survived the upgrade
        for (uint256 i = 0; i < 2; i++) {
            SettlementDispatcherV2 sd = SettlementDispatcherV2(payable(ds[i]));
            assertEq(sd.getSettlementRecipient(USDC), RAIN_REAP_RECIPIENT);
            assertEq(sd.getSettlementRecipient(USDT), RAIN_REAP_RECIPIENT);
            assertEq(sd.getSettlementRecipient(USDT0), RAIN_REAP_RECIPIENT);
            assertEq(sd.getRefundWallet(), RAIN_REAP_REFUND_WALLET);
        }
        assertEq(SettlementDispatcherV2(payable(PIX)).getSettlementRecipient(USDT), PIX_USDT_RECIPIENT);
    }

    function test_fork_rollout_roleGatingAfterStep3() public {
        _rollout("rollout-role-gating");
        address[] memory tokens = new address[](1);
        tokens[0] = EURC;
        bool[] memory no = new bool[](1);

        // Rain and Reap: only the SettlementTimelock changes settings now
        vm.prank(OPERATING_TL);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        SettlementDispatcherV2(payable(RAIN)).setRefundTransferAllowed(tokens, no);
        vm.prank(SAFE);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        SettlementDispatcherV2(payable(REAP)).setRefundTransferAllowed(tokens, no);

        // PIX and CardOrder: still the operating timelock, never the SettlementTimelock
        vm.prank(STL);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        SettlementDispatcherV2(payable(PIX)).setRefundTransferAllowed(tokens, no);
        vm.prank(STL);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        SettlementDispatcherV2(payable(PCO)).setRefundTransferAllowed(tokens, no);

        // Only the upgrade timelock flips the flag
        vm.prank(STL);
        vm.expectRevert(RoleRegistry.OnlyUpgrader.selector);
        SettlementDispatcherV2(payable(RAIN)).setUseSettlementDispatcherTimelock(false);

        // Refund top-ups keep working through the upgrade
        deal(USDC, RAIN, 1000e6);
        uint256 before = IERC20(USDC).balanceOf(RAIN_REAP_REFUND_WALLET);
        vm.prank(BRIDGER);
        SettlementDispatcherV2(payable(RAIN)).transferFundsToRefundWallet(USDC, 100e6);
        assertEq(IERC20(USDC).balanceOf(RAIN_REAP_REFUND_WALLET), before + 100e6);
    }

    /// @dev The written bundles themselves: each is one Safe transaction, and bundle 2 waits for the 48h delay
    function test_fork_rollout_bundles_oneSafeTxEach_andExecuteWaits48h() public {
        // The harness exists before the snapshot, so reverting the snapshot keeps it
        SettlementGateRolloutHarness h = new SettlementGateRolloutHarness(_dir("rollout-bundles"));
        uint256 snapshot = vm.snapshotState();
        h.run();
        string memory schedulePath = h.schedulePath();
        string memory executePath = h.executePath();
        vm.revertToState(snapshot);
        assertTrue(address(uint160(uint256(vm.load(RAIN, EIP1967_IMPL_SLOT)))) != RAIN_IMPL, "state restored");

        uint256 nonce = _safeNonce();
        h.execAsSafe(schedulePath);
        assertEq(_safeNonce(), nonce + 1, "bundle 1 is one Safe transaction");
        uint256 scheduledAt = block.timestamp;

        // The 8h seed is ready, but the multisend also carries the 48h upgrade, so it reverts as a unit
        vm.warp(scheduledAt + 8 hours + 1);
        vm.expectRevert();
        h.execAsSafe(executePath);
        vm.warp(scheduledAt + 48 hours - 1);
        vm.expectRevert();
        h.execAsSafe(executePath);
        assertTrue(address(uint160(uint256(vm.load(RAIN, EIP1967_IMPL_SLOT)))) != RAIN_IMPL, "nothing applied early");

        vm.warp(scheduledAt + 48 hours);
        h.execAsSafe(executePath);
        assertEq(_safeNonce(), nonce + 2, "bundle 2 is one Safe transaction");
        _assertStep4State();
    }

    function test_fork_rollout_reverts_whenAlreadyDone() public {
        SettlementGateRolloutHarness h = _rollout("rollout-twice");
        vm.expectRevert(bytes("dispatcher already upgraded - rollout already done?"));
        h.run();
    }

    function test_fork_rollout_reverts_whenSettlementTimelockMissing() public {
        vm.etch(STL, "");
        SettlementGateRolloutHarness h = new SettlementGateRolloutHarness(_dir("rollout-no-stl"));
        vm.expectRevert(bytes("SettlementTimelock code != local build (deploy it first)"));
        h.run();
    }

    // ── Step 5 ───────────────────────────────────────────────────────────────────

    function test_fork_cutover_removeAllThree_endState() public {
        _rollout("cutover-all-rollout");
        _fundRainAndReap();
        _cutover("cutover-all", "USDC_USDT_USDT0").run();

        address[2] memory gated = [RAIN, REAP];
        for (uint256 i = 0; i < 2; i++) {
            SettlementDispatcherV2 sd = SettlementDispatcherV2(payable(gated[i]));
            assertFalse(sd.isRefundTransferAllowed(USDC));
            assertFalse(sd.isRefundTransferAllowed(USDT));
            assertFalse(sd.isRefundTransferAllowed(USDT0));
            assertTrue(sd.isRefundTransferAllowed(EURC));
            assertTrue(sd.isRefundTransferAllowed(ZCHF));
            assertEq(sd.getSettlementRecipient(USDC), spigot);
            assertEq(sd.getSettlementRecipient(USDT), spigot);
            assertEq(sd.getSettlementRecipient(USDT0), spigot);
        }
        _assertPixAndCardOrderUntouched();

        // The bridger can no longer top up the refund wallet from Rain, and settles to the Spigot
        vm.startPrank(BRIDGER);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        SettlementDispatcherV2(payable(RAIN)).transferFundsToRefundWallet(USDC, 1e6);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        SettlementDispatcherV2(payable(REAP)).transferFundsToRefundWallet(USDT, 1e6);
        SettlementDispatcherV2(payable(RAIN)).settle(USDC, 1000e6);
        SettlementDispatcherV2(payable(REAP)).settle(USDT, 1000e6);
        vm.stopPrank();
        assertEq(IERC20(USDC).balanceOf(spigot), 1000e6);
        assertEq(IERC20(USDT).balanceOf(spigot), 1000e6);
    }

    function test_fork_cutover_keepUsdt_endState() public {
        _rollout("cutover-keep-usdt-rollout");
        _fundRainAndReap();
        _cutover("cutover-keep-usdt", "USDC_USDT0").run();

        address[2] memory gated = [RAIN, REAP];
        for (uint256 i = 0; i < 2; i++) {
            SettlementDispatcherV2 sd = SettlementDispatcherV2(payable(gated[i]));
            assertFalse(sd.isRefundTransferAllowed(USDC));
            assertTrue(sd.isRefundTransferAllowed(USDT));
            assertFalse(sd.isRefundTransferAllowed(USDT0));
            assertTrue(sd.isRefundTransferAllowed(EURC));
            assertTrue(sd.isRefundTransferAllowed(ZCHF));
            assertEq(sd.getSettlementRecipient(USDC), spigot);
            assertEq(sd.getSettlementRecipient(USDT), RAIN_REAP_RECIPIENT);
            assertEq(sd.getSettlementRecipient(USDT0), spigot);
        }
        _assertPixAndCardOrderUntouched();

        // USDT still tops up the refund wallet and settles to today's recipient
        uint256 before = IERC20(USDT).balanceOf(RAIN_REAP_REFUND_WALLET);
        vm.startPrank(BRIDGER);
        SettlementDispatcherV2(payable(RAIN)).transferFundsToRefundWallet(USDT, 100e6);
        vm.expectRevert(SettlementDispatcherV2.RefundTransferNotAllowed.selector);
        SettlementDispatcherV2(payable(RAIN)).transferFundsToRefundWallet(USDC, 1e6);
        vm.stopPrank();
        assertEq(IERC20(USDT).balanceOf(RAIN_REAP_REFUND_WALLET), before + 100e6);
    }

    /// @dev The written bundles and operation file: early execute reverts, Credit Coop cancels with the printed id
    function test_fork_cutover_earlyExecuteReverts_andCancelWorks() public {
        _rollout("cutover-cancel-rollout");
        SettlementCutoverHarness h = _cutover("cutover-cancel", "USDC_USDT_USDT0");
        uint256 snapshot = vm.snapshotState();
        h.run();
        bytes32 id = h.operationId();
        string memory schedulePath = h.schedulePath();
        string memory executePath = h.executePath();
        string memory operation = vm.readFile(h.operationPath());
        vm.revertToState(snapshot);

        // The operation file names the id the timelock computes for its own targets and payloads
        TimelockController stl = TimelockController(payable(STL));
        assertEq(vm.parseJsonBytes32(operation, ".operationId"), id);
        assertEq(vm.parseJsonAddress(operation, ".canceller"), creditCoop);
        assertEq(vm.parseJsonAddress(operation, ".spigot"), spigot);
        assertEq(vm.parseJsonBytes(operation, ".cancelCalldata"), abi.encodeCall(TimelockController.cancel, (id)));
        address[] memory targets = vm.parseJsonAddressArray(operation, ".targets");
        bytes[] memory payloads = vm.parseJsonBytesArray(operation, ".payloads");
        assertEq(stl.hashOperationBatch(targets, new uint256[](targets.length), payloads, bytes32(0), vm.parseJsonBytes32(operation, ".salt")), id);

        h.execAsSafe(schedulePath);
        assertTrue(stl.isOperationPending(id));
        uint256 scheduledAt = block.timestamp;

        // The canceller cannot schedule or execute
        bytes32 proposerRole = stl.PROPOSER_ROLE();
        vm.prank(creditCoop);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, creditCoop, proposerRole));
        stl.scheduleBatch(targets, new uint256[](targets.length), payloads, bytes32(0), bytes32("other"), 48 hours);

        vm.warp(scheduledAt + 48 hours - 1);
        vm.expectRevert();
        h.execAsSafe(executePath);

        vm.prank(creditCoop);
        stl.cancel(id);
        assertFalse(stl.isOperation(id));

        vm.warp(scheduledAt + 48 hours + 1);
        vm.expectRevert();
        h.execAsSafe(executePath);
        assertTrue(SettlementDispatcherV2(payable(RAIN)).isRefundTransferAllowed(USDC), "allowlist unchanged after cancel");
        assertEq(SettlementDispatcherV2(payable(RAIN)).getSettlementRecipient(USDC), RAIN_REAP_RECIPIENT, "recipient unchanged after cancel");

        // A cancelled id can be scheduled again with the same bundle
        h.execAsSafe(schedulePath);
        assertTrue(stl.isOperationPending(id));
    }

    function test_fork_cutover_reverts_withMissingInputs() public {
        _rollout("cutover-inputs-rollout");

        SettlementCutoverHarness h = new SettlementCutoverHarness(_dir("cutover-inputs"), "USDC_USDT_USDT0", spigot, address(0), address(0));
        vm.expectRevert(bytes("SETTLEMENT_TIMELOCK_CANCELLER is unset or zero"));
        h.run();

        h = new SettlementCutoverHarness(_dir("cutover-inputs"), "", spigot, spigot, creditCoop);
        vm.expectRevert(bytes("CUTOVER_TOKEN_SET must be USDC_USDT_USDT0 or USDC_USDT0"));
        h.run();

        address noCode = makeAddr("notTheCanceller");
        h = new SettlementCutoverHarness(_dir("cutover-inputs"), "USDC_USDT_USDT0", noCode, noCode, creditCoop);
        vm.expectRevert(bytes("CREDIT_COOP_SPIGOT has no code on this chain"));
        h.run();

        h = new SettlementCutoverHarness(_dir("cutover-inputs"), "USDC_USDT_USDT0", spigot, spigot, makeAddr("notTheCanceller"));
        vm.expectRevert(bytes("canceller lacks CANCELLER_ROLE on the SettlementTimelock"));
        h.run();
    }

    function test_fork_cutover_reverts_whenSpigotNotPinned() public {
        _rollout("cutover-unpinned-rollout");

        // The shipped config: no Spigot pinned yet
        SettlementCutoverHarness h = new SettlementCutoverHarness(_dir("cutover-unpinned"), "USDC_USDT_USDT0", address(0), address(0), creditCoop);
        vm.expectRevert(bytes("CREDIT_COOP_SPIGOT is not pinned in SettlementGateConfig"));
        h.run();

        // An env value cannot stand in for the pinned Spigot
        h = new SettlementCutoverHarness(_dir("cutover-unpinned"), "USDC_USDT_USDT0", address(0), spigot, creditCoop);
        vm.expectRevert(bytes("CREDIT_COOP_SPIGOT is not pinned in SettlementGateConfig"));
        h.run();
    }

    function test_fork_cutover_reverts_whenEnvSpigotDiffersFromPinned() public {
        _rollout("cutover-mismatch-rollout");

        address otherSpigot = makeAddr("otherSpigot");
        vm.etch(otherSpigot, hex"00");
        SettlementCutoverHarness h = new SettlementCutoverHarness(_dir("cutover-mismatch"), "USDC_USDT_USDT0", spigot, otherSpigot, creditCoop);
        vm.expectRevert(bytes("CREDIT_COOP_SPIGOT env differs from the pinned Spigot"));
        h.run();
    }

    function test_fork_cutover_usesPinnedSpigot_withoutEnvSpigot() public {
        _rollout("cutover-no-env-rollout");

        new SettlementCutoverHarness(_dir("cutover-no-env"), "USDC_USDT_USDT0", spigot, address(0), creditCoop).run();
        assertEq(SettlementDispatcherV2(payable(RAIN)).getSettlementRecipient(USDC), spigot);
        assertEq(SettlementDispatcherV2(payable(REAP)).getSettlementRecipient(USDC), spigot);
    }

    function test_fork_cutover_reverts_beforeRollout() public {
        SettlementCutoverHarness h = _cutover("cutover-early", "USDC_USDT_USDT0");
        vm.expectRevert(bytes("step 4: proxy impl is not the pinned impl"));
        h.run();
    }

    // ── Helpers ──────────────────────────────────────────────────────────────────

    function _rollout(string memory name) internal returns (SettlementGateRolloutHarness h) {
        h = new SettlementGateRolloutHarness(_dir(name));
        h.run();
    }

    function _cutover(string memory name, string memory tokenSet) internal returns (SettlementCutoverHarness) {
        return new SettlementCutoverHarness(_dir(name), tokenSet, spigot, spigot, creditCoop);
    }

    function _dir(string memory name) internal pure returns (string memory) {
        return string.concat("./cache/settlement-gate-test/", name);
    }

    function _safeNonce() internal view returns (uint256) {
        (bool ok, bytes memory ret) = SAFE.staticcall(abi.encodeWithSignature("nonce()"));
        require(ok, "Safe nonce");
        return abi.decode(ret, (uint256));
    }

    function _fundRainAndReap() internal {
        deal(USDC, RAIN, 10_000e6);
        deal(USDT, RAIN, 10_000e6);
        deal(USDC, REAP, 10_000e6);
        deal(USDT, REAP, 10_000e6);
    }

    function _assertStep4State() internal view {
        address[4] memory ds = [REAP, RAIN, PIX, PCO];
        address[5] memory tokens = [USDC, USDT, USDT0, EURC, ZCHF];
        for (uint256 d = 0; d < 4; d++) {
            for (uint256 i = 0; i < 5; i++) {
                assertTrue(SettlementDispatcherV2(payable(ds[d])).isRefundTransferAllowed(tokens[i]), "refund token allowed");
            }
        }
        assertTrue(SettlementDispatcherV2(payable(RAIN)).useSettlementDispatcherTimelock(), "Rain flag");
        assertTrue(SettlementDispatcherV2(payable(REAP)).useSettlementDispatcherTimelock(), "Reap flag");
        assertFalse(SettlementDispatcherV2(payable(PIX)).useSettlementDispatcherTimelock(), "PIX flag");
        assertFalse(SettlementDispatcherV2(payable(PCO)).useSettlementDispatcherTimelock(), "CardOrder flag");
        address[] memory holders = RR.roleHolders(TIMELOCK_ROLE);
        assertEq(holders.length, 1, "role holder count");
        assertEq(holders[0], STL, "role holder");
        assertEq(RR.owner(), UPGRADE_TL, "RoleRegistry owner");
    }

    function _assertPixAndCardOrderUntouched() internal view {
        address[5] memory tokens = [USDC, USDT, USDT0, EURC, ZCHF];
        for (uint256 i = 0; i < 5; i++) {
            assertTrue(SettlementDispatcherV2(payable(PIX)).isRefundTransferAllowed(tokens[i]), "PIX allowlist");
            assertTrue(SettlementDispatcherV2(payable(PCO)).isRefundTransferAllowed(tokens[i]), "CardOrder allowlist");
        }
        assertEq(SettlementDispatcherV2(payable(PIX)).getSettlementRecipient(USDT), PIX_USDT_RECIPIENT);
        assertFalse(SettlementDispatcherV2(payable(PIX)).useSettlementDispatcherTimelock());
        assertFalse(SettlementDispatcherV2(payable(PCO)).useSettlementDispatcherTimelock());
    }
}

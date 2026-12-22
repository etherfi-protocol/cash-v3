// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";

import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { BinSponsor } from "../utils/BinSponsor.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";

/**
 * @title SettlementGate3CP
 * @notice Upgrades the five Optimism settlement dispatchers to the settings-gate code and keeps their current
 *         configuration. Two timelock operations, two Safes:
 *           A. Upgrade Safe, upgrade timelock (2 days): upgrade Reap, Rain, PIX, CardOrder and Corporate, and grant
 *              SETTLEMENT_DISPATCHER_TIMELOCK_ROLE to the SettlementTimelock.
 *           B. Admin Safe, admin timelock (8 hours): allow refund transfers of USDC, USDT, USDT0, EURC and ZCHF on all
 *              five dispatchers. The new code blocks every refund transfer until a token is allowed, so this keeps
 *              refunds working.
 *         useSettlementDispatcherTimelock stays false on every dispatcher, so the settings setters stay on the admin
 *         timelock and the SettlementTimelock's role has no effect until a later operation turns the flag on.
 *         Settlement recipients, destination data and every other setting are unchanged.
 *         Execute order is A, then B: B reverts before A because the allowlist setter does not exist yet. Execute B
 *         right after A, because refund transfers revert between the two.
 *
 * Deploy the five implementations (CREATE3 through the EtherFiDeployer, PRIVATE_KEY a registered deployer):
 *   forge script scripts/settlement-gate/SettlementGate3CP.s.sol --sig "deploy()" --rpc-url optimism --broadcast --verify
 *
 * Write the four Safe bundles to ./output and replay them on a fork (no broadcast). Before deploy() has run, the
 * replay deploys the implementations on the fork from the PRIVATE_KEY address:
 *   forge script scripts/settlement-gate/SettlementGate3CP.s.sol --rpc-url optimism --no-isolate -vvv
 */
contract SettlementGate3CP is EtherFiDeployerHelper, GnosisHelpers, Test {
    RoleRegistry constant REGISTRY = RoleRegistry(0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B);
    address constant DATA_PROVIDER = 0xDC515Cb479a64552c5A11a57109C314E40A1A778;

    address constant UPGRADE_SAFE = 0xBAf0E1af05c5ab8Bb709d13e1B6DeDd53b492588;
    address constant UPGRADE_TIMELOCK = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434;
    uint256 constant UPGRADE_DELAY = 2 days;
    address constant ADMIN_SAFE = 0x47992A4E7920EE57eb3dD06131C1a086963b240B;
    address constant ADMIN_TIMELOCK = 0x9AEb8eaa982084219d1A938D8F7B5040a1d47849;
    uint256 constant ADMIN_DELAY = 8 hours;
    address constant SETTLEMENT_TIMELOCK = 0x16Ba6741CE9D04F31d396cA5eb77BA968E2511D2;
    address constant CREDIT_COOP_CANCELLER = 0xC1aF21b9f237E3332843F63364A1599Aa722947c;

    address constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address constant USDT = 0x94b008aA00579c1307B0EF2c499aD98a8ce58e58;
    address constant USDT0 = 0x01bFF41798a0BcF287b996046Ca68b395DbC1071;
    address constant EURC = 0xDCB612005417Dc906fF72c87DF732e5a90D49e11;
    address constant ZCHF = 0xD4dD9e2F021BB459D5A5f6c24C12fE09c5D45553;

    bytes32 constant SALT_UPGRADE = keccak256("Prod.SettlementGate.upgradeAndGrant");
    bytes32 constant SALT_ALLOWLIST = keccak256("Prod.SettlementGate.refundAllowlist");
    bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    struct Dispatcher {
        string name;
        address proxy;
        uint8 binSponsor;
        address currentImpl;
    }

    struct Snapshot {
        address refundWallet;
        bool paused;
        address liquidQueue;
        address fraxUsd;
        address fraxCustodian;
        address fraxRemoteHop;
        address fraxRecipient;
        address cctpMessenger;
        uint32 cctpDomain;
        bytes32 destHash;
        address[5] recipients;
        uint256[5] balances;
    }

    Dispatcher[] dispatchers;
    address[] impls;
    Snapshot[] before;

    address[] upTargets;
    bytes[] upPayloads;
    address[] allowTargets;
    bytes[] allowPayloads;

    function setUp() public {
        dispatchers.push(Dispatcher("Reap", 0x9623e86Df854FF3b48F7B4079a516a4F64861Db2, BinSponsor.Reap, 0xc681E6b2F17CE92849E6060D28D49E2Ee0b7EF47));
        dispatchers.push(Dispatcher("Rain", 0x50A233C4a0Bb1d7124b0224880037d35767a501C, BinSponsor.Rain, 0xE380476F12f8A00B51CbbFb91680b12d84a6c9b1));
        dispatchers.push(Dispatcher("PIX", 0x95aaddD43b6edF838ec486E9f9814787212Bf42D, BinSponsor.PIX, 0xdc7A04aE046C699cdD64c7881c986689CAF83f60));
        dispatchers.push(Dispatcher("CardOrder", 0xb14FDfd7D2cfFb6Cc6953C1b80F1B1d12c2F766a, BinSponsor.CardOrder, 0xd511123163D70edf29C006220864F023bd19D845));
        dispatchers.push(Dispatcher("Corporate", 0x74BC6BBb3F41e7f0054AaDb2b27997D266352CB7, BinSponsor.Corporate, 0xcd68d68c574021E9995ed1bdc36ba5772e2193ea));
    }

    function _saltName(Dispatcher memory d) internal pure returns (string memory) {
        return string.concat("Prod.SettlementDispatcherV2.", d.name, ".SettingsGateImpl");
    }

    function deploy() external {
        require(block.chainid == 10, "Optimism only");
        uint256 pk = vm.envUint("PRIVATE_KEY");
        require(DEPLOYER.isDeployer(vm.addr(pk)), "PRIVATE_KEY is not an EtherFiDeployer deployer");
        vm.startBroadcast(pk);
        for (uint256 i; i < dispatchers.length; ++i) {
            address impl = _create3(_saltName(dispatchers[i]), type(SettlementDispatcherV2).creationCode, abi.encode(dispatchers[i].binSponsor, DATA_PROVIDER));
            console.log(dispatchers[i].name, "implementation:", impl);
        }
        vm.stopBroadcast();
        for (uint256 i; i < dispatchers.length; ++i) {
            _checkArgs(dispatchers[i], _predictAddress(_saltName(dispatchers[i])));
        }
    }

    function run() external {
        require(block.chainid == 10, "Optimism only");
        _checkPreconditions();
        for (uint256 i; i < dispatchers.length; ++i) {
            address impl = _predictAddress(_saltName(dispatchers[i]));
            if (impl.code.length == 0) {
                vm.prank(vm.addr(vm.envUint("PRIVATE_KEY")));
                DEPLOYER.deploy(getSalt(_saltName(dispatchers[i])), abi.encodePacked(type(SettlementDispatcherV2).creationCode, abi.encode(dispatchers[i].binSponsor, DATA_PROVIDER)));
                console.log("[REHEARSAL] not deployed yet, deployed on the fork:", dispatchers[i].name);
            }
            _checkImpl(dispatchers[i], impl);
            impls.push(impl);
        }
        _build();

        console.log("operation ids: upgrade and grant, refund allowlist");
        console.logBytes32(_id(upTargets, upPayloads, SALT_UPGRADE));
        console.logBytes32(_id(allowTargets, allowPayloads, SALT_ALLOWLIST));

        string memory upSchedule = _write("upgrade-safe-schedule-upgrade-and-grant", UPGRADE_SAFE, UPGRADE_TIMELOCK, _schedule(upTargets, upPayloads, SALT_UPGRADE, UPGRADE_DELAY));
        string memory allowSchedule = _write("admin-safe-schedule-refund-allowlist", ADMIN_SAFE, ADMIN_TIMELOCK, _schedule(allowTargets, allowPayloads, SALT_ALLOWLIST, ADMIN_DELAY));
        string memory upExecute = _write("upgrade-safe-execute-upgrade-and-grant", UPGRADE_SAFE, UPGRADE_TIMELOCK, _execute(upTargets, upPayloads, SALT_UPGRADE));
        string memory allowExecute = _write("admin-safe-execute-refund-allowlist", ADMIN_SAFE, ADMIN_TIMELOCK, _execute(allowTargets, allowPayloads, SALT_ALLOWLIST));

        _snapshotAll();
        console.log("fork block", block.number);

        executeGnosisTransactionBundle(upSchedule);
        executeGnosisTransactionBundle(allowSchedule);

        // Wrong order: the allowlist before the upgrade reverts (setRefundTransferAllowed does not exist yet)
        vm.warp(block.timestamp + ADMIN_DELAY + 1);
        vm.prank(ADMIN_SAFE);
        (bool ok,) = ADMIN_TIMELOCK.call(_execute(allowTargets, allowPayloads, SALT_ALLOWLIST));
        assertFalse(ok, "allowlist executed before the upgrade");

        vm.warp(block.timestamp + UPGRADE_DELAY);
        executeGnosisTransactionBundle(upExecute);
        _assertUpgraded();
        _assertGrantInert();
        _assertPreserved();
        _assertRefundsBlocked();

        executeGnosisTransactionBundle(allowExecute);
        _assertAllowlist();
        _assertGrantInert();
        _assertPreserved();
        _assertFlows();
        console.log("All checks passed");
    }

    // ── Bundles ────────────────────────────────────────────────────────────────────

    function _build() internal {
        address[] memory refundTokens = _refundTokens();
        bool[] memory allowed = new bool[](5);
        for (uint256 i; i < 5; ++i) {
            allowed[i] = true;
        }
        for (uint256 i; i < dispatchers.length; ++i) {
            upTargets.push(dispatchers[i].proxy);
            upPayloads.push(abi.encodeWithSignature("upgradeToAndCall(address,bytes)", impls[i], ""));
            allowTargets.push(dispatchers[i].proxy);
            allowPayloads.push(abi.encodeCall(SettlementDispatcherV2.setRefundTransferAllowed, (refundTokens, allowed)));
        }
        upTargets.push(address(REGISTRY));
        upPayloads.push(abi.encodeCall(RoleRegistry.grantRole, (_gateRole(), SETTLEMENT_TIMELOCK)));
    }

    function _schedule(address[] memory targets, bytes[] memory payloads, bytes32 salt, uint256 delay) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)", targets, new uint256[](targets.length), payloads, bytes32(0), salt, delay);
    }

    function _execute(address[] memory targets, bytes[] memory payloads, bytes32 salt) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("executeBatch(address[],uint256[],bytes[],bytes32,bytes32)", targets, new uint256[](targets.length), payloads, bytes32(0), salt);
    }

    function _id(address[] memory targets, bytes[] memory payloads, bytes32 salt) internal pure returns (bytes32) {
        return keccak256(abi.encode(targets, new uint256[](targets.length), payloads, bytes32(0), salt));
    }

    function _write(string memory step, address safe, address timelock, bytes memory data) internal returns (string memory) {
        string memory json = string.concat(_getGnosisHeader("10", addressToHex(safe)), _getGnosisTransaction(addressToHex(timelock), iToHex(data), "0", true));
        vm.createDir("./output", true);
        string memory path = string.concat("./output/SettlementGate3CP-10-", step, ".json");
        vm.writeFile(path, json);
        console.log("Wrote", path);
        return path;
    }

    // ── Checks ─────────────────────────────────────────────────────────────────────

    function _checkPreconditions() internal view {
        require(REGISTRY.owner() == UPGRADE_TIMELOCK, "RoleRegistry owner is not the upgrade timelock");
        address[] memory adminTimelocks = REGISTRY.roleHolders(REGISTRY.ADMIN_TIMELOCK_ROLE());
        require(adminTimelocks.length == 1 && adminTimelocks[0] == ADMIN_TIMELOCK, "ADMIN_TIMELOCK_ROLE holders");
        require(REGISTRY.roleHolders(_gateRole()).length == 0, "SETTLEMENT_DISPATCHER_TIMELOCK_ROLE already has holders");
        _checkTimelock(UPGRADE_TIMELOCK, UPGRADE_DELAY, UPGRADE_SAFE);
        _checkTimelock(ADMIN_TIMELOCK, ADMIN_DELAY, ADMIN_SAFE);
        _checkTimelock(SETTLEMENT_TIMELOCK, 2 days, UPGRADE_SAFE);
        EtherFiTimelock st = EtherFiTimelock(payable(SETTLEMENT_TIMELOCK));
        require(st.hasRole(st.CANCELLER_ROLE(), CREDIT_COOP_CANCELLER), "Credit Coop is not a SettlementTimelock canceller");
        for (uint256 i; i < dispatchers.length; ++i) {
            Dispatcher memory d = dispatchers[i];
            require(_implOf(d.proxy) == d.currentImpl, string.concat(d.name, ": unexpected current implementation"));
            require(SettlementDispatcherV2(payable(d.proxy)).binSponsor() == d.binSponsor, string.concat(d.name, ": bin sponsor"));
            require(address(SettlementDispatcherV2(payable(d.proxy)).roleRegistry()) == address(REGISTRY), string.concat(d.name, ": role registry"));
        }
    }

    function _checkTimelock(address timelock, uint256 delay, address safe) internal view {
        EtherFiTimelock tl = EtherFiTimelock(payable(timelock));
        require(tl.getMinDelay() == delay, "timelock delay");
        require(tl.hasRole(tl.PROPOSER_ROLE(), safe) && tl.hasRole(tl.EXECUTOR_ROLE(), safe), "Safe is not proposer and executor");
    }

    function _checkArgs(Dispatcher memory d, address impl) internal view {
        SettlementDispatcherV2 i = SettlementDispatcherV2(payable(impl));
        require(i.binSponsor() == d.binSponsor, string.concat(d.name, ": implementation bin sponsor"));
        require(address(i.dataProvider()) == DATA_PROVIDER, string.concat(d.name, ": implementation data provider"));
    }

    /// @dev Constructor arguments, and the same runtime code as a local build with the self address blanked
    function _checkImpl(Dispatcher memory d, address impl) internal {
        _checkArgs(d, impl);
        address local = address(new SettlementDispatcherV2(d.binSponsor, DATA_PROVIDER));
        require(keccak256(_blankSelf(impl.code, impl)) == keccak256(_blankSelf(local.code, local)), string.concat(d.name, ": deployed code != local build"));
        console.log(d.name, "implementation", impl);
    }

    function _snapshotAll() internal {
        for (uint256 i; i < dispatchers.length; ++i) {
            before.push(_snapshot(dispatchers[i].proxy));
        }
    }

    function _snapshot(address proxy) internal view returns (Snapshot memory s) {
        SettlementDispatcherV2 d = SettlementDispatcherV2(payable(proxy));
        s.refundWallet = d.getRefundWallet();
        s.paused = d.paused();
        s.liquidQueue = d.getLiquidAssetWithdrawQueue(0x08c6F91e2B681FaF5e17227F2a44C307b3C1364C);
        (s.fraxUsd, s.fraxCustodian, s.fraxRemoteHop, s.fraxRecipient) = d.getFraxConfig();
        (s.cctpMessenger, s.cctpDomain,,) = d.getCCTPConfig();
        address[] memory toks = _refundTokens();
        bytes memory dest;
        for (uint256 t; t < 5; ++t) {
            dest = abi.encode(dest, d.destinationData(toks[t]));
            s.recipients[t] = d.getSettlementRecipient(toks[t]);
            s.balances[t] = IERC20(toks[t]).balanceOf(proxy);
        }
        s.destHash = keccak256(dest);
    }

    function _assertUpgraded() internal view {
        address[] memory holders = REGISTRY.roleHolders(_gateRole());
        assertEq(holders.length, 1, "gate role holder count");
        assertEq(holders[0], SETTLEMENT_TIMELOCK, "gate role holder");
        for (uint256 i; i < dispatchers.length; ++i) {
            SettlementDispatcherV2 d = SettlementDispatcherV2(payable(dispatchers[i].proxy));
            assertEq(_implOf(dispatchers[i].proxy), impls[i], string.concat(dispatchers[i].name, ": implementation"));
            assertEq(d.binSponsor(), dispatchers[i].binSponsor, string.concat(dispatchers[i].name, ": bin sponsor"));
            assertFalse(d.useSettlementDispatcherTimelock(), string.concat(dispatchers[i].name, ": flag on"));
            assertEq(d.settingsTimelockRole(), REGISTRY.ADMIN_TIMELOCK_ROLE(), string.concat(dispatchers[i].name, ": settings role"));
        }
    }

    /// @dev With the flag off, the SettlementTimelock's role changes nothing: the admin timelock still controls the settings setters
    function _assertGrantInert() internal {
        address[] memory one = new address[](1);
        one[0] = USDC;
        address[] memory rec = new address[](1);
        rec[0] = address(0xBEEF);
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        for (uint256 i; i < dispatchers.length; ++i) {
            address d = dispatchers[i].proxy;
            string memory n = dispatchers[i].name;
            uint256 snap = vm.snapshotState();
            vm.prank(SETTLEMENT_TIMELOCK);
            (bool gateRecipients,) = d.call(abi.encodeCall(SettlementDispatcherV2.setSettlementRecipients, (one, rec)));
            vm.prank(SETTLEMENT_TIMELOCK);
            (bool gateAllow,) = d.call(abi.encodeCall(SettlementDispatcherV2.setRefundTransferAllowed, (one, yes)));
            vm.prank(ADMIN_TIMELOCK);
            (bool adminRecipients,) = d.call(abi.encodeCall(SettlementDispatcherV2.setSettlementRecipients, (one, rec)));
            vm.revertToState(snap);
            assertFalse(gateRecipients, string.concat(n, ": SettlementTimelock set recipients"));
            assertFalse(gateAllow, string.concat(n, ": SettlementTimelock set allowlist"));
            assertTrue(adminRecipients, string.concat(n, ": admin timelock lost recipients"));
        }
    }

    /// @dev Everything except the implementation, the allowlist and the role grant reads the same as before
    function _assertPreserved() internal view {
        for (uint256 i; i < dispatchers.length; ++i) {
            Snapshot memory a = _snapshot(dispatchers[i].proxy);
            Snapshot memory b = before[i];
            string memory n = dispatchers[i].name;
            assertEq(a.refundWallet, b.refundWallet, string.concat(n, ": refund wallet"));
            assertEq(a.paused, b.paused, string.concat(n, ": paused"));
            assertEq(a.liquidQueue, b.liquidQueue, string.concat(n, ": liquid queue"));
            assertEq(abi.encode(a.fraxUsd, a.fraxCustodian, a.fraxRemoteHop, a.fraxRecipient), abi.encode(b.fraxUsd, b.fraxCustodian, b.fraxRemoteHop, b.fraxRecipient), string.concat(n, ": frax"));
            assertEq(abi.encode(a.cctpMessenger, a.cctpDomain), abi.encode(b.cctpMessenger, b.cctpDomain), string.concat(n, ": cctp"));
            assertEq(a.destHash, b.destHash, string.concat(n, ": destination data"));
            for (uint256 t; t < 5; ++t) {
                assertEq(a.balances[t], b.balances[t], string.concat(n, ": balance"));
                assertEq(a.recipients[t], b.recipients[t], string.concat(n, ": settlement recipient"));
            }
        }
    }

    /// @dev Between A and B every refund transfer reverts, which is why B executes right after A
    function _assertRefundsBlocked() internal {
        address bridger = _bridger();
        for (uint256 i; i < dispatchers.length; ++i) {
            SettlementDispatcherV2 d = SettlementDispatcherV2(payable(dispatchers[i].proxy));
            assertFalse(d.isRefundTransferAllowed(USDC), string.concat(dispatchers[i].name, ": allowlist not empty after upgrade"));
            uint256 snap = vm.snapshotState();
            deal(USDC, address(d), IERC20(USDC).balanceOf(address(d)) + 1e6);
            vm.prank(bridger);
            (bool ok,) = address(d).call(abi.encodeCall(SettlementDispatcherV2.transferFundsToRefundWallet, (USDC, 1e6)));
            vm.revertToState(snap);
            assertFalse(ok, string.concat(dispatchers[i].name, ": refund went through with an empty allowlist"));
        }
    }

    function _assertAllowlist() internal view {
        address[] memory toks = _refundTokens();
        for (uint256 i; i < dispatchers.length; ++i) {
            SettlementDispatcherV2 d = SettlementDispatcherV2(payable(dispatchers[i].proxy));
            for (uint256 t; t < 5; ++t) {
                assertTrue(d.isRefundTransferAllowed(toks[t]), string.concat(dispatchers[i].name, ": refund token not allowed"));
            }
            assertFalse(d.isRefundTransferAllowed(address(0xdead)), "unexpected token allowed");
        }
    }

    /// @dev The bridger still settles to the current recipient and refunds to the current refund wallet
    function _assertFlows() internal {
        address bridger = _bridger();
        address[] memory toks = _refundTokens();
        for (uint256 i; i < dispatchers.length; ++i) {
            SettlementDispatcherV2 d = SettlementDispatcherV2(payable(dispatchers[i].proxy));
            string memory n = dispatchers[i].name;
            uint256 snap = vm.snapshotState();
            for (uint256 t; t < 3; ++t) {
                address recipient = before[i].recipients[t];
                if (recipient == address(0)) continue;
                deal(toks[t], address(d), IERC20(toks[t]).balanceOf(address(d)) + 1e6);
                uint256 got = IERC20(toks[t]).balanceOf(recipient);
                vm.prank(bridger);
                d.settle(toks[t], 1e6);
                assertEq(IERC20(toks[t]).balanceOf(recipient), got + 1e6, string.concat(n, ": settle did not reach the current recipient"));
            }
            address refund = d.getRefundWallet();
            deal(USDC, address(d), IERC20(USDC).balanceOf(address(d)) + 1e6);
            uint256 refundBefore = IERC20(USDC).balanceOf(refund);
            vm.prank(bridger);
            d.transferFundsToRefundWallet(USDC, 1e6);
            assertEq(IERC20(USDC).balanceOf(refund), refundBefore + 1e6, string.concat(n, ": refund did not reach the refund wallet"));
            vm.revertToState(snap);
        }
    }

    function _bridger() internal view returns (address) {
        return REGISTRY.roleHolders(SettlementDispatcherV2(payable(dispatchers[0].proxy)).SETTLEMENT_DISPATCHER_BRIDGER_ROLE())[0];
    }

    // ── Helpers ────────────────────────────────────────────────────────────────────

    function _refundTokens() internal pure returns (address[] memory toks) {
        toks = new address[](5);
        (toks[0], toks[1], toks[2], toks[3], toks[4]) = (USDC, USDT, USDT0, EURC, ZCHF);
    }

    function _gateRole() internal pure returns (bytes32) {
        return keccak256("SETTLEMENT_DISPATCHER_TIMELOCK_ROLE");
    }

    function _implOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPL_SLOT))));
    }

    function _blankSelf(bytes memory code, address self) internal pure returns (bytes memory) {
        bytes20 needle = bytes20(self);
        for (uint256 i; i + 20 <= code.length; ++i) {
            bool hit = true;
            for (uint256 j; j < 20 && hit; ++j) {
                hit = code[i + j] == needle[j];
            }
            if (hit) {
                for (uint256 j; j < 20; ++j) {
                    code[i + j] = 0;
                }
                i += 19;
            }
        }
        return code;
    }
}

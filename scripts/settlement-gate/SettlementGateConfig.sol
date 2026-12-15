// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { stdJson } from "forge-std/StdJson.sol";

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";

import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { SettlementTimelock } from "../../src/timelock/SettlementTimelock.sol";
import { BinSponsor } from "../utils/BinSponsor.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";

/// @dev The Safe 1.4.1 calls the rollout simulations make.
interface ISafeExec {
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
    function nonce() external view returns (uint256);
    function approveHash(bytes32 hashToApprove) external;
    function getTransactionHash(address to, uint256 value, bytes calldata data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, uint256 _nonce) external view returns (bytes32);
    function execTransaction(address to, uint256 value, bytes calldata data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address payable refundReceiver, bytes memory signatures) external payable returns (bool);
}

/**
 * @title SettlementGateConfig
 * @author ether.fi
 * @notice Shared Optimism addresses, batches and checks for the settlement gate rollout of the
 *         four settlement dispatchers (Reap, Rain, PIX, CardOrder):
 *
 *           Step 1, 48h upgrade timelock: upgrade the four dispatchers, flag still false.
 *           Step 2, 8h operating timelock: allow USDC, USDT, EURC and ZCHF for refund
 *                   transfers on all four, so refunds keep working with no gap. USDT0 is
 *                   never allowed on any dispatcher.
 *           Step 3, 48h upgrade timelock: grant SETTLEMENT_DISPATCHER_TIMELOCK_ROLE to the
 *                   SettlementTimelock and set useSettlementDispatcherTimelock on Rain and Reap.
 *           Step 4: assert the end state (`_assertStep4`).
 *           Step 5, later, 48h SettlementTimelock: the Credit Coop cutover
 *                   (scripts/gnosis-txs/SettlementCutoverOP3CP.s.sol).
 *
 *         Used by DeploySettlementGateImpls.s.sol, SettlementGateRolloutOP3CP.s.sol and
 *         SettlementCutoverOP3CP.s.sol.
 */
abstract contract SettlementGateConfig is EtherFiDeployerHelper, GnosisHelpers {
    using stdJson for string;

    uint256 internal constant OPTIMISM_CHAIN_ID = 10;

    // ── Governance ───────────────────────────────────────────────────────────────
    /// @dev Admin Safe: proposer and executor on all three timelocks
    address internal constant OPS_SAFE = 0xA6cf33124cb342D1c604cAC87986B965F428AAC4;
    /// @dev 48h timelock, owner of the RoleRegistry (the upgrader)
    address internal constant UPGRADE_TIMELOCK = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434;
    /// @dev 8h timelock, the only ADMIN_TIMELOCK_ROLE holder
    address internal constant OPERATING_TIMELOCK = 0x9AEb8eaa982084219d1A938D8F7B5040a1d47849;
    /// @dev 48h SettlementTimelock (scripts/settlement-timelock/DeploySettlementTimelock.s.sol)
    address internal constant SETTLEMENT_TIMELOCK = 0x16Ba6741CE9D04F31d396cA5eb77BA968E2511D2;
    uint256 internal constant UPGRADE_TIMELOCK_DELAY = 48 hours;
    uint256 internal constant OPERATING_TIMELOCK_DELAY = 8 hours;
    uint256 internal constant SETTLEMENT_TIMELOCK_DELAY = 48 hours;
    /// @dev Credit Coop Spigot: receives Rain and Reap settlements of the cutover tokens in step 5.
    ///      Zero until Credit Coop confirms the address; set it only through a reviewed commit.
    ///      SettlementCutoverOP3CP refuses to run while it is zero.
    address internal constant CREDIT_COOP_SPIGOT = address(0);
    /// @dev Safe 1.4.1 MultiSendCallOnly, which the Safe UI uses for a Transaction Builder bundle
    address internal constant MULTISEND_CALL_ONLY = 0x9641d764fc13c8B624c04430C7356C1C7C8102e2;

    address internal constant ROLE_REGISTRY = 0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B;
    address internal constant DATA_PROVIDER = 0xDC515Cb479a64552c5A11a57109C314E40A1A778;

    // ── Dispatchers ──────────────────────────────────────────────────────────────
    address internal constant REAP_PROXY = 0x9623e86Df854FF3b48F7B4079a516a4F64861Db2;
    address internal constant RAIN_PROXY = 0x50A233C4a0Bb1d7124b0224880037d35767a501C;
    address internal constant PIX_PROXY = 0x95aaddD43b6edF838ec486E9f9814787212Bf42D;
    address internal constant CARD_ORDER_PROXY = 0xb14FDfd7D2cfFb6Cc6953C1b80F1B1d12c2F766a;

    // ── Tokens ───────────────────────────────────────────────────────────────────
    address internal constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address internal constant USDT = 0x94b008aA00579c1307B0EF2c499aD98a8ce58e58;
    address internal constant USDT0 = 0x01bFF41798a0BcF287b996046Ca68b395DbC1071;
    address internal constant EURC = 0xDCB612005417Dc906fF72c87DF732e5a90D49e11;
    address internal constant ZCHF = 0xD4dD9e2F021BB459D5A5f6c24C12fE09c5D45553;

    // ── Implementations (CREATE3 through the EtherFiDeployer) ────────────────────
    string internal constant REAP_IMPL_SALT = "Prod.SettlementGate.Optimism.SettlementDispatcherReapImpl";
    string internal constant RAIN_IMPL_SALT = "Prod.SettlementGate.Optimism.SettlementDispatcherRainImpl";
    string internal constant PIX_IMPL_SALT = "Prod.SettlementGate.Optimism.SettlementDispatcherPixImpl";
    string internal constant CARD_ORDER_IMPL_SALT = "Prod.SettlementGate.Optimism.SettlementDispatcherCardOrderImpl";

    address internal constant EXPECTED_REAP_IMPL = 0x6523F1C2e4Bf514dfCdf6950A0615C55B1cA32CA;
    address internal constant EXPECTED_RAIN_IMPL = 0x6CfCe92948546308702c76BeD57b47e29E7FC6BC;
    address internal constant EXPECTED_PIX_IMPL = 0x3cAc14899901D9d53E69Cbf0c9F3C596689c26A4;
    address internal constant EXPECTED_CARD_ORDER_IMPL = 0x2bab47D647CA2F49bd2E06AF7a739A2B26E7Af2b;

    // ── Timelock operations for steps 1 to 3 ─────────────────────────────────────
    /// @dev TimelockController keeps an executed id forever, so each batch has its own salt
    bytes32 internal constant STEP1_UPGRADE_SALT = keccak256("SettlementGate.Optimism.Step1.UpgradeDispatchers.v1");
    bytes32 internal constant STEP2_SEED_SALT = keccak256("SettlementGate.Optimism.Step2.SeedRefundAllowlist.v1");
    bytes32 internal constant STEP3_ROLE_SALT = keccak256("SettlementGate.Optimism.Step3.SettlementTimelockRoleAndFlag.v1");
    bytes32 internal constant NO_PREDECESSOR = bytes32(0);

    bytes32 internal constant EIP1967_IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant ROLE_REGISTRY_SLOT = 0xa5586bb7fe6c4d1a576fc53fefe6d5915940638d338769f6905020734977f500;

    /// @dev Directory the bundles are written to. Virtual so script tests can write elsewhere.
    function _outputDir() internal view virtual returns (string memory) {
        return "./output";
    }

    // ── Lists ────────────────────────────────────────────────────────────────────

    function _proxies() internal pure returns (address[4] memory) {
        return [REAP_PROXY, RAIN_PROXY, PIX_PROXY, CARD_ORDER_PROXY];
    }

    function _expectedImpls() internal pure returns (address[4] memory) {
        return [EXPECTED_REAP_IMPL, EXPECTED_RAIN_IMPL, EXPECTED_PIX_IMPL, EXPECTED_CARD_ORDER_IMPL];
    }

    function _implSalts() internal pure returns (string[4] memory) {
        return [REAP_IMPL_SALT, RAIN_IMPL_SALT, PIX_IMPL_SALT, CARD_ORDER_IMPL_SALT];
    }

    function _sponsors() internal pure returns (uint8[4] memory) {
        return [BinSponsor.Reap, BinSponsor.Rain, BinSponsor.PIX, BinSponsor.CardOrder];
    }

    /// @dev The tokens step 2 allows for refund transfers on all four dispatchers. USDT0 is left
    ///      out on purpose: it is never allowed on any dispatcher.
    function _seedTokens() internal pure returns (address[] memory tokens) {
        tokens = new address[](4);
        tokens[0] = USDC;
        tokens[1] = USDT;
        tokens[2] = EURC;
        tokens[3] = ZCHF;
    }

    // ── Batches ──────────────────────────────────────────────────────────────────

    /// @dev Step 1 on the upgrade timelock: the four UUPS upgrades, with no call data, so the flag stays false
    function _step1UpgradeBatch() internal pure returns (address[] memory targets, uint256[] memory values, bytes[] memory payloads) {
        address[4] memory proxies = _proxies();
        address[4] memory impls = _expectedImpls();
        targets = new address[](4);
        values = new uint256[](4);
        payloads = new bytes[](4);
        for (uint256 i = 0; i < 4; i++) {
            targets[i] = proxies[i];
            payloads[i] = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (impls[i], bytes("")));
        }
    }

    /// @dev Step 2 on the operating timelock: allow the four refund tokens on all four dispatchers
    function _step2SeedBatch() internal pure returns (address[] memory targets, uint256[] memory values, bytes[] memory payloads) {
        address[] memory tokens = _seedTokens();
        bool[] memory allowed = new bool[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            allowed[i] = true;
        }
        address[4] memory proxies = _proxies();
        targets = new address[](4);
        values = new uint256[](4);
        payloads = new bytes[](4);
        for (uint256 i = 0; i < 4; i++) {
            targets[i] = proxies[i];
            payloads[i] = abi.encodeCall(SettlementDispatcherV2.setRefundTransferAllowed, (tokens, allowed));
        }
    }

    /// @dev Step 3 on the upgrade timelock: grant the SettlementTimelock its role, then turn the flag on for Rain and Reap
    function _step3RoleBatch() internal pure returns (address[] memory targets, uint256[] memory values, bytes[] memory payloads) {
        targets = new address[](3);
        values = new uint256[](3);
        payloads = new bytes[](3);
        targets[0] = ROLE_REGISTRY;
        payloads[0] = abi.encodeCall(RoleRegistry.grantRole, (_settlementTimelockRole(), SETTLEMENT_TIMELOCK));
        targets[1] = RAIN_PROXY;
        payloads[1] = abi.encodeCall(SettlementDispatcherV2.setUseSettlementDispatcherTimelock, (true));
        targets[2] = REAP_PROXY;
        payloads[2] = abi.encodeCall(SettlementDispatcherV2.setUseSettlementDispatcherTimelock, (true));
    }

    function _settlementTimelockRole() internal pure returns (bytes32) {
        return keccak256("SETTLEMENT_DISPATCHER_TIMELOCK_ROLE");
    }

    function _step1Id() internal pure returns (bytes32) {
        (address[] memory t, uint256[] memory v, bytes[] memory p) = _step1UpgradeBatch();
        return _hashBatch(t, v, p, STEP1_UPGRADE_SALT);
    }

    function _step2Id() internal pure returns (bytes32) {
        (address[] memory t, uint256[] memory v, bytes[] memory p) = _step2SeedBatch();
        return _hashBatch(t, v, p, STEP2_SEED_SALT);
    }

    function _step3Id() internal pure returns (bytes32) {
        (address[] memory t, uint256[] memory v, bytes[] memory p) = _step3RoleBatch();
        return _hashBatch(t, v, p, STEP3_ROLE_SALT);
    }

    /// @dev Same as TimelockController.hashOperationBatch with no predecessor
    function _hashBatch(address[] memory targets, uint256[] memory values, bytes[] memory payloads, bytes32 opSalt) internal pure returns (bytes32) {
        return keccak256(abi.encode(targets, values, payloads, NO_PREDECESSOR, opSalt));
    }

    // ── Checks ───────────────────────────────────────────────────────────────────

    /**
     * @dev Requires `impl` to be this build's SettlementDispatcherV2 for `sponsor`. The immutables
     *      (bin sponsor, data provider) are checked directly. The UUPS `__self` immutable is the only
     *      address-dependent part of the code, so every copy of the local build's own address is
     *      rebound to `impl` and the result must equal the deployed code exactly. A CREATE3 address
     *      does not commit to bytecode, so this is what proves the code at the pinned address.
     */
    function _requireImplBuilt(address impl, uint8 sponsor) internal {
        _requireImplImmutables(impl, sponsor);
        address local = address(new SettlementDispatcherV2(sponsor, DATA_PROVIDER));
        bytes memory expected = local.code;
        uint256 rebound = _rebindAddress(expected, local, impl);
        require(rebound > 0, "local dispatcher build embeds no own address");
        require(keccak256(expected) == keccak256(impl.code), "dispatcher impl code != local SettlementDispatcherV2 build");
    }

    /// @dev The impl's bin sponsor and data provider immutables, and its UUPS slot
    function _requireImplImmutables(address impl, uint8 sponsor) internal view {
        require(impl.code.length > 0, "dispatcher impl has no code");
        SettlementDispatcherV2 deployed = SettlementDispatcherV2(payable(impl));
        require(deployed.binSponsor() == sponsor, "dispatcher impl bin sponsor mismatch");
        require(address(deployed.dataProvider()) == DATA_PROVIDER, "dispatcher impl data provider mismatch");
        require(UUPSUpgradeable(impl).proxiableUUID() == EIP1967_IMPL_SLOT, "dispatcher impl proxiableUUID mismatch");
    }

    /**
     * @dev Replaces, in place, every 20-byte copy of `from` in `code` with `to` and returns how
     *      many it replaced. Reads a word per offset in assembly: a byte-by-byte Solidity loop over
     *      a 22 KB contract costs more gas than a script or test call gets.
     */
    function _rebindAddress(bytes memory code, address from, address to) internal pure returns (uint256 rebound) {
        assembly ("memory-safe") {
            let start := add(code, 0x20)
            let len := mload(code)
            let mask := not(shr(160, not(0))) // the top 20 bytes of a word
            let needle := shl(96, from)
            let replacement := shl(96, to)
            for { let i := 0 } lt(add(i, 19), len) { i := add(i, 1) } {
                let p := add(start, i)
                let word := mload(p)
                if eq(and(word, mask), needle) {
                    mstore(p, or(replacement, and(word, not(mask))))
                    rebound := add(rebound, 1)
                    i := add(i, 19)
                }
            }
        }
    }

    /// @dev The governance the rollout relies on: owners, timelock delays, Safe proposer and executor rights
    function _requireGovernance() internal view {
        require(RoleRegistry(ROLE_REGISTRY).owner() == UPGRADE_TIMELOCK, "RoleRegistry owner is not the upgrade timelock");
        require(RoleRegistry(ROLE_REGISTRY).hasRole(RoleRegistry(ROLE_REGISTRY).ADMIN_TIMELOCK_ROLE(), OPERATING_TIMELOCK), "operating timelock lacks ADMIN_TIMELOCK_ROLE");
        _requireSafeRuns(UPGRADE_TIMELOCK, UPGRADE_TIMELOCK_DELAY);
        _requireSafeRuns(OPERATING_TIMELOCK, OPERATING_TIMELOCK_DELAY);
        require(MULTISEND_CALL_ONLY.code.length > 0, "MultiSendCallOnly has no code on this chain");
    }

    /// @dev The SettlementTimelock is this build's code, waits 48h, and the Safe proposes and executes on it
    function _requireSettlementTimelock() internal view {
        require(keccak256(SETTLEMENT_TIMELOCK.code) == keccak256(type(SettlementTimelock).runtimeCode), "SettlementTimelock code != local build (deploy it first)");
        _requireSafeRuns(SETTLEMENT_TIMELOCK, SETTLEMENT_TIMELOCK_DELAY);
    }

    function _requireSafeRuns(address timelock_, uint256 minDelay) internal view {
        TimelockController tl = TimelockController(payable(timelock_));
        require(tl.getMinDelay() == minDelay, "timelock min delay mismatch");
        require(tl.hasRole(tl.PROPOSER_ROLE(), OPS_SAFE), "Safe is not a proposer on the timelock");
        require(tl.hasRole(tl.EXECUTOR_ROLE(), OPS_SAFE) || tl.hasRole(tl.EXECUTOR_ROLE(), address(0)), "Safe is not an executor on the timelock");
    }

    /**
     * @dev Step 4: the four seed tokens are allowed and USDT0 is not, on all four dispatchers, the flag is true on Rain
     *      and Reap and false on PIX and CardOrder, the SettlementTimelock is the only holder of
     *      SETTLEMENT_DISPATCHER_TIMELOCK_ROLE, every proxy runs its pinned impl with the prod
     *      RoleRegistry, and the RoleRegistry owner is still the upgrade timelock.
     */
    function _assertStep4() internal view {
        address[4] memory proxies = _proxies();
        address[4] memory impls = _expectedImpls();
        uint8[4] memory sponsors = _sponsors();
        address[] memory tokens = _seedTokens();
        for (uint256 d = 0; d < 4; d++) {
            SettlementDispatcherV2 sd = SettlementDispatcherV2(payable(proxies[d]));
            require(_implOf(proxies[d]) == impls[d], "step 4: proxy impl is not the pinned impl");
            require(address(uint160(uint256(vm.load(proxies[d], ROLE_REGISTRY_SLOT)))) == ROLE_REGISTRY, "step 4: proxy role registry changed");
            require(sd.binSponsor() == sponsors[d], "step 4: bin sponsor mismatch");
            for (uint256 i = 0; i < tokens.length; i++) {
                require(sd.isRefundTransferAllowed(tokens[i]), "step 4: refund token not allowed");
            }
            require(!sd.isRefundTransferAllowed(USDT0), "step 4: USDT0 must never be allowed");
        }
        require(SettlementDispatcherV2(payable(RAIN_PROXY)).useSettlementDispatcherTimelock(), "step 4: Rain flag is not true");
        require(SettlementDispatcherV2(payable(REAP_PROXY)).useSettlementDispatcherTimelock(), "step 4: Reap flag is not true");
        require(!SettlementDispatcherV2(payable(PIX_PROXY)).useSettlementDispatcherTimelock(), "step 4: PIX flag is not false");
        require(!SettlementDispatcherV2(payable(CARD_ORDER_PROXY)).useSettlementDispatcherTimelock(), "step 4: CardOrder flag is not false");

        address[] memory holders = RoleRegistry(ROLE_REGISTRY).roleHolders(_settlementTimelockRole());
        require(holders.length == 1 && holders[0] == SETTLEMENT_TIMELOCK, "step 4: SETTLEMENT_DISPATCHER_TIMELOCK_ROLE holders are not exactly the SettlementTimelock");
        require(RoleRegistry(ROLE_REGISTRY).owner() == UPGRADE_TIMELOCK, "step 4: RoleRegistry owner changed");
    }

    function _implOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, EIP1967_IMPL_SLOT))));
    }

    // ── Bundles ──────────────────────────────────────────────────────────────────

    function _scheduleBatchTx(address timelock_, address[] memory t, uint256[] memory v, bytes[] memory p, bytes32 opSalt, uint256 minDelay, bool isLast) internal pure returns (string memory) {
        bytes memory data = abi.encodeCall(TimelockController.scheduleBatch, (t, v, p, NO_PREDECESSOR, opSalt, minDelay));
        return _getGnosisTransaction(addressToHex(timelock_), vm.toString(data), "0", isLast);
    }

    function _executeBatchTx(address timelock_, address[] memory t, uint256[] memory v, bytes[] memory p, bytes32 opSalt, bool isLast) internal pure returns (string memory) {
        bytes memory data = abi.encodeCall(TimelockController.executeBatch, (t, v, p, NO_PREDECESSOR, opSalt));
        return _getGnosisTransaction(addressToHex(timelock_), vm.toString(data), "0", isLast);
    }

    function _writeBundle(string memory name, string memory txs) internal returns (string memory path) {
        vm.createDir(_outputDir(), true);
        path = string.concat(_outputDir(), "/", name, ".json");
        vm.writeFile(path, txs);
    }

    // ── Fork simulation through the real Safe ────────────────────────────────────

    /**
     * @dev Executes a Transaction Builder bundle the way the Safe UI does: one transaction goes
     *      straight to its target; more go through MultiSendCallOnly as one delegatecall, so the
     *      whole bundle is one Safe transaction that succeeds or reverts as a unit. The owners up
     *      to the threshold approve by hash (pranked). Fork simulation only.
     */
    function _execBundleAsSafe(string memory path) internal {
        (address to, bytes memory data, uint8 operation) = _bundleAsSafeTx(path);
        require(_trySafeExec(to, data, operation), "Safe transaction failed");
    }

    /// @dev True if executing the bundle now reverts; state is restored either way
    function _bundleReverts(string memory path) internal returns (bool reverts) {
        (address to, bytes memory data, uint8 operation) = _bundleAsSafeTx(path);
        uint256 snapshot = vm.snapshotState();
        reverts = !_trySafeExec(to, data, operation);
        vm.revertToState(snapshot);
    }

    /// @dev The one Safe transaction the Safe UI makes from a Transaction Builder bundle
    function _bundleAsSafeTx(string memory path) internal view returns (address to, bytes memory data, uint8 operation) {
        string memory json = vm.readFile(path);
        require(json.readAddress(".safeAddress") == OPS_SAFE, "bundle is not for the admin Safe");
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".transactions[", Strings.toString(n), "]"))) n++;
        require(n > 0, "empty bundle");

        if (n == 1) {
            require(json.readUint(".transactions[0].value") == 0, "bundle sends ETH");
            return (json.readAddress(".transactions[0].to"), json.readBytes(".transactions[0].data"), 0);
        }
        bytes memory packed;
        for (uint256 i = 0; i < n; i++) {
            string memory key = string.concat(".transactions[", Strings.toString(i), "]");
            require(json.readUint(string.concat(key, ".value")) == 0, "bundle sends ETH");
            bytes memory txData = json.readBytes(string.concat(key, ".data"));
            packed = abi.encodePacked(packed, uint8(0), json.readAddress(string.concat(key, ".to")), uint256(0), txData.length, txData);
        }
        return (MULTISEND_CALL_ONLY, abi.encodeWithSignature("multiSend(bytes)", packed), 1);
    }

    /**
     * @dev Signs and executes one Safe transaction: the owners up to the threshold approve by hash
     *      (pranked), then the first of them executes. Returns false if the transaction reverts.
     *      With safeTxGas 0 the Safe reverts when the inner call fails, so a failure never just
     *      bumps the nonce. Fork simulation only.
     */
    function _trySafeExec(address to, bytes memory data, uint8 operation) internal returns (bool ok) {
        ISafeExec safe = ISafeExec(OPS_SAFE);
        address[] memory owners = safe.getOwners();
        uint256 threshold = safe.getThreshold();
        bytes32 txHash = safe.getTransactionHash(to, 0, data, operation, 0, 0, 0, address(0), address(0), safe.nonce());

        // Safe wants the signatures sorted by owner, ascending
        address[] memory signers = new address[](threshold);
        for (uint256 i = 0; i < threshold; i++) {
            signers[i] = owners[i];
        }
        for (uint256 i = 0; i < threshold; i++) {
            for (uint256 j = i + 1; j < threshold; j++) {
                if (signers[j] < signers[i]) (signers[i], signers[j]) = (signers[j], signers[i]);
            }
        }
        bytes memory signatures;
        for (uint256 i = 0; i < threshold; i++) {
            vm.prank(signers[i]);
            safe.approveHash(txHash);
            signatures = abi.encodePacked(signatures, bytes32(uint256(uint160(signers[i]))), bytes32(0), uint8(1));
        }
        vm.prank(signers[0]);
        try safe.execTransaction(to, 0, data, operation, 0, 0, 0, address(0), payable(address(0)), signatures) returns (bool success) {
            ok = success;
        } catch {
            ok = false;
        }
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";

import { ICashModule } from "../../src/interfaces/ICashModule.sol";
import { CashLendLib } from "../../src/modules/cash/CashLendLib.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { BinSponsor } from "../utils/BinSponsor.sol";
import { ContractCodeChecker } from "../utils/ContractCodeChecker.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";

/**
 * @title CorporateDispatcher3CP
 * @notice Adds the Corporate card program (bin sponsor 4) on Optimism with a settlement dispatcher configured the
 *         same as Rain's. Needs cash-v3 #386 live (3CP-796): only its CashModule takes program 4.
 *
 *         Deploy (registered deployer, CREATE3): a SettlementDispatcherV2 implementation for program 4, and a
 *         UUPSProxy initialized with the Cash RoleRegistry and Rain's EURC destination data.
 *
 *         Admin Safe on the 8-hour admin timelock (the only ADMIN_TIMELOCK_ROLE holder), one batch copying the rest
 *         of Rain's configuration to the Corporate proxy:
 *           1. setSettlementRecipients for USDC, USDT, USD₮0 and ZCHF
 *           2. setLiquidAssetWithdrawQueue for liquidUSD
 *           3-5. setMidasRedemptionVault for weEUR, liquidRESERVE and liquidRWA
 *           6. setFraxConfig
 *         Rain has no CCTP config and no refund wallet of its own (it falls back to the data provider's), so neither
 *         is set here.
 *
 *         Upgrade Safe on the 2-day upgrade timelock (RoleRegistry owner):
 *           1. CashModule.setSettlementDispatcher(4, Corporate proxy)
 *
 *         Rain's values are pinned below. The run reads Rain live and refuses to write bundles if any has drifted.
 *
 * Deploy:
 *   forge script scripts/settlement-dispatcher/CorporateDispatcher3CP.s.sol --sig "deploy()" --rpc-url $OPTIMISM_RPC --private-key $PRIVATE_KEY --broadcast --verify
 *
 * The upgrade batch names 3CP-796's operation as its timelock predecessor, so it cannot execute before 3CP-796 even
 *         past its own delay. Upgrade Safe nonces: 15 schedule 3CP-796, 16 schedule this, 17 execute 3CP-796, 18 execute this.
 *
 * Bundles and fork replay (no broadcast; replays 3CP-796 in that nonce order if it has not executed):
 *   forge script scripts/settlement-dispatcher/CorporateDispatcher3CP.s.sol --rpc-url $OPTIMISM_RPC --sender 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E --no-isolate -vvv
 */
contract CorporateDispatcher3CP is EtherFiDeployerHelper, GnosisHelpers, ContractCodeChecker, Test {
    address constant CASH_MODULE = 0x7Ca0b75E67E33c0014325B739A8d019C4FE445F0;
    address constant DATA_PROVIDER = 0xDC515Cb479a64552c5A11a57109C314E40A1A778;
    RoleRegistry constant REGISTRY = RoleRegistry(0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B);
    SettlementDispatcherV2 constant RAIN = SettlementDispatcherV2(payable(0x50A233C4a0Bb1d7124b0224880037d35767a501C));

    /// @dev The Admin Safe set up in 3CP-724 (3 of 6). The cash controller Safe 0xA6cf33124cb342D1c604cAC87986B965F428AAC4 also
    ///      still holds these timelock roles but is not the one used for admin-timelock 3CPs.
    address constant ADMIN_SAFE = 0x47992A4E7920EE57eb3dD06131C1a086963b240B;
    address constant ADMIN_TIMELOCK = 0x9AEb8eaa982084219d1A938D8F7B5040a1d47849;
    uint256 constant ADMIN_DELAY = 8 hours;
    address constant UPGRADE_SAFE = 0xBAf0E1af05c5ab8Bb709d13e1B6DeDd53b492588;
    address constant UPGRADE_TIMELOCK = 0x9106cD76E10Ac60D1dd16144243416EbD2C64434;
    uint256 constant UPGRADE_DELAY = 2 days;
    address constant REGISTERED_DEPLOYER = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;

    /// @dev 3CP-796 (cash-v3 #386): the upgrade this one needs
    bytes32 constant OP_796 = 0x8ccb2cd1ff450a2921146f574d4b11f0c34349ceaacfe8d5fa08f78c70e45dad;
    string constant BUNDLE_796_SCHEDULE = "./output/BinSponsorUint83CP-10-upgrade-safe-schedule.json";
    string constant BUNDLE_796_EXECUTE = "./output/BinSponsorUint83CP-10-upgrade-safe-execute.json";

    // Rain's configuration on 2026-12-15 (Optimism block 160838082)
    address constant EURC = 0xDCB612005417Dc906fF72c87DF732e5a90D49e11;
    uint32 constant EURC_DEST_EID = 30101;
    address constant EURC_DEST_RECIPIENT = 0xbb4dACb34E4cBE5B25D8f48cbb775a7BEf5D4E63;

    address constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address constant USDT = 0x94b008aA00579c1307B0EF2c499aD98a8ce58e58;
    address constant USDT0 = 0x01bFF41798a0BcF287b996046Ca68b395DbC1071;
    address constant ZCHF = 0xD4dD9e2F021BB459D5A5f6c24C12fE09c5D45553;
    address constant STABLE_RECIPIENT = 0xe04031f03DeB0aD7010C5AD0D70e9f1611Aa85DD;
    address constant ZCHF_RECIPIENT = 0x4358f4940283E6357128941a5c508e5F314D79CB;

    address constant LIQUID_USD = 0x08c6F91e2B681FaF5e17227F2a44C307b3C1364C;
    address constant LIQUID_USD_QUEUE = 0x38FC1BA73b7ED289955a07d9F11A85b6E388064A;

    address constant WEEUR = 0xcC476B1a49bcDf5192561e87b6Fb8ea78aa28C13;
    address constant WEEUR_VAULT = 0xDC87653FCc5c16407Cd2e199d5Db48BaB71e7861;
    address constant LIQUID_RESERVE = 0xca5921DF65E2e1b0B98Ae91c0187BA80D4124898;
    address constant LIQUID_RESERVE_VAULT = 0xC87b51735ea5Eeee59D3e12601dC931F77F2837a;
    address constant LIQUID_RWA = 0x17bC8Ffd82b8a36e737Ca1141C025089589B915e;
    address constant LIQUID_RWA_VAULT = 0x12Ae90dCe5C2a4Ee5141FBfc408ff1022D051F42;

    address constant FRAX_USD = 0x80Eede496655FB9047dd39d9f418d5483ED600df;
    address constant FRAX_CUSTODIAN = 0x8C81eda18b8F1cF5AdB4f2dcDb010D0B707fd940;
    address constant FRAX_REMOTE_HOP = 0x31D982ebd82Ad900358984bd049207A4c2468640;
    address constant FRAX_ASYNC_RECIPIENT = 0xBF0b6cC19cB93EdC3162cc3293129069A7D61E75;

    string constant SALT_IMPL = "Prod.CorporateDispatcher.Impl";
    string constant SALT_PROXY = "Prod.CorporateDispatcher.Proxy";
    bytes32 constant SALT_ADMIN = keccak256("Prod.CorporateDispatcher.config");
    bytes32 constant SALT_UPGRADE = keccak256("Prod.CorporateDispatcher.setDispatcher");
    bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address[] adminTargets;
    bytes[] adminPayloads;
    address[] upgradeTargets;
    bytes[] upgradePayloads;

    function deploy() external {
        require(block.chainid == 10, "Optimism only");
        _checkRainUnchanged();
        vm.startBroadcast();
        _create3(SALT_IMPL, _implCreationCode(), "");
        _create3(SALT_PROXY, _proxyCreationCode(), "");
        vm.stopBroadcast();
        console.log("Corporate impl ", _predictAddress(SALT_IMPL));
        console.log("Corporate proxy", _predictAddress(SALT_PROXY));
    }

    function run() external {
        require(block.chainid == 10, "Optimism only");
        _checkPreconditions();
        _checkRainUnchanged();

        address impl = _predictAddress(SALT_IMPL);
        address proxy = _predictAddress(SALT_PROXY);
        if (impl.code.length == 0) {
            vm.prank(REGISTERED_DEPLOYER);
            require(DEPLOYER.deploy(getSalt(SALT_IMPL), _implCreationCode()) == impl, "CREATE3 mismatch");
            console.log("[REHEARSAL] impl not deployed yet, deployed on the fork:", impl);
        }
        if (proxy.code.length == 0) {
            bytes memory proxyCode = _proxyCreationCode(); // reads the deployer, so build it before the prank
            vm.prank(REGISTERED_DEPLOYER);
            require(DEPLOYER.deploy(getSalt(SALT_PROXY), proxyCode) == proxy, "CREATE3 mismatch");
            console.log("[REHEARSAL] proxy not deployed yet, deployed on the fork:", proxy);
        }
        _checkDeployed(impl, proxy);

        _buildBatches(proxy);
        string memory adminSchedule = _write("admin-safe-schedule", ADMIN_SAFE, ADMIN_TIMELOCK, _schedule(adminTargets, adminPayloads, bytes32(0), SALT_ADMIN, ADMIN_DELAY));
        string memory adminExecute = _write("admin-safe-execute", ADMIN_SAFE, ADMIN_TIMELOCK, _execute(adminTargets, adminPayloads, bytes32(0), SALT_ADMIN));
        string memory upgradeSchedule = _write("upgrade-safe-schedule", UPGRADE_SAFE, UPGRADE_TIMELOCK, _schedule(upgradeTargets, upgradePayloads, OP_796, SALT_UPGRADE, UPGRADE_DELAY));
        string memory upgradeExecute = _write("upgrade-safe-execute", UPGRADE_SAFE, UPGRADE_TIMELOCK, _execute(upgradeTargets, upgradePayloads, OP_796, SALT_UPGRADE));
        console.log("admin operation id");
        console.logBytes32(EtherFiTimelock(payable(ADMIN_TIMELOCK)).hashOperationBatch(adminTargets, new uint256[](adminTargets.length), adminPayloads, bytes32(0), SALT_ADMIN));
        console.log("upgrade operation id (predecessor: 3CP-796)");
        console.logBytes32(EtherFiTimelock(payable(UPGRADE_TIMELOCK)).hashOperationBatch(upgradeTargets, new uint256[](upgradeTargets.length), upgradePayloads, OP_796, SALT_UPGRADE));
        console.log("fork block", block.number);

        // Admin Safe: schedule, early execute fails, wait 8h, execute
        executeGnosisTransactionBundle(adminSchedule);
        vm.prank(ADMIN_SAFE);
        (bool ok,) = ADMIN_TIMELOCK.call(_execute(adminTargets, adminPayloads, bytes32(0), SALT_ADMIN));
        assertFalse(ok, "admin batch executed before the delay");
        vm.warp(block.timestamp + ADMIN_DELAY);
        executeGnosisTransactionBundle(adminExecute);
        _assertSameConfigAsRain(proxy);

        // Upgrade Safe in nonce order: 15 schedule 3CP-796, 16 schedule this, 17 execute 3CP-796, 18 execute this
        EtherFiTimelock up = EtherFiTimelock(payable(UPGRADE_TIMELOCK));
        bool pending796 = !up.isOperationDone(OP_796);
        if (pending796 && !up.isOperation(OP_796)) executeGnosisTransactionBundle(BUNDLE_796_SCHEDULE);
        executeGnosisTransactionBundle(upgradeSchedule);
        vm.prank(UPGRADE_SAFE);
        (ok,) = UPGRADE_TIMELOCK.call(_execute(upgradeTargets, upgradePayloads, OP_796, SALT_UPGRADE));
        assertFalse(ok, "upgrade batch executed before the delay");
        vm.warp(block.timestamp + UPGRADE_DELAY);
        if (pending796) {
            // Past the delay, the predecessor still holds it back until 3CP-796 has executed
            vm.prank(UPGRADE_SAFE);
            (ok,) = UPGRADE_TIMELOCK.call(_execute(upgradeTargets, upgradePayloads, OP_796, SALT_UPGRADE));
            assertFalse(ok, "upgrade batch executed before 3CP-796");
            if (block.timestamp < up.getTimestamp(OP_796)) vm.warp(up.getTimestamp(OP_796));
            executeGnosisTransactionBundle(BUNDLE_796_EXECUTE);
            require(up.isOperationDone(OP_796), "3CP-796 did not execute on the fork");
            console.log("[FORK] 3CP-796 executed before this batch");
        }
        executeGnosisTransactionBundle(upgradeExecute);
        _assertCorporateLive(proxy);

        console.log("All checks passed");
    }

    // ── Batches ────────────────────────────────────────────────────────────────────

    function _buildBatches(address proxy) internal {
        address[] memory tokens = new address[](4);
        address[] memory recipients = new address[](4);
        (tokens[0], tokens[1], tokens[2], tokens[3]) = (USDC, USDT, USDT0, ZCHF);
        (recipients[0], recipients[1], recipients[2], recipients[3]) = (STABLE_RECIPIENT, STABLE_RECIPIENT, STABLE_RECIPIENT, ZCHF_RECIPIENT);
        _pushAdmin(proxy, abi.encodeCall(SettlementDispatcherV2.setSettlementRecipients, (tokens, recipients)));
        _pushAdmin(proxy, abi.encodeCall(SettlementDispatcherV2.setLiquidAssetWithdrawQueue, (LIQUID_USD, LIQUID_USD_QUEUE)));
        _pushAdmin(proxy, abi.encodeCall(SettlementDispatcherV2.setMidasRedemptionVault, (WEEUR, WEEUR_VAULT)));
        _pushAdmin(proxy, abi.encodeCall(SettlementDispatcherV2.setMidasRedemptionVault, (LIQUID_RESERVE, LIQUID_RESERVE_VAULT)));
        _pushAdmin(proxy, abi.encodeCall(SettlementDispatcherV2.setMidasRedemptionVault, (LIQUID_RWA, LIQUID_RWA_VAULT)));
        _pushAdmin(proxy, abi.encodeCall(SettlementDispatcherV2.setFraxConfig, (FRAX_USD, FRAX_CUSTODIAN, FRAX_REMOTE_HOP, FRAX_ASYNC_RECIPIENT)));

        upgradeTargets.push(CASH_MODULE);
        upgradePayloads.push(abi.encodeCall(ICashModule.setSettlementDispatcher, (BinSponsor.Corporate, proxy)));
    }

    function _pushAdmin(address target, bytes memory data) internal {
        adminTargets.push(target);
        adminPayloads.push(data);
    }

    // ── Checks ─────────────────────────────────────────────────────────────────────

    function _checkPreconditions() internal view {
        require(REGISTRY.owner() == UPGRADE_TIMELOCK, "RoleRegistry owner is not the upgrade timelock");
        require(REGISTRY.hasRole(REGISTRY.ADMIN_TIMELOCK_ROLE(), ADMIN_TIMELOCK), "admin timelock lacks ADMIN_TIMELOCK_ROLE");
        EtherFiTimelock admin = EtherFiTimelock(payable(ADMIN_TIMELOCK));
        require(admin.getMinDelay() == ADMIN_DELAY, "admin timelock delay");
        require(admin.hasRole(admin.PROPOSER_ROLE(), ADMIN_SAFE) && admin.hasRole(admin.EXECUTOR_ROLE(), ADMIN_SAFE), "Admin Safe is not proposer and executor");
        EtherFiTimelock up = EtherFiTimelock(payable(UPGRADE_TIMELOCK));
        require(up.getMinDelay() == UPGRADE_DELAY, "upgrade timelock delay");
        require(up.hasRole(up.PROPOSER_ROLE(), UPGRADE_SAFE) && up.hasRole(up.EXECUTOR_ROLE(), UPGRADE_SAFE), "Upgrade Safe is not proposer and executor");
        require(address(RAIN.roleRegistry()) == address(REGISTRY), "Rain role registry");
        require(address(RAIN.dataProvider()) == DATA_PROVIDER, "Rain data provider");
    }

    /// @dev Rain's live configuration equals the values pinned above
    function _checkRainUnchanged() internal view {
        _assertSameConfig(address(RAIN), "Rain moved since this script was written");
        SettlementDispatcherV2.DestinationData memory d = RAIN.destinationData(EURC);
        require(d.destEid == EURC_DEST_EID && d.destRecipient == EURC_DEST_RECIPIENT && d.stargate == EURC && d.isOFT && !d.useCanonicalBridge && d.minGasLimit == 0 && d.remoteToken == address(0) && !d.useCCTP, "Rain EURC destination moved");
    }

    function _assertSameConfig(address d, string memory err) internal view {
        SettlementDispatcherV2 sd = SettlementDispatcherV2(payable(d));
        require(sd.getSettlementRecipient(USDC) == STABLE_RECIPIENT, err);
        require(sd.getSettlementRecipient(USDT) == STABLE_RECIPIENT, err);
        require(sd.getSettlementRecipient(USDT0) == STABLE_RECIPIENT, err);
        require(sd.getSettlementRecipient(ZCHF) == ZCHF_RECIPIENT, err);
        require(sd.getLiquidAssetWithdrawQueue(LIQUID_USD) == LIQUID_USD_QUEUE, err);
        require(sd.getMidasRedemptionVault(WEEUR) == WEEUR_VAULT, err);
        require(sd.getMidasRedemptionVault(LIQUID_RESERVE) == LIQUID_RESERVE_VAULT, err);
        require(sd.getMidasRedemptionVault(LIQUID_RWA) == LIQUID_RWA_VAULT, err);
        (address f1, address f2, address f3, address f4) = sd.getFraxConfig();
        require(f1 == FRAX_USD && f2 == FRAX_CUSTODIAN && f3 == FRAX_REMOTE_HOP && f4 == FRAX_ASYNC_RECIPIENT, err);
        (address c1, uint32 c2, uint256 c3, uint32 c4) = sd.getCCTPConfig();
        require(c1 == address(0) && c2 == 0 && c3 == 0 && c4 == 0, err);
    }

    function _checkDeployed(address impl, address proxy) internal {
        assertEq(uint256(SettlementDispatcherV2(payable(impl)).binSponsor()), BinSponsor.Corporate, "impl bin sponsor");
        assertEq(address(SettlementDispatcherV2(payable(impl)).dataProvider()), DATA_PROVIDER, "impl data provider");
        requireCodeMatchAllowingAddressEmbeds(SALT_IMPL, impl, address(new SettlementDispatcherV2(BinSponsor.Corporate, DATA_PROVIDER)));
        assertEq(keccak256(proxy.code), keccak256(address(new UUPSProxy(impl, _initData())).code), "proxy code");
        assertEq(address(uint160(uint256(vm.load(proxy, IMPL_SLOT)))), impl, "proxy implementation");
        assertEq(address(SettlementDispatcherV2(payable(proxy)).roleRegistry()), address(REGISTRY), "proxy role registry");
        assertEq(uint256(SettlementDispatcherV2(payable(proxy)).binSponsor()), BinSponsor.Corporate, "proxy bin sponsor");
        SettlementDispatcherV2.DestinationData memory got = SettlementDispatcherV2(payable(proxy)).destinationData(EURC);
        assertEq(keccak256(abi.encode(got)), keccak256(abi.encode(RAIN.destinationData(EURC))), "proxy EURC destination");
        vm.expectRevert();
        SettlementDispatcherV2(payable(proxy)).initialize(address(REGISTRY), new address[](0), new SettlementDispatcherV2.DestinationData[](0));
        console.log("Corporate impl and proxy match the local build:", impl, proxy);
    }

    function _assertSameConfigAsRain(address proxy) internal view {
        _assertSameConfig(proxy, "Corporate config differs from Rain");
        SettlementDispatcherV2 c = SettlementDispatcherV2(payable(proxy));
        assertEq(c.getRefundWallet(), RAIN.getRefundWallet(), "refund wallet");
        assertEq(keccak256(abi.encode(c.destinationData(EURC))), keccak256(abi.encode(RAIN.destinationData(EURC))), "EURC destination");
        assertFalse(c.paused(), "Corporate paused");
    }

    function _assertCorporateLive(address proxy) internal {
        ICashModule cm = ICashModule(CASH_MODULE);
        assertEq(cm.getSettlementDispatcher(BinSponsor.Corporate), proxy, "Corporate dispatcher");
        assertTrue(cm.isAllowedLendRecipient(proxy, false), "Corporate is not an allowed lend recipient");
        assertEq(cm.getSettlementDispatcher(BinSponsor.Reap), 0x9623e86Df854FF3b48F7B4079a516a4F64861Db2, "Reap moved");
        assertEq(cm.getSettlementDispatcher(BinSponsor.Rain), address(RAIN), "Rain moved");
        assertEq(cm.getSettlementDispatcher(BinSponsor.PIX), 0x95aaddD43b6edF838ec486E9f9814787212Bf42D, "PIX moved");
        assertEq(cm.getSettlementDispatcher(BinSponsor.CardOrder), 0xb14FDfd7D2cfFb6Cc6953C1b80F1B1d12c2F766a, "CardOrder moved");
        vm.expectRevert(CashLendLib.SettlementDispatcherNotSetForBinSponsor.selector);
        cm.getSettlementDispatcher(5);
    }

    // ── Creation code ──────────────────────────────────────────────────────────────

    function _implCreationCode() internal pure returns (bytes memory) {
        return abi.encodePacked(type(SettlementDispatcherV2).creationCode, abi.encode(BinSponsor.Corporate, DATA_PROVIDER));
    }

    function _proxyCreationCode() internal view returns (bytes memory) {
        return abi.encodePacked(type(UUPSProxy).creationCode, abi.encode(_predictAddress(SALT_IMPL), _initData()));
    }

    function _initData() internal pure returns (bytes memory) {
        address[] memory tokens = new address[](1);
        tokens[0] = EURC;
        SettlementDispatcherV2.DestinationData[] memory dests = new SettlementDispatcherV2.DestinationData[](1);
        dests[0] = SettlementDispatcherV2.DestinationData({
            destEid: EURC_DEST_EID,
            destRecipient: EURC_DEST_RECIPIENT,
            stargate: EURC,
            useCanonicalBridge: false,
            minGasLimit: 0,
            isOFT: true,
            remoteToken: address(0),
            useCCTP: false
        });
        return abi.encodeCall(SettlementDispatcherV2.initialize, (address(REGISTRY), tokens, dests));
    }

    // ── Bundle encoding ────────────────────────────────────────────────────────────

    function _schedule(address[] memory t, bytes[] memory p, bytes32 predecessor, bytes32 salt, uint256 delay) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)", t, new uint256[](t.length), p, predecessor, salt, delay);
    }

    function _execute(address[] memory t, bytes[] memory p, bytes32 predecessor, bytes32 salt) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("executeBatch(address[],uint256[],bytes[],bytes32,bytes32)", t, new uint256[](t.length), p, predecessor, salt);
    }

    function _write(string memory step, address safe, address timelock, bytes memory data) internal returns (string memory) {
        string memory json = string.concat(_getGnosisHeader("10", addressToHex(safe)), _getGnosisTransaction(addressToHex(timelock), iToHex(data), "0", true));
        vm.createDir("./output", true);
        string memory path = string.concat("./output/CorporateDispatcher3CP-10-", step, ".json");
        vm.writeFile(path, json);
        console.log("Wrote", path);
        return path;
    }
}

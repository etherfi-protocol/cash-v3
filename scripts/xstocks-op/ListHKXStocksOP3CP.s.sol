// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC4626 } from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { stdJson } from "forge-std/Script.sol";
import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";

import { IBackedCCIPBridge } from "../../src/interfaces/IBackedCCIPBridge.sol";
import { ICashModule } from "../../src/interfaces/ICashModule.sol";
import { StockWrapModule } from "../../src/modules/stock-wrap/StockWrapModule.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { StockBridgeWithdrawModule } from "../../src/stock-withdraw/StockBridgeWithdrawModule.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { TopUpDest } from "../../src/top-up/TopUpDest.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";
import { EtherFiDeployerHelper } from "../utils/EtherFiDeployerHelper.sol";
import { XStocksOPProd as C } from "./XStocksOPProdConfig.sol";

/**
 * @title ListHKXStocksOP3CP
 * @notice Lists five Hong Kong xStocks (Tencent, Xiaomi, Pop Mart, BYD, MiniMax) as trade-only stocks on Optimism,
 *         the same rows ListANTxOP3CP set for ANTx. No price, collateral or lend listing.
 *
 *           admin-safe-schedule   Admin Safe, 8h admin timelock: StockWrapModule.setWrapPairs,
 *                                 StockBridgeWithdrawModule.configureWrappers, TopUpDest.setStockWrappers
 *           admin-safe-execute    Admin Safe, >= 8h later
 *           controller-safe-withdraw  Operating Safe (AAC4), direct: CashModule.configureWithdrawAssets(the five wrappers)
 *
 * Usage (no broadcast; writes ./output/*.json and simulates every bundle on the fork):
 *   forge script scripts/xstocks-op/ListHKXStocksOP3CP.s.sol --rpc-url $OPTIMISM_RPC --sender 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E --no-isolate -vvv
 */
contract ListHKXStocksOP3CP is EtherFiDeployerHelper, GnosisHelpers, Test {
    using stdJson for string;

    // Raw / wrapper pairs from Backed's xStocks catalogue; same addresses on Ethereum and Optimism.
    address constant TCENTX = 0xfa15e42C18CF57aEEf4b1baC1CEE7754af7CFe42;
    address constant WTCENTX = 0x41333Df9E7639188BBfca5522dC4844398Af9f9E;
    address constant XIAOX = 0xfb4f81f511b40b80996062032260A539E60aDFc0;
    address constant WXIAOX = 0x076CF393E701839FC7a5832D2c68AaFA235682AE;
    address constant POPMTX = 0x3A0a47A9C2713A7049d1052CC8EbD39c41570580;
    address constant WPOPMTX = 0x4Ebf5Fd25B02022AfaD96E2fA25dA54A246FDEd0;
    address constant BYDCOX = 0x2d2B6Cb9eE02535d1a36fDb1b130A488891B895b;
    address constant WBYDCOX = 0xdedEC592f4Ad28Fa2780b8174C7b6331d53D1E98;
    address constant MINIMAXX = 0x561a48C0019219a620F60387D483A1F30EbF7ce9;
    address constant WMINIMAXX = 0x6aA329b79fE8E4A74021BB6A33E5C778F00D10ff;

    bytes32 constant TL_PREDECESSOR = bytes32(0);
    bytes32 constant SALT = keccak256("XStocksOP.list.HKBatch1");

    RoleRegistry roleRegistry;
    EtherFiTimelock tl;
    ICashModule cashModule;
    TopUpDest topUpDest;
    StockWrapModule wrap;
    StockBridgeWithdrawModule bridgeWithdraw;
    address[] raws;
    address[] wrappers;
    address[] targets;
    bytes[] payloads;

    function run() public {
        require(block.chainid == C.OP_CHAIN_ID, "Optimism only");
        require(isEqualString(getEnv(), "mainnet"), "prod script: ENV must be mainnet (or unset)");
        _load();
        _buildBatch();
        _checkPreconditions();

        string memory schedule = _writeBundle("admin-safe-schedule", string.concat(_header(C.ADMIN_SAFE), _tx(address(tl), abi.encodeWithSignature("scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)", targets, new uint256[](targets.length), payloads, TL_PREDECESSOR, SALT, C.ADMIN_DELAY), true)));
        string memory execute = _writeBundle("admin-safe-execute", string.concat(_header(C.ADMIN_SAFE), _tx(address(tl), abi.encodeWithSignature("executeBatch(address[],uint256[],bytes[],bytes32,bytes32)", targets, new uint256[](targets.length), payloads, TL_PREDECESSOR, SALT), true)));
        string memory withdraw = _writeBundle("controller-safe-withdraw", string.concat(_header(C.SAFE), _tx(address(cashModule), abi.encodeCall(ICashModule.configureWithdrawAssets, (wrappers, C.flags(wrappers.length, true))), true)));

        console.log("=== Schedule the batch, withdraw assets direct ===");
        executeGnosisTransactionBundle(schedule);
        require(tl.getOperationState(_id()) == TimelockController.OperationState.Waiting, "batch not scheduled");
        executeGnosisTransactionBundle(withdraw);

        console.log("=== Warp 8h, execute ===");
        vm.warp(block.timestamp + C.ADMIN_DELAY + 1);
        executeGnosisTransactionBundle(execute);
        require(tl.getOperationState(_id()) == TimelockController.OperationState.Done, "batch not executed");

        _assertAfter();
        console.log("Simulation OK");
    }

    function _load() internal {
        string memory d = readDeploymentFile();
        roleRegistry = RoleRegistry(d.readAddress(".addresses.RoleRegistry"));
        tl = EtherFiTimelock(payable(C.ADMIN_TIMELOCK));
        cashModule = ICashModule(d.readAddress(".addresses.CashModule"));
        topUpDest = TopUpDest(payable(d.readAddress(".addresses.TopUpDest")));
        wrap = StockWrapModule(d.readAddress(string.concat(".addresses.", C.KEY_WRAP)));
        bridgeWithdraw = StockBridgeWithdrawModule(d.readAddress(string.concat(".addresses.", C.KEY_BRIDGE_WITHDRAW)));
        raws = [TCENTX, XIAOX, POPMTX, BYDCOX, MINIMAXX];
        wrappers = [WTCENTX, WXIAOX, WPOPMTX, WBYDCOX, WMINIMAXX];
    }

    function _checkPreconditions() internal view {
        require(roleRegistry.hasRole(keccak256("ADMIN_TIMELOCK_ROLE"), C.ADMIN_TIMELOCK), "admin timelock lacks ADMIN_TIMELOCK_ROLE");
        require(roleRegistry.hasRole(keccak256("ADMIN_ROLE"), C.SAFE), "Safe lacks ADMIN_ROLE");
        require(tl.getMinDelay() == C.ADMIN_DELAY, "timelock minDelay mismatch");
        require(tl.hasRole(tl.PROPOSER_ROLE(), C.ADMIN_SAFE), "Admin Safe is not a proposer");
        require(tl.hasRole(tl.EXECUTOR_ROLE(), C.ADMIN_SAFE) || tl.hasRole(tl.EXECUTOR_ROLE(), address(0)), "Admin Safe is not an executor");
        require(!tl.isOperation(_id()), "batch already scheduled");

        address[] memory withdrawable = cashModule.getWhitelistedWithdrawAssets();
        for (uint256 i; i < raws.length; ++i) {
            (address raw, address w) = (raws[i], wrappers[i]);
            require(w.code.length != 0 && raw.code.length != 0, "pair not deployed on Optimism");
            require(IERC4626(w).asset() == raw, "wrapper asset is not the raw stock");
            require(IBackedCCIPBridge(C.BACKED_BRIDGE).tokenIds(raw) != 0, "raw stock not on the Backed bridge");
            require(wrap.wrapPairFor(raw) == address(0) && topUpDest.stockWrapperFor(raw) == address(0) && !bridgeWithdraw.isWrapperSupported(w), "pair already set");
            require(!_contains(withdrawable, w) && !_contains(withdrawable, raw), "already a withdraw asset");
        }
    }

    function _buildBatch() internal {
        targets.push(address(wrap));
        payloads.push(abi.encodeCall(StockWrapModule.setWrapPairs, (raws, wrappers)));
        targets.push(address(bridgeWithdraw));
        payloads.push(abi.encodeCall(StockBridgeWithdrawModule.configureWrappers, (wrappers, C.flags(wrappers.length, true))));
        targets.push(address(topUpDest));
        payloads.push(abi.encodeCall(TopUpDest.setStockWrappers, (raws, wrappers)));
        console.log(string.concat("HK batch: salt ", vm.toString(SALT), " id ", vm.toString(_id())));
    }

    function _assertAfter() internal view {
        address[] memory withdrawable = cashModule.getWhitelistedWithdrawAssets();
        for (uint256 i; i < raws.length; ++i) {
            (address raw, address w) = (raws[i], wrappers[i]);
            assertEq(wrap.wrapPairFor(raw), w, "wrap pair");
            assertTrue(bridgeWithdraw.isWrapperSupported(w), "bridge wrapper");
            assertEq(topUpDest.stockWrapperFor(raw), w, "TopUpDest wrapper");
            assertTrue(_contains(withdrawable, w), "wrapper not a withdraw asset");
            assertFalse(_contains(withdrawable, raw), "raw stock must not be a withdraw asset");
        }
    }

    function _header(address safe) internal pure returns (string memory) {
        return _getGnosisHeader("10", addressToHex(safe));
    }

    function _tx(address to, bytes memory data, bool isLast) internal pure returns (string memory) {
        return _getGnosisTransaction(addressToHex(to), iToHex(data), "0", isLast);
    }

    function _writeBundle(string memory step, string memory txs) internal returns (string memory) {
        vm.createDir("./output", true);
        string memory path = string.concat("./output/ListHKXStocksOP3CP-10-", step, ".json");
        vm.writeFile(path, txs);
        console.log("Wrote", path);
        return path;
    }

    function _id() internal view returns (bytes32) {
        return tl.hashOperationBatch(targets, new uint256[](targets.length), payloads, TL_PREDECESSOR, SALT);
    }

    function _contains(address[] memory list, address item) internal pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == item) return true;
        }
        return false;
    }
}

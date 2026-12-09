// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console2 } from "forge-std/console2.sol";

import { EtherFiDataProvider } from "../../../src/data-provider/EtherFiDataProvider.sol";
import { ICashModule } from "../../../src/interfaces/ICashModule.sol";
import { LendGateway } from "../../../src/modules/lend-gateway/LendGateway.sol";
import { Utils } from "../../utils/Utils.sol";

/**
 * @notice Retires the dev modules that SyncDevWithProdOP / SyncDevWithProdEth replaced, the dev counterpart
 *         of 3CP-792. Run it only after cash-be dev and the dev indexer point at the new modules
 *         (cash-be #12023, cash-event-indexer #222).
 *
 *         Optimism: old FraxModule, MidasModule, EtherFiStakeModule and OpenOceanSwapModule.
 *         Ethereum: old TradingSafeLiquidDepositModule.
 *         For each old module, in order: LendGateway.setDriver(old, false) if it is a driver,
 *         CashModule.configureModulesCanRequestWithdraw([old], [false]) if it is a requester, then
 *         EtherFiDataProvider.configureModules([old], [false]), which drops it from the whitelist and the
 *         default set. Before touching anything the script requires every replacement to hold each role
 *         its old module holds, so no flow loses its module.
 *
 *         Idempotent: a step already done is skipped. With PRIVATE_KEY unset the run impersonates DEV_ADMIN
 *         (fork simulation).
 *
 * Usage: ENV=dev op run --environment <cash-v3> -- forge script \
 *          scripts/dev/prod-parity/RetireDevPreSyncModules.s.sol:RetireDevPreSyncModules --rpc-url optimism|mainnet [--broadcast]
 */
contract RetireDevPreSyncModules is Utils {
    address private constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;

    // -- Optimism dev --
    address private constant OP_DATA_PROVIDER = 0x4a9c44c97BBf6079db37C4769AebE425bBcDD09a;
    address private constant OP_CASH_MODULE = 0xA4F3A3229FDFBfc7A30FEAC42337d931E85Dc969;
    address private constant OP_LEND_GATEWAY = 0x26ba458CFc67e73dB227AB7BBd71d33d04865695;

    // -- Ethereum dev trading --
    address private constant ETH_TRADING_DATA_PROVIDER = 0x2e2790AaE33b8f287D6eEB479011bF655D9738D4;

    function run() external {
        address[] memory oldModules;
        address[] memory newModules;
        address dataProvider;
        bool cashChain;

        if (block.chainid == 10) {
            (dataProvider, cashChain) = (OP_DATA_PROVIDER, true);
            oldModules = new address[](4);
            newModules = new address[](4);
            (oldModules[0], newModules[0]) = (0xfD96FfD67d3b0c0E431aFd1096205111F19B9e1B, 0xFca6985b4020F8F1ddbD55DDbF44114D8b9228A4); // Frax
            (oldModules[1], newModules[1]) = (0x3b4094d25633d6a79108B5F5178189979c27696F, 0xa04fcE271Ca33B6a55ed2341f4cBc7dCAD13108b); // Midas
            (oldModules[2], newModules[2]) = (0xeA133f9C8A131b3cDbaA5A787693D65FA19dD885, 0x2c95c1506cE5388b478696f4E1FF7aE053168010); // Stake
            (oldModules[3], newModules[3]) = (0x7234eA1E1120CfcC1A73e4B7b0678C824855A9cc, 0xBcd151d40d0293b8bc263bb7FE6f3567017F26AF); // OpenOcean
        } else if (block.chainid == 1) {
            dataProvider = ETH_TRADING_DATA_PROVIDER;
            oldModules = new address[](1);
            newModules = new address[](1);
            (oldModules[0], newModules[0]) = (0x2c6aF8712c7883fD87C7F0Ae80c64e1A65838e6b, 0x33EAb656ab598CD8eACb4eF62c74889cDC1EE61b); // deposit
        } else {
            revert("run on Optimism or Ethereum");
        }

        EtherFiDataProvider dp = EtherFiDataProvider(dataProvider);
        for (uint256 i = 0; i < oldModules.length; ++i) {
            address o = oldModules[i];
            address n = newModules[i];
            require(dp.isWhitelistedModule(n), "replacement not whitelisted");
            require(!dp.isDefaultModule(o) || dp.isDefaultModule(n), "replacement not default");
            if (cashChain) {
                require(!_isDriver(o) || _isDriver(n), "replacement not a LendGateway driver");
                require(!_isRequester(o) || _isRequester(n), "replacement not a withdraw requester");
            }
        }

        _startBroadcast();
        for (uint256 i = 0; i < oldModules.length; ++i) {
            address o = oldModules[i];
            address[] memory one = new address[](1);
            one[0] = o;
            bool[] memory no = new bool[](1);

            if (cashChain && _isDriver(o)) {
                LendGateway(payable(OP_LEND_GATEWAY)).setDriver(o, false);
                console2.log("  [OK] driver removed", o);
            }
            if (cashChain && _isRequester(o)) {
                ICashModule(OP_CASH_MODULE).configureModulesCanRequestWithdraw(one, no);
                console2.log("  [OK] withdraw requester removed", o);
            }
            if (dp.isWhitelistedModule(o)) {
                dp.configureModules(one, no);
                console2.log("  [OK] de-whitelisted", o);
            } else {
                console2.log("  [SKIP] already retired", o);
            }
        }
        vm.stopBroadcast();

        for (uint256 i = 0; i < oldModules.length; ++i) {
            address o = oldModules[i];
            address n = newModules[i];
            require(!dp.isWhitelistedModule(o) && !dp.isDefaultModule(o), "old module still enabled");
            require(dp.isWhitelistedModule(n), "replacement lost whitelist");
            if (cashChain) require(!_isDriver(o) && !_isRequester(o), "old module kept a role");
        }
        console2.log("=== old dev modules retired ===");
    }

    function _isDriver(address m) internal view returns (bool) {
        return LendGateway(payable(OP_LEND_GATEWAY)).isDriver(m);
    }

    function _isRequester(address m) internal view returns (bool) {
        address[] memory r = ICashModule(OP_CASH_MODULE).getWhitelistedModulesCanRequestWithdraw();
        for (uint256 i = 0; i < r.length; ++i) {
            if (r[i] == m) return true;
        }
        return false;
    }

    function _startBroadcast() private {
        uint256 privateKey = vm.envOr("PRIVATE_KEY", uint256(0));
        if (privateKey == 0) {
            vm.startBroadcast(DEV_ADMIN);
        } else {
            require(vm.addr(privateKey) == DEV_ADMIN, "PRIVATE_KEY is not the dev admin");
            vm.startBroadcast(privateKey);
        }
    }
}

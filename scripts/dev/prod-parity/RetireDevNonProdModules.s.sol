// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console2 } from "forge-std/console2.sol";

import { EtherFiDataProvider } from "../../../src/data-provider/EtherFiDataProvider.sol";
import { ICashModule } from "../../../src/interfaces/ICashModule.sol";
import { LendGateway } from "../../../src/modules/lend-gateway/LendGateway.sol";
import { Utils } from "../../utils/Utils.sol";

/**
 * @notice Retires every dev module left over from before the prod-parity sync whose runtime code matches no module
 *         whitelisted on prod (checked 2026-12-16, following proxies and ignoring embedded addresses).
 *         Removes the withdraw-requester role, then the whitelist and default status. None is a LendGateway driver.
 *
 *         Also retires 0xd41b7A19FFf428Dbb9fe8BCCBf6217F36AF7deD7, which matches prod's OpenOceanSwapModule but is a
 *         duplicate of 0xBcd151d40d0293b8bc263bb7FE6f3567017F26AF, the one cash-be dev uses.
 *
 *         0x1Be35a19955606B43B812737375cBada8A95A440 (old SafeAssetRecoveryModule) could only go after cash-be dev
 *         moved to 0xf7eF41dCd3f807A001929c1559CF5Db0C5Eb0199 (cash-be #12370).
 *
 *         Idempotent. With PRIVATE_KEY unset the run impersonates DEV_ADMIN (fork simulation).
 *
 * Usage: ENV=dev op run --environment <cash-v3> -- forge script \
 *          scripts/dev/prod-parity/RetireDevNonProdModules.s.sol --rpc-url optimism|mainnet [--broadcast]
 */
contract RetireDevNonProdModules is Utils {
    address private constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;
    address private constant OP_DATA_PROVIDER = 0x4a9c44c97BBf6079db37C4769AebE425bBcDD09a;
    address private constant OP_CASH_MODULE = 0xA4F3A3229FDFBfc7A30FEAC42337d931E85Dc969;
    address private constant OP_LEND_GATEWAY = 0x26ba458CFc67e73dB227AB7BBd71d33d04865695;
    address private constant ETH_TRADING_DATA_PROVIDER = 0x2e2790AaE33b8f287D6eEB479011bF655D9738D4;

    function run() external {
        require(block.chainid == 10 || block.chainid == 1, "run on Optimism or Ethereum");
        bool cashChain = block.chainid == 10;
        EtherFiDataProvider dp = EtherFiDataProvider(cashChain ? OP_DATA_PROVIDER : ETH_TRADING_DATA_PROVIDER);
        address[] memory old = cashChain ? _optimism() : _ethereum();
        address[] memory kept = _without(dp.getWhitelistedModules(), old);

        address[] memory whitelisted = _filter(old, dp.getWhitelistedModules());
        address[] memory requesters;
        if (cashChain) {
            requesters = _filter(old, ICashModule(OP_CASH_MODULE).getWhitelistedModulesCanRequestWithdraw());
            for (uint256 i = 0; i < old.length; ++i) {
                require(!LendGateway(payable(OP_LEND_GATEWAY)).isDriver(old[i]), "module is a LendGateway driver");
            }
        }

        _startBroadcast();
        if (requesters.length > 0) ICashModule(OP_CASH_MODULE).configureModulesCanRequestWithdraw(requesters, new bool[](requesters.length));
        if (whitelisted.length > 0) dp.configureModules(whitelisted, new bool[](whitelisted.length));
        vm.stopBroadcast();

        for (uint256 i = 0; i < old.length; ++i) {
            require(!dp.isWhitelistedModule(old[i]) && !dp.isDefaultModule(old[i]), "module still enabled");
        }
        if (cashChain) require(_filter(old, ICashModule(OP_CASH_MODULE).getWhitelistedModulesCanRequestWithdraw()).length == 0, "module can still request withdrawals");
        address[] memory live = dp.getWhitelistedModules();
        require(live.length == kept.length && _filter(kept, live).length == kept.length, "another module changed");
        console2.log("requester roles removed:", requesters.length);
        console2.log("modules de-whitelisted:", whitelisted.length);
        console2.log("modules still whitelisted:", live.length);
    }

    function _optimism() internal pure returns (address[] memory old) {
        old = new address[](21);
        old[0] = 0xE0E41aD11FD94693036A39bDDF09d520baf3730d;
        old[1] = 0x7a9294A22A5863942135430e6F736B82C210a787;
        old[2] = 0x5a38410881153157c9Dbb402C26AE21BC09fc259;
        old[3] = 0x24688672A7deabE6F6495De95B11cC3411407807;
        old[4] = 0xBf3f1A1cEC22eec7F6cE7dDa4Ac9AB808DF46439;
        old[5] = 0x062fd4115566D8A2B57F08bbA868daE6a03dde53;
        old[6] = 0x292B353d262E00a215E096A97596b55F8AFb00Df;
        old[7] = 0xDFd46315E24372619153672311707DdEe8422D2F;
        old[8] = 0x6477daec9a81AC76A7276e3f62136E0A10ca7A68;
        old[9] = 0xD504Bb924534994D777F486C7067186172510597;
        old[10] = 0x442932A3F38CA8A1369a1D74Aa77d301a4E46de0;
        old[11] = 0x2D749A1A0cdB663780b16b401d55e9D31FE85C7b;
        old[12] = 0x9EF2C6a01EbD49EfAdA26B5a0a19f5C4FB7FC8A1;
        old[13] = 0x913B27840Ea4c409665eFe7bcA738B6e0E948b0d;
        old[14] = 0x30064c501A1b3B3f08b6AF6D8894707db506D3B5;
        old[15] = 0x2C8fA5677160a6Ca98E93a5e1d38275E276c4578;
        old[16] = 0xADD5ab3E0C247D49e8a16e0144c770899d2f002D;
        old[17] = 0x7b370f2582C07D042408304D720Bbef5133cA0B2;
        old[18] = 0x1bfCca1f03252D6734dCaB45F37AE3f81f6E0781;
        old[19] = 0xd41b7A19FFf428Dbb9fe8BCCBf6217F36AF7deD7;
        old[20] = 0x1Be35a19955606B43B812737375cBada8A95A440;
    }

    function _ethereum() internal pure returns (address[] memory old) {
        old = new address[](3);
        old[0] = 0x2D749A1A0cdB663780b16b401d55e9D31FE85C7b;
        old[1] = 0xeaBf20f60594bCE8edde7bBc767528B2ef30DEc6;
        old[2] = 0x913B27840Ea4c409665eFe7bcA738B6e0E948b0d;
    }

    function _filter(address[] memory list, address[] memory set) internal pure returns (address[] memory) {
        return _select(list, set, true);
    }

    function _without(address[] memory list, address[] memory set) internal pure returns (address[] memory) {
        return _select(list, set, false);
    }

    /// @dev The entries of `list` whose membership in `set` equals `member`
    function _select(address[] memory list, address[] memory set, bool member) private pure returns (address[] memory out) {
        out = new address[](list.length);
        uint256 n;
        for (uint256 i = 0; i < list.length; ++i) {
            bool found;
            for (uint256 j = 0; j < set.length && !found; ++j) {
                found = list[i] == set[j];
            }
            if (found == member) out[n++] = list[i];
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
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

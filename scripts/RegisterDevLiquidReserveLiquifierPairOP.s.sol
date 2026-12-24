// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { stdJson } from "forge-std/StdJson.sol";
import { console } from "forge-std/console.sol";

import { IMidasVault } from "../src/interfaces/IMidasVault.sol";
import { MidasLiquifierModule } from "../src/modules/etherfi/MidasLiquifierModule.sol";
import { Utils } from "./utils/Utils.sol";

/**
 * @title RegisterDevLiquidReserveLiquifierPairOP
 * @notice Dev counterpart of RegisterLiquidReserveLiquifierPairOP3CP: registers liquidRESERVE -> USDC at 0 fee on the
 *         Optimism dev MidasLiquifierModule. Dev reuses the prod token and Midas redemption vault, and the dev admin
 *         EOA holds ADMIN_TIMELOCK_ROLE itself, so this is one direct call.
 *
 * Usage (simulates as the dev admin when PRIVATE_KEY is unset; add --broadcast to send):
 *   ENV=dev PRIVATE_KEY=$DEV_KEY forge script scripts/RegisterDevLiquidReserveLiquifierPairOP.s.sol --rpc-url $OPTIMISM_RPC -vvvv
 */
contract RegisterDevLiquidReserveLiquifierPairOP is Utils {
    address constant DEV_ADMIN = 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E;
    address constant LIQUID_RESERVE = 0xca5921DF65E2e1b0B98Ae91c0187BA80D4124898;
    address constant LIQUID_RESERVE_REDEMPTION_VAULT = 0xC87b51735ea5Eeee59D3e12601dC931F77F2837a;
    address constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;

    function run() public {
        require(block.chainid == 10, "Must run on Optimism (10)");
        require(isEqualString(getEnv(), "dev"), "dev-only: ENV must be dev");

        MidasLiquifierModule liquifier = MidasLiquifierModule(stdJson.readAddress(readDeploymentFile(), ".addresses.MidasLiquifierModule"));
        require(IMidasVault(LIQUID_RESERVE_REDEMPTION_VAULT).mToken() == LIQUID_RESERVE, "redemption vault mToken mismatch");
        require(liquifier.pairs(LIQUID_RESERVE).debtToken == address(0), "liquidRESERVE pair already set");

        uint256 key = vm.envOr("PRIVATE_KEY", uint256(0));
        if (key == 0) vm.startBroadcast(DEV_ADMIN);
        else vm.startBroadcast(key);
        liquifier.setPair(LIQUID_RESERVE, USDC, LIQUID_RESERVE_REDEMPTION_VAULT, 0, 0);
        vm.stopBroadcast();

        MidasLiquifierModule.Pair memory pair = liquifier.pairs(LIQUID_RESERVE);
        require(pair.debtToken == USDC && pair.redemptionVault == LIQUID_RESERVE_REDEMPTION_VAULT && pair.feeBps == 0 && pair.flatFee == 0, "pair mismatch");
        require(liquifier.convertDebtToPayment(LIQUID_RESERVE, 1e6) > 0, "cannot price a 1 USDC repay");
        console.log("liquidRESERVE -> USDC registered on", address(liquifier));
    }
}

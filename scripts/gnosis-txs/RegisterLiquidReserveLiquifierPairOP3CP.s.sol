// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { stdJson } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";

import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { MidasLiquifierModule } from "../../src/modules/etherfi/MidasLiquifierModule.sol";
import { LendGateway } from "../../src/modules/lend-gateway/LendGateway.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiTimelock } from "../../src/timelock/EtherFiTimelock.sol";
import { GnosisHelpers } from "../utils/GnosisHelpers.sol";
import { Utils } from "../utils/Utils.sol";

interface IMidasRedemptionVault {
    function mToken() external view returns (address);
    function getPaymentTokens() external view returns (address[] memory);
    function paused() external view returns (bool);
}

/**
 * @title RegisterLiquidReserveLiquifierPairOP3CP
 * @notice Registers liquidRESERVE on the Optimism prod MidasLiquifierModule so members can repay USDC debt with it.
 *         Two Admin Safe bundles around one call on the 8h admin timelock:
 *           MidasLiquifierModule.setPair(liquidRESERVE, USDC, Midas redemption vault, feeBps 0, flatFee 0)
 *
 *           step1-admin-safe-schedule   day 0
 *           step2-admin-safe-execute    >= 8h after step 1 executes
 *
 *         Repay with liquidRESERVE works as soon as step 2 executes: the module is already a default module and
 *         gateway driver, and liquidRESERVE is already priced and a gateway reserve. The preconditions check this.
 *
 * @dev Two Optimism tokens are named "Ether.Fi Liquid Reserve". This is the Midas token, not the legacy OFT
 *      0xE5d3854736e0D513aAE2D8D708Ad94d14Fd56A6a.
 *
 * Usage (no broadcast; writes ./output/*.json and simulates both steps on the fork):
 *   forge script scripts/gnosis-txs/RegisterLiquidReserveLiquifierPairOP3CP.s.sol --rpc-url $OPTIMISM_RPC --sender 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E --no-isolate -vvv
 */
contract RegisterLiquidReserveLiquifierPairOP3CP is Utils, GnosisHelpers {
    using stdJson for string;

    address constant ADMIN_SAFE = 0x47992A4E7920EE57eb3dD06131C1a086963b240B;
    address constant ADMIN_TIMELOCK = 0x9AEb8eaa982084219d1A938D8F7B5040a1d47849;
    uint256 constant ADMIN_DELAY = 8 hours;
    bytes32 constant TL_PREDECESSOR = bytes32(0);
    bytes32 constant TL_SALT = keccak256("RegisterLiquidReserveLiquifierPair.OP");

    address constant LIQUID_RESERVE = 0xca5921DF65E2e1b0B98Ae91c0187BA80D4124898;
    address constant LIQUID_RESERVE_REDEMPTION_VAULT = 0xC87b51735ea5Eeee59D3e12601dC931F77F2837a;
    address constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;

    EtherFiTimelock timelockController = EtherFiTimelock(payable(ADMIN_TIMELOCK));
    RoleRegistry roleRegistry;
    EtherFiDataProvider dataProvider;
    LendGateway gateway;
    MidasLiquifierModule liquifier;

    function run() public {
        require(block.chainid == 10, "Optimism only");
        require(isEqualString(getEnv(), "mainnet"), "prod script: ENV must be mainnet (or unset)");
        _load();
        _checkPreconditions();

        string memory step1 = _writeBundle("step1-admin-safe-schedule", abi.encodeCall(TimelockController.schedule, (address(liquifier), 0, _setPairData(), TL_PREDECESSOR, TL_SALT, ADMIN_DELAY)));
        string memory step2 = _writeBundle("step2-admin-safe-execute", abi.encodeCall(TimelockController.execute, (address(liquifier), 0, _setPairData(), TL_PREDECESSOR, TL_SALT)));
        console.log("Timelock operation id:", vm.toString(_operationId()));

        _simulate(step1, step2);
    }

    function _load() internal {
        string memory d = readDeploymentFile();
        roleRegistry = RoleRegistry(d.readAddress(".addresses.RoleRegistry"));
        dataProvider = EtherFiDataProvider(d.readAddress(".addresses.EtherFiDataProvider"));
        gateway = LendGateway(d.readAddress(".addresses.LendGateway"));
        liquifier = MidasLiquifierModule(d.readAddress(".addresses.MidasLiquifierModule"));
    }

    function _checkPreconditions() internal view {
        require(roleRegistry.hasRole(roleRegistry.ADMIN_TIMELOCK_ROLE(), ADMIN_TIMELOCK), "admin timelock lacks ADMIN_TIMELOCK_ROLE");
        require(timelockController.getMinDelay() == ADMIN_DELAY, "admin timelock minDelay mismatch");
        require(timelockController.hasRole(timelockController.PROPOSER_ROLE(), ADMIN_SAFE), "Admin Safe is not a proposer");
        require(timelockController.hasRole(timelockController.EXECUTOR_ROLE(), ADMIN_SAFE), "Admin Safe is not an executor");
        require(!timelockController.isOperation(_operationId()), "setPair already scheduled");

        IMidasRedemptionVault vault = IMidasRedemptionVault(LIQUID_RESERVE_REDEMPTION_VAULT);
        require(vault.mToken() == LIQUID_RESERVE, "redemption vault mToken mismatch");
        require(_contains(vault.getPaymentTokens(), USDC), "redemption vault does not pay out USDC");
        require(!vault.paused(), "redemption vault paused");

        require(address(liquifier.roleRegistry()) == address(roleRegistry), "liquifier bound to another RoleRegistry");
        require(liquifier.pairs(LIQUID_RESERVE).debtToken == address(0), "liquidRESERVE pair already set");
        require(dataProvider.isDefaultModule(address(liquifier)), "liquifier is not a default module");
        require(gateway.isDriver(address(liquifier)), "liquifier is not a gateway driver");
        require(gateway.isRegistered(LIQUID_RESERVE), "liquidRESERVE is not a gateway reserve");
    }

    function _setPairData() internal pure returns (bytes memory) {
        return abi.encodeCall(MidasLiquifierModule.setPair, (LIQUID_RESERVE, USDC, LIQUID_RESERVE_REDEMPTION_VAULT, 0, 0));
    }

    function _operationId() internal view returns (bytes32) {
        return timelockController.hashOperation(address(liquifier), 0, _setPairData(), TL_PREDECESSOR, TL_SALT);
    }

    function _writeBundle(string memory step, bytes memory timelockCall) internal returns (string memory) {
        vm.createDir("./output", true);
        string memory path = string.concat("./output/RegisterLiquidReserveLiquifierPairOP3CP-10-", step, ".json");
        vm.writeFile(path, string.concat(_getGnosisHeader("10", addressToHex(ADMIN_SAFE)), _getGnosisTransaction(addressToHex(ADMIN_TIMELOCK), iToHex(timelockCall), "0", true)));
        console.log("Wrote", path);
        return path;
    }

    function _contains(address[] memory list, address item) internal pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == item) return true;
        }
        return false;
    }

    function _simulate(string memory step1, string memory step2) internal {
        console.log("=== Step 1: schedule ===");
        executeGnosisTransactionBundle(step1);
        require(timelockController.isOperationPending(_operationId()), "setPair not scheduled");
        require(liquifier.pairs(LIQUID_RESERVE).debtToken == address(0), "pair set before the delay");

        console.log("=== Warp 8h, step 2: execute ===");
        vm.warp(block.timestamp + ADMIN_DELAY);
        executeGnosisTransactionBundle(step2);
        MidasLiquifierModule.Pair memory pair = liquifier.pairs(LIQUID_RESERVE);
        require(pair.debtToken == USDC && pair.redemptionVault == LIQUID_RESERVE_REDEMPTION_VAULT && pair.feeBps == 0 && pair.flatFee == 0, "pair mismatch");
        require(liquifier.convertDebtToPayment(LIQUID_RESERVE, 1e6) > 0, "cannot price a 1 USDC repay");
        console.log("Simulation OK: liquidRESERVE repays USDC debt at 0 fee");
    }
}

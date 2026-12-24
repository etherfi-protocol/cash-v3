// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { RegisterLiquidReserveLiquifierPairOP3CP } from "../../../scripts/gnosis-txs/RegisterLiquidReserveLiquifierPairOP3CP.s.sol";
import { MidasLiquifierModule } from "../../../src/modules/etherfi/MidasLiquifierModule.sol";
import { LendGateway } from "../../../src/modules/lend-gateway/LendGateway.sol";
import { RoleRegistry } from "../../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafeFactory } from "../../../src/safe/EtherFiSafeFactory.sol";

/**
 * @notice Runs the liquidRESERVE pair registration bundles against the production Optimism deployment, then repays a
 *         fresh gateway safe's USDC debt with liquidRESERVE and requests redemption of what the module collected.
 *
 * Env: OPTIMISM_RPC (archive), LIQUID_RESERVE_FORK_BLOCK (0 = latest). The default block is before the registration,
 *      because the script refuses to run once the pair is set.
 *
 * Run: forge test --match-contract LiquidReserveLiquifierPairForkE2E -vvv
 */
contract LiquidReserveLiquifierPairForkE2E is Test {
    address constant ROLE_REGISTRY = 0x5C1E3D653fcbC54Ae25c2AD9d59548D2082C687B;
    address constant SAFE_FACTORY = 0xF4e147Db314947fC1275a8CbB6Cde48c510cd8CF;
    address constant CASH_MODULE = 0x7Ca0b75E67E33c0014325B739A8d019C4FE445F0;
    address constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address constant LIQUID_RESERVE = 0xca5921DF65E2e1b0B98Ae91c0187BA80D4124898;
    address constant REDEMPTION_VAULT = 0xC87b51735ea5Eeee59D3e12601dC931F77F2837a;

    RoleRegistry constant roleRegistry = RoleRegistry(ROLE_REGISTRY);
    LendGateway constant gateway = LendGateway(0x01F8cDFb1694eA8fE4ED6c38a0fD78d1188E03F4);
    MidasLiquifierModule constant liquifier = MidasLiquifierModule(0x162c9f902867308B6f92c80B7329f5883385FC87);

    address safe;

    function setUp() public {
        string memory rpc = vm.envOr("OPTIMISM_RPC", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("LIQUID_RESERVE_FORK_BLOCK", uint256(161_266_000));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);

        assertEq(liquifier.pairs(LIQUID_RESERVE).debtToken, address(0), "fork block is after the registration");
        // The script warps past the timelock delay, but fork feeds do not update, so the vault would see its USDC feed as stale
        uint256 forkTimestamp = block.timestamp;
        new RegisterLiquidReserveLiquifierPairOP3CP().run();
        vm.warp(forkTimestamp);
        safe = _deployGatewaySafe();
    }

    /// @notice Verifies the bundles register liquidRESERVE against USDC with its redemption vault and no fee.
    function test_bundles_registerPair() public view {
        MidasLiquifierModule.Pair memory pair = liquifier.pairs(LIQUID_RESERVE);
        assertEq(pair.debtToken, USDC, "debt token");
        assertEq(pair.redemptionVault, REDEMPTION_VAULT, "redemption vault");
        assertEq(pair.feeBps, 0, "feeBps");
        assertEq(pair.flatFee, 0, "flatFee");
    }

    /// @notice Verifies a repay reduces USDC debt, charges exactly the quoted liquidRESERVE, and the vault accepts its redemption.
    function test_repay_chargesNoFeeAndCollectedTokensAreRedeemable() public {
        deal(LIQUID_RESERVE, safe, 1000e18);
        vm.startPrank(address(liquifier));
        gateway.supply(safe, LIQUID_RESERVE, 1000e18);
        gateway.borrow(safe, USDC, 200e6, safe);
        vm.stopPrank();

        uint256 debtAmount = 100e6;
        uint256 quote = liquifier.convertDebtToPayment(LIQUID_RESERVE, debtAmount);
        uint256 debtBefore = gateway.debtOf(safe, USDC);
        uint256 floatBefore = IERC20(USDC).balanceOf(address(liquifier));
        uint256 collectedBefore = IERC20(LIQUID_RESERVE).balanceOf(address(liquifier));

        address wallet = roleRegistry.roleHolders(liquifier.ETHER_FI_WALLET_ROLE())[0];
        vm.expectEmit(address(liquifier));
        emit MidasLiquifierModule.Repaid(safe, LIQUID_RESERVE, USDC, debtAmount, quote, 0);
        vm.prank(wallet);
        // The quote as the maximum payment makes the repay revert if any fee is charged
        liquifier.repay(safe, LIQUID_RESERVE, debtAmount, quote);

        assertApproxEqAbs(debtBefore - gateway.debtOf(safe, USDC), debtAmount, 1, "debt not reduced");
        assertEq(floatBefore - IERC20(USDC).balanceOf(address(liquifier)), debtAmount, "float not spent");
        assertEq(IERC20(LIQUID_RESERVE).balanceOf(address(liquifier)) - collectedBefore, quote, "payment differs from the quote");

        address bridger = roleRegistry.roleHolders(liquifier.SETTLEMENT_DISPATCHER_BRIDGER_ROLE())[0];
        vm.prank(bridger);
        liquifier.redeemMidas(LIQUID_RESERVE, quote);
        assertEq(IERC20(LIQUID_RESERVE).balanceOf(address(liquifier)), collectedBefore, "redemption not requested");
    }

    function _deployGatewaySafe() internal returns (address) {
        EtherFiSafeFactory factory = EtherFiSafeFactory(SAFE_FACTORY);
        address[] memory owners = new address[](1);
        owners[0] = makeAddr("safeOwner");
        address[] memory modules = new address[](1);
        modules[0] = CASH_MODULE;
        bytes[] memory setupData = new bytes[](1);
        setupData[0] = abi.encode(uint256(10_000e6), uint256(10_000e6), int256(0), true);
        bytes32 salt = keccak256("LiquidReserveLiquifierPairForkE2E");

        address factoryAdmin = roleRegistry.roleHolders(factory.ETHERFI_SAFE_FACTORY_ADMIN_ROLE())[0];
        vm.prank(factoryAdmin);
        factory.deployEtherFiSafe(salt, owners, modules, setupData, 1);
        return factory.getDeterministicAddress(salt);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { IERC20, SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Test, console } from "forge-std/Test.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";
import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { TopUp } from "../../src/top-up/TopUp.sol";
import { BeaconFactory, TopUpFactory } from "../../src/top-up/TopUpFactory.sol";
import { EtherFiOFTBridgeAdapter } from "../../src/top-up/bridge/EtherFiOFTBridgeAdapter.sol";
import { ScrollERC20BridgeAdapter } from "../../src/top-up/bridge/ScrollERC20BridgeAdapter.sol";
import { SendParam } from "../../src/interfaces/IOFT.sol";
import { StargateAdapter } from "../../src/top-up/bridge/StargateAdapter.sol";
import { EtherFiLiquidBridgeAdapter } from "../../src/top-up/bridge/EtherFiLiquidBridgeAdapter.sol";
import {NTTAdapter} from "../../src/top-up/bridge/NTTAdapter.sol";
import { CCTPAdapter } from "../../src/top-up/bridge/CCTPAdapter.sol";
import { BaseWithdrawERC20BridgeAdapter } from "../../src/top-up/bridge/BaseWithdrawERC20BridgeAdapter.sol";
import { OptimismBridgeAdapter } from "../../src/top-up/bridge/OptimismBridgeAdapter.sol";
import { HopBridgeAdapter } from "../../src/top-up/bridge/HopBridgeAdapter.sol";
import { Constants } from "../../src/utils/Constants.sol";

contract TopUpFactoryTest is Test, Constants {
    TopUpFactory public factory;
    TopUp public implementation;
    address public owner;
    address public admin;
    address public alice;
    address public user;
    address public pauser;
    address public unpauser;
    RoleRegistry public roleRegistry;
    EtherFiOFTBridgeAdapter oftBridgeAdapter;
    EtherFiLiquidBridgeAdapter liquidBridgeAdapter;
    StargateAdapter stargateAdapter;
    ScrollERC20BridgeAdapter scrollErc20Adapter;
    NTTAdapter nttAdapter;
    address public dataProvider = makeAddr("dataProvider");
    uint96 maxSlippage = 100;
    uint256 constant DEST_CHAIN_ID = 534352;

    address constant OP_USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    uint256 constant OP_CHAIN_ID = 10;

    IERC20 constant frxUSD = IERC20(0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29);
    address constant HOP_V2_ROUTER = 0x3ad4dC2319394bB4BE99A0e4aE2AbF7bCEbD648E;
    address constant FRXUSD_OFT = 0x566a6442A5A6e9895B9dCA97cC7879D632c6e4B0;
    uint32 constant OP_DEST_EID = 30111;

    IERC20 weth = IERC20(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    IERC20 weETH = IERC20(0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee);
    IERC20 usdc = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 ethfi = IERC20(0xFe0c30065B384F05761f15d0CC899D4F9F9Cc0eB);
    IERC20 baseUsdt = IERC20(0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2);
    IERC20 usdcBase = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);

    address weETHOftAddress = 0xcd2eb13D6831d4602D80E5db9230A57596CDCA63;
    address usdcStargatePool = 0xc026395860Db2d07ee33e05fE50ed7bD583189C7;
    address ethStargatePool = 0x77b2043768d28E9C9aB44E1aBfC95944bcE57931;
    address nttManager = 0x344169Cc4abE9459e77bD99D13AA8589b55b6174;
    address scrollGatewayRouter = 0xF8B1378579659D8F7EE5f3C929c2f3E332E41Fd6;
    uint256 gasLimitForScrollGateway = 200_000;

    IERC20 public liquidEth = IERC20(0xf0bb20865277aBd641a307eCe5Ee04E79073416C);
    address public liquidEthTeller = address(0x9AA79C84b79816ab920bBcE20f8f74557B514734);
    
    IERC20 public liquidUsd = IERC20(0x08c6F91e2B681FaF5e17227F2a44C307b3C1364C);
    address public liquidUsdTeller = address(0x4DE413a26fC24c3FC27Cc983be70aA9c5C299387);
    
    IERC20 public liquidBtc = IERC20(0x5f46d540b6eD704C3c8789105F30E075AA900726);
    address public liquidBtcTeller = address(0x8Ea0B382D054dbEBeB1d0aE47ee4AC433C730353);

    IERC20 public eUsd = IERC20(0x939778D83b46B456224A33Fb59630B11DEC56663);
    address public eUsdTeller = address(0xCc9A7620D0358a521A068B444846E3D5DebEa8fA);

    function setUp() public {
        string memory rpcUrl = vm.envString("MAINNET_RPC");
        if (bytes(rpcUrl).length == 0) rpcUrl = "https://mainnet.gateway.tenderly.co";
        // Pin a mainnet block so fork tests are deterministic. The weETH OFT outbound
        // rate limit to Scroll (eid 30214) was later set to 0, which breaks bridge tests
        // when forking at the latest block.
        vm.createSelectFork(rpcUrl, 25103571);

        owner = makeAddr("owner");
        admin = makeAddr("admin");
        user = makeAddr("user");
        alice = makeAddr("alice");
        pauser = makeAddr("pauser");
        unpauser = makeAddr("unpauser");

        vm.startPrank(owner);

        stargateAdapter = new StargateAdapter(address(weth));
        scrollErc20Adapter = new ScrollERC20BridgeAdapter();
        oftBridgeAdapter = new EtherFiOFTBridgeAdapter();
        liquidBridgeAdapter = new EtherFiLiquidBridgeAdapter();
        nttAdapter = new NTTAdapter();
        address roleRegistryImpl = address(new RoleRegistry(dataProvider));
        roleRegistry = RoleRegistry(address(new UUPSProxy(roleRegistryImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));
        roleRegistry.grantRole(roleRegistry.TIMED_PAUSER(), pauser);
        roleRegistry.grantRole(roleRegistry.PAUSE_ADMIN(), unpauser);
        roleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), owner);
        roleRegistry.grantRole(keccak256("ADMIN_ROLE"), owner);

        implementation = new TopUp(address(weth));
        address factoryImpl = address(new TopUpFactory());
        factory = TopUpFactory(payable(address(new UUPSProxy(factoryImpl, abi.encodeWithSelector(TopUpFactory.initialize.selector, address(roleRegistry), implementation)))));

        // weETH is not registered for Scroll here as its OFT route is deprecated; it is configured for Optimism only below.
        address[] memory tokens = new address[](8);
        tokens[0] = address(usdc);
        tokens[1] = address(ETH);
        tokens[2] = address(liquidEth);
        tokens[3] = address(liquidBtc);
        tokens[4] = address(liquidUsd);
        tokens[5] = address(eUsd);
        tokens[6] = address(weth);
        tokens[7] = address(ethfi);

        TopUpFactory.TokenConfig[] memory tokenConfigs = new TopUpFactory.TokenConfig[](8);
        tokenConfigs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(scrollErc20Adapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(scrollGatewayRouter, gasLimitForScrollGateway) });
        tokenConfigs[1] = TopUpFactory.TokenConfig({ bridgeAdapter: address(stargateAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(ethStargatePool, uint32(30214)) });
        tokenConfigs[2] = TopUpFactory.TokenConfig({ bridgeAdapter: address(liquidBridgeAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(liquidEthTeller, uint32(30214)) });
        tokenConfigs[3] = TopUpFactory.TokenConfig({ bridgeAdapter: address(liquidBridgeAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(liquidBtcTeller, uint32(30214)) });
        tokenConfigs[4] = TopUpFactory.TokenConfig({ bridgeAdapter: address(liquidBridgeAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(liquidUsdTeller, uint32(30214)) });
        tokenConfigs[5] = TopUpFactory.TokenConfig({ bridgeAdapter: address(liquidBridgeAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(eUsdTeller, uint32(30214)) });
        tokenConfigs[6] = TopUpFactory.TokenConfig({ bridgeAdapter: address(stargateAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(ethStargatePool, uint32(30214)) });
        tokenConfigs[7] = TopUpFactory.TokenConfig({ bridgeAdapter: address(nttAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(nttManager, 10) });
        factory.setTokenConfig(tokens, _chainIds(8), tokenConfigs);

        // Configure Optimism bridge adapter for USDC → OP
        OptimismBridgeAdapter opAdapter = new OptimismBridgeAdapter();
        address[] memory opTokens = new address[](1);
        opTokens[0] = address(usdc);
        uint256[] memory opChainIds = new uint256[](1);
        opChainIds[0] = OP_CHAIN_ID;
        TopUpFactory.TokenConfig[] memory opConfigs = new TopUpFactory.TokenConfig[](1);
        opConfigs[0] = TopUpFactory.TokenConfig({
            bridgeAdapter: address(opAdapter),
            recipientOnDestChain: alice,
            maxSlippageInBps: 0,
            additionalData: abi.encode(OP_USDC, uint32(200_000))
        });
        factory.setTokenConfig(opTokens, opChainIds, opConfigs);

        // Configure Hop bridge adapter for frxUSD → Optimism
        HopBridgeAdapter hopAdapter = new HopBridgeAdapter();
        address[] memory hopTokens = new address[](1);
        hopTokens[0] = address(frxUSD);
        uint256[] memory hopChainIds = new uint256[](1);
        hopChainIds[0] = OP_CHAIN_ID;
        TopUpFactory.TokenConfig[] memory hopConfigs = new TopUpFactory.TokenConfig[](1);
        hopConfigs[0] = TopUpFactory.TokenConfig({
            bridgeAdapter: address(hopAdapter),
            recipientOnDestChain: alice,
            maxSlippageInBps: 0,
            additionalData: abi.encode(HOP_V2_ROUTER, FRXUSD_OFT, OP_DEST_EID)
        });
        factory.setTokenConfig(hopTokens, hopChainIds, hopConfigs);

        // weETH OFT bridge test targets Optimism (eid 30111, chainId 10) since Mainnet->Scroll (eid 30214) is deprecated.

        address[] memory weEthOpTokens = new address[](1);
        weEthOpTokens[0] = address(weETH);
        uint256[] memory weEthOpChainIds = new uint256[](1);
        weEthOpChainIds[0] = OP_CHAIN_ID;
        TopUpFactory.TokenConfig[] memory weEthOpConfigs = new TopUpFactory.TokenConfig[](1);
        weEthOpConfigs[0] = TopUpFactory.TokenConfig({
            bridgeAdapter: address(oftBridgeAdapter),
            recipientOnDestChain: alice,
            maxSlippageInBps: maxSlippage,
            additionalData: abi.encode(weETHOftAddress, OP_DEST_EID)
        });
        factory.setTokenConfig(weEthOpTokens, weEthOpChainIds, weEthOpConfigs);

        roleRegistry.grantRole(factory.TOPUP_FACTORY_BRIDGER_ROLE(), address(this));

        vm.stopPrank();
    }

    function _chainIds(uint256 len) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](len);
        for (uint256 i = 0; i < len; i++) ids[i] = DEST_CHAIN_ID;
    }

    /// @dev Test deployment of TopUp contract
    function test_deployTopUpContract_succeeds_whenCalledByAdmin() public {
        vm.startPrank(admin);

        bytes32 salt = bytes32(uint256(1));

        vm.expectEmit(true, true, true, true);
        emit BeaconFactory.BeaconProxyDeployed(salt, factory.getDeterministicAddress(salt));
        factory.deployTopUpContract(salt);
        vm.stopPrank();
    }

    /// @dev Test bridge initialization
    function test_deployTopUpContract_setsFactoryAsOwner() public {
        bytes32 salt = bytes32(uint256(1));
        vm.prank(admin);
        factory.deployTopUpContract(salt);

        address topUpAddr = factory.getDeterministicAddress(salt);
        TopUp topUp = TopUp(payable(topUpAddr));

        assertEq(topUp.owner(), address(factory), "Factory should be bridge owner");
    }

    /// @dev Test cannot deploy with same salt
    function test_deployTopUpContract_reverts_whenSaltAlreadyUsed() public {
        vm.startPrank(admin);

        bytes32 salt = bytes32(uint256(1));
        factory.deployTopUpContract(salt);

        vm.expectRevert();
        factory.deployTopUpContract(salt);

        vm.stopPrank();
    }

    /// @dev Test recovery wallet functionality
    function test_setRecoveryWallet_succeeds() public {
        address newWallet = makeAddr("recovery");

        vm.startPrank(owner);
        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.RecoveryWalletSet(address(0), newWallet);
        factory.setRecoveryWallet(newWallet);
        assertEq(factory.getRecoveryWallet(), newWallet, "Recovery wallet not set correctly");
        vm.stopPrank();
    }

    function test_setRecoveryWallet_reverts_whenCalledByNonOwner() public {
        vm.prank(user);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        factory.setRecoveryWallet(makeAddr("recovery"));
    }

    function test_setRecoveryWallet_reverts_whenZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(TopUpFactory.RecoveryWalletCannotBeZeroAddress.selector);
        factory.setRecoveryWallet(address(0));
    }

    /// @dev Test recovery functionality
    function test_recoverFunds_succeeds() public {
        address recoveryWallet = makeAddr("recovery");
        MockERC20 unsupportedToken = new MockERC20("Unsupported", "UNS", 18);

        vm.startPrank(owner);
        factory.setRecoveryWallet(recoveryWallet);

        // Send tokens to factory
        unsupportedToken.mint(address(factory), 100);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Recovery(recoveryWallet, address(unsupportedToken), 100);
        factory.recoverFunds(address(unsupportedToken), 100);

        assertEq(unsupportedToken.balanceOf(recoveryWallet), 100, "Funds not recovered correctly");
        vm.stopPrank();
    }

    function test_recoverFunds_reverts_when_NativeTransferFails() public {
        // Deploy a new factory instance without ETH configured as supported token
        vm.startPrank(owner);
        
        // Deploy new factory without ETH in supported tokens
        address newFactoryImpl = address(new TopUpFactory());
        TopUpFactory newFactory = TopUpFactory(payable(address(new UUPSProxy(newFactoryImpl, abi.encodeWithSelector(TopUpFactory.initialize.selector, address(roleRegistry), implementation)))));
        
        // Set recovery wallet that will reject ETH transfers
        // Using a contract address that doesn't have a receive/fallback function
        address recoveryWallet = address(roleRegistry); // roleRegistry doesn't accept ETH
        newFactory.setRecoveryWallet(recoveryWallet);
        
        // Send ETH to the new factory
        deal(address(newFactory), 1 ether);
        
        // Now try to recover ETH - it should fail because roleRegistry can't receive ETH
        vm.expectRevert(TopUpFactory.NativeTransferFailed.selector);
        newFactory.recoverFunds(ETH, 1 ether);
        
        vm.stopPrank();
    }

    function test_recoverFunds_reverts_whenZeroAmount() public {
        address recoveryWallet = makeAddr("recovery");
        MockERC20 unsupportedToken = new MockERC20("Unsupported", "UNS", 18);

        vm.startPrank(owner);
        factory.setRecoveryWallet(recoveryWallet);

        unsupportedToken.mint(address(factory), 100);
        factory.recoverFunds(address(unsupportedToken), 0);
        // Should succeed with zero amount
    }

    function test_recoverFunds_reverts_whenNoRecoveryWallet() public {
        MockERC20 unsupportedToken = new MockERC20("Unsupported", "UNS", 18);

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.RecoveryWalletNotSet.selector);
        factory.recoverFunds(address(unsupportedToken), 100);
    }

    function test_recoverFunds_reverts_whenSupportedToken() public {
        address recoveryWallet = makeAddr("recovery");

        vm.startPrank(owner);
        factory.setRecoveryWallet(recoveryWallet);

        vm.expectRevert(TopUpFactory.OnlyUnsupportedTokens.selector);
        factory.recoverFunds(address(usdc), 100);
        vm.stopPrank();
    }

    /// @dev Test getters
    function test_getDeployedAddresses_succeeds() public {
        // Deploy multiple TopUp contracts
        vm.startPrank(admin);
        for (uint256 i = 0; i < 3; i++) {
            factory.deployTopUpContract(bytes32(i));
        }
        vm.stopPrank();

        // Test getting subset of addresses
        address[] memory addresses = factory.getDeployedAddresses(1, 2);
        assertEq(addresses.length, 2, "Wrong number of addresses returned");

        // Test getting addresses with overflow
        addresses = factory.getDeployedAddresses(2, 2);
        assertEq(addresses.length, 1, "Should return only available addresses");
    }

    /// @dev Test processTopUp
    function test_processTopUp_transfersFundsToFactory() public {
        // Deploy TopUp through factory
        bytes32 salt = bytes32(uint256(1));
        vm.prank(admin);
        factory.deployTopUpContract(salt);

        // Get deployed topUp contract address
        address topUpAddr = factory.getDeterministicAddress(salt);

        // Test topUp contract functionality
        address[] memory tokens = new address[](3);
        tokens[0] = address(usdc);
        tokens[1] = address(weETH);
        tokens[2] = address(ETH);

        // Send some tokens and ETH to topUp contract
        deal(address(usdc), topUpAddr, 100);
        deal(address(weETH), topUpAddr, 1 ether);
        deal(topUpAddr, 1 ether);

        // Test processTopUp
        factory.processTopUp(tokens, 0, 1);

        // Verify balances
        assertEq(usdc.balanceOf(topUpAddr), 0, "TopUp contract should have 0 USDC");
        assertEq(weETH.balanceOf(topUpAddr), 0, "TopUp contract should have 0 weETH");
        assertEq(address(topUpAddr).balance, 0, "TopUp contract should have 0 ETH");
        assertEq(usdc.balanceOf(address(factory)), 100, "Factory should have received USDC");
        assertEq(weETH.balanceOf(address(factory)), 1 ether, "Factory should have received weETH");
        assertEq(weth.balanceOf(address(factory)), 1 ether, "Factory should have received weth");
    }

    /// @dev Test processTopUp with invalid inputs
    function test_processTopUpFromContracts_reverts_whenInvalidAddress() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        address[] memory topUpContracts = new address[](1);
        topUpContracts[0] = makeAddr("invalid");

        vm.expectRevert(TopUpFactory.InvalidTopUpAddress.selector);
        factory.processTopUpFromContracts(tokens, topUpContracts);
    }

    function test_processTopUpFromContracts_succeeds() public {
        // Deploy TopUp through factory
        vm.startPrank(admin);
        bytes32 salt1 = bytes32(uint256(1));
        bytes32 salt2 = bytes32(uint256(2));
        factory.deployTopUpContract(salt1);
        factory.deployTopUpContract(salt2);
        vm.stopPrank();

        // Get deployed topUp contract address
        address topUpAddr1 = factory.getDeterministicAddress(salt1);
        address topUpAddr2 = factory.getDeterministicAddress(salt2);

        // Test topUp contract functionality
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(weETH);

        uint256 usdcBalTopUp1 = 100;
        uint256 usdcBalTopUp2 = 500;
        uint256 weETHBalTopUp1 = 1 ether;
        uint256 weETHBalTopUp2 = 2 ether;

        // Send some tokens and ETH to topUp contract
        deal(address(usdc), topUpAddr1, usdcBalTopUp1);
        deal(address(weETH), topUpAddr1, weETHBalTopUp1);
        deal(address(usdc), topUpAddr2, usdcBalTopUp2);
        deal(address(weETH), topUpAddr2, weETHBalTopUp2);

        address[] memory topUpContracts = new address[](2);
        topUpContracts[0] = topUpAddr1;
        topUpContracts[1] = topUpAddr2;

        // Test processTopUpFromContracts
        factory.processTopUpFromContracts(tokens, topUpContracts);

        // Verify balances
        assertEq(usdc.balanceOf(topUpAddr1), 0, "TopUp contract 1 should have 0 USDC");
        assertEq(weETH.balanceOf(topUpAddr1), 0, "TopUp contract 1 should have 0 weETH");
        assertEq(usdc.balanceOf(topUpAddr2), 0, "TopUp contract 2 should have 0 USDC");
        assertEq(weETH.balanceOf(topUpAddr2), 0, "TopUp contract 2 should have 0 weETH");
        assertEq(usdc.balanceOf(address(factory)), usdcBalTopUp1 + usdcBalTopUp2, "Factory should have received USDC");
        assertEq(weETH.balanceOf(address(factory)), weETHBalTopUp1 + weETHBalTopUp2, "Factory should have received weETH");
    }

    function test_processTopUp_reverts_whenStartTooHigh() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);

        vm.expectRevert(TopUpFactory.InvalidStartIndex.selector);
        factory.processTopUp(tokens, 100, 1);
    }

    /// @dev Both sweep entry points are permissionless, so the only thing keeping them off tokens
    ///      the redirect path owns is the topup-supported check.
    function test_processTopUp_reverts_whenTokenIsNotSupported() public {
        bytes32 salt = bytes32(uint256(7));
        vm.prank(admin);
        factory.deployTopUpContract(salt);

        MockERC20 stray = new MockERC20("Stray", "STRAY", 18);
        address[] memory tokens = new address[](1);
        tokens[0] = address(stray);

        vm.expectRevert(TopUpFactory.OnlySupportedTokens.selector);
        factory.processTopUp(tokens, 0, 1);

        address[] memory topUpContracts = new address[](1);
        topUpContracts[0] = factory.getDeterministicAddress(salt);
        vm.expectRevert(TopUpFactory.OnlySupportedTokens.selector);
        factory.processTopUpFromContracts(tokens, topUpContracts);
    }

    /// @dev On mainnet the native-ETH sentinel carries no token config of its own — WETH does, and
    ///      `TopUp.processTopUp` converts before it transfers. The sweep guard has to let the
    ///      sentinel through on that basis, or native top-ups stop being collectable. This builds
    ///      a factory shaped like prod (WETH configured, ETH not) to pin that down; the shared
    ///      `factory` in this suite happens to configure ETH too, which would hide the case.
    function test_processTopUp_sweepsEthSentinel_whenOnlyWethIsConfigured() public {
        TopUpFactory freshFactory = TopUpFactory(payable(address(new UUPSProxy(
            address(new TopUpFactory()),
            abi.encodeWithSelector(TopUpFactory.initialize.selector, address(roleRegistry), address(implementation))
        ))));

        address[] memory wethOnly = new address[](1);
        wethOnly[0] = address(weth);
        TopUpFactory.TokenConfig[] memory configs = new TopUpFactory.TokenConfig[](1);
        configs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(stargateAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(ethStargatePool, uint32(30214)) });
        vm.prank(owner);
        freshFactory.setTokenConfig(wethOnly, _chainIds(1), configs);

        assertFalse(freshFactory.isTokenSupported(ETH), "ETH sentinel must be unconfigured for this test to mean anything");

        bytes32 salt = bytes32(uint256(42));
        freshFactory.deployTopUpContract(salt);
        address topUpAddr = freshFactory.getDeterministicAddress(salt);
        deal(topUpAddr, 1 ether);

        address[] memory tokens = new address[](1);
        tokens[0] = ETH;
        freshFactory.processTopUp(tokens, 0, 1);

        assertEq(topUpAddr.balance, 0, "native ETH not swept out of the TopUp");
        assertEq(weth.balanceOf(address(freshFactory)), 1 ether, "factory should have received the wrapped ETH");
    }

    /// @dev Test token configuration validation
    function test_setTokenConfig_succeeds_whenCalledByAdmin() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(weth); // Using a new token not configured in setup

        TopUpFactory.TokenConfig[] memory configs = new TopUpFactory.TokenConfig[](1);
        configs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(oftBridgeAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(weETHOftAddress, uint32(30214)) });

        vm.prank(owner);
        factory.setTokenConfig(tokens, _chainIds(tokens.length), configs);

        assertTrue(factory.isTokenSupported(address(weth)), "Token should be supported after config");
        TopUpFactory.TokenConfig memory config = factory.getTokenConfig(address(weth), DEST_CHAIN_ID);
        assertEq(config.bridgeAdapter, address(oftBridgeAdapter), "Bridge adapter not set correctly");
        assertEq(config.recipientOnDestChain, alice, "Recipient not set correctly");
        assertEq(config.maxSlippageInBps, maxSlippage, "Slippage not set correctly");
    }

    function test_setTokenConfig_reverts_whenCalledByNonOwner() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(weETH);

        TopUpFactory.TokenConfig[] memory configs = new TopUpFactory.TokenConfig[](1);
        configs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(oftBridgeAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(weETHOftAddress, uint32(30214)) });

        vm.prank(user);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        factory.setTokenConfig(tokens, _chainIds(tokens.length), configs);
    }

    function test_setTokenConfig_reverts_whenInvalidSlippage() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(weETH);

        TopUpFactory.TokenConfig[] memory configs = new TopUpFactory.TokenConfig[](1);
        configs[0] = TopUpFactory.TokenConfig({
            bridgeAdapter: address(oftBridgeAdapter),
            recipientOnDestChain: alice,
            maxSlippageInBps: 201, // MAX_ALLOWED_SLIPPAGE is 200
            additionalData: abi.encode(weETHOftAddress, uint32(30214))
        });

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.InvalidConfig.selector);
        factory.setTokenConfig(tokens, _chainIds(tokens.length), configs);
    }

    function test_setTokenConfig_reverts_whenZeroBridgeAdapter() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(weETH);

        TopUpFactory.TokenConfig[] memory configs = new TopUpFactory.TokenConfig[](1);
        configs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(0), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(weETHOftAddress, uint32(30214)) });

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.InvalidConfig.selector);
        factory.setTokenConfig(tokens, _chainIds(tokens.length), configs);
    }

    function test_setTokenConfig_reverts_whenZeroRecipient() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(weETH);

        TopUpFactory.TokenConfig[] memory configs = new TopUpFactory.TokenConfig[](1);
        configs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(oftBridgeAdapter), recipientOnDestChain: address(0), maxSlippageInBps: maxSlippage, additionalData: abi.encode(weETHOftAddress, uint32(30214)) });

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.InvalidConfig.selector);
        factory.setTokenConfig(tokens, _chainIds(tokens.length), configs);
    }

    /// @dev Retiring an asset from the topup lane — the inverse of setTokenConfig.
    function test_removeTokenConfig_clearsRouteAndUnsupportsToken() public {
        assertTrue(factory.isTokenSupported(address(ethfi)), "precondition: ETHFI is topup-supported");

        address[] memory tokens = new address[](1);
        tokens[0] = address(ethfi);

        vm.expectEmit(true, true, true, true, address(factory));
        emit TopUpFactory.TokenConfigRemoved(tokens, _chainIds(1));

        vm.prank(owner);
        factory.removeTokenConfig(tokens, _chainIds(1));

        assertFalse(factory.isTokenSupported(address(ethfi)), "token still in the supported set");
        TopUpFactory.TokenConfig memory config = factory.getTokenConfig(address(ethfi), DEST_CHAIN_ID);
        assertEq(config.bridgeAdapter, address(0), "bridge adapter not cleared");
        assertEq(config.recipientOnDestChain, address(0), "recipient not cleared");
        assertEq(config.maxSlippageInBps, 0, "slippage not cleared");
        assertEq(config.additionalData.length, 0, "additionalData not cleared");
    }

    function test_removeTokenConfig_closesTheBridgeRoute() public {
        // `bridge` gates on the config, never on the supported set, so clearing the config is the
        // half that actually stops the route.
        address[] memory tokens = new address[](1);
        tokens[0] = address(ethfi);
        vm.prank(owner);
        factory.removeTokenConfig(tokens, _chainIds(1));

        vm.expectRevert(TopUpFactory.TokenConfigNotSet.selector);
        factory.bridge(address(ethfi), 1, DEST_CHAIN_ID);
    }

    function test_removeTokenConfig_closesTheSweepRail() public {
        // And dropping it from the set is the half that stops `processTopUp` from pulling an asset
        // the factory can no longer route anywhere.
        address[] memory tokens = new address[](1);
        tokens[0] = address(ethfi);
        vm.prank(owner);
        factory.removeTokenConfig(tokens, _chainIds(1));

        vm.expectRevert(TopUpFactory.OnlySupportedTokens.selector);
        factory.processTopUp(tokens, 0, 1);
    }

    function test_removeTokenConfig_leavesOtherRoutesOfTheSameTokenUntouched() public {
        // USDC is configured for Scroll and Optimism. Removing one route clears that route only,
        // but the token leaves the supported set immediately — the documented consequence of the
        // set having no per-chain granularity, and why every route must be passed in.
        assertTrue(factory.isTokenSupported(address(usdc)));

        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory scrollOnly = new uint256[](1);
        scrollOnly[0] = DEST_CHAIN_ID;

        vm.prank(owner);
        factory.removeTokenConfig(tokens, scrollOnly);

        assertFalse(factory.isTokenSupported(address(usdc)), "token should leave the set");
        assertEq(factory.getTokenConfig(address(usdc), DEST_CHAIN_ID).bridgeAdapter, address(0), "scroll route not cleared");
        assertTrue(factory.getTokenConfig(address(usdc), OP_CHAIN_ID).bridgeAdapter != address(0), "OP route must survive");

        // Passing the remaining route finishes the job.
        uint256[] memory opOnly = new uint256[](1);
        opOnly[0] = OP_CHAIN_ID;
        vm.prank(owner);
        factory.removeTokenConfig(tokens, opOnly);
        assertEq(factory.getTokenConfig(address(usdc), OP_CHAIN_ID).bridgeAdapter, address(0), "OP route not cleared");
    }

    function test_removeTokenConfig_canBeReconfiguredAfterwards() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(ethfi);

        vm.prank(owner);
        factory.removeTokenConfig(tokens, _chainIds(1));

        TopUpFactory.TokenConfig[] memory configs = new TopUpFactory.TokenConfig[](1);
        configs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(nttAdapter), recipientOnDestChain: alice, maxSlippageInBps: maxSlippage, additionalData: abi.encode(nttManager, 10) });

        vm.prank(owner);
        factory.setTokenConfig(tokens, _chainIds(1), configs);

        assertTrue(factory.isTokenSupported(address(ethfi)), "retiring an asset must not be permanent");
        assertEq(factory.getTokenConfig(address(ethfi), DEST_CHAIN_ID).bridgeAdapter, address(nttAdapter));
    }

    function test_removeTokenConfig_reverts_whenCalledByNonOwner() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(ethfi);

        vm.prank(user);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        factory.removeTokenConfig(tokens, _chainIds(1));
    }

    function test_removeTokenConfig_reverts_whenRouteNotConfigured() public {
        // A mistyped chain id must not read as a closed route.
        address[] memory tokens = new address[](1);
        tokens[0] = address(ethfi);
        uint256[] memory wrongChain = new uint256[](1);
        wrongChain[0] = OP_CHAIN_ID;

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.TokenConfigNotSet.selector);
        factory.removeTokenConfig(tokens, wrongChain);

        assertTrue(factory.isTokenSupported(address(ethfi)), "failed removal must not unsupport");
    }

    function test_removeTokenConfig_reverts_whenLengthMismatch() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(ethfi);
        tokens[1] = address(usdc);

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.ArrayLengthMismatch.selector);
        factory.removeTokenConfig(tokens, _chainIds(1));
    }

    function test_removeTokenConfig_reverts_whenZeroToken() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(0);

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.TokenCannotBeZeroAddress.selector);
        factory.removeTokenConfig(tokens, _chainIds(1));
    }

    function test_removeTokenConfig_reverts_whenZeroChainId() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(ethfi);
        uint256[] memory zeroChain = new uint256[](1);

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.ChainIdCannotBeZero.selector);
        factory.removeTokenConfig(tokens, zeroChain);
    }

    function test_removeTokenConfig_isAtomicAcrossEntries() public {
        // Second entry names a route that doesn't exist → the first removal rolls back.
        address[] memory tokens = new address[](2);
        tokens[0] = address(ethfi);
        tokens[1] = address(weth);
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = DEST_CHAIN_ID;
        chainIds[1] = OP_CHAIN_ID; // weth is Scroll-only

        vm.prank(owner);
        vm.expectRevert(TopUpFactory.TokenConfigNotSet.selector);
        factory.removeTokenConfig(tokens, chainIds);

        assertTrue(factory.isTokenSupported(address(ethfi)), "first entry must roll back");
        assertTrue(factory.getTokenConfig(address(ethfi), DEST_CHAIN_ID).bridgeAdapter != address(0), "first entry must roll back");
    }

    /// @dev Test bridging functionality
    function test_bridge_reverts_whenCallerNotBridger() public {
        vm.prank(user);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        factory.bridge(address(usdc), 1, DEST_CHAIN_ID);
    }

    function test_bridge_reverts_whenZeroBalance() public {
        vm.expectRevert(TopUpFactory.AmountCannotBeZero.selector);
        factory.bridge(address(weETH), 0, DEST_CHAIN_ID);
    }

    function test_bridge_reverts_whenUnsupportedToken() public {
        MockERC20 unsupportedToken = new MockERC20("Unsupported", "UNS", 18);
        vm.expectRevert(TopUpFactory.TokenConfigNotSet.selector);
        factory.bridge(address(unsupportedToken), 1, DEST_CHAIN_ID);
    }

    function test_getBridgeFee_reverts_whenUnsupportedToken() public {
        MockERC20 unsupportedToken = new MockERC20("Unsupported", "UNS", 18);
        vm.expectRevert(TopUpFactory.TokenConfigNotSet.selector);
        factory.getBridgeFee(address(unsupportedToken), 1, DEST_CHAIN_ID);
    }
    
    function test_getBridgeFee_reverts_whenAmountIsZero() public {
        vm.expectRevert(TopUpFactory.AmountCannotBeZero.selector);
        factory.getBridgeFee(address(usdc), 0, DEST_CHAIN_ID);
    }

    /// @dev Test token support checks
    function test_isTokenSupported_returnsCorrectValue() public {
        assertTrue(factory.isTokenSupported(address(weETH)), "weETH should be supported");
        assertTrue(factory.isTokenSupported(address(usdc)), "USDC should be supported");

        MockERC20 unsupportedToken = new MockERC20("Unsupported", "UNS", 18);
        assertFalse(factory.isTokenSupported(address(unsupportedToken)), "Unsupported token should return false");
    }

    /// @dev Test token config getters
    function test_getTokenConfig_returnsCorrectConfig() public view {
        TopUpFactory.TokenConfig memory config = factory.getTokenConfig(address(weETH), OP_CHAIN_ID);

        assertEq(config.bridgeAdapter, address(oftBridgeAdapter), "Wrong bridge adapter");
        assertEq(config.recipientOnDestChain, alice, "Wrong recipient");
        assertEq(config.maxSlippageInBps, maxSlippage, "Wrong slippage");
        assertEq(abi.decode(config.additionalData, (address)), weETHOftAddress, "Wrong additional data");
    }

    function test_bridge_succeeds_withUsdc() public {
        address token = address(usdc);
        uint256 amount = 100e6;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    function test_bridge_succeeds_withWeth() public {
        address token = address(weth);
        uint256 amount = 1 ether;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    /// @dev Confirms empty taxi parameters select Stargate's enforced destination options.
    function test_prepareTakeTaxi_usesEmptyCommandAndExtraOptions() public view {
        (, SendParam memory sendParam,,) = stargateAdapter.prepareTakeTaxi(ethStargatePool, uint32(30_214), 1 ether, alice, 0);

        assertEq(sendParam.oftCmd.length, 0);
        assertEq(sendParam.extraOptions.length, 0);
    }

    function test_bridge_succeeds_withLiquidEth() public {
        address token = address(liquidEth);
        uint256 amount = 1 ether;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    function test_bridge_succeeds_withLiquidBtc() public {
        address token = address(liquidBtc);
        uint256 amount = 1e5;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    function test_bridge_succeeds_withLiquidUsd() public {
        address token = address(liquidUsd);
        uint256 amount = 1e6;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    function test_bridge_succeeds_withEUsd() public {
        address token = address(eUsd);
        uint256 amount = 1 ether;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    function test_bridge_succeeds_withEth() public {
        address token = ETH;
        uint256 amount = 1e18;
        deal(address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);
        
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    function test_bridge_succeeds_withWeEth() public {
        // weETH bridges mainnet → OP (eid 30111, live route); Scroll (eid 30214) has 0 outbound rate.

        address token = address(weETH);
        uint256 amount = 1 ether;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, OP_CHAIN_ID);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(token, amount, OP_CHAIN_ID);
        factory.bridge{ value: fee }(token, amount, OP_CHAIN_ID);
    }

    // function test_bridge_succeeds_withEthfi() public {
    //     address token = address(ethfi);
    //     uint256 amount = 1 ether;
    //     deal(token, address(factory), amount);
    //     (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

    //     vm.expectEmit(true, true, true, true);
    //     emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
    //     factory.bridge{value: fee}(token, amount);
    // }

    // function test_bridge_succeeds_withEthfi_dust() public {
    //     address token = address(ethfi);
    //     uint256 amount = 1111111111111111111;
    //     deal(token, address(factory), amount);
    //     (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

    //     vm.expectEmit(true, true, true, true);
    //     emit TopUpFactory.Bridge(token, amount, DEST_CHAIN_ID);
    //     factory.bridge{value: fee}(token, amount);
    // }

    function test_bridge_reverts_whenInsufficientFeeIsPassed() public {
        // weETH -> OP via OFT: a live route with a real nonzero fee. The USDC -> OP native bridge
        // quotes fee 0, and fee / 2 (not fee - 1) keeps the value short even if the quote drifts
        // between the isolated quote and bridge transactions.
        address token = address(weETH);
        uint256 amount = 1 ether;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, OP_CHAIN_ID);
        assertGt(fee, 0, "test premise: the route charges a fee");

        vm.expectRevert(TopUpFactory.InsufficientFeePassed.selector);
        factory.bridge{ value: fee / 2 }(token, amount, OP_CHAIN_ID);
    }

    /// @dev Test bridging when paused
    function test_bridge_reverts_whenPaused() public {
        address token = address(usdc);
        uint256 amount = 100e6;
        deal(token, address(factory), amount);
        (, uint256 fee) = factory.getBridgeFee(token, amount, DEST_CHAIN_ID);

        vm.prank(unpauser);
        factory.pause();

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        factory.bridge{ value: fee }(token, amount, DEST_CHAIN_ID);
    }

    /// @dev Test pausing functionality
    function test_pause_succeeds() public {
        vm.prank(unpauser);
        factory.pause();

        // Try to bridge tokens while paused
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        factory.bridge(address(usdc), 1, DEST_CHAIN_ID);
    }

    function test_unpause_succeeds() public {
        vm.prank(unpauser);
        factory.pause();
        vm.prank(unpauser);
        factory.unpause();

        assertTrue(!factory.paused(), "Contract should be unpaused");
    }

    function test_pause_reverts_whenCalledByNonPauser() public {
        vm.prank(user);
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        factory.pause();
    }

    function test_unpause_reverts_whenCalledByNonUnpauser() public {
        vm.prank(unpauser);
        factory.pause();

        vm.prank(user);
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        factory.unpause();
    }

    function test_upgradeBeaconImplementation_succeeds() public {
        vm.startPrank(owner);
        
        address newImplementation = address(new TopUp(address(weth)));
        // Get the current implementation before upgrade
        address oldImpl = UpgradeableBeacon(factory.beacon()).implementation();
        
        // Verify old implementation is not the same as new implementation
        assertNotEq(oldImpl, address(newImplementation));
        
        // Check for event emission
        vm.expectEmit(true, true, true, true);
        emit BeaconFactory.BeaconImplemenationUpgraded(oldImpl, address(newImplementation));
        
        // Upgrade the implementation
        factory.upgradeBeaconImplementation(address(newImplementation));
        
        // Verify the implementation was updated
        address updatedImpl = UpgradeableBeacon(factory.beacon()).implementation();
        assertEq(updatedImpl, address(newImplementation));
        
        vm.stopPrank();
    }
    
    function test_upgradeBeaconImplementation_reverts_whenCallerIsNotOwner() public {
        vm.startPrank(makeAddr("notOwner"));

        address newImplementation = address(new TopUp(address(weth)));
        
        // Expect the upgrade to revert because caller is not the owner
        vm.expectRevert(UpgradeableProxy.OnlyRoleRegistryOwner.selector);
        factory.upgradeBeaconImplementation(address(newImplementation));
        
        vm.stopPrank();
    }
    
    function test_upgradeBeaconImplementation_reverts_whenNewImplIsZeroAddress() public {
        vm.startPrank(owner);
        
        // Expect the upgrade to revert because new implementation is zero address
        vm.expectRevert(BeaconFactory.InvalidInput.selector);
        factory.upgradeBeaconImplementation(address(0));
        
        vm.stopPrank();
    }
    
    function test_upgradeBeaconImplementation_affectsNewDeployments() public {
        // First upgrade the implementation
        vm.startPrank(owner);
        address newImplementation = address(new TopUp(address(weth)));
        factory.upgradeBeaconImplementation(address(newImplementation));
        vm.stopPrank();
        
        // Now deploy a new topUp contract
        vm.startPrank(admin);
        bytes32 salt = bytes32(uint256(1));
        factory.deployTopUpContract(salt);
        vm.stopPrank();
        
        // Get the deployed topUp address
        address deployedTopUp = factory.getDeterministicAddress(salt);
        
        // Verify the topUp contract was deployed correctly
        assertTrue(factory.isTopUpContract(deployedTopUp), "Address should be a valid TopUp contract");
        
        // Check if the topUp is properly initialized (owner should be factory)
        TopUp topUp = TopUp(payable(deployedTopUp));
        assertEq(topUp.owner(), address(factory), "Factory should be TopUp owner");
    }
    
    function test_upgradeBeaconImplementation_doesNotAffectExistingDeployments() public {
        // First deploy a topUp contract
        vm.startPrank(admin);
        bytes32 salt = bytes32(uint256(1));
        factory.deployTopUpContract(salt);
        address deployedTopUp = factory.getDeterministicAddress(salt);
        vm.stopPrank();
        
        // Note the original topUp state
        TopUp topUp = TopUp(payable(deployedTopUp));
        address originalOwner = topUp.owner();
        address newImplementation = address(new TopUp(address(weth)));
        // Now upgrade the implementation
        vm.prank(owner);
        factory.upgradeBeaconImplementation(address(newImplementation));
        
        // Verify the existing topUp still has the same state
        address postUpgradeOwner = topUp.owner();
        
        // Compare owner
        assertEq(originalOwner, postUpgradeOwner, "Owner should remain the same after upgrade");
        assertEq(postUpgradeOwner, address(factory), "Owner should still be the factory");
    }
    
    function test_baseTestSetUp() public {
        vm.createSelectFork("https://mainnet.base.org");

        owner = makeAddr("owner");
        admin = makeAddr("admin");
        alice = makeAddr("alice");

        vm.startPrank(owner);

        address baseAdapter = address(new BaseWithdrawERC20BridgeAdapter());
        address cctpAdapter = address(new CCTPAdapter());
        address roleRegistryImpl = address(new RoleRegistry(dataProvider));
        roleRegistry = RoleRegistry(address(new UUPSProxy(roleRegistryImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));
        roleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), owner);

        implementation = new TopUp(address(weth));
        address factoryImpl = address(new TopUpFactory());
        factory = TopUpFactory(payable(address(new UUPSProxy(factoryImpl, abi.encodeWithSelector(TopUpFactory.initialize.selector, address(roleRegistry), implementation)))));

        address cctpTokenMessenger = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;

        address[] memory baseTokens = new address[](1);
        baseTokens[0] = address(baseUsdt);
        TopUpFactory.TokenConfig[] memory baseConfigs = new TopUpFactory.TokenConfig[](1);
        baseConfigs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: address(baseAdapter), recipientOnDestChain: alice, maxSlippageInBps: 0, additionalData: abi.encode(200_000, "") });
        factory.setTokenConfig(baseTokens, _chainIds(1), baseConfigs);

        address[] memory cctpTokens = new address[](1);
        cctpTokens[0] = address(usdcBase);
        TopUpFactory.TokenConfig[] memory cctpConfigs = new TopUpFactory.TokenConfig[](1);
        cctpConfigs[0] = TopUpFactory.TokenConfig({ bridgeAdapter: cctpAdapter, recipientOnDestChain: alice, maxSlippageInBps: 0, additionalData: abi.encode(uint32(0), cctpTokenMessenger, uint256(0), uint32(2000)) });
        factory.setTokenConfig(cctpTokens, _chainIds(1), cctpConfigs);

        roleRegistry.grantRole(factory.TOPUP_FACTORY_BRIDGER_ROLE(), address(this));
        vm.stopPrank();
    }

    function test_baseBaseWithdrawAdapter() public {
        test_baseTestSetUp();
        uint256 balBefore = 100e6;

        deal(address(baseUsdt), address(factory), balBefore);

        factory.bridge(address(baseUsdt), balBefore, DEST_CHAIN_ID);

        assertEq(baseUsdt.balanceOf(address(factory)), 0);
    }

    function test_baseCCTPAdapter() public {
        test_baseTestSetUp();
        
        uint256 amount = 1000e6;
        deal(address(usdcBase), address(factory), amount);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(address(usdcBase), amount, DEST_CHAIN_ID);
        factory.bridge(address(usdcBase), amount, DEST_CHAIN_ID);
    }

    function test_baseCCTPAdapter_dust() public {
        test_baseTestSetUp();
        
        uint256 amount = 111111111111;
        deal(address(usdcBase), address(factory), amount);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(address(usdcBase), amount, DEST_CHAIN_ID);
        factory.bridge(address(usdcBase), amount, DEST_CHAIN_ID);

    }

    // ═══════════════════════════════════════════════════════════════
    //              OPTIMISM BRIDGE ADAPTER TESTS
    // ═══════════════════════════════════════════════════════════════

    function test_optimismBridgeAdapter() public {
        uint256 amount = 10_000e6;
        deal(address(usdc), address(factory), amount);

        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(address(usdc), amount, OP_CHAIN_ID);
        factory.bridge(address(usdc), amount, OP_CHAIN_ID);

        assertEq(usdc.balanceOf(address(factory)), 0);
    }

    function test_optimismBridgeAdapter_getBridgeFee() public view {
        (address feeToken, uint256 fee) = factory.getBridgeFee(address(usdc), 1e6, OP_CHAIN_ID);
        assertEq(feeToken, 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);
        assertEq(fee, 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //              HOP BRIDGE ADAPTER TESTS (frxUSD → Optimism)
    // ═══════════════════════════════════════════════════════════════

    function test_hopBridgeAdapter_bridgeFrxUsdToOptimism() public {
        uint256 amount = 50e18;
        deal(address(frxUSD), address(factory), amount);

        // Get bridge fee
        (, uint256 fee) = factory.getBridgeFee(address(frxUSD), amount, OP_CHAIN_ID);
        assertTrue(fee > 0, "Hop fee should be non-zero (LZ messaging fee)");

        // Bridge
        deal(address(this), fee);
        vm.expectEmit(true, true, true, true);
        emit TopUpFactory.Bridge(address(frxUSD), amount, OP_CHAIN_ID);
        factory.bridge{ value: fee }(address(frxUSD), amount, OP_CHAIN_ID);

        assertEq(frxUSD.balanceOf(address(factory)), 0, "frxUSD should be bridged out");
    }

    function test_hopBridgeAdapter_getBridgeFee() public view {
        (address feeToken, uint256 fee) = factory.getBridgeFee(address(frxUSD), 100e18, OP_CHAIN_ID);
        assertEq(feeToken, 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);
        assertTrue(fee > 0, "Hop fee should be non-zero");
    }

    // ═══════════════════════════════════════════════════════════════

    function test_optimismBridgeAdapter_sameTokenDifferentChains() public {
        // USDC configured for Scroll (DEST_CHAIN_ID) in setUp and Optimism (OP_CHAIN_ID) above
        assertTrue(factory.isTokenSupportedOnChain(address(usdc), DEST_CHAIN_ID));
        assertTrue(factory.isTokenSupportedOnChain(address(usdc), OP_CHAIN_ID));

        deal(address(usdc), address(factory), 20_000e6);

        // Bridge to Optimism
        factory.bridge(address(usdc), 10_000e6, OP_CHAIN_ID);

        // Bridge to Scroll
        (, uint256 scrollFee) = factory.getBridgeFee(address(usdc), 10_000e6, DEST_CHAIN_ID);
        factory.bridge{ value: scrollFee }(address(usdc), 10_000e6, DEST_CHAIN_ID);

        assertEq(usdc.balanceOf(address(factory)), 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { stdJson } from "forge-std/StdJson.sol";
import { Test } from "forge-std/Test.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";
import { CREATE3 } from "solady/utils/CREATE3.sol";

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { EtherFiDataProvider } from "../../src/data-provider/EtherFiDataProvider.sol";
import { ICashModule } from "../../src/interfaces/ICashModule.sol";
import { PaymentLinkModule } from "../../src/payment-link/PaymentLinkModule.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiDeployer } from "../../src/utils/EtherFiDeployer.sol";
import { EnablePaymentLinkModuleOP3CP } from "../../scripts/gnosis-txs/EnablePaymentLinkModuleOP3CP.s.sol";
import { DeployPaymentLinkModule } from "../../scripts/payment-link/DeployPaymentLinkModule.s.sol";
import { VerifyPaymentLinkBytecode } from "../../scripts/payment-link/VerifyPaymentLinkBytecode.s.sol";
import { PaymentLinkConfig } from "../../scripts/payment-link/PaymentLinkConfig.sol";
import { VerifyPaymentLinkModule } from "../../scripts/payment-link/VerifyPaymentLinkModule.s.sol";

// ---- Harnesses: the real scripts with their environment inputs pinned per instance ----
// (overriding the virtual hooks instead of vm.setEnv, which would leak into parallel suites)

contract DeployHarness is DeployPaymentLinkModule {
    string internal env_;
    uint256 internal key_;

    constructor(string memory env__, uint256 key__) {
        env_ = env__;
        key_ = key__;
    }

    function _env() internal view override returns (string memory) {
        return env_;
    }

    function _deployerKey() internal view override returns (uint256) {
        return key_;
    }
}

contract VerifyHarness is VerifyPaymentLinkModule {
    string internal env_;
    bool internal deployOnly_;

    constructor(string memory env__, bool deployOnly__) {
        env_ = env__;
        deployOnly_ = deployOnly__;
    }

    function _env() internal view override returns (string memory) {
        return env_;
    }

    function _deployOnly() internal view override returns (bool) {
        return deployOnly_;
    }
}

contract BytecodeHarness is VerifyPaymentLinkBytecode {
    string internal env_;

    constructor(string memory env__) {
        env_ = env__;
    }

    function _env() internal view override returns (string memory) {
        return env_;
    }
}

contract Enable3CPHarness is EnablePaymentLinkModuleOP3CP {
    address internal txTo;
    bytes internal txInput;
    bool internal txSuccess;
    bytes32 internal txBlockHash;
    uint256 internal txBlockNumber;

    /// @dev The proxy deploy transaction the provenance check sees, in place of `cast` over RPC.
    ///      A zero `to` with empty input stands for "no tx hash provided". The block still goes
    ///      through the real canonical and finality checks against Optimism.
    constructor(address to, bytes memory input, bool success, bytes32 blockHash, uint256 blockNumber) {
        txTo = to;
        txInput = input;
        txSuccess = success;
        txBlockHash = blockHash;
        txBlockNumber = blockNumber;
    }

    function _env() internal pure override returns (string memory) {
        return "mainnet";
    }

    function _proxyDeployTx() internal view override returns (bytes32) {
        return txTo == address(0) && txInput.length == 0 ? bytes32(0) : keccak256("test-proxy-deploy-tx");
    }

    function _fetchTx(bytes32) internal view override returns (DeployTx memory) {
        return DeployTx({ to: txTo, input: txInput, success: txSuccess, blockHash: txBlockHash, blockNumber: txBlockNumber });
    }

    /// @dev Runs only the preconditions (the gate before any bundle is written).
    function checkPreconditions() external {
        _load();
        _checkPreconditions();
    }
}

/// @dev Runs the shared deployment check against any stack and any pair of addresses.
contract BuiltCodeHarness is PaymentLinkConfig {
    function check(string memory env, address impl, address proxy) external {
        _requireBuiltCode(_stack(env), impl, proxy);
    }
}

/// @dev Exposes the launch token list the enable batch allows.
contract LaunchTokensProbe is PaymentLinkConfig {
    function launchTokens() external pure returns (address[] memory) {
        return _launchTokens();
    }
}

/// @dev Exposes the real `cast`-over-ffi transaction reader.
contract ProvenanceProbe is PaymentLinkConfig {
    function fetch(bytes32 txHash) external returns (DeployTx memory) {
        return _fetchTx(txHash);
    }

    function requireCanonical(bytes32 blockHash, uint256 blockNumber) external {
        _requireCanonicalOnReviewedChain(blockHash, blockNumber);
    }
}

/// @dev The same reader pointed at another chain (Arbitrum One, whose block heights exceed
///      Optimism's, so the anchor height exists there with a different hash).
contract OtherChainProvenanceProbe is ProvenanceProbe {
    function _provenanceRpc() internal pure override returns (string memory) {
        return "https://arb1.arbitrum.io/rpc";
    }
}

/// @dev Attack: a custom constructor that leaves exactly the expected proxy runtime,
///      impl slot, RoleRegistry slot and Initializable state, but also seeds a Funded link with no
///      liability behind it. Runtime and slot checks cannot see it; only deployment provenance can.
contract PoisonedProxy {
    constructor(address impl, address registry, address seededSigner, address token) {
        bytes32 linkSlot = keccak256(abi.encode(seededSigner, uint256(0x72f6ddc7d992479425dc8c9c22860bd7f83946c3315c4ff3de0873cbf7571b00)));
        assembly {
            sstore(0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc, impl)
            sstore(0xa5586bb7fe6c4d1a576fc53fefe6d5915940638d338769f6905020734977f500, registry)
            sstore(0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00, 1)
            sstore(linkSlot, 0xdead) // safe
            sstore(add(linkSlot, 1), token)
            sstore(add(linkSlot, 2), 100000000) // 100 USDC
            sstore(add(linkSlot, 3), shl(16, 2)) // feeBps 0, status Funded
        }
        bytes memory runtime = type(UUPSProxy).runtimeCode;
        assembly {
            return(add(runtime, 32), mload(runtime))
        }
    }
}

/// @dev Attack shape: an ERC-1967 proxy with the genuine impl in its slot, so every slot
///      and getter check passes, plus one extra function that only a bytecode check can see.
contract ProxyWithBackdoor is UUPSProxy {
    constructor(address impl) UUPSProxy(impl, "") { }

    receive() external payable { }

    function sweep(address token, address to) external {
        IERC20(token).transfer(to, IERC20(token).balanceOf(address(this)));
    }
}

/**
 * @title PaymentLinkScriptsTest
 * @notice Runs the payment link deploy, verify and enable scripts end to end on an Optimism mainnet fork, without broadcasting
 *         anything: the prod deploy, the deploy-only verification, the bytecode check, the
 *         timelocked enable 3CP with its own simulation, the post-enable verification, the dev
 *         deploy with direct wiring to the DEV stack only, and re-runs that must change nothing.
 *         The deployer is a test key registered on the fork's EtherFiDeployer by pranking its owner.
 * @dev Needs an Optimism RPC: TEST_RPC (as in CI), falling back to the fixtures' public RPC.
 *      Run with: TEST_CHAIN=10 TEST_RPC=<optimism rpc> forge test --match-path test/payment-link/PaymentLinkScripts.t.sol
 */
contract PaymentLinkScriptsTest is Test {
    using stdJson for string;

    EtherFiDeployer internal constant DEPLOYER = EtherFiDeployer(0xFCD957b5913d607BF2222280093421B1e2Af6f30);
    address internal constant PROD_PROXY = 0x7402a988651bAF0558642647e0D7366D939d35c4;
    address internal constant PROD_IMPL = 0x4d3B98947f10c36FE495110186fF854aB0F5593f;
    address internal constant DEV_PROXY = 0x3753EB90B48028e64f4F042E08358b00E9B11822;
    address internal constant DEV_IMPL = 0x7ead558E8e8918590414d2B8E4A02E18716d45d8;
    address internal constant PROD_SAFE = 0xA6cf33124cb342D1c604cAC87986B965F428AAC4;
    address internal constant USDC = 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85;
    address internal constant EURC = 0xDCB612005417Dc906fF72c87DF732e5a90D49e11;
    address internal constant USDT0 = 0x01bFF41798a0BcF287b996046Ca68b395DbC1071;
    address internal constant ZCHF = 0xD4dD9e2F021BB459D5A5f6c24C12fE09c5D45553;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    /// @dev A real EtherFiDeployer.deploy tx on Optimism (wspyx price feeds, recorded in
    ///      broadcast/DeployWspyxPaxgProdFeeds.s.sol) and its finalized, canonical block.
    bytes32 internal constant REAL_DEPLOY_TX = 0x4c0685a2f0eca4c8da73e2de9fac18691be90cd7a1bf543aaa7fd1b19a3b8bfe;
    bytes32 internal constant REAL_BLOCK_HASH = 0xb9728515776b3827d7efa7c94e25c8dc253ad759057889ad5a488cac6dc509cb;
    uint256 internal constant REAL_BLOCK_NUMBER = 155_269_969;
    /// @dev The Optimism block just before the dev deployment at the current dev salts, which
    ///      landed in block 159_704_052. The dev deploy tests fork here so they deploy THIS build
    ///      fresh, whatever build is live at the pinned dev addresses. Every launch token but wANTx
    ///      is on the dev CashModule's withdraw-asset list at this block, and `_fork` lists wANTx
    ///      there; the earlier dev module, at other salts and addresses, already exists here and is
    ///      untouched.
    uint256 internal constant BEFORE_DEV_DEPLOY_BLOCK = 159_704_051;
    /// @dev The Optimism block just before the prod deployment, whose implementation landed in block
    ///      159_753_943. The prod tests fork here so they deploy and enable THIS build fresh rather
    ///      than meet the live deployment at the pinned addresses. Every launch token, wANTx included
    ///      (listed in block 159_731_794), is on the prod CashModule's withdraw-asset list here.
    uint256 internal constant BEFORE_PROD_DEPLOY_BLOCK = 159_753_942;
    address internal constant WANTX = 0xabec6AeAb037b77c09a2a99264F9C81a35B02649;
    bytes32 internal constant EIP1967_IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant UPGRADEABLE_PROXY_STORAGE_SLOT = 0xa5586bb7fe6c4d1a576fc53fefe6d5915940638d338769f6905020734977f500;
    bytes32 internal constant INITIALIZABLE_STORAGE_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    /// @dev The calldata the deploy script sent to `EtherFiDeployer.deploy` for the prod proxy.
    bytes internal proxyDeployCall;

    address internal deployerAddr;
    uint256 internal deployerPk;

    EtherFiDataProvider internal prodDataProvider;
    ICashModule internal prodCashModule;
    RoleRegistry internal prodRoleRegistry;
    EtherFiDataProvider internal devDataProvider;
    ICashModule internal devCashModule;
    RoleRegistry internal devRoleRegistry;

    function setUp() public {
        _fork(BEFORE_PROD_DEPLOY_BLOCK);
    }

    /// @dev Forks Optimism at `blockNumber` (the latest block when zero) and registers the test
    ///      deployer on the EtherFiDeployer there. At `BEFORE_DEV_DEPLOY_BLOCK` it also lists wANTx
    ///      on the dev CashModule's withdraw-asset list, which a launch token must be on.
    function _fork(uint256 blockNumber) internal {
        string memory rpc = vm.envOr("TEST_RPC", string("https://mainnet.optimism.io"));
        if (blockNumber == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, blockNumber);
        require(block.chainid == 10, "PaymentLinkScriptsTest needs an Optimism RPC");

        (deployerAddr, deployerPk) = makeAddrAndKey("paymentLinkTestDeployer");
        address[] memory deployers = new address[](1);
        deployers[0] = deployerAddr;
        bool[] memory yes = new bool[](1);
        yes[0] = true;
        vm.prank(DEPLOYER.owner());
        DEPLOYER.configureDeployers(deployers, yes);

        string memory prod = vm.readFile(string.concat(vm.projectRoot(), "/deployments/mainnet/10/deployments.json"));
        prodDataProvider = EtherFiDataProvider(prod.readAddress(".addresses.EtherFiDataProvider"));
        prodCashModule = ICashModule(prod.readAddress(".addresses.CashModule"));
        prodRoleRegistry = RoleRegistry(prod.readAddress(".addresses.RoleRegistry"));
        string memory dev = vm.readFile(string.concat(vm.projectRoot(), "/deployments/dev/10/deployments.json"));
        devDataProvider = EtherFiDataProvider(dev.readAddress(".addresses.EtherFiDataProvider"));
        devCashModule = ICashModule(dev.readAddress(".addresses.CashModule"));
        devRoleRegistry = RoleRegistry(dev.readAddress(".addresses.RoleRegistry"));

        if (blockNumber == BEFORE_DEV_DEPLOY_BLOCK) {
            address[] memory assets = new address[](1);
            assets[0] = WANTX;
            vm.prank(devRoleRegistry.roleHolders(devRoleRegistry.ADMIN_ROLE())[0]);
            devCashModule.configureWithdrawAssets(assets, yes);
        }
    }

    function test_pinnedAddresses_matchSaltsAndDeployer() public view {
        assertEq(CREATE3.predictDeterministicAddress(keccak256("Prod.PaymentLink.PaymentLinkModuleProxy"), address(DEPLOYER)), PROD_PROXY);
        assertEq(CREATE3.predictDeterministicAddress(keccak256("Prod.PaymentLink.PaymentLinkModuleImpl"), address(DEPLOYER)), PROD_IMPL);
        assertEq(CREATE3.predictDeterministicAddress(keccak256("Dev.PaymentLink.PaymentLinkModuleProxy.V2"), address(DEPLOYER)), DEV_PROXY);
        assertEq(CREATE3.predictDeterministicAddress(keccak256("Dev.PaymentLink.PaymentLinkModuleImpl.V2"), address(DEPLOYER)), DEV_IMPL);
        assertEq(DEPLOYER.getDeterministicAddress(keccak256("Prod.PaymentLink.PaymentLinkModuleProxy")), PROD_PROXY);
        assertEq(DEPLOYER.getDeterministicAddress(keccak256("Dev.PaymentLink.PaymentLinkModuleProxy.V2")), DEV_PROXY);
    }

    function test_prod_deployVerifyEnable3CP_endToEnd() public {
        // 1. Deploy (unprivileged CREATE3 only on prod).
        _deployProd();
        assertGt(PROD_PROXY.code.length, 0);
        assertEq(address(uint160(uint256(vm.load(PROD_PROXY, EIP1967_IMPL_SLOT)))), PROD_IMPL);
        assertFalse(prodDataProvider.isWhitelistedModule(PROD_PROXY), "prod deploy must not wire anything");
        (uint16 feeBps, address feeReceiver) = PaymentLinkModule(PROD_PROXY).getFee();
        assertEq(feeBps, 0);
        assertEq(feeReceiver, address(0));

        // 2. Verification between deploy and the 3CP, plus the bytecode proof.
        new VerifyHarness("mainnet", true).run();
        new BytecodeHarness("mainnet").run();

        // 3. The enable 3CP: writes both bundles and simulates schedule -> 8h -> execute.
        //    The simulation pauses the module as the Safe. A module built from this source checks
        //    PAUSE_ADMIN, which the registry at this fork block predates, so apply that upgrade first.
        _upgradeProdRoleRegistryPauseRoles();
        Enable3CPHarness gen = _new3CP();
        gen.run();
        _assertBundle(gen.step1Path(), bytes4(keccak256("scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)")));
        _assertBundle(gen.step2Path(), bytes4(keccak256("executeBatch(address[],uint256[],bytes[],bytes32,bytes32)")));

        // 4. The simulated end state passes the full verification.
        new VerifyHarness("mainnet", false).run();
        assertTrue(prodDataProvider.isWhitelistedModule(PROD_PROXY));
        assertFalse(prodDataProvider.isDefaultModule(PROD_PROXY));
        (feeBps, feeReceiver) = PaymentLinkModule(PROD_PROXY).getFee();
        assertEq(feeBps, 0);
        assertEq(feeReceiver, address(0));

        // 5. Re-running is refused: mainnet never reuses code at the pinned addresses,
        //    and the 3CP refuses to rebuild an applied bundle.
        DeployHarness redeploy = new DeployHarness("mainnet", deployerPk);
        vm.expectRevert(bytes("mainnet: code already exists at the pinned impl address - refusing to reuse it"));
        redeploy.run();
        Enable3CPHarness again = _new3CP();
        vm.expectRevert(bytes("module already whitelisted - enable already done?"));
        again.run();

        vm.removeFile(gen.step1Path());
        vm.removeFile(gen.step2Path());
    }

    function test_dev_deployWiresDevStackOnly_andIsIdempotent() public {
        _fork(BEFORE_DEV_DEPLOY_BLOCK);
        assertEq(DEV_IMPL.code.length, 0, "fork must predate the dev deployment");
        assertEq(DEV_PROXY.code.length, 0, "fork must predate the dev deployment");
        // The dev broadcaster holds every role on the dev RoleRegistry; mirror that for the test key.
        vm.startPrank(devRoleRegistry.owner());
        devRoleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), deployerAddr);
        vm.stopPrank();

        new DeployHarness("dev", deployerPk).run();

        assertTrue(devDataProvider.isWhitelistedModule(DEV_PROXY));
        assertFalse(devDataProvider.isDefaultModule(DEV_PROXY));
        (uint16 feeBps, address feeReceiver) = PaymentLinkModule(DEV_PROXY).getFee();
        assertEq(feeBps, 0);
        assertEq(feeReceiver, address(0));
        assertEq(address(PaymentLinkModule(DEV_PROXY).cashModule()), address(devCashModule));
        assertTrue(PaymentLinkModule(DEV_PROXY).isTokenAllowed(USDC), "dev deploy allows USDC");
        assertTrue(PaymentLinkModule(DEV_PROXY).isTokenAllowed(EURC), "dev deploy allows EURC");
        assertTrue(PaymentLinkModule(DEV_PROXY).isTokenAllowed(USDT0), "dev deploy allows USDT0");
        assertTrue(PaymentLinkModule(DEV_PROXY).isTokenAllowed(ZCHF), "dev deploy allows ZCHF");
        assertTrue(PaymentLinkModule(DEV_PROXY).isTokenAllowed(WETH), "dev deploy allows WETH");

        // Production cannot see the dev instance.
        assertFalse(prodDataProvider.isWhitelistedModule(DEV_PROXY));
        address[] memory prodRequesters = prodCashModule.getWhitelistedModulesCanRequestWithdraw();
        for (uint256 i = 0; i < prodRequesters.length; i++) {
            assertTrue(prodRequesters[i] != DEV_PROXY, "dev module on the prod CashModule requester list");
        }

        // The verifier passes (including its own prod-isolation checks) and the bytecode matches.
        new VerifyHarness("dev", false).run();
        new BytecodeHarness("dev").run();

        // A re-run deploys nothing and re-wires nothing.
        vm.recordLogs();
        new DeployHarness("dev", deployerPk).run();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _assertNoDeploys(logs);
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != DEV_PROXY && logs[i].emitter != address(devDataProvider), "re-run emitted state changes");
        }

        // A dev module that an earlier run gave a fee: a re-run turns it off.
        vm.prank(deployerAddr);
        PaymentLinkModule(DEV_PROXY).setFee(30, deployerAddr);
        new DeployHarness("dev", deployerPk).run();
        (feeBps, feeReceiver) = PaymentLinkModule(DEV_PROXY).getFee();
        assertEq(feeBps, 0);
        assertEq(feeReceiver, address(0));
        new VerifyHarness("dev", false).run();
    }

    function test_verify_detectsHijackedProxy() public {
        _deployProd();
        VerifyHarness verifier = new VerifyHarness("mainnet", true);
        verifier.run();

        uint256 snap = vm.snapshotState();
        vm.store(PROD_PROXY, EIP1967_IMPL_SLOT, bytes32(uint256(uint160(makeAddr("evilImpl")))));
        vm.expectRevert(bytes("impl address mismatch - possible hijack"));
        verifier.run();
        vm.revertToState(snap);

        vm.store(PROD_PROXY, UPGRADEABLE_PROXY_STORAGE_SLOT, bytes32(uint256(uint160(makeAddr("evilRegistry")))));
        vm.expectRevert(bytes("roleRegistry mismatch - possible hijack"));
        verifier.run();
    }

    function test_deploy_mainnetRefusesExistingCodeAtPinnedAddresses() public {
        // Code at the impl address only (for example an earlier deploy from other code).
        uint256 snap = vm.snapshotState();
        vm.etch(PROD_IMPL, hex"00");
        DeployHarness script = new DeployHarness("mainnet", deployerPk);
        vm.expectRevert(bytes("mainnet: code already exists at the pinned impl address - refusing to reuse it"));
        script.run();
        vm.revertToState(snap);

        // Code at the proxy address only.
        vm.etch(PROD_PROXY, hex"00");
        script = new DeployHarness("mainnet", deployerPk);
        vm.expectRevert(bytes("mainnet: code already exists at the pinned proxy address - refusing to reuse it"));
        script.run();
    }

    /// @dev A proxy that keeps the right slots and getters but adds a function must not
    ///      get an enable bundle.
    function test_enable3CP_rejectsProxyWhoseCodeDiffers() public {
        _deployProd();
        Enable3CPHarness gen = _new3CP();
        gen.checkPreconditions(); // control: the genuine proxy passes

        vm.etch(PROD_PROXY, address(new ProxyWithBackdoor(PROD_IMPL)).code);
        // The swap is invisible to the slot and getter checks...
        assertEq(address(uint160(uint256(vm.load(PROD_PROXY, EIP1967_IMPL_SLOT)))), PROD_IMPL);
        assertEq(address(uint160(uint256(vm.load(PROD_PROXY, UPGRADEABLE_PROXY_STORAGE_SLOT)))), address(prodRoleRegistry));
        assertEq(address(PaymentLinkModule(PROD_PROXY).cashModule()), address(prodCashModule));
        (uint16 feeBps, address feeReceiver) = PaymentLinkModule(PROD_PROXY).getFee();
        assertEq(feeBps, 0);
        assertEq(feeReceiver, address(0));

        // ...but not to the exact proxy bytecode comparison.
        gen = _new3CP();
        vm.expectRevert();
        gen.checkPreconditions();

        // The standalone bytecode verifier rejects it the same way.
        BytecodeHarness verifier = new BytecodeHarness("mainnet");
        vm.expectRevert();
        verifier.run();
    }

    /// @dev The right runtime code is not enough; a proxy that never ran its initializer
    ///      (or an impl whose initializers are not locked) could be initialized by anyone later.
    function test_enable3CP_rejectsUninitialisedProxyOrUnlockedImpl() public {
        _deployProd();
        Enable3CPHarness gen = _new3CP();
        gen.checkPreconditions(); // control

        uint256 snap = vm.snapshotState();
        vm.store(PROD_PROXY, INITIALIZABLE_STORAGE_SLOT, bytes32(0));
        gen = _new3CP();
        vm.expectRevert(bytes("proxy not initialised exactly once"));
        gen.checkPreconditions();
        vm.revertToState(snap);

        // Version 1 but flagged mid-initialization is rejected too (the whole slot is compared).
        vm.store(PROD_PROXY, INITIALIZABLE_STORAGE_SLOT, bytes32(uint256(1) | (uint256(1) << 64)));
        gen = _new3CP();
        vm.expectRevert(bytes("proxy not initialised exactly once"));
        gen.checkPreconditions();
        vm.revertToState(snap);

        vm.store(PROD_IMPL, INITIALIZABLE_STORAGE_SLOT, bytes32(0));
        gen = _new3CP();
        vm.expectRevert(bytes("impl initializers not disabled"));
        gen.checkPreconditions();
    }

    /// @dev An impl built against another stack must fail the prod check by its
    ///      immutables, whatever the embedded-address code comparison would conclude.
    function test_builtCode_rejectsImplBoundToAnotherStack() public {
        _fork(BEFORE_DEV_DEPLOY_BLOCK);
        vm.startPrank(devRoleRegistry.owner());
        devRoleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), deployerAddr);
        vm.stopPrank();
        new DeployHarness("dev", deployerPk).run();

        BuiltCodeHarness checker = new BuiltCodeHarness();
        checker.check("dev", DEV_IMPL, DEV_PROXY); // control: right stack

        vm.expectRevert(bytes("PaymentLinkModule impl: etherFiDataProvider immutable is not this stack's"));
        checker.check("mainnet", DEV_IMPL, DEV_PROXY);
    }

    /// @dev A dev re-run reuses the code at the pinned addresses, so it must refuse an implementation
    ///      that is not this build (for example one deployed from an earlier version of the module).
    function test_dev_deployRefusesExistingImplFromAnotherBuild() public {
        _fork(BEFORE_DEV_DEPLOY_BLOCK);
        vm.startPrank(devRoleRegistry.owner());
        devRoleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), deployerAddr);
        vm.stopPrank();
        new DeployHarness("dev", deployerPk).run();

        // Change one byte of the trailing compiler-version metadata: the code still runs the same,
        // but it is no longer byte-for-byte this build.
        bytes memory code = DEV_IMPL.code;
        code[code.length - 3] = bytes1(uint8(code[code.length - 3]) ^ 0x01);
        vm.etch(DEV_IMPL, code);

        DeployHarness rerun = new DeployHarness("dev", deployerPk);
        vm.expectRevert(bytes("PaymentLinkModuleImpl: bytecode differs from the local build with every __self rebound to the impl"));
        rerun.run();
    }

    /// @dev Allowing a launch token CashModule cannot withdraw would make every request in it
    ///      revert, so the enable bundle is refused unless all of them are on that list.
    function test_enable3CP_requiresLaunchTokensOnCashModuleWithdrawList() public {
        _deployProd();
        _new3CP().checkPreconditions(); // control: every launch token is on the live list

        address[] memory listed = prodCashModule.getWhitelistedWithdrawAssets();
        address[] memory withoutUsdt0 = new address[](listed.length);
        uint256 n;
        for (uint256 i = 0; i < listed.length; i++) {
            if (listed[i] != USDT0) withoutUsdt0[n++] = listed[i];
        }
        assertEq(n, listed.length - 1, "USDT0 is on the live withdraw-asset list");
        assembly {
            mstore(withoutUsdt0, n)
        }
        vm.mockCall(address(prodCashModule), abi.encodeWithSelector(ICashModule.getWhitelistedWithdrawAssets.selector), abi.encode(withoutUsdt0));

        Enable3CPHarness gen = _new3CP();
        vm.expectRevert(bytes(string.concat("launch token not on CashModule's withdraw-asset list: ", vm.toString(USDT0))));
        gen.checkPreconditions();
    }

    function test_enable3CP_refusesWithoutDeployment() public {
        Enable3CPHarness gen = _new3CP();
        vm.expectRevert(bytes("PaymentLinkModule proxy has no code - deploy it first"));
        gen.run();
    }

    function test_deploy_refusesUnregisteredDeployer() public {
        (, uint256 strangerPk) = makeAddrAndKey("notADeployer");
        DeployHarness script = new DeployHarness("mainnet", strangerPk);
        vm.expectRevert(bytes("broadcaster is not an EtherFiDeployer deployer"));
        script.run();
    }

    // ---- deployment provenance ----

    function test_enable3CP_rejectsDeployTxThatIsNotTheExpectedCall() public {
        _deployProd();
        _new3CP().checkPreconditions(); // control: the call the deploy script actually sent

        Enable3CPHarness gen = new Enable3CPHarness(address(0), "", false, REAL_BLOCK_HASH, REAL_BLOCK_NUMBER);
        vm.expectRevert(bytes("proxy deploy tx hash not provided (set PAYMENT_LINK_PROXY_DEPLOY_TX)"));
        gen.checkPreconditions();

        gen = new Enable3CPHarness(address(DEPLOYER), proxyDeployCall, false, REAL_BLOCK_HASH, REAL_BLOCK_NUMBER);
        vm.expectRevert(bytes("proxy deploy tx did not succeed"));
        gen.checkPreconditions();

        gen = new Enable3CPHarness(makeAddr("someBatcher"), proxyDeployCall, true, REAL_BLOCK_HASH, REAL_BLOCK_NUMBER);
        vm.expectRevert(bytes("proxy deploy tx was not a direct call to the EtherFiDeployer"));
        gen.checkPreconditions();

        bytes memory otherInit = abi.encodeCall(PaymentLinkModule.initialize, (address(prodRoleRegistry), 30, PROD_SAFE));
        bytes memory otherCall = abi.encodeCall(EtherFiDeployer.deploy, (keccak256("Prod.PaymentLink.PaymentLinkModuleProxy"), abi.encodePacked(type(UUPSProxy).creationCode, abi.encode(PROD_IMPL, otherInit))));
        gen = new Enable3CPHarness(address(DEPLOYER), otherCall, true, REAL_BLOCK_HASH, REAL_BLOCK_NUMBER);
        vm.expectRevert(bytes("proxy deploy tx is not the expected EtherFiDeployer.deploy call - proxy storage unverified"));
        gen.checkPreconditions();

        // The exact expected call, but in a block that is not this chain's
        // canonical block at that height (another chain, a fork or a reorged-out branch).
        gen = new Enable3CPHarness(address(DEPLOYER), proxyDeployCall, true, keccak256("a block on another branch"), REAL_BLOCK_NUMBER);
        vm.expectRevert(bytes("proxy deploy tx's block is not canonical on the chain under review"));
        gen.checkPreconditions();
    }

    /// @dev The deploy tx's block must be this chain's canonical,
    ///      finalized block at its height, older than the reviewed state, and the provenance RPC
    ///      must follow the chain under review. Forks the latest block: a block a few blocks back is
    ///      unfinalized only near the live head, which the finality check reads.
    function test_provenance_requiresCanonicalFinalizedAncestorBlock() public {
        _fork(0);
        ProvenanceProbe probe = new ProvenanceProbe();
        probe.requireCanonical(REAL_BLOCK_HASH, REAL_BLOCK_NUMBER); // control

        // Known only on another branch (or chain) at that height.
        vm.expectRevert(bytes("proxy deploy tx's block is not canonical on the chain under review"));
        probe.requireCanonical(keccak256("reorged-out block"), REAL_BLOCK_NUMBER);

        // Not an ancestor of the state under review.
        vm.expectRevert(bytes("proxy deploy tx's block is not before the state under review"));
        probe.requireCanonical(REAL_BLOCK_HASH, block.number + 10);

        // Canonical but too recent to be final.
        uint256 recent = block.number - 3;
        bytes32 recentHash = blockhash(recent);
        vm.expectRevert(bytes("proxy deploy tx's block is not finalized yet"));
        probe.requireCanonical(recentHash, recent);

        // Provenance read from another chain.
        OtherChainProvenanceProbe other = new OtherChainProvenanceProbe();
        vm.expectRevert(bytes("provenance RPC does not follow the chain under review"));
        other.requireCanonical(REAL_BLOCK_HASH, REAL_BLOCK_NUMBER);
    }

    /// @dev The right runtime, slots and Initializable state with a seeded
    ///      Funded link passes every runtime check; the provenance check rejects it.
    function test_enable3CP_rejectsPoisonedConstructorState() public {
        address attacker = makeAddr("seededLinkSigner");
        deployCodeTo("PaymentLinkModule.sol:PaymentLinkModule", abi.encode(address(prodDataProvider), address(prodCashModule)), PROD_IMPL);
        bytes memory poisonedArgs = abi.encode(PROD_IMPL, address(prodRoleRegistry), attacker, USDC);
        deployCodeTo("PaymentLinkScripts.t.sol:PoisonedProxy", poisonedArgs, PROD_PROXY);

        // Invisible to the runtime, slot and initialisation checks...
        new BuiltCodeHarness().check("mainnet", PROD_IMPL, PROD_PROXY);
        assertEq(uint8(PaymentLinkModule(PROD_PROXY).getLink(attacker).status), 2, "seeded link is Funded");
        assertEq(PaymentLinkModule(PROD_PROXY).getLiabilities(USDC), 0, "with no liability behind it");

        // ...but its deploy tx is not the expected call, so no enable bundle is written.
        bytes memory poisonedCall = abi.encodeCall(EtherFiDeployer.deploy, (keccak256("Prod.PaymentLink.PaymentLinkModuleProxy"), abi.encodePacked(type(PoisonedProxy).creationCode, poisonedArgs)));
        Enable3CPHarness gen = new Enable3CPHarness(address(DEPLOYER), poisonedCall, true, REAL_BLOCK_HASH, REAL_BLOCK_NUMBER);
        vm.expectRevert(bytes("proxy deploy tx is not the expected EtherFiDeployer.deploy call - proxy storage unverified"));
        gen.checkPreconditions();
    }

    /// @dev An impl whose embedded `__self` copies all equal the local reference's
    ///      address would byte-match the reference under an embed-tolerant comparison.
    function test_builtCode_rejectsImplWhoseSelfIsNotItsAddress() public {
        _deployProd();
        BuiltCodeHarness checker = new BuiltCodeHarness();
        address localRef = vm.computeCreateAddress(address(checker), vm.getNonce(address(checker)));

        bytes memory code = PROD_IMPL.code;
        bytes20 from = bytes20(PROD_IMPL);
        bytes20 to = bytes20(localRef);
        uint256 patched;
        for (uint256 i = 0; i + 20 <= code.length; i++) {
            bool hit = true;
            for (uint256 j = 0; j < 20 && hit; j++) {
                hit = code[i + j] == from[j];
            }
            if (hit) {
                for (uint256 j = 0; j < 20; j++) {
                    code[i + j] = to[j];
                }
                patched++;
                i += 19;
            }
        }
        assertGt(patched, 0, "impl embeds its own address");
        vm.etch(PROD_IMPL, code);

        vm.expectRevert(bytes("PaymentLinkModuleImpl: bytecode differs from the local build with every __self rebound to the impl"));
        checker.check("mainnet", PROD_IMPL, PROD_PROXY);
    }

    /// @dev Keep every `__self` copy correct except ONE, pointed at the
    ///      local reference's address (e.g. only the copy `_checkProxy` compares against, which
    ///      would brick upgrades while `proxiableUUID` still answers). Each copy is tried alone.
    function test_builtCode_rejectsImplWithAnySingleSelfCopyRedirected() public {
        _deployProd();
        bytes memory genuine = PROD_IMPL.code;
        bytes20 self = bytes20(PROD_IMPL);
        uint256[] memory offsets = new uint256[](16);
        uint256 copies;
        for (uint256 i = 0; i + 20 <= genuine.length && copies < offsets.length; i++) {
            bool hit = true;
            for (uint256 j = 0; j < 20 && hit; j++) {
                hit = genuine[i + j] == self[j];
            }
            if (hit) {
                offsets[copies++] = i;
                i += 19;
            }
        }
        assertGt(copies, 1, "UUPS embeds __self more than once");

        for (uint256 k = 0; k < copies; k++) {
            uint256 snap = vm.snapshotState();
            BuiltCodeHarness checker = new BuiltCodeHarness();
            bytes20 localRef = bytes20(vm.computeCreateAddress(address(checker), vm.getNonce(address(checker))));
            bytes memory code = PROD_IMPL.code;
            for (uint256 j = 0; j < 20; j++) {
                code[offsets[k] + j] = localRef[j];
            }
            vm.etch(PROD_IMPL, code);
            vm.expectRevert(bytes("PaymentLinkModuleImpl: bytecode differs from the local build with every __self rebound to the impl"));
            checker.check("mainnet", PROD_IMPL, PROD_PROXY);
            vm.revertToState(snap);
        }

        // Control: the untouched deployment passes.
        new BuiltCodeHarness().check("mainnet", PROD_IMPL, PROD_PROXY);
    }

    /// @dev The real reader (`cast` over ffi) on a real EtherFiDeployer.deploy transaction on
    ///      Optimism (the wspyx price-feed deploy recorded in broadcast/DeployWspyxPaxgProdFeeds.s.sol).
    function test_provenance_readsARealDeployerTransaction() public {
        ProvenanceProbe probe = new ProvenanceProbe();
        PaymentLinkConfig.DeployTx memory t = probe.fetch(REAL_DEPLOY_TX);
        assertEq(t.to, address(DEPLOYER));
        assertTrue(t.success);
        assertEq(bytes4(t.input), EtherFiDeployer.deploy.selector);
        assertGt(t.input.length, 68);
        assertEq(t.blockHash, REAL_BLOCK_HASH);
        assertEq(t.blockNumber, REAL_BLOCK_NUMBER);

        // Its block passes the canonical and finality binding.
        probe.requireCanonical(t.blockHash, t.blockNumber);
    }

    // ---- helpers ----

    /// @dev Runs the real prod deploy and keeps the calldata it sent for the proxy, which the
    ///      3CP's provenance check is then given in place of an on-chain transaction.
    /// @dev Upgrades the forked prod RoleRegistry to this source and gives the Safe PAUSE_ADMIN,
    ///      the role that replaced UNPAUSER.
    function _upgradeProdRoleRegistryPauseRoles() internal {
        address newImpl = address(new RoleRegistry(address(prodRoleRegistry.etherFiDataProvider())));
        vm.startPrank(prodRoleRegistry.owner());
        prodRoleRegistry.upgradeToAndCall(newImpl, "");
        prodRoleRegistry.grantRole(prodRoleRegistry.PAUSE_ADMIN(), PROD_SAFE);
        vm.stopPrank();
    }

    function _deployProd() internal {
        vm.startStateDiffRecording();
        new DeployHarness("mainnet", deployerPk).run();
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        bytes32 proxySalt = keccak256("Prod.PaymentLink.PaymentLinkModuleProxy");
        delete proxyDeployCall;
        for (uint256 i = 0; i < accesses.length; i++) {
            if (accesses[i].account != address(DEPLOYER) || accesses[i].kind != VmSafe.AccountAccessKind.Call) continue;
            bytes memory data = accesses[i].data;
            if (data.length < 36 || bytes4(data) != EtherFiDeployer.deploy.selector) continue;
            bytes32 salt;
            assembly {
                salt := mload(add(data, 36))
            }
            if (salt == proxySalt) proxyDeployCall = data;
        }
        require(proxyDeployCall.length > 0, "prod proxy deploy call not captured");
    }

    /// @dev A 3CP generator that sees the captured deploy call as a successful tx in a real,
    ///      finalized, canonical Optimism block (the block itself is borrowed from a real deploy).
    function _new3CP() internal returns (Enable3CPHarness) {
        return new Enable3CPHarness(address(DEPLOYER), proxyDeployCall, true, REAL_BLOCK_HASH, REAL_BLOCK_NUMBER);
    }

    /// @dev A bundle is one Safe transaction to the operating timelock carrying the enable batch.
    function _assertBundle(string memory path, bytes4 selector) internal {
        string memory json = vm.readFile(path);
        assertEq(json.readAddress(".safeAddress"), PROD_SAFE);
        assertEq(json.readString(".chainId"), "10");
        assertEq(json.readAddress(".transactions[0].to"), 0x9AEb8eaa982084219d1A938D8F7B5040a1d47849);
        assertFalse(vm.keyExistsJson(json, ".transactions[1]"), "bundle must hold exactly one transaction");

        bytes memory data = json.readBytes(".transactions[0].data");
        assertEq(bytes4(data), selector);
        bytes memory args = new bytes(data.length - 4);
        for (uint256 i = 0; i < args.length; i++) {
            args[i] = data[i + 4];
        }
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) = abi.decode(args, (address[], uint256[], bytes[]));
        address[] memory tokens = new LaunchTokensProbe().launchTokens();
        assertEq(tokens.length, 119, "launch token count");
        assertEq(tokens[0], USDC);
        assertEq(tokens[1], EURC);
        assertEq(tokens[2], USDT0);
        assertEq(tokens[3], ZCHF);
        assertEq(tokens[4], WETH);
        for (uint256 i = 0; i < tokens.length; i++) {
            for (uint256 j = i + 1; j < tokens.length; j++) {
                assertTrue(tokens[i] != tokens[j], "duplicate launch token");
            }
        }
        assertEq(targets.length, 2 + tokens.length);
        assertEq(values.length, targets.length);
        assertEq(payloads.length, targets.length);
        assertEq(targets[0], address(prodDataProvider));
        assertEq(targets[1], address(prodCashModule));
        for (uint256 i = 2; i < targets.length; i++) {
            assertEq(targets[i], PROD_PROXY);
        }
        for (uint256 i = 0; i < values.length; i++) {
            assertEq(values[i], 0);
        }
        address[] memory modules = new address[](1);
        modules[0] = PROD_PROXY;
        bool[] memory enable = new bool[](1);
        enable[0] = true;
        assertEq(payloads[0], abi.encodeCall(EtherFiDataProvider.configureModules, (modules, enable)));
        assertEq(payloads[1], abi.encodeCall(ICashModule.configureModulesCanRequestWithdraw, (modules, enable)));
        for (uint256 i = 0; i < tokens.length; i++) {
            assertEq(payloads[2 + i], abi.encodeCall(PaymentLinkModule.setTokenAllowed, (tokens[i], true)));
        }
    }

    function _assertNoDeploys(Vm.Log[] memory logs) internal pure {
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != address(DEPLOYER), "re-run deployed a contract");
        }
    }
}

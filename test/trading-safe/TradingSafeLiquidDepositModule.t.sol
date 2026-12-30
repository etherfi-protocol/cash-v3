// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { ILayerZeroTeller } from "../../src/interfaces/ILayerZeroTeller.sol";
import { ITradingSafeLiquidDepositModule } from "../../src/interfaces/ITradingSafeLiquidDepositModule.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafeErrors } from "../../src/safe/EtherFiSafeErrors.sol";
import { TradingSafe } from "../../src/trading-safe/TradingSafe.sol";
import { TradingSafeFactory } from "../../src/trading-safe/TradingSafeFactory.sol";
import { TradingSafeLiquidDepositModule } from "../../src/trading-safe/TradingSafeLiquidDepositModule.sol";
import { TradingSafeTestBase } from "./TradingSafeTestBase.t.sol";
import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";

/// @dev Minimal stand-in for the Liquid BTC Veda BoringVault: the ERC20 share token that is also
///      the approved spender that pulls the deposit asset. Only the configured teller may `enter`.
contract MockBoringVault is ERC20 {
    address public teller;

    constructor() ERC20("Liquid BTC", "LBTC") { }

    function decimals() public pure override returns (uint8) {
        return 8;
    }

    function setTeller(address _teller) external {
        teller = _teller;
    }

    /// @dev Pulls `pull` of `asset` from `from` (the safe, which approved this vault) and mints
    ///      `shares` to `to`. Splitting the pulled amount from the minted shares lets tests model a
    ///      teller that debits less than requested.
    function enter(address from, address asset, uint256 pull, address to, uint256 shares) external {
        require(msg.sender == teller, "only teller");
        MockERC20(asset).transferFrom(from, address(this), pull);
        _mint(to, shares);
    }
}

/// @dev Configurable Veda-style teller over `MockBoringVault`. Mirrors the parts the module reads:
///      `vault()`, `assetData().allowDeposits`, `shareLockPeriod()`, and a 3-arg `deposit`.
contract MockLiquidTeller {
    MockBoringVault public immutable vaultToken;
    bool public allowDeposits = true;
    uint64 public lockPeriod;

    // Mint rate as a 1e18 fraction of the deposited amount (default 1:1).
    uint256 public rate = 1e18;
    // When set, the teller pulls this much of the deposit asset instead of the full amount.
    uint256 public pullOverride;
    bool public usePullOverride;
    // When true, the teller skips its own minimum-mint check so the module's guard can be exercised.
    bool public skipMinCheck;

    constructor(MockBoringVault _vault) {
        vaultToken = _vault;
    }

    function setAllowDeposits(bool v) external {
        allowDeposits = v;
    }

    function setLockPeriod(uint64 v) external {
        lockPeriod = v;
    }

    function setRate(uint256 v) external {
        rate = v;
    }

    function setPullOverride(uint256 v) external {
        pullOverride = v;
        usePullOverride = true;
    }

    function setSkipMinCheck(bool v) external {
        skipMinCheck = v;
    }

    function vault() external view returns (address) {
        return address(vaultToken);
    }

    function assetData(ERC20) external view returns (ILayerZeroTeller.Asset memory) {
        return ILayerZeroTeller.Asset({ allowDeposits: allowDeposits, allowWithdraws: true, sharePremium: 0 });
    }

    function shareLockPeriod() external view returns (uint64) {
        return lockPeriod;
    }

    function deposit(ERC20 depositAsset, uint256 depositAmount, uint256 minimumMint) external returns (uint256 shares) {
        shares = (depositAmount * rate) / 1e18;
        if (!skipMinCheck) require(shares >= minimumMint, "min");
        uint256 pull = usePullOverride ? pullOverride : depositAmount;
        vaultToken.enter(msg.sender, address(depositAsset), pull, msg.sender, shares);
    }
}

contract TradingSafeLiquidDepositModuleTest is TradingSafeTestBase {
    using MessageHashUtils for bytes32;

    TradingSafeFactory internal factory;
    TradingSafeLiquidDepositModule internal module;
    TradingSafe internal safe;

    MockERC20 internal wbtc;
    MockBoringVault internal liquidBtc;
    MockLiquidTeller internal teller;

    address internal safeAddr;
    address internal topUp; // factory-resolved TopUp (== sourceSafe here)
    address internal relayer = makeAddr("relayer");
    address internal pauser = makeAddr("pauser");
    address internal unpauser = makeAddr("unpauser");
    address internal sourceSafe = makeAddr("sourceSafe");

    address internal owner1;
    uint256 internal owner1Pk;
    address internal owner2;
    uint256 internal owner2Pk;

    uint256 internal constant DEADLINE = type(uint256).max;
    uint256 internal constant WBTC_UNIT = 1e8;

    function setUp() public {
        (owner1, owner1Pk) = makeAddrAndKey("owner1");
        (owner2, owner2Pk) = makeAddrAndKey("owner2");

        _setupCore();

        vm.startPrank(owner);
        factory = _deployFactory();
        _initDataProvider(address(factory));

        roleRegistry.grantRole(factory.TRADING_SAFE_FACTORY_ADMIN_ROLE(), owner);
        roleRegistry.grantRole(roleRegistry.ADMIN_TIMELOCK_ROLE(), owner);
        roleRegistry.grantRole(roleRegistry.TIMED_PAUSER(), pauser);
        roleRegistry.grantRole(roleRegistry.PAUSE_ADMIN(), unpauser);

        wbtc = new MockERC20("Wrapped BTC", "WBTC", 8);
        liquidBtc = new MockBoringVault();
        teller = new MockLiquidTeller(liquidBtc);
        liquidBtc.setTeller(address(teller));

        module = TradingSafeLiquidDepositModule(address(new UUPSProxy(address(new TradingSafeLiquidDepositModule(address(dataProvider))), abi.encodeCall(TradingSafeLiquidDepositModule.initialize, (address(roleRegistry), _single(address(liquidBtc)), _single(address(teller)))))));
        roleRegistry.grantRole(module.TRADING_SAFE_LIQUID_DEPOSIT_MODULE_ADMIN(), owner);

        // Register as a DEFAULT module so it is enabled on every TradingSafe automatically.
        address[] memory mods = new address[](1);
        mods[0] = address(module);
        bool[] memory flags = new bool[](1);
        flags[0] = true;
        dataProvider.configureDefaultModules(mods, flags);

        address[] memory initialOwners = new address[](2);
        initialOwners[0] = owner1;
        initialOwners[1] = owner2;
        safe = _deployTradingSafe(factory, sourceSafe, initialOwners, 2);
        safeAddr = address(safe);
        vm.stopPrank();

        topUp = factory.getTopUpAddress(safeAddr);
    }

    // ---- Initializer validation ----

    function test_initialize_revertsOnZeroConfig() public {
        address impl = address(new TradingSafeLiquidDepositModule(address(dataProvider)));
        bytes memory initData = abi.encodeCall(TradingSafeLiquidDepositModule.initialize, (address(roleRegistry), _single(address(0)), _single(address(teller))));
        vm.expectRevert(ITradingSafeLiquidDepositModule.InvalidConfiguration.selector);
        new UUPSProxy(impl, initData);
    }

    function test_initialize_revertsIfTellerVaultMismatch() public {
        MockBoringVault otherVault = new MockBoringVault();
        address impl = address(new TradingSafeLiquidDepositModule(address(dataProvider)));
        bytes memory initData = abi.encodeCall(TradingSafeLiquidDepositModule.initialize, (address(roleRegistry), _single(address(otherVault)), _single(address(teller))));
        vm.expectRevert(ITradingSafeLiquidDepositModule.InvalidConfiguration.selector);
        new UUPSProxy(impl, initData);
    }

    function test_initialize_revertsIfConfigArrayLengthsMismatch() public {
        address impl = address(new TradingSafeLiquidDepositModule(address(dataProvider)));
        bytes memory initData = abi.encodeCall(TradingSafeLiquidDepositModule.initialize, (address(roleRegistry), _single(address(liquidBtc)), new address[](0)));
        vm.expectRevert(ITradingSafeLiquidDepositModule.ConfigArrayLengthMismatch.selector);
        new UUPSProxy(impl, initData);
    }

    // ---- Route configuration ----

    function test_routeAdmin_addsFutureVaultAndDepositsDifferentAsset() public {
        MockERC20 otherAsset = new MockERC20("Other Asset", "OTHER", 6);
        MockBoringVault otherLiquidAsset = new MockBoringVault();
        MockLiquidTeller otherTeller = new MockLiquidTeller(otherLiquidAsset);
        otherLiquidAsset.setTeller(address(otherTeller));

        vm.prank(owner);
        module.addLiquidAssets(_single(address(otherLiquidAsset)), _single(address(otherTeller)));
        assertEq(address(module.liquidAssetToTeller(address(otherLiquidAsset))), address(otherTeller), "future route configured");

        uint256 amount = 25e6;
        otherAsset.mint(safeAddr, amount);
        ITradingSafeLiquidDepositModule.DepositRequest memory request = _request(safeAddr, address(otherAsset), address(otherLiquidAsset), amount, amount, DEADLINE);
        (address[] memory signers, bytes[] memory sigs) = _signRequestFor(address(module), request);

        vm.prank(relayer);
        module.depositToTopUp(request, signers, sigs);

        assertEq(otherAsset.balanceOf(safeAddr), 0, "new input deposited");
        assertEq(otherLiquidAsset.balanceOf(topUp), amount, "new vault shares forwarded");
    }

    function test_routeAdmin_removesVault() public {
        vm.prank(owner);
        module.removeLiquidAssets(_single(address(liquidBtc)));
        assertEq(address(module.liquidAssetToTeller(address(liquidBtc))), address(0), "route removed");

        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.UnsupportedLiquidAsset.selector);
        _deposit(WBTC_UNIT, WBTC_UNIT, DEADLINE, signers, sigs);
    }

    function test_routeAdmin_revertsForUnauthorizedCaller() public {
        vm.prank(makeAddr("random"));
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.addLiquidAssets(_single(address(liquidBtc)), _single(address(teller)));

        vm.prank(makeAddr("random"));
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        module.removeLiquidAssets(_single(address(liquidBtc)));
    }

    /// Adding a route needs the operating timelock; the route admin role can only remove routes.
    function test_routeAdmin_moduleAdminCanRemoveButNotAdd() public {
        address routeAdmin = makeAddr("routeAdmin");
        bytes32 moduleAdminRole = module.TRADING_SAFE_LIQUID_DEPOSIT_MODULE_ADMIN();
        vm.prank(owner);
        roleRegistry.grantRole(moduleAdminRole, routeAdmin);

        vm.prank(routeAdmin);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.addLiquidAssets(_single(address(liquidBtc)), _single(address(teller)));

        vm.prank(routeAdmin);
        module.removeLiquidAssets(_single(address(liquidBtc)));
        assertEq(address(module.liquidAssetToTeller(address(liquidBtc))), address(0), "route removed");
    }

    function test_routeAdmin_revertsIfTellerVaultMismatch() public {
        MockBoringVault otherVault = new MockBoringVault();
        vm.prank(owner);
        vm.expectRevert(ITradingSafeLiquidDepositModule.InvalidConfiguration.selector);
        module.addLiquidAssets(_single(address(otherVault)), _single(address(teller)));
    }

    // ---- Happy path ----

    function test_deposit_mintsLiquidBtcAndForwardsToTopUp() public {
        uint256 amount = 2 * WBTC_UNIT;
        wbtc.mint(safeAddr, amount);

        (address[] memory signers, bytes[] memory sigs) = _sign(amount, amount, DEADLINE);

        vm.expectEmit(true, true, true, true, address(module));
        emit ITradingSafeLiquidDepositModule.DepositedToTopUp(safeAddr, topUp, address(wbtc), address(liquidBtc), amount, amount);

        // Permissionless relay: an arbitrary caller submits the owner-signed authorization.
        vm.prank(relayer);
        _deposit(amount, amount, DEADLINE, signers, sigs);

        assertEq(wbtc.balanceOf(safeAddr), 0, "all WBTC deposited");
        assertEq(liquidBtc.balanceOf(topUp), amount, "TopUp credited minted Liquid BTC");
        assertEq(liquidBtc.balanceOf(safeAddr), 0, "no Liquid BTC lingers in safe");
        assertEq(wbtc.allowance(safeAddr, address(liquidBtc)), 0, "deposit allowance reset");
    }

    function test_deposit_partialAmountKeepsRemainder() public {
        uint256 held = 5 * WBTC_UNIT;
        uint256 amount = 2 * WBTC_UNIT;
        wbtc.mint(safeAddr, held);

        (address[] memory signers, bytes[] memory sigs) = _sign(amount, amount, DEADLINE);
        vm.prank(relayer);
        _deposit(amount, amount, DEADLINE, signers, sigs);

        assertEq(wbtc.balanceOf(safeAddr), held - amount, "unspent WBTC kept");
        assertEq(liquidBtc.balanceOf(topUp), amount, "TopUp credited");
    }

    /// @dev Pre-existing Liquid BTC in the safe must be left untouched; only the freshly minted
    ///      delta is forwarded.
    function test_deposit_forwardsOnlyMintedDelta() public {
        uint256 preexisting = 3 * WBTC_UNIT;
        deal(address(liquidBtc), safeAddr, preexisting);

        uint256 amount = 1 * WBTC_UNIT;
        wbtc.mint(safeAddr, amount);

        (address[] memory signers, bytes[] memory sigs) = _sign(amount, amount, DEADLINE);
        vm.prank(relayer);
        _deposit(amount, amount, DEADLINE, signers, sigs);

        assertEq(liquidBtc.balanceOf(safeAddr), preexisting, "pre-existing Liquid BTC untouched");
        assertEq(liquidBtc.balanceOf(topUp), amount, "only minted delta forwarded");
    }

    // ---- Amount / slippage validation ----

    function test_deposit_revertsIfAmountZero() public {
        (address[] memory signers, bytes[] memory sigs) = _sign(0, 1, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.InvalidAmount.selector);
        _deposit(0, 1, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsIfMinReturnZero() public {
        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, 0, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.InvalidMinReturn.selector);
        _deposit(WBTC_UNIT, 0, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsIfInsufficientBalance() public {
        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(2 * WBTC_UNIT, 2 * WBTC_UNIT, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.InsufficientBalance.selector);
        _deposit(2 * WBTC_UNIT, 2 * WBTC_UNIT, DEADLINE, signers, sigs);
    }

    /// @dev Module's own minimum-output guard, exercised by making the teller skip its own check and
    ///      mint below the signed minimum.
    function test_deposit_revertsIfMintedBelowMinimum() public {
        teller.setSkipMinCheck(true);
        teller.setRate(0.5e18); // mints half the deposit

        uint256 amount = 2 * WBTC_UNIT;
        wbtc.mint(safeAddr, amount);
        (address[] memory signers, bytes[] memory sigs) = _sign(amount, amount, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.InsufficientReturnAmount.selector);
        _deposit(amount, amount, DEADLINE, signers, sigs);
    }

    /// @dev Asserts the exact-WBTC-debit guard: a teller that pulls less than requested is rejected.
    function test_deposit_revertsIfWbtcDebitInexact() public {
        uint256 amount = 2 * WBTC_UNIT;
        teller.setPullOverride(amount - 1);
        wbtc.mint(safeAddr, amount);
        (address[] memory signers, bytes[] memory sigs) = _sign(amount, 1, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.DepositTransferFailed.selector);
        _deposit(amount, 1, DEADLINE, signers, sigs);
    }

    // ---- Teller readiness ----

    function test_deposit_revertsIfDepositsDisabled() public {
        teller.setAllowDeposits(false);
        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.DepositAssetNotAllowed.selector);
        _deposit(WBTC_UNIT, WBTC_UNIT, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsIfSharesLocked() public {
        teller.setLockPeriod(1);
        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);
        vm.expectRevert(ITradingSafeLiquidDepositModule.SharesLocked.selector);
        _deposit(WBTC_UNIT, WBTC_UNIT, DEADLINE, signers, sigs);
    }

    // ---- Signature / replay / authorization ----

    function test_deposit_revertsIfExpired() public {
        wbtc.mint(safeAddr, WBTC_UNIT);
        uint256 deadline = block.timestamp + 1 hours;
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, deadline);
        vm.warp(deadline + 1);
        vm.expectRevert(ITradingSafeLiquidDepositModule.DepositExpired.selector);
        _deposit(WBTC_UNIT, WBTC_UNIT, deadline, signers, sigs);
    }

    function test_deposit_revertsIfSignatureOverDifferentAmount() public {
        wbtc.mint(safeAddr, 3 * WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);
        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        _deposit(2 * WBTC_UNIT, WBTC_UNIT, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsOnNonceReplay() public {
        wbtc.mint(safeAddr, 4 * WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(2 * WBTC_UNIT, 2 * WBTC_UNIT, DEADLINE);

        _deposit(2 * WBTC_UNIT, 2 * WBTC_UNIT, DEADLINE, signers, sigs);
        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        _deposit(2 * WBTC_UNIT, 2 * WBTC_UNIT, DEADLINE, signers, sigs);
    }

    function test_deposit_revertsIfBelowThreshold() public {
        wbtc.mint(safeAddr, 2 * WBTC_UNIT);
        (, bytes[] memory fullSigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);

        address[] memory oneSigner = new address[](1);
        oneSigner[0] = owner1;
        bytes[] memory oneSig = new bytes[](1);
        oneSig[0] = fullSigs[0];

        vm.expectRevert(EtherFiSafeErrors.InsufficientSigners.selector);
        _deposit(WBTC_UNIT, WBTC_UNIT, DEADLINE, oneSigner, oneSig);
    }

    function test_deposit_revertsForNonTradingSafe() public {
        address notASafe = makeAddr("notASafe");
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);
        vm.expectRevert(ModuleBase.OnlyEtherFiSafe.selector);
        module.depositToTopUp(_request(notASafe, address(wbtc), address(liquidBtc), WBTC_UNIT, WBTC_UNIT, DEADLINE), signers, sigs);
    }

    // ---- Module enablement ----

    function test_deposit_revertsIfModuleNotEnabledOnSafe() public {
        TradingSafeLiquidDepositModule module2 = TradingSafeLiquidDepositModule(address(new UUPSProxy(address(new TradingSafeLiquidDepositModule(address(dataProvider))), abi.encodeCall(TradingSafeLiquidDepositModule.initialize, (address(roleRegistry), _single(address(liquidBtc)), _single(address(teller)))))));
        address[] memory mods = new address[](1);
        mods[0] = address(module2);
        bool[] memory flags = new bool[](1);
        flags[0] = true;
        vm.prank(owner);
        dataProvider.configureModules(mods, flags);

        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _signFor(address(module2), WBTC_UNIT, WBTC_UNIT, DEADLINE);
        vm.expectRevert(EtherFiSafeErrors.OnlyModules.selector);
        module2.depositToTopUp(_request(safeAddr, address(wbtc), address(liquidBtc), WBTC_UNIT, WBTC_UNIT, DEADLINE), signers, sigs);
    }

    // ---- Pause ----

    function test_deposit_revertsWhenPaused() public {
        vm.prank(unpauser);
        module.pause();

        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);
        vm.expectRevert(bytes4(keccak256("EnforcedPause()")));
        _deposit(WBTC_UNIT, WBTC_UNIT, DEADLINE, signers, sigs);
    }

    function test_pause_onlyPauser() public {
        vm.prank(makeAddr("random"));
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        module.pause();
    }

    function test_unpause_onlyUnpauserAndResumes() public {
        vm.prank(unpauser);
        module.pause();

        vm.prank(makeAddr("random"));
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        module.unpause();

        vm.prank(unpauser);
        module.unpause();

        wbtc.mint(safeAddr, WBTC_UNIT);
        (address[] memory signers, bytes[] memory sigs) = _sign(WBTC_UNIT, WBTC_UNIT, DEADLINE);
        _deposit(WBTC_UNIT, WBTC_UNIT, DEADLINE, signers, sigs);
        assertEq(liquidBtc.balanceOf(topUp), WBTC_UNIT, "deposit resumes after unpause");
    }

    // --- helpers ---

    function _deposit(uint256 amount, uint256 minReturn, uint256 deadline, address[] memory signers, bytes[] memory sigs) internal {
        module.depositToTopUp(_request(safeAddr, address(wbtc), address(liquidBtc), amount, minReturn, deadline), signers, sigs);
    }

    function _sign(uint256 amount, uint256 minReturn, uint256 deadline) internal view returns (address[] memory signers, bytes[] memory sigs) {
        return _signFor(address(module), amount, minReturn, deadline);
    }

    function _signFor(address module_, uint256 amount, uint256 minReturn, uint256 deadline) internal view returns (address[] memory signers, bytes[] memory sigs) {
        return _signRequestFor(module_, _request(safeAddr, address(wbtc), address(liquidBtc), amount, minReturn, deadline));
    }

    function _signRequestFor(address module_, ITradingSafeLiquidDepositModule.DepositRequest memory request) internal view returns (address[] memory signers, bytes[] memory sigs) {
        bytes32 digest = keccak256(abi.encodePacked(keccak256("TradingSafeLiquidDepositModule.depositToTopUp"), block.chainid, module_, safe.nonce(), request.safe, topUp, keccak256(abi.encode(request)))).toEthSignedMessageHash();

        signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;

        sigs = new bytes[](2);
        sigs[0] = _signDigest(owner1Pk, digest);
        sigs[1] = _signDigest(owner2Pk, digest);
    }

    function _request(address safe_, address assetToDeposit, address liquidAsset, uint256 amount, uint256 minReturn, uint256 deadline) internal pure returns (ITradingSafeLiquidDepositModule.DepositRequest memory) {
        return ITradingSafeLiquidDepositModule.DepositRequest({ safe: safe_, assetToDeposit: assetToDeposit, liquidAsset: liquidAsset, amountToDeposit: amount, minReturn: minReturn, deadline: deadline });
    }

    function _single(address value) internal pure returns (address[] memory values) {
        values = new address[](1);
        values[0] = value;
    }

    function _signDigest(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }
}

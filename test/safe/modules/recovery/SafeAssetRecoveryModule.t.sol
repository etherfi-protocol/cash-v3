// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";

import { SafeTestSetup } from "../../SafeTestSetup.t.sol";
import { ISafeAssetRecoveryModule } from "../../../../src/interfaces/ISafeAssetRecoveryModule.sol";
import { SafeAssetRecoveryModule } from "../../../../src/modules/recovery/SafeAssetRecoveryModule.sol";
import { ModuleBase } from "../../../../src/modules/ModuleBase.sol";
import { RoleRegistry } from "../../../../src/role-registry/RoleRegistry.sol";
import { EtherFiSafeErrors } from "../../../../src/safe/EtherFiSafe.sol";
import { MockERC20 } from "../../../../src/mocks/MockERC20.sol";
import { UUPSProxy } from "../../../../src/UUPSProxy.sol";
import { IEtherFiDataProvider } from "../../../../src/interfaces/IEtherFiDataProvider.sol";

/// @dev ERC20 that returns `false` from transfer without moving funds — exercises the post-transfer
///      balance assertion in `recover`.
contract FalseTransferToken {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 amt) external { balanceOf[to] += amt; }
    function transfer(address, uint256) external pure returns (bool) { return false; }
}

/// @dev ERC20 that retains 1 wei of dust in the sender on a full-balance transfer, mimicking the
///      share-rounding of rebasing tokens like stETH — exercises the relaxed "balance decreased"
///      postcondition in `recover` (an `== 0` check would revert and trap the token).
contract DustLeavingToken {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 amt) external { balanceOf[to] += amt; }
    function transfer(address to, uint256 amt) external returns (bool) {
        uint256 moved = amt - 1; // leave 1 wei behind (rounding dust)
        balanceOf[msg.sender] -= moved;
        balanceOf[to] += moved;
        return true;
    }
}

contract SafeAssetRecoveryModuleTest is SafeTestSetup {
    SafeAssetRecoveryModule public module;
    MockERC20 public token;
    address public safeAddr;
    address public recipient = makeAddr("recipient");

    /// @dev Never-expiring deadline for the tests that don't exercise expiry.
    uint256 internal constant DEADLINE = type(uint256).max;

    function setUp() public override {
        super.setUp();
        safeAddr = address(safe);

        vm.startPrank(owner);
        module = SafeAssetRecoveryModule(address(new UUPSProxy(address(new SafeAssetRecoveryModule(address(dataProvider))), abi.encodeCall(SafeAssetRecoveryModule.initialize, (address(IEtherFiDataProvider(address(dataProvider)).roleRegistry()))))));

        address[] memory modules = new address[](1);
        modules[0] = address(module);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;
        dataProvider.configureModules(modules, shouldWhitelist);

        bytes[] memory moduleSetupData = new bytes[](1);
        moduleSetupData[0] = "";
        _configureModules(modules, shouldWhitelist, moduleSetupData);

        token = new MockERC20("Stuck", "STUCK", 18);
        vm.stopPrank();
    }

    function test_recover_happyPath_sweepsFullBalanceAndEmits() public {
        uint256 amount = 1_000e18;
        token.mint(safeAddr, amount);

        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), recipient);

        vm.expectEmit(true, true, true, true, address(module));
        emit ISafeAssetRecoveryModule.AssetRecovered(safeAddr, address(token), recipient, amount);
        module.recover(safeAddr, address(token), recipient, DEADLINE, signers, sigs);

        assertEq(token.balanceOf(recipient), amount, "recipient balance");
        assertEq(token.balanceOf(safeAddr), 0, "safe drained");
    }

    function test_recover_revertsIfTokenZero() public {
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(0), recipient);
        vm.expectRevert(ISafeAssetRecoveryModule.InvalidToken.selector);
        module.recover(safeAddr, address(0), recipient, DEADLINE, signers, sigs);
    }

    function test_recover_revertsIfRecipientZero() public {
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), address(0));
        vm.expectRevert(ISafeAssetRecoveryModule.InvalidRecipient.selector);
        module.recover(safeAddr, address(token), address(0), DEADLINE, signers, sigs);
    }

    /// @dev I-04 regression: an expired deadline must revert before the signature is honoured, so a
    ///      relayer cannot stash a signed recovery and replay it against a future deposit.
    function test_recover_revertsIfExpired() public {
        token.mint(safeAddr, 1e18);
        uint256 deadline = block.timestamp + 1 hours;
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), recipient, deadline);

        vm.warp(deadline + 1);
        vm.expectRevert(ISafeAssetRecoveryModule.RecoveryExpired.selector);
        module.recover(safeAddr, address(token), recipient, deadline, signers, sigs);
    }

    function test_recover_revertsIfSupportedToken() public {
        // usdc is configured as a cash collateral/borrow token in SafeTestSetup.
        token.mint(safeAddr, 0); // no-op; ensure compiler keeps token ref
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(usdc), recipient);
        vm.expectRevert(ISafeAssetRecoveryModule.OnlySupportedTokensCannotBeRecovered.selector);
        module.recover(safeAddr, address(usdc), recipient, DEADLINE, signers, sigs);
    }

    /// @dev M-01 regression: a token whitelisted for delayed withdrawals — but neither collateral
    ///      nor borrow — must not be sweepable. Sweeping it here would skip the CashModule
    ///      withdrawal delay (and could drain a pending withdrawal).
    function test_recover_revertsIfWithdrawWhitelistedToken() public {
        MockERC20 withdrawable = new MockERC20("Withdrawable", "WDL", 18);

        // Whitelist for withdrawals only; it is registered as neither a collateral nor borrow token,
        // so the pre-existing collateral/borrow gate would let it through.
        address[] memory assets = new address[](1);
        assets[0] = address(withdrawable);
        bool[] memory whitelist = new bool[](1);
        whitelist[0] = true;
        vm.prank(owner);
        cashModule.configureWithdrawAssets(assets, whitelist);

        withdrawable.mint(safeAddr, 1_000e18);

        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(withdrawable), recipient);
        vm.expectRevert(ISafeAssetRecoveryModule.OnlySupportedTokensCannotBeRecovered.selector);
        module.recover(safeAddr, address(withdrawable), recipient, DEADLINE, signers, sigs);
    }

    /// @dev L-07 regression: a token registered as a LendGateway reserve — but absent from every
    ///      legacy DebtManager list and the withdraw whitelist — is in active use by gateway safes'
    ///      Aave positions (loose funds awaiting auto-supply included) and must not be sweepable.
    ///      The gateway registry and the legacy lists diverge by design as DebtManager is retired.
    function test_recover_revertsIfGatewayRegisteredToken() public {
        MockERC20 gatewayAsset = new MockERC20("Gateway Reserve", "GWR", 18);
        gateway.setRegistered(address(gatewayAsset), true);
        gatewayAsset.mint(safeAddr, 1_000e18);

        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(gatewayAsset), recipient);
        vm.expectRevert(ISafeAssetRecoveryModule.OnlySupportedTokensCannotBeRecovered.selector);
        module.recover(safeAddr, address(gatewayAsset), recipient, DEADLINE, signers, sigs);
    }

    /// @dev With no gateway configured the registry check is skipped, not reverted on: a genuinely
    ///      unsupported token still recovers.
    function test_recover_worksWhenNoGatewayConfigured() public {
        vm.mockCall(address(cashModule), abi.encodeWithSignature("getLendGateway()"), abi.encode(address(0)));

        uint256 amount = 1_000e18;
        token.mint(safeAddr, amount);
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), recipient);
        module.recover(safeAddr, address(token), recipient, DEADLINE, signers, sigs);
        assertEq(token.balanceOf(recipient), amount, "sweep unaffected by missing gateway");
    }

    function test_recover_revertsIfZeroBalance() public {
        // token unsupported but safe holds none.
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), recipient);
        vm.expectRevert(ISafeAssetRecoveryModule.NoBalanceToRecover.selector);
        module.recover(safeAddr, address(token), recipient, DEADLINE, signers, sigs);
    }

    function test_recover_revertsIfBadSignature() public {
        token.mint(safeAddr, 1e18);
        // sign over `recipient`, submit a different recipient -> digest mismatch.
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), recipient);
        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.recover(safeAddr, address(token), makeAddr("other"), DEADLINE, signers, sigs);
    }

    function test_recover_digestReplayReverts() public {
        token.mint(safeAddr, 2e18);
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), recipient);

        module.recover(safeAddr, address(token), recipient, DEADLINE, signers, sigs);
        // nonce advanced; same sigs no longer match.
        token.mint(safeAddr, 2e18);
        vm.expectRevert(ModuleBase.InvalidSignature.selector);
        module.recover(safeAddr, address(token), recipient, DEADLINE, signers, sigs);
    }

    function test_recover_revertsWhenPaused() public {
        vm.prank(unpauser);
        module.pause();

        token.mint(safeAddr, 1e18);
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(token), recipient);
        vm.expectRevert(bytes4(keccak256("EnforcedPause()")));
        module.recover(safeAddr, address(token), recipient, DEADLINE, signers, sigs);
    }

    function test_pause_onlyPauser() public {
        vm.prank(makeAddr("random"));
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        module.pause();
    }

    function test_recover_revertsIfModuleNotEnabledOnSafe() public {
        // A second module: whitelisted on the data provider but NOT enabled on the safe.
        SafeAssetRecoveryModule module2 = SafeAssetRecoveryModule(address(new UUPSProxy(address(new SafeAssetRecoveryModule(address(dataProvider))), abi.encodeCall(SafeAssetRecoveryModule.initialize, (address(roleRegistry))))));
        address[] memory mods = new address[](1);
        mods[0] = address(module2);
        bool[] memory wl = new bool[](1);
        wl[0] = true;
        vm.prank(owner);
        dataProvider.configureModules(mods, wl);

        token.mint(safeAddr, 1e18);
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module2), address(token), recipient);
        // Signature + support + balance pass; execTransactionFromModule rejects the unenabled module.
        vm.expectRevert(EtherFiSafeErrors.OnlyModules.selector);
        module2.recover(safeAddr, address(token), recipient, DEADLINE, signers, sigs);
    }

    function test_recover_revertsOnFalseReturningToken() public {
        FalseTransferToken bad = new FalseTransferToken();
        bad.mint(safeAddr, 5e18);
        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(bad), recipient);
        vm.expectRevert(ISafeAssetRecoveryModule.RecoveryTransferFailed.selector);
        module.recover(safeAddr, address(bad), recipient, DEADLINE, signers, sigs);
    }

    /// @dev L-01 regression: a token that leaves dust on a full-balance sweep (rebasing /
    ///      share-rounding, e.g. stETH) must still recover. The old `== 0` postcondition reverted
    ///      here and trapped the token; the relaxed "balance decreased" check tolerates the dust,
    ///      and the event reports the amount that actually left the safe.
    function test_recover_succeedsWhenTokenLeavesDust() public {
        DustLeavingToken dust = new DustLeavingToken();
        uint256 amount = 1_000e18;
        dust.mint(safeAddr, amount);

        (address[] memory signers, bytes[] memory sigs) = _signRecover(address(module), address(dust), recipient);

        vm.expectEmit(true, true, true, true, address(module));
        emit ISafeAssetRecoveryModule.AssetRecovered(safeAddr, address(dust), recipient, amount - 1);
        module.recover(safeAddr, address(dust), recipient, DEADLINE, signers, sigs);

        assertEq(dust.balanceOf(recipient), amount - 1, "recipient received all but dust");
        assertEq(dust.balanceOf(safeAddr), 1, "1 wei dust remains; token not trapped");
    }

    // --- helpers ---

    function _signRecover(address module_, address token_, address recipient_)
        internal
        view
        returns (address[] memory signers, bytes[] memory sigs)
    {
        return _signRecover(module_, token_, recipient_, DEADLINE);
    }

    function _signRecover(address module_, address token_, address recipient_, uint256 deadline_)
        internal
        view
        returns (address[] memory signers, bytes[] memory sigs)
    {
        bytes32 digest = keccak256(abi.encode(
            block.chainid,
            module_,
            SafeAssetRecoveryModule(module_).getNonce(safeAddr),
            safeAddr,
            token_,
            recipient_,
            deadline_
        ));

        signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;

        sigs = new bytes[](2);
        sigs[0] = _signDigest(owner1Pk, digest);
        sigs[1] = _signDigest(owner2Pk, digest);
    }

    function _signDigest(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }
}

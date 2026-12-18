// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { StableVault } from "../../src/stable-vault/StableVault.sol";

import { ReentrancyGuardTransientUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardTransientUpgradeable.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC20 as SoladyERC20 } from "solady/tokens/ERC20.sol";

/// Takes 1% of every transfer between accounts.
contract FeeOnTransferToken is ERC20 {
    constructor() ERC20("Fee Token", "FEE") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// Calls the sender back before each transfer between accounts, like an ERC-777 hook.
contract HookToken is ERC20 {
    constructor() ERC20("Hook Token", "HOOK") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && from.code.length > 0) ReentrantAttacker(from).onTokenTransfer();
        super._update(from, to, value);
    }
}

/// Tries to re-enter the vault from the token's hook.
contract ReentrantAttacker {
    StableVault public vault;
    bool public reenterWithDeposit;
    bool internal entered;

    constructor(StableVault _vault, IERC20Like token) {
        vault = _vault;
        token.approve(address(_vault), type(uint256).max);
    }

    function setReenterWithDeposit(bool value) external {
        reenterWithDeposit = value;
    }

    function deposit(uint256 amount) external {
        vault.deposit(amount);
    }

    function onTokenTransfer() external {
        if (entered) return;
        entered = true;
        if (reenterWithDeposit) vault.deposit(1e6);
        else vault.withdraw(1e6);
    }
}

interface IERC20Like {
    function approve(address spender, uint256 amount) external returns (bool);
}

contract StableVaultTest is Test {
    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    RoleRegistry internal roleRegistry;
    MockERC20 internal usdc;
    StableVault internal vault;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Deposit(address indexed account, uint256 amount);
    event Withdrawal(address indexed account, uint256 amount);

    function setUp() public {
        usdc = new MockERC20("USD Coin", "USDC", 6);

        vm.prank(owner);
        address rrImpl = address(new RoleRegistry(makeAddr("dataProvider")));
        roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));

        vault = StableVault(address(new UUPSProxy(address(_newImpl()), abi.encodeWithSelector(StableVault.initialize.selector, address(roleRegistry)))));

        usdc.mint(alice, 1_000_000e6);
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _newImpl() internal returns (StableVault) {
        return new StableVault("ether.fi USD", "eUSD", address(usdc));
    }

    // ─── Setup ───────────────────────────────────────────────────────────────

    function test_metadata_isImmutable() public view {
        assertEq(vault.name(), "ether.fi USD");
        assertEq(vault.symbol(), "eUSD");
        assertEq(vault.decimals(), 6);
        assertEq(address(vault.underlying()), address(usdc));
        assertEq(address(vault.roleRegistry()), address(roleRegistry));
    }

    function test_pause_blocksDepositWithdrawAndTransfer() public {
        vm.prank(alice);
        vault.deposit(100e6);

        vm.startPrank(owner);
        roleRegistry.grantRole(roleRegistry.PAUSER(), owner);
        roleRegistry.grantRole(roleRegistry.UNPAUSER(), owner);
        vault.pause();
        vm.stopPrank();

        vm.startPrank(alice);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vault.deposit(1e6);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vault.withdraw(1e6);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vault.transfer(bob, 1e6);
        vault.approve(bob, 1e6);
        vm.stopPrank();

        vm.prank(owner);
        vault.unpause();
        vm.prank(alice);
        vault.withdraw(100e6);
        assertEq(vault.totalSupply(), 0);
    }

    function test_pause_onlyPauser() public {
        vm.prank(alice);
        vm.expectRevert(RoleRegistry.OnlyPauser.selector);
        vault.pause();
    }

    /// Solady's slot formulas, copied from solady/tokens/ERC20.sol
    function test_storageLayout_soladySlots() public {
        vm.startPrank(alice);
        vault.deposit(100e6);
        vault.approve(bob, 7);
        vm.stopPrank();

        assertEq(uint256(vm.load(address(vault), bytes32(uint256(0x05345cdf77eb68f44c)))), 100e6, "totalSupply");
        bytes32 balanceSlot = keccak256(abi.encodePacked(alice, bytes8(0), uint32(0x87a211a2)));
        bytes32 allowanceSlot = keccak256(abi.encodePacked(alice, bytes8(0), uint32(0x7f5e9f20), bob));
        assertEq(uint256(vm.load(address(vault), balanceSlot)), 100e6, "balanceOf");
        assertEq(uint256(vm.load(address(vault), allowanceSlot)), 7, "allowance");
        assertEq(uint256(vm.load(address(vault), bytes32(uint256(0)))), 0, "slot 0 unused");
    }

    function test_permit2_hasNoDefaultAllowance() public view {
        assertEq(vault.allowance(alice, 0x000000000022D473030F116dDEE9F6B43aC78BA3), 0);
    }

    function test_permit_setsAllowance() public {
        (address signer, uint256 key) = makeAddrAndKey("signer");
        bytes32 typehash = keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), keccak256(abi.encode(typehash, signer, bob, 5e6, 0, block.timestamp))));
        (uint8 v, bytes32 r, bytes32 sig) = vm.sign(key, digest);

        vault.permit(signer, bob, 5e6, block.timestamp, v, r, sig);
        assertEq(vault.allowance(signer, bob), 5e6);
        assertEq(vault.nonces(signer), 1);
    }

    function test_initialize_revertsOnSecondCall() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vault.initialize(address(roleRegistry));
    }

    function test_implementation_cannotBeInitialized() public {
        StableVault impl = _newImpl();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(roleRegistry));
    }

    function test_constructor_revertsOnZeroUnderlying() public {
        vm.expectRevert(StableVault.InvalidInput.selector);
        new StableVault("ether.fi USD", "eUSD", address(0));
    }

    function test_upgrade_onlyRoleRegistryOwner() public {
        address newImpl = address(_newImpl());
        vm.prank(alice);
        vm.expectRevert(RoleRegistry.OnlyUpgrader.selector);
        vault.upgradeToAndCall(newImpl, "");

        vm.prank(owner);
        vault.upgradeToAndCall(newImpl, "");
    }

    function test_upgrade_keepsBalances() public {
        vm.prank(alice);
        vault.deposit(100e6);

        address newImpl = address(_newImpl());
        vm.prank(owner);
        vault.upgradeToAndCall(newImpl, "");

        assertEq(vault.balanceOf(alice), 100e6);
        assertEq(vault.totalSupply(), 100e6);
    }

    // ─── Deposit and withdraw ────────────────────────────────────────────────

    function test_deposit_mintsOneToOne() public {
        vm.expectEmit(address(vault));
        emit Transfer(address(0), alice, 100e6);
        vm.expectEmit(address(vault));
        emit Deposit(alice, 100e6);

        vm.prank(alice);
        vault.deposit(100e6);

        assertEq(vault.balanceOf(alice), 100e6);
        assertEq(vault.totalSupply(), 100e6);
        assertEq(usdc.balanceOf(address(vault)), 100e6);
    }

    function test_deposit_revertsWithoutUnderlyingApproval() public {
        usdc.mint(bob, 100e6);
        vm.prank(bob);
        vm.expectRevert();
        vault.deposit(100e6);
    }

    function test_withdraw_returnsOneToOne() public {
        vm.startPrank(alice);
        vault.deposit(100e6);

        vm.expectEmit(address(vault));
        emit Transfer(alice, address(0), 40e6);
        vm.expectEmit(address(vault));
        emit Withdrawal(alice, 40e6);
        vault.withdraw(40e6);
        vm.stopPrank();

        assertEq(vault.balanceOf(alice), 60e6);
        assertEq(vault.totalSupply(), 60e6);
        assertEq(usdc.balanceOf(alice), 1_000_000e6 - 60e6);
    }

    function test_withdraw_revertsAboveBalance() public {
        vm.startPrank(alice);
        vault.deposit(100e6);
        vm.expectRevert(SoladyERC20.InsufficientBalance.selector);
        vault.withdraw(101e6);
        vm.stopPrank();
    }

    // ─── ERC-20 ──────────────────────────────────────────────────────────────

    function test_transfer_movesBalance() public {
        vm.startPrank(alice);
        vault.deposit(100e6);
        assertTrue(vault.transfer(bob, 30e6));
        vm.stopPrank();

        assertEq(vault.balanceOf(alice), 70e6);
        assertEq(vault.balanceOf(bob), 30e6);

        vm.prank(bob);
        vault.withdraw(30e6);
        assertEq(usdc.balanceOf(bob), 30e6);
    }

    function test_transfer_revertsAboveBalance() public {
        vm.prank(alice);
        vm.expectRevert(SoladyERC20.InsufficientBalance.selector);
        vault.transfer(bob, 1);
    }

    function test_transferFrom_spendsAllowance() public {
        vm.startPrank(alice);
        vault.deposit(100e6);
        vault.approve(bob, 50e6);
        vm.stopPrank();

        vm.prank(bob);
        vault.transferFrom(alice, bob, 20e6);
        assertEq(vault.allowance(alice, bob), 30e6);

        vm.prank(bob);
        vm.expectRevert(SoladyERC20.InsufficientAllowance.selector);
        vault.transferFrom(alice, bob, 31e6);
    }

    function test_transferFrom_maxAllowanceIsNotReduced() public {
        vm.startPrank(alice);
        vault.deposit(100e6);
        vault.approve(bob, type(uint256).max);
        vm.stopPrank();

        vm.prank(bob);
        vault.transferFrom(alice, bob, 100e6);
        assertEq(vault.allowance(alice, bob), type(uint256).max);
    }

    function test_transferFrom_ownTokensNeedAllowance() public {
        vm.startPrank(alice);
        vault.deposit(100e6);
        vm.expectRevert(SoladyERC20.InsufficientAllowance.selector);
        vault.transferFrom(alice, bob, 100e6);
        vm.stopPrank();
    }

    // ─── Fuzz ────────────────────────────────────────────────────────────────

    function testFuzz_underlyingAlwaysEqualsSupply(uint96 depositAmount, uint96 sent, uint96 withdrawn) public {
        uint256 d = bound(depositAmount, 0, 1_000_000e6);
        uint256 s = bound(sent, 0, d);
        uint256 w = bound(withdrawn, 0, s);

        vm.startPrank(alice);
        vault.deposit(d);
        vault.transfer(bob, s);
        vm.stopPrank();
        vm.prank(bob);
        vault.withdraw(w);

        assertEq(usdc.balanceOf(address(vault)), vault.totalSupply());
        assertEq(vault.balanceOf(alice) + vault.balanceOf(bob), vault.totalSupply());
        assertEq(usdc.balanceOf(bob), w);
    }
    // ─── Underlying tokens with unusual behavior ─────────────────────────────

    function _vaultFor(address token) internal returns (StableVault) {
        StableVault impl = new StableVault("ether.fi Test", "eTEST", token);
        return StableVault(address(new UUPSProxy(address(impl), abi.encodeWithSelector(StableVault.initialize.selector, address(roleRegistry)))));
    }

    function test_deposit_feeOnTransferToken_mintsWhatArrives() public {
        FeeOnTransferToken token = new FeeOnTransferToken();
        StableVault feeVault = _vaultFor(address(token));
        token.mint(alice, 100e6);

        vm.startPrank(alice);
        token.approve(address(feeVault), type(uint256).max);
        uint256 received = feeVault.deposit(100e6);
        vm.stopPrank();

        assertEq(received, 99e6);
        assertEq(feeVault.balanceOf(alice), 99e6);
        assertEq(token.balanceOf(address(feeVault)), feeVault.totalSupply());
    }

    function test_deposit_hookToken_cannotReenterDeposit() public {
        HookToken token = new HookToken();
        StableVault hookVault = _vaultFor(address(token));
        ReentrantAttacker attacker = new ReentrantAttacker(hookVault, IERC20Like(address(token)));
        token.mint(address(attacker), 100e6);
        attacker.setReenterWithDeposit(true);

        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        attacker.deposit(50e6);
    }

    function test_deposit_hookToken_cannotReenterWithdraw() public {
        HookToken token = new HookToken();
        StableVault hookVault = _vaultFor(address(token));
        ReentrantAttacker attacker = new ReentrantAttacker(hookVault, IERC20Like(address(token)));
        token.mint(address(attacker), 100e6);

        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        attacker.deposit(50e6);
    }
}

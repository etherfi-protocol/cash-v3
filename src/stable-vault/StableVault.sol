// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ShortString, ShortStrings } from "@openzeppelin/contracts/utils/ShortStrings.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";

import { UpgradeableProxy } from "../utils/UpgradeableProxy.sol";

/**
 * @title StableVault
 * @author ether.fi
 * @notice Wraps one token 1:1, in the style of WETH9. `deposit` takes the underlying token and mints the same amount of the
 *         wrapper; `withdraw` burns the wrapper and returns the same amount of the underlying token.
 * @dev The ERC-20 is Solady's (with EIP-2612 permit), so total supply, balances, allowances and permit nonces sit at
 *      Solady's fixed storage slots. A token that already uses Solady's ERC20 keeps its balances when its proxy is
 *      upgraded to this contract. The contract declares no state variables of its own; the inherited UpgradeableProxy and
 *      OpenZeppelin contracts keep their state in namespaced slots, so nothing overlaps.
 *
 *      Name, symbol, decimals and the underlying token are immutable and live in the implementation's bytecode; changing
 *      them takes an upgrade. Permit2 gets no automatic infinite allowance; holders approve it like any other spender.
 *
 *      RoleRegistry PAUSER and UNPAUSER accounts can call `pause()` and `unpause()`, inherited from UpgradeableProxy. While
 *      paused, deposit, withdraw and transfers revert; approvals and permits still work.
 */
contract StableVault is ERC20, UpgradeableProxy {
    using SafeERC20 for IERC20;

    ShortString private immutable _NAME;
    ShortString private immutable _SYMBOL;
    uint8 private immutable _DECIMALS;
    /// @notice The token this contract wraps
    IERC20 public immutable underlying;

    event Deposit(address indexed account, uint256 amount);
    event Withdrawal(address indexed account, uint256 amount);

    error InvalidInput();

    /**
     * @param name_ Wrapper name, at most 31 bytes
     * @param symbol_ Wrapper symbol, at most 31 bytes
     * @param underlying_ Token to wrap
     * @custom:oz-upgrades-unsafe-allow constructor state-variable-immutable
     */
    constructor(string memory name_, string memory symbol_, address underlying_) {
        if (underlying_ == address(0)) revert InvalidInput();
        _NAME = ShortStrings.toShortString(name_);
        _SYMBOL = ShortStrings.toShortString(symbol_);
        _DECIMALS = IERC20Metadata(underlying_).decimals();
        underlying = IERC20(underlying_);
        _disableInitializers();
    }

    /**
     * @notice Initializes the proxy
     * @param _roleRegistry Address of the RoleRegistry, which controls upgrades
     */
    function initialize(address _roleRegistry) external initializer {
        if (_roleRegistry == address(0)) revert InvalidInput();
        __UpgradeableProxy_init(_roleRegistry);
    }

    /**
     * @notice Takes `amount` of the underlying token from the caller and mints what the vault received to the caller
     * @dev Mints the vault's balance change, not `amount`, so a token that takes a fee on transfer can't leave the wrapper
     *      under-backed. `nonReentrant` stops a token with transfer hooks from re-entering between the two balance reads.
     *      Reverts while paused: `_mint` runs `_beforeTokenTransfer`, which checks the pause.
     * @param amount Amount of the underlying token to send
     * @return received Amount of the wrapper minted
     */
    function deposit(uint256 amount) external nonReentrant returns (uint256 received) {
        uint256 balanceBefore = underlying.balanceOf(address(this));
        underlying.safeTransferFrom(msg.sender, address(this), amount);
        received = underlying.balanceOf(address(this)) - balanceBefore;

        _mint(msg.sender, received);
        emit Deposit(msg.sender, received);
    }

    /**
     * @notice Burns `amount` of the caller's wrapper and sends `amount` of the underlying token to the caller
     * @dev Reverts while paused: `_burn` runs `_beforeTokenTransfer`, which checks the pause.
     * @param amount Amount to unwrap
     */
    function withdraw(uint256 amount) external nonReentrant {
        _burn(msg.sender, amount);
        underlying.safeTransfer(msg.sender, amount);
        emit Withdrawal(msg.sender, amount);
    }

    function name() public view override returns (string memory) {
        return ShortStrings.toString(_NAME);
    }

    function symbol() public view override returns (string memory) {
        return ShortStrings.toString(_SYMBOL);
    }

    /// @notice Decimals of the wrapper, the same as the underlying token's
    function decimals() public view override returns (uint8) {
        return _DECIMALS;
    }

    /// @dev Runs before every transfer, mint and burn
    function _beforeTokenTransfer(address, address, uint256) internal view override {
        _requireNotPaused();
    }

    function _givePermit2InfiniteAllowance() internal pure override returns (bool) {
        return false;
    }
}

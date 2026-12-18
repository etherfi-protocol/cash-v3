// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ShortString, ShortStrings } from "@openzeppelin/contracts/utils/ShortStrings.sol";

import { UpgradeableProxy } from "../utils/UpgradeableProxy.sol";

/**
 * @title StableVault
 * @author ether.fi
 * @notice Wraps one token 1:1, in the style of WETH9. `deposit` takes the underlying token and mints the same amount of the
 *         wrapper; `withdraw` burns the wrapper and returns the same amount of the underlying token.
 * @dev Name, symbol, decimals and the underlying token are immutable and live in the implementation's bytecode; changing
 *      them takes an upgrade. The only state is total supply, balances and allowances, in plain storage from slot 0. The
 *      inherited UpgradeableProxy and OpenZeppelin contracts keep their state in namespaced slots, so nothing overlaps.
 *      Upgrades must only append new state variables after `allowance`.
 *
 *      RoleRegistry PAUSER and UNPAUSER accounts can call `pause()` and `unpause()`, inherited from UpgradeableProxy. While
 *      paused, deposit, withdraw and transfers revert; approvals still work.
 */
contract StableVault is UpgradeableProxy {
    using SafeERC20 for IERC20;

    ShortString private immutable _NAME;
    ShortString private immutable _SYMBOL;
    /// @notice Decimals of the wrapper, the same as the underlying token's
    uint8 public immutable decimals;
    /// @notice The token this contract wraps
    IERC20 public immutable underlying;

    /// @notice Total amount of the wrapper in existence (slot 0)
    uint256 public totalSupply;
    /// @notice Wrapper balance of each account (slot 1)
    mapping(address account => uint256) public balanceOf;
    /// @notice Amount each spender may move from each owner (slot 2)
    mapping(address owner => mapping(address spender => uint256)) public allowance;

    event Approval(address indexed owner, address indexed spender, uint256 amount);
    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Deposit(address indexed account, uint256 amount);
    event Withdrawal(address indexed account, uint256 amount);

    error InvalidInput();
    error InsufficientBalance();
    error InsufficientAllowance();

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
        decimals = IERC20Metadata(underlying_).decimals();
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
     * @param amount Amount of the underlying token to send
     * @return received Amount of the wrapper minted
     */
    function deposit(uint256 amount) external whenNotPaused nonReentrant returns (uint256 received) {
        uint256 balanceBefore = underlying.balanceOf(address(this));
        underlying.safeTransferFrom(msg.sender, address(this), amount);
        received = underlying.balanceOf(address(this)) - balanceBefore;

        balanceOf[msg.sender] += received;
        totalSupply += received;
        emit Transfer(address(0), msg.sender, received);
        emit Deposit(msg.sender, received);
    }

    /**
     * @notice Burns `amount` of the caller's wrapper and sends `amount` of the underlying token to the caller
     * @param amount Amount to unwrap
     */
    function withdraw(uint256 amount) external whenNotPaused nonReentrant {
        if (balanceOf[msg.sender] < amount) revert InsufficientBalance();
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        underlying.safeTransfer(msg.sender, amount);
        emit Transfer(msg.sender, address(0), amount);
        emit Withdrawal(msg.sender, amount);
    }

    function name() external view returns (string memory) {
        return ShortStrings.toString(_NAME);
    }

    function symbol() external view returns (string memory) {
        return ShortStrings.toString(_SYMBOL);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        return transferFrom(msg.sender, to, amount);
    }

    /// @dev As in WETH9: no allowance is needed to move your own tokens, and an allowance of type(uint256).max is never reduced.
    function transferFrom(address from, address to, uint256 amount) public whenNotPaused returns (bool) {
        if (balanceOf[from] < amount) revert InsufficientBalance();

        if (from != msg.sender && allowance[from][msg.sender] != type(uint256).max) {
            if (allowance[from][msg.sender] < amount) revert InsufficientAllowance();
            allowance[from][msg.sender] -= amount;
        }

        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

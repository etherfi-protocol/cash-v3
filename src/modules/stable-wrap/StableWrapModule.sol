// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { IEtherFiSafe } from "../../interfaces/IEtherFiSafe.sol";
import { IStableVault } from "../../interfaces/IStableVault.sol";
import { UpgradeableProxy } from "../../utils/UpgradeableProxy.sol";
import { ModuleBase } from "../ModuleBase.sol";
import { ModuleCheckBalance } from "../ModuleCheckBalance.sol";

/**
 * @title StableWrapModule
 * @notice Wraps a supported stablecoin sitting in a safe into its StableVault wrapper, credited to the same safe.
 *         Anyone may call it, since the value stays in the safe; nothing here needs a user signature.
 * @dev A default module (it drives `execTransactionFromModule` on any safe) and nothing more: it never holds
 *      tokens. The stablecoin-to-wrapper pairs live on the EtherFiDataProvider. Only the balance net of pending
 *      withdrawals is wrapped.
 * @author ether.fi
 */
contract StableWrapModule is ModuleBase, ModuleCheckBalance, UpgradeableProxy {
    event Wrapped(address indexed safe, address indexed stablecoin, address indexed wrapper, uint256 amount, uint256 received);
    event WrapSkipped(address indexed safe, address indexed stablecoin, bytes reason);

    error OnlySelf();
    error WrapperNotSet();
    error NothingToWrap();
    error WrapMintedNothing();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _etherFiDataProvider) ModuleBase(_etherFiDataProvider) ModuleCheckBalance(_etherFiDataProvider) {
        _disableInitializers();
    }

    /// @notice Sets up the proxy with the role registry that gates upgrades and pause calls
    function initialize(address _roleRegistry) external initializer {
        __UpgradeableProxy_init(_roleRegistry);
    }

    /**
     * @notice Wraps the stablecoin a safe holds, net of pending withdrawals, into its wrapper, credited to the safe
     * @param safe The safe holding the stablecoin
     * @param stablecoin The stablecoin to wrap
     * @return Amount of the wrapper the safe received
     */
    function wrap(address safe, address stablecoin) external whenNotPaused nonReentrant onlyEtherFiSafe(safe) returns (uint256) {
        return _wrap(safe, stablecoin);
    }

    /**
     * @notice Wraps a stablecoin in many safes; a safe that fails is skipped with its reason
     * @param safes The safes holding the stablecoin
     * @param stablecoin The stablecoin to wrap
     * @return How many safes were wrapped in this call
     */
    function wrapMany(address[] calldata safes, address stablecoin) external whenNotPaused nonReentrant returns (uint256) {
        uint256 wrapped;
        uint256 len = safes.length;
        for (uint256 i = 0; i < len; ++i) {
            try this.wrapSelf(safes[i], stablecoin) {
                ++wrapped;
            } catch (bytes memory reason) {
                emit WrapSkipped(safes[i], stablecoin, reason);
            }
        }
        return wrapped;
    }

    /// @dev Self-call target for wrapMany's try/catch; nothing else may call it
    function wrapSelf(address safe, address stablecoin) external onlyEtherFiSafe(safe) returns (uint256) {
        if (msg.sender != address(this)) revert OnlySelf();
        return _wrap(safe, stablecoin);
    }

    /// @dev Has the safe deposit its available stablecoin into the wrapper and returns the wrapper it received
    function _wrap(address safe, address stablecoin) internal returns (uint256) {
        address wrapper = etherFiDataProvider.getStableWrapper(stablecoin);
        if (wrapper == address(0)) revert WrapperNotSet();

        uint256 amount = _getAvailableAmount(safe, stablecoin);
        if (amount == 0) revert NothingToWrap();

        // The safe approves the wrapper, deposits and clears the approval, in one module batch. The vault mints
        // to its caller, which is the safe.
        address[] memory to = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory data = new bytes[](3);
        to[0] = stablecoin;
        data[0] = abi.encodeCall(IERC20.approve, (wrapper, amount));
        to[1] = wrapper;
        data[1] = abi.encodeCall(IStableVault.deposit, (amount));
        to[2] = stablecoin;
        data[2] = abi.encodeCall(IERC20.approve, (wrapper, 0));

        uint256 before = IERC20(wrapper).balanceOf(safe);
        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);
        uint256 received = IERC20(wrapper).balanceOf(safe) - before;
        if (received == 0) revert WrapMintedNothing();

        emit Wrapped(safe, stablecoin, wrapper, amount, received);
        return received;
    }
}

# Enso keeper swap module

A design sketch. It is not production code.

`EnsoKeeperSwapModule` swaps a held asset (collateral or a card spend asset) for another token on the same chain through Enso. The safe's owners sign the order only. The route is chosen by a keeper when the swap runs, so no route sits on chain during the hold delay.

It is a separate module with its own proxy and storage. `src/enso/EnsoSwapModule.sol` is unchanged.

## Files

- `ISwapRoutePolicy.sol`: the order struct and the route policy interface.
- `EnsoRouteExecutor.sol`: the contract that calls the Enso Router. The router never sees the safe.
- `EnsoKeeperSwapModule.sol`: the module.

## Flow

1. The owners sign an order: sell `srcAmount` of `srcToken` for at least `minOut` of `dstToken` before `deadline`. The signed digest also binds the chain, this module, the safe nonce, the safe and the pinned router.
2. Anyone submits it with `requestSwap`. The module checks the order, stores it, and places a CashModule withdrawal hold on the input. A safe has one stored order at a time.
3. After the hold delay, the keeper quotes a route from Enso with the executor as both sender and receiver.
4. The keeper calls `executeSwap(safe, expectedSwapId, swapData, keeperMinOut)`. The caller needs `ENSO_SWAP_KEEPER_ROLE`.
5. The module deletes the order, releases the hold, and pulls any missing input out of the safe's Aave position.
6. The module asks the policy to approve the exact route with a static call. The policy must return the expected context hash. The module also checks that the policy's code is the code pinned when the executor was deployed.
7. The safe runs one batch: transfer the input to the executor, then call `executor.execute`.
8. The executor checks it received exactly the input amount, approves the router, calls it, resets the approval, checks the router took exactly the input amount, measures how much output token it gained, and sends all of that to the safe.
9. The module reads that amount from the executor, requires it to be at least `minOut` and `keeperMinOut`, resupplies it to Aave where that applies, runs the health checks, and emits `SwapExecuted` with the amount.

To cancel, the owners sign `cancelSwap`, or anyone calls `cancelExpiredSwap` after the deadline. Both read the live CashModule request. If it still belongs to this module, they cancel it through CashModule, which calls back and clears the order. If it does not, they clear the order directly.

## Design choices

- The executor is deployed inside `initialize` with `new`. `initialize` runs through the proxy, so the executor records the proxy as its module. Nothing found while building required a separate admin function.
- The executor publishes the output amount in a transient storage slot (`amountOut`). The safe's batch call returns no data, so the module reads the slot right after the batch. The batch reverts unless `execute` ran, and `execute` always overwrites the slot.
- The output is measured at the executor, not at the safe. Tokens that reach the safe some other way during the route do not count as swap output.
- The output must be an ERC-20. Orders that buy the native token are rejected. Supporting it needs a payable receive path and a native balance measurement on the executor, which this sketch leaves out.
- There are no native fees. `executeSwap` is not payable.
- The policy and the executor are fixed for the life of the proxy. Changing the policy needs a module upgrade that deploys a new executor.

## What is not done

- No production policy exists. The stub policy in the tests understands only the stub router. The real policy is the main safety control and is unwritten.
- The "router pays the executor" flow is not verified against the real Enso Router or the Enso API.
- The tests were written and compiled. They were not run.
- The code is not audited.
- There are no deployment scripts.

## Known limits

- The minimum-output checks use the amount the executor sends. If the output token takes a fee on transfer, the safe receives less than that amount. The policy would have to refuse such tokens.
- If an admin removes this module from CashModule's withdraw whitelist while a hold is still live, CashModule rejects the module's cancel call, so `cancelSwap`, `cancelExpiredSwap` and `executeSwap` revert. Worse, CashModule checks the whitelist as it is when a withdrawal is processed, so once the hold's finalize time passes anyone can call `processWithdrawal` and the input moves from the safe to this module, which has no function to return it. Recovery would need an upgrade. If something else replaces the hold first (for example the owners request their own withdrawal), both cancel functions work again. The full fix is in CashModule: record at request time that a hold belongs to a module.
- Tokens sent to the executor by mistake stay there. There is no rescue function.

# Held Enso swaps

Fresh routing is opt-in. The existing request and execute functions keep the signed route, including orders already in storage. Mode 1 requires a hold, a same-chain destination, distinct tokens, an ERC-20 input and the signing safe as recipient.

## Upgrade and verification

1. Audit the implementation, linked library and executor together. Validate on a fork and dev before scheduling an Optimism upgrade. Do not reuse the older native-fee deployment scripts or their CREATE3 salts.
2. Deploy and verify `src/enso/FreshSwapLib.sol:FreshSwapLib` first. Pin its address for every build, script and bytecode check with `--libraries src/enso/FreshSwapLib.sol:FreshSwapLib:<address>`. Run `forge build --sizes` with that link. Unpinned Foundry test addresses differ from deployed addresses.
3. Deploy the implementation with both current immutables, `etherFiDataProvider()` and `tradingSafeFactory()`. Check those values and `cashModule()` against the proxy. Use a new deployment salt. Verify the linked library address and runtime hashes before proposing the upgrade.
4. Upgrade the proxy through governance. As admin timelock call `initializeFreshSwapExecutor()` on the proxy once. Verify `freshSwapExecutor().module()` is the proxy and its code matches the audited executor. Calling the initializer on the implementation would configure only implementation storage.
5. Grant `keccak256("ENSO_SWAP_EXECUTOR_ROLE")` to the intended keeper in the data provider's role registry. Confirm cancellation, timeouts, legacy settlement, balance deltas, native fees and role restrictions before enabling new quotes.

## Execution

Use `freshSwapEligible(safe, srcToken)` before signing. Sign a zero native fee and send no value at execution. Fresh swaps reject nonzero fees. Quote the pinned `getSwap(safe).target` with the executor as sender and the safe as receiver. Recheck the stored ID, mode, router, source restrictions and fee. Simulate the full call from the authorized keeper immediately before sending. On failure keep the hold and requote until expiry. The signed floor and fresh floor both apply. Timing, minimum and assets remain visible on chain.

## Rollback

Disable new fresh quotes. Wait for cached signatures to expire and drain every outstanding mode 1 order through execution or cancellation. Reconcile active orders against on-chain state. Only then revoke the role or roll back the implementation. A legacy implementation cannot dispatch mode 1 and may leave the appended mode byte behind when clearing storage.

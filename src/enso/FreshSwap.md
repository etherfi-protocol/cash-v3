# Held Enso swaps

Fresh routing is opt-in. The existing request and execute functions keep the signed route, including orders already in storage. Mode 1 requires a hold, a same-chain destination, distinct tokens, an ERC-20 input and the signing safe as recipient.

## Route verification is required

Leave fresh requests disabled until a separately audited policy exists. This change contains no production policy. The only implementation in tests understands a fixed mock route. The [verified Optimism router](https://optimism.blockscout.com/address/0xF75584eF6673aD213a685a1B58Cc0330B8eA22Cf?tab=contract) pulls input from its caller, then forwards commands to a separate shortcuts contract. Isolating the caller alone cannot rule out use of existing allowances to other spenders.

The timelock pins the policy address and runtime code hash once per executor. Verify a non-upgradeable implementation and its dependencies. A proxy code hash cannot attest to its implementation. The validator must check the complete route and every nested operation, deny unknown or dynamic behavior it cannot prove safe, and exclude all use of third-party balances and approvals. An outer selector allowlist is insufficient.

The module makes a static call before funding. Only after independent verification may the policy return `keccak256(abi.encode(block.chainid, msg.sender, safe, executor, swap, freshMinOut))`, where msg.sender is the module proxy. This binds the full order, router, swap ID, exact route and both floors. A validator revert, malformed response or mismatched context raises `UnverifiedRoute()` and leaves the hold intact for retry or expiry. Missing policy configuration on a held input causes the eligibility check to revert.

## Upgrade and verification

1. Audit the implementation, linked library and executor together. Validate on a fork and dev before scheduling an Optimism upgrade. Do not reuse the older native-fee deployment scripts or their CREATE3 salts.
2. Deploy and verify `src/enso/FreshSwapLib.sol:FreshSwapLib` first. Pin its address for every build, script and bytecode check with `--libraries src/enso/FreshSwapLib.sol:FreshSwapLib:<address>`. Run `forge build --sizes` with that link. Unpinned Foundry test addresses differ from deployed addresses.
3. Deploy the implementation with both current immutables, `etherFiDataProvider()` and `tradingSafeFactory()`. Check those values and `cashModule()` against the proxy. Use a new deployment salt. Verify the linked library address and runtime hashes before proposing the upgrade.
4. Upgrade the proxy through governance. As admin timelock call `initializeFreshSwapExecutor(policy)` on the proxy once. Verify the executor policy and policyCodeHash against the audited artifact. Confirm `freshSwapExecutor().module()` is the proxy and its code matches the audited executor. Calling the initializer on the implementation would configure only implementation storage.
5. Grant `keccak256("ENSO_SWAP_EXECUTOR_ROLE")` to the intended keeper in the data provider's role registry. Confirm cancellation, timeouts, legacy settlement, balance deltas, native fees and role restrictions before enabling new quotes.

## Execution

Use `freshSwapEligible(safe, srcToken)` before signing. Sign a zero native fee and send no value at execution. Fresh swaps reject nonzero fees. Quote the pinned `getSwap(safe).target` with the executor as sender and the safe as receiver. Recheck the stored ID, mode, router, source restrictions and fee. Simulate the full call from the authorized keeper immediately before sending. On failure keep the hold and requote until expiry. The signed floor and fresh floor both apply. Timing, minimum and assets remain visible on chain.

## Rollback

Disable new fresh quotes. Wait for cached signatures to expire and drain every outstanding mode 1 order through execution or cancellation. Reconcile active orders against on-chain state. Only then revoke the role or roll back the implementation. A legacy implementation cannot dispatch mode 1 and may leave the appended mode byte behind when clearing storage.

## Keeper trust and supported inputs

The signer authorizes the order and pinned router. The keeper chooses timing within the allowed window, the route and the fresh minimum. On chain the keeper can choose a fresh minimum as low as one unit. The signed minimum remains binding, but a tighter backend slippage rule, best execution, off-chain fees and availability are not guaranteed by the module. Audit the keeper, its role membership, simulation and quote source separately. The independent policy must constrain fees and recipients even for a compromised keeper.

The pinned policy must implement `supportsInput(address)` using an audited, chain-specific allowlist. Reject unknown inputs, fee-on-transfer tokens, rebasing or share-based balances with rounding, and any token with unverified upgrade or callback behavior. Check exact debits and credits for both transfer legs and audit output behavior in route validation. Never use a balance tolerance or spend existing executor dust. A one-unit funding mismatch reverts in the executor. The safe wraps that error as `CallFailed(1)`, which can also indicate router failure. Inspect simulation traces before assigning a cause. A false result makes that input ineligible before signing. A false result does not prove that no hold applies. Before signing a legacy route, the backend must independently check the hold and apply the existing held-order slippage rules. A missing or invalid policy must prevent fresh signing. Recheck compatibility at execution and cancel if support is lost.

## Emergency response and replacement

Immediately stop new quotes and keeper broadcasts on suspected compromise. Revoke compromised executor roles through the existing registry. If pending signatures or the policy itself are unsafe, use the existing module pause, which also interrupts legacy requests and executions. Both cancellation methods remain callable while paused. Use signed `cancelSwap` or permissionless `cancelExpiredSwap` strictly after the deadline. Confirm the hold and stored order are cleared for every safe.

There is no policy setter or executor reset. A policy change requires a separately audited governance upgrade with a fresh executor and migration, or a new module deployment. Do not edit the existing storage slot manually. Before activation, drain orders and wait out signed requests since the signature binds the module and router but does not bind the policy address. Recheck the new code hashes, input list, roles and fork behavior before resuming.

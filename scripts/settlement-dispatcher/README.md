# Bin sponsor as uint8 upgrade (cash-v3 #386)

#386 replaces the `BinSponsor` enum with a `uint8` ID and keeps every settlement dispatcher in one mapping, so a new bin sponsor needs a `setSettlementDispatcher` call instead of an upgrade. `BinSponsorUint83CP.s.sol` deploys the new implementations and writes the Upgrade Safe bundles for Optimism.

The batch runs on the 2-day upgrade timelock (RoleRegistry owner) in this order:

| # | Target | Call |
|---|---|---|
| 1 | CashModule | `upgradeToAndCall(CashModuleCore impl, "")` |
| 2 | CashModule | `setCashModuleSettersAddress(CashModuleSetters impl)` |
| 3 | CashEventEmitter | `upgradeToAndCall(impl, "")` |
| 4 | DebtManager | `upgradeToAndCall(DebtManagerCore impl, "")` |
| 5-8 | SettlementDispatcher Reap, Rain, PIX, CardOrder | `upgradeToAndCall(impl, "")`, one impl per bin sponsor since `binSponsor` is immutable |
| 9-12 | CashModule | `setSettlementDispatcher(0..3, current dispatcher)` |

Calls 9-12 have to be in the same batch as the upgrade. The new CashModuleCore reads only the mapping, so spends for IDs 0-3 revert until they run. Corporate (ID 4) is not set here; it needs its own dispatcher proxy and a later `setSettlementDispatcher(4, ...)` call.

1. **Deploy the implementations** (EOA, registered EtherFiDeployer deployer). CREATE3 pins them at:

   | Implementation | Address |
   |---|---|
   | CashModuleCore | `0x894D5895f28bEa8D7ec20818951f1afDF5E3Fa26` |
   | CashModuleSetters | `0x184107934453A9EFfd8Afb6a1962D87454f946ff` |
   | CashEventEmitter | `0x85BcC9cC725848ae1e599649252fa8D9a5706F1F` |
   | DebtManagerCore | `0xDd08ea6998b9b1b3BB4D8E93542cB48858dCDD5a` |
   | SettlementDispatcherV2 (Reap) | `0xc681E6b2F17CE92849E6060D28D49E2Ee0b7EF47` |
   | SettlementDispatcherV2 (Rain) | `0xE380476F12f8A00B51CbbFb91680b12d84a6c9b1` |
   | SettlementDispatcherV2 (PIX) | `0xdc7A04aE046C699cdD64c7881c986689CAF83f60` |
   | SettlementDispatcherV2 (CardOrder) | `0xd511123163D70edf29C006220864F023bd19D845` |

   ```sh
   forge script scripts/settlement-dispatcher/BinSponsorUint83CP.s.sol --sig "deploy()" --rpc-url $OPTIMISM_RPC --account dev-admin --broadcast --verify
   ```

2. **Generate the bundles** (no broadcast). Checks the live implementations have not moved, rehearses the deploy when it has not happened, matches each implementation to a local build, replays both bundles on a fork, and checks the result: new implementations behind every proxy, IDs 0-3 resolve to the same dispatchers, each is still an allowed lend recipient, Corporate is unset, and the configuration each proxy exposes is unchanged.

   ```sh
   forge script scripts/settlement-dispatcher/BinSponsorUint83CP.s.sol --rpc-url $OPTIMISM_RPC --sender 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E --no-isolate -vvv
   ```

   | Bundle | Safe | When | What |
   |---|---|---|---|
   | `upgrade-safe-schedule` | Upgrade | session day | schedule the 12-call batch (2d) |
   | `upgrade-safe-execute` | Upgrade | 2d later | execute the batch |

3. **Check bytecode** with `test/upgrade-bytecode-verification/VerifyOPMainnet.t.sol`. The `pending386_*` tests check the pinned implementations once they are deployed; the live checks for the eight proxies skip until the batch executes.

IDs 0-3 keep their values, so cash-be's `CashContractBinSponsor` needs no change for this upgrade. It needs `Corporate = 4` before ID 4 is set.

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

# Corporate settlement dispatcher (bin sponsor 4)

Adds the Corporate card program on Optimism with a settlement dispatcher configured the same as Rain's. Needs the uint8 upgrade above (3CP-796) to have executed: only that CashModule takes program 4. `CorporateDispatcher3CP.s.sol` pins Rain's configuration and refuses to write bundles if Rain has changed since.

1. **Deploy** (EOA, registered EtherFiDeployer deployer). CREATE3 pins:

   | Contract | Address |
   |---|---|
   | SettlementDispatcherV2 implementation, program 4 | `0xcd68d68c574021E9995ed1bdc36ba5772e2193ea` |
   | Corporate dispatcher proxy (UUPSProxy, initialized with the Cash RoleRegistry and Rain's EURC destination) | `0x74BC6BBb3F41e7f0054AaDb2b27997D266352CB7` |

   ```sh
   forge script scripts/settlement-dispatcher/CorporateDispatcher3CP.s.sol --sig "deploy()" --rpc-url $OPTIMISM_RPC --private-key $PRIVATE_KEY --broadcast --verify
   ```

2. **Generate the bundles** (no broadcast). Applies 3CP-796 on the fork first if it has not executed, rehearses the deploy, matches the implementation and proxy to a local build, replays both timelock batches and checks the Corporate configuration equals Rain's.

   ```sh
   forge script scripts/settlement-dispatcher/CorporateDispatcher3CP.s.sol --rpc-url $OPTIMISM_RPC --sender 0x7D829d50aAF400B8B29B3b311F4aD70aD819DC6E --no-isolate -vvv
   ```

   | Bundle | Safe | Timelock | What |
   |---|---|---|---|
   | `admin-safe-schedule`, `admin-safe-execute` | Admin Safe `0x47992A4E7920EE57eb3dD06131C1a086963b240B` (nonces 34, 35) | admin timelock, 8h | copy Rain's settlement recipients (USDC, USDT, USD₮0, ZCHF), liquidUSD withdraw queue, Midas vaults (weEUR, liquidRESERVE, liquidRWA) and Frax config to the Corporate proxy |
   | `upgrade-safe-schedule`, `upgrade-safe-execute` | Upgrade Safe (nonces 16, 18) | upgrade timelock, 2d | `CashModule.setSettlementDispatcher(4, Corporate proxy)`, with 3CP-796's operation as its timelock predecessor |

   The Upgrade Safe runs both 3CPs interleaved so they execute together: 15 schedule 3CP-796, 16 schedule Corporate, 17 execute 3CP-796, 18 execute Corporate. The predecessor makes the timelock refuse the Corporate execute until 3CP-796 has executed, whatever the Safe order.

Rain has no CCTP config and no refund wallet of its own (it falls back to the data provider's), so neither is set. The settlement recipients and the EURC destination are Rain's, so Corporate spends settle to the same places as Rain's until they are changed. cash-be needs `Corporate = 4` in `CashContractBinSponsor` before it routes spends to program 4.

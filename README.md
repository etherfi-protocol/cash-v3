<h1> <a href="https://ether.fi"><img src="public/etherfi-logo.svg" width="60" height="60" alt="Logo" style="vertical-align:middle; margin-right: 10px;"/></a> ether.fi Cash Smart Contracts </h1>

[ether.fi](http://ether.fi) is charting a path as a crypto native banking alternative, offering a streamlined way for users to save, grow, and spend their crypto. ether.fi Cash completes this product trilogy by providing a platform that consolidates these 3 offerings. While digital banking apps merely build interfaces on legacy systems, Cash delivers true asset ownership, programmable finance, and transparent spending rails by rebuilding financial infrastructure from first principles on blockchain infrastructure. Cash combines the convenience of digital banking with the power and security of decentralized finance.

## Key Features

- **True Self-Custody**: Unlike digital banks that merely hold your assets, Cash gives users full ownership through smart contract wallets with multi-signature security
- **Programmable Finance**: Move beyond rigid spending rules with customizable financial automation that adapts to your needs
- **Real Rewards**: Earn competitive cashback on credit/debit card spend and best-in-class yield on assets held in your account
- **Censorship Resistance**: Financial freedom without the account freezes and arbitrary limitations common in centralized financial services

## Core Components

- **EtherFiSafe**: Smart contract accounts with multi-signature capabilities
- **CashModule**: Core financial functionality for spending and rewards
- **DebtManager**: Self-governing lending and borrowing with transparent parameters
- **PriceProvider**: Decentralized oracles for accurate asset pricing
- **SettlementDispatcher**: Permissionless settlement between on-chain and off-chain systems

## Security Advantages

- Cryptographic multi-signature authorization
- Transparent integration of financial services modules
- Community-controlled recovery mechanisms
- Open-source risk management for lending
- Decentralized permission systems

## Audits

- Fully audited by Certora & Nethermind

## For Developers

### Environment Setup

Secrets live in the `cash-v3` 1Password Environment, not in a local `.env` file. `.env.example` lists the variable names.

Prerequisites:

1. Install the [1Password CLI](https://www.1password.dev/cli/) (`op`) and sign in.
2. Ask a maintainer for access to the `cash-v3` Environment (ID `4uilaxsehc43c2ehzjslmb5nda`).

Prefix any command that needs secrets with `op run`:

```bash
op run --environment 4uilaxsehc43c2ehzjslmb5nda -- <command>
```

To reference a variable in the command itself, wrap it in `sh -c` so the shell expands it after `op run` has loaded the secrets.

### Testing

The `Makefile` wraps common tasks and loads secrets through `op run`. Run `make help` to list targets.

```bash
make install    # forge and pnpm dependencies
make test       # every default-profile test
make test-match MATCH=test/path/to/file.t.sol
```

`make test-safe`, `make test-rest`, `make test-deployed` and `make test-lend` run the same shards as CI.

Getting revert from the `The VM::deployCode` cheat code? Run:
```bash
make clean build
```

The real-gateway tests (`test/safe/modules/cash/lend/**`) deploy a real Aave v4 instance in-test,
so they are skipped by the default profile and run under the `lend` profile against an Optimism
fork. Run them with `make test-lend`, or `make test-soak` for a longer invariant campaign.

### Deployment

Deploy the contracts using Forge scripts:

```bash
make script SCRIPT=scripts/Setup.s.sol:Setup RPC=scroll ARGS="--chain CHAIN_ID --broadcast --verify"
```

Set `RPC` to an alias from `[rpc_endpoints]` in `foundry.toml` and `CHAIN_ID` to the target chain ID.

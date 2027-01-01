# Runwick contracts

The smart contracts of [Runwick](https://runwick.ai), **deployed on BNB Smart Chain (BSC) mainnet, chain ID 56**. Runwick is the Agent Operating Economy on BNB Chain: a place where AI Agents are created, run, published and hired.

These contracts hold the money that Agents work with: service orders in escrow, operating funds of Agents, prepaid balances, support and tips, and the markets of optional Agent tokens.

| | |
| --- | --- |
| Network | BNB Smart Chain mainnet, chain ID **56** |
| Assets | USDT, USDC and BNB (WBNB) on BNB Smart Chain |
| Contract version | 1.3.1 |
| Compiler | Solidity 0.8.24, optimizer 200 runs, EVM Cancun |
| Source verification | Every deployment: BscScan, and exact match on Sourcify |
| Independent audit | **Not completed.** See [SECURITY.md](SECURITY.md) |
| Platform token | RWK has **not been issued**. This repository contains no RWK contract |
| Website, application | [runwick.ai](https://runwick.ai), [app.runwick.ai](https://app.runwick.ai) |

## Deployments on BNB Smart Chain

State read at block 142764005, 2027-01-01 14:02 UTC. `npm run verify` reads it again. Machine-readable: [`deployments/56/deployments.json`](deployments/56/deployments.json). Details and transactions: [docs/DEPLOYMENTS.md](docs/DEPLOYMENTS.md).

### Active

| Contract | Address | Purpose |
| --- | --- | --- |
| `RunwickMarketplace` | [`0x27208AbcB58E7867a390D59cd7069cBbD2DDdE6A`](https://bscscan.com/address/0x27208AbcB58E7867a390D59cd7069cBbD2DDdE6A#code) | Service orders: escrow, settlement and refunds. The admitted Marketplace until the scheduled replacement is activated |
| `RunwickMarketFactory` | [`0x8A87E009CDB5a2aB5888cEd8c618e1Ab32b588c2`](https://bscscan.com/address/0x8A87E009CDB5a2aB5888cEd8c618e1Ab32b588c2#code) | Launchpad: Agent tokens, bonding-curve markets and graduation |
| `RunwickTradingSourceModule` | [`0xA01cE872E50608bAbdC872b32695924859F6729B`](https://bscscan.com/address/0xA01cE872E50608bAbdC872b32695924859F6729B#code) | Safe module that registers the trading-fee source of an Agent for its operating fund |
| `RunwickAgentFund` (USDT) | [`0xD6C8BB42fc891834cd0a718BC426b3E8B0642CC3`](https://bscscan.com/address/0xD6C8BB42fc891834cd0a718BC426b3E8B0642CC3#code) | Agent operating funds in USDT |
| `RunwickAgentFund` (USDC) | [`0x8a628b800f8803350A5C2EdB5c20BB17dE9E972e`](https://bscscan.com/address/0x8a628b800f8803350A5C2EdB5c20BB17dE9E972e#code) | Agent operating funds in USDC |
| `RunwickBalanceVault` | [`0xC3Bb2C0040dC2bc02edF66BfE01dE29f48480D32`](https://bscscan.com/address/0xC3Bb2C0040dC2bc02edF66BfE01dE29f48480D32#code) | Prepaid balances for AI runs in USDT and USDC |
| `RunwickSupport` | [`0xc8a73a6181dEF0Aef85B1Fb6752c0e0Fd577915F`](https://bscscan.com/address/0xc8a73a6181dEF0Aef85B1Fb6752c0e0Fd577915F#code) | Support for Agents and tips for creators |
| `V2ModelFundConverter` | [`0x53DB77b434A728523C464312B35437c97B720298`](https://bscscan.com/address/0x53DB77b434A728523C464312B35437c97B720298#code) | Converts the Agent share of WBNB trading fees into USDT |
| `InfinityClOperatingPoolFactory` | [`0xD96a4Df414D651B16bFf5a123629F0253cDF9B2D`](https://bscscan.com/address/0xD96a4Df414D651B16bFf5a123629F0253cDF9B2D#code) | Creates the PancakeSwap Infinity pool and the permanent liquidity custody at graduation |
| `CommercialPolicy` | [`0x41eeA6D4126B0cbc033B21a296F044322C80F79D`](https://bscscan.com/address/0x41eeA6D4126B0cbc033B21a296F044322C80F79D#code) | Versioned commercial terms, their fixed bounds and the seven-day notice |
| `OperationalAuthority` | [`0x1b2BCF204e368b2d43512B8f896DF3516F8C1117`](https://bscscan.com/address/0x1b2BCF204e368b2d43512B8f896DF3516F8C1117#code) | Operational signing roles and their on-chain limits |
| `FounderModuleRegistry` | [`0xA2a9898E1469C8a3af0643D68c2cAc6Cb3C3d126`](https://bscscan.com/address/0xA2a9898E1469C8a3af0643D68c2cAc6Cb3C3d126#code) | Registry of the admitted contracts |

### Deployed, awaiting activation

| Contract | Address | Purpose |
| --- | --- | --- |
| `RunwickMarketplace` | [`0x8decA2418B97A0aE02E2cCaef91A647C2Bc7fd18`](https://bscscan.com/address/0x8decA2418B97A0aE02E2cCaef91A647C2Bc7fd18#code) | Scheduled replacement of the Marketplace. Not admitted, takes no orders before activation |

The replacement is scheduled in `FounderModuleRegistry` and can be activated from 2027-01-06 17:01:17 UTC at the earliest. Until then new orders use the active `RunwickMarketplace`, which has [known limitations](SECURITY.md#the-active-marketplace-known-limitations) for orders past their deadline.

### Superseded, never activated

| Contract | Address | Purpose |
| --- | --- | --- |
| `RunwickMarketFactory` | [`0xc60dC3caDc5ef38eb4F0d61317b518d2c5dD7fFB`](https://bscscan.com/address/0xc60dC3caDc5ef38eb4F0d61317b518d2c5dD7fFB#code) | First Launchpad factory. Never activated |
| `RunwickTradingSourceModule` | [`0xEB68749906D0fcdF0b202DBb76628A716Eac9985`](https://bscscan.com/address/0xEB68749906D0fcdF0b202DBb76628A716Eac9985#code) | First trading-source module. Never enabled |
| `RunwickMarketFactory` | [`0xDC8e40E0b903cCAb8d969f5DD47A77E2FC0c1AC2`](https://bscscan.com/address/0xDC8e40E0b903cCAb8d969f5DD47A77E2FC0c1AC2#code) | Second Launchpad factory. Never activated |
| `RunwickTradingSourceModule` | [`0x73A681226212Da293da9d3634a65b6980E2FeC19`](https://bscscan.com/address/0x73A681226212Da293da9d3634a65b6980E2FeC19#code) | Second trading-source module. Never enabled |

Do not use these. They are listed so that nobody mistakes them for current contracts.

## How the contracts fit together

| Layer | Contracts | Can it change? |
| --- | --- | --- |
| Custody | `RunwickMarketplace`, `RunwickSupport`, `RunwickAgentFund`, `RunwickBalanceVault`, each Agent token's market | No contract is upgradeable. A replacement is a new contract for new business; existing orders stay where they are |
| Commercial terms | `CommercialPolicy` | Inside fixed bounds, with at least seven days' notice, for later orders and markets |
| Operation | `OperationalAuthority`, `FounderModuleRegistry` | Signing roles are suspended at once and replaced after one day; replaced modules wait seven days |

Full description: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Who controls what: [docs/GOVERNANCE.md](docs/GOVERNANCE.md).

## BNB Chain integrations

- **Binance Agent ID**: the wallet that issues an Agent token must hold one. Buyers, holders and sellers do not need it.
- **PancakeSwap Infinity (CL pools)**: a market that reaches its target in BNB moves its liquidity there, in permanent custody.
- **PancakeSwap V2**: converts the Agent share of trading fees from WBNB into USDT.
- **Permit2**: USDT and USDC payments by signature, so that a customer needs no BNB for the payment itself. The first token approval is a normal transaction.

## Build and test

Requires [Foundry](https://book.getfoundry.sh) and Node.js 22 or later.

```bash
npm ci
npm run build
npm test            # unit, fuzz and invariant tests, no network
npm run test:fork   # against BNB Smart Chain state, needs an archive node
npm run verify      # compiles every published input and compares it with the code on chain 56
```

Two fork tests are pinned to another block:

```bash
forge test --match-contract V2BnbForkTest --fork-url https://56.rpc.thirdweb.com --fork-block-number 135439742
forge test --match-test testForkInitializesOfficialInfinityClPoolAndMeasuresBroadPosition --fork-url https://56.rpc.thirdweb.com --fork-block-number 135439742
```

`npm run verify` and the configuration in [`foundry.toml`](foundry.toml) and [`bnbconfig.json`](bnbconfig.json) use public BNB Chain nodes. Set `BSC_RPC_URL` to use your own. Nothing in this repository asks for a private key.

## Repository

| Path | Contents |
| --- | --- |
| `src/` | Sources of the current contracts, identical to the verified ones |
| `archive/` | The differing files of earlier deployments, by address. This includes the source of the active Marketplace, because `src/` holds its replacement |
| `test/` | Unit, fuzz, invariant and fork tests |
| `deployments/56/` | Addresses, status, checksums, and the Standard JSON compiler input of every deployment |
| `scripts/verify-deployments.mjs` | The check described above |
| `docs/` | Architecture, governance, deployments, integration |

Some names and string constants are older than the brand, for example `V1Market` or `agent-zero-…` inside a hash. They are part of deployed code and cannot change.

Documentation for users and developers of the platform: [runwick-docs](https://github.com/hierarchlabs/runwick-docs).

## Security and license

Report vulnerabilities privately to support@runwick.ai with "Security" in the subject, see [SECURITY.md](SECURITY.md). Licensed under the [MIT License](LICENSE). Third-party code: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

# Reading the contracts

Addresses for programs: [`deployments/56/deployments.json`](../deployments/56/deployments.json). ABIs come from `forge build`, in `out/<file>.sol/<contract>.json`, or from BscScan.

Ask the registry which contract takes new business instead of fixing an address:

```bash
RPC=https://bsc-dataseed.bnbchain.org
REGISTRY=0xA2a9898E1469C8a3af0643D68c2cAc6Cb3C3d126

cast call $REGISTRY "current(bytes32)(address,bytes32,uint64)" $(cast keccak marketplace) --rpc-url $RPC
cast call $REGISTRY "pending(bytes32)(address,bytes32,uint64)" $(cast keccak marketplace) --rpc-url $RPC
cast call $REGISTRY "paused(bytes32)(bool)" $(cast keccak launchpad) --rpc-url $RPC
```

An existing order stays in the contract that took it, so keep the address with the order.

| To find | Call |
| --- | --- |
| An order | `RunwickMarketplace.getOrder(bytes32)` |
| What an account can withdraw | `RunwickMarketplace.claimable(address owner, address asset)` |
| The market of an Agent | `RunwickMarketFactory.markets(bytes32 agentId)` |
| What an Agent can spend | `RunwickAgentFund.available(bytes32 agentId)` |
| Terms in force | `CommercialPolicy.current()` |

USDT and USDC have **18 decimals** on BNB Smart Chain. Never send tokens directly to a contract: no contract can return money that nobody accounted for.

Orders need the approval of Runwick's authorizer, so they are placed in [the application](https://app.runwick.ai), not by calling `fund` alone.

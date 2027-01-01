# Architecture

All contracts run on BNB Smart Chain, chain ID 56. Nothing here can create or sell RWK, which has not been issued.

## Contracts

| Contract | Purpose | Holds money of |
| --- | --- | --- |
| `RunwickMarketplace` | Orders, creator reserves, earnings that can be withdrawn | Customers, creators, Runwick's income |
| `RunwickSupport` | Support for an Agent, tips for a creator | Tips and Runwick's income until withdrawn |
| `RunwickAgentFund` (USDT, USDC) | Money that can only pay for the runs of one Agent | Creators, supporters, trading fees, grants |
| `RunwickBalanceVault` | Prepaid balances for AI runs | Their owners, Runwick's income |
| `RunwickMarketFactory` | Agent tokens and their bonding-curve markets | Nobody; each market holds its own BNB |
| `RunwickTradingSourceModule` | Registers the fee source of a market for the fund of the same Agent | Nobody |
| `InfinityClOperatingPoolFactory` | PancakeSwap Infinity pool after graduation | Liquidity in permanent custody |
| `V2ModelFundConverter` | WBNB trading fees into USDT for the Agent's fund | Nothing between two calls |
| `CommercialPolicy` | Versions of the commercial terms | Nobody |
| `OperationalAuthority` | Signing roles and their limits | Nobody |
| `FounderModuleRegistry` | Contracts that may take new business | Nobody |

## A service order

1. The creator signs an offer: price, highest running cost, highest cancellation charge, times, Agent, reinvestment.
2. The customer signs the purchase with that exact price. USDT or USDC moves through Permit2.
3. Runwick's authorizer approves the order. It cannot change a term of either side.
4. The creator's reserve commits the highest running cost. Money of customers and reserves of creators are counted separately.
5. A delivered order divides the price: commission, running cost, reinvestment, the rest to the creator. `claimFor` sends an amount to its owner and to nobody else.

| Step | Time limit |
| --- | --- |
| Start | 1 hour, then the full price returns |
| Delivery | 10 minutes to 30 days, as the offer says, then the full price returns |
| Review by the customer | None for results a machine can check, otherwise 24 to 72 hours |
| Cost statement after a cancellation | 24 hours, then the full price returns |
| Decision of a dispute | 14 days, then the disputed part returns to the customer |
| Appeal | Within 48 hours, decided within 14 days |

## Commercial terms

| Term | Now | Bounds fixed in the contract |
| --- | --- | --- |
| Marketplace commission | 20% | 0 to 25% |
| Smallest order | 1 USDT or USDC | 0.10 to 100 |
| Fee on support, fee on a tip | 5% each | 0 to 10% |
| Fee when a creator closes an Agent, on the creator's own remaining money | 10% | 0 to 10% |
| Trading fee on an Agent token, buying and selling | 1.25% each | 0 to 2% |
| Its division: creator, Agent fund, Runwick | 50 / 20 / 30% | At least 50, at least 10, at most 40 |

New terms need seven days' notice. An order, a gift and a market keep the terms under which they began.

## Agent token markets

- Supply 1,000,000,000: 600,000,000 on the curve, 400,000,000 for liquidity.
- Target 1, 3 or 5 BNB, or 5 to 1,000 BNB in steps of 0.01, fixed at creation.
- At the target the raised BNB and the reserved tokens become PancakeSwap Infinity liquidity that nobody can withdraw. The curve fee ends; the pool's own fee of 0.25% that this liquidity collects follows the same division.
- A token gives no share of an Agent, its earnings or Runwick.

## Agent funds

Sources are counted apart: creator, reinvestment, support, trading fees, grants. When an Agent closes, after 30 days' notice, what is left returns in proportion to the people who paid it in. The part from trading fees can only fund other Agents.

## Signatures

Payments, withdrawals, reserves and deposits can be signed instead of sent. A signature (EIP-712) names owner, asset, amount, highest network fee, a number that counts once, and a time limit. Whoever sends it can change nothing. The network fee never passes 0.50 USDT or USDC.

Signatures are checked with OpenZeppelin `SignatureChecker`, so ERC-1271 smart accounts work. An account with an EIP-7702 delegation is treated as a smart account. **The contracts do not depend on EIP-7702**, and none of Runwick's signing accounts uses a delegation.

## Exits that need no Runwick key

Withdrawing earnings, tips and refunds, taking back a free reserve or a prepaid balance, ending an overdue order with `finalize`, finishing the closing of an Agent, and selling an Agent token on its curve.

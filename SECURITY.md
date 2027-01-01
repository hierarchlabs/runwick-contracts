# Security

## Report a vulnerability

Write to **support@runwick.ai** with "Security" in the subject. Please do not open a public issue, do not use other people's funds or data, and test on a local fork. There is no bug bounty programme at present.

## State of review

**No independent security audit of these contracts has been completed.** The engineering team has tested and reviewed them itself, with unit, fuzz, invariant and fork tests and static analysis. That does not replace an audit.

## The active Marketplace: known limitations

Service orders use the original `RunwickMarketplace`, `0x27208AbcB58E7867a390D59cd7069cBbD2DDdE6A`. Two of its rules do not stop at the delivery deadline of an order. They are corrected in the scheduled replacement, `0x8decA2418B97A0aE02E2cCaef91A647C2Bc7fd18`, which is **not active** and can be activated from 2027-01-06 17:01:17 UTC at the earliest.

| After the deadline of a started order | Active contract | Replacement |
| --- | --- | --- |
| The customer cancels | Opens a 24-hour window in which the verifier can state a cost, up to the maximum the customer signed. The customer can then receive less than the full price | The full price returns at once |
| The verifier records a failure | Still possible until the order is finalized. The customer gets the full price, but a cost up to the signed ceiling can be taken from the creator's reserve | Refused |

- **What a customer can do:** after the deadline, call `finalize` instead of `cancel`. Anybody can call it, and it returns the full price.
- **What Runwick does:** its verifier service checks the finalized times and signs neither charge after the deadline. This is a safeguard of the service. The active contract does not enforce it.
- An order stays in the contract that took it, so these limitations apply to every order of the original contract, also after the replacement is active.

## Static analysis

Slither 0.11.6 on a clean build of `src/`, 2027-01-01: 168 results, 24 High, 45 Medium, 74 Low, 25 informational. The original Marketplace in `archive/` was analysed separately, with the same classes of result. The team read every High and Medium and found no defect:

| Result | Judgement |
| --- | --- |
| `arbitrary-send-erc20` in `SignedPayments._pull` | Every caller passes `msg.sender` as the payer or has just checked that they are equal |
| `arbitrary-send-eth` in `V1Market.sell` | Pays the seller, who is `msg.sender`, for tokens received in the same call |
| `reentrancy-balance`, `reentrancy-eth`, `reentrancy-no-eth` | The balance is compared on purpose, to refuse a token that moves another amount. Entry points that move money are guarded against re-entry or open to one fixed caller, and the contracts called are fixed at deployment or created by the factory |
| `incorrect-equality` | Compares amounts with zero, a status or an address |
| `unused-return`, `uninitialized-local`, `divide-before-multiply` | Tuple values that are not needed, counters that start at zero, and a split that keeps the remainder |

This is the team's own judgement, not an audit.

## Known limits

- The administrative Safes need one signature each, without an independent co-signer. See [docs/GOVERNANCE.md](docs/GOVERNANCE.md).
- The issuers of USDT and USDC on BNB Smart Chain can freeze or upgrade their tokens.
- A dispute that nobody decides within 14 days returns the disputed part to the customer.
- A caller of `finalize` who supplies too little gas can make a creator's voluntary reinvestment fail. The amount then stays with the creator as earnings.
- Accounts with an EIP-7702 delegation are checked through ERC-1271. If the delegated code does not support it, their signatures are refused; they can still send transactions themselves.
- Tokens sent directly to a contract, outside its functions, are lost.

## Scope

The contracts marked active or awaiting activation in [`deployments/56/deployments.json`](deployments/56/deployments.json). Runwick never asks for a private key or a recovery phrase, and RWK has not been issued: any token presented as RWK is not ours.

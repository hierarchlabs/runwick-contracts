# Governance and control

**Runwick administers the contracts itself.** The Safes below each need one signature of one owner. There is no independent co-signer and no token vote. Delays and bounds in the contracts limit what an administrator can do; they do not make the control independent.

## Safes

| Safe | Address | May | May not |
| --- | --- | --- | --- |
| Governance | [`0x4B3cdF6bAE89d232e209ebFe3A0d47DE045285Cd`](https://bscscan.com/address/0x4B3cdF6bAE89d232e209ebFe3A0d47DE045285Cd) | Schedule terms, admit contracts, replace signers, raise limits after seven days, end a pause, decide an appeal | Move money of an order, balance or reserve, or change a term of an existing order or market |
| Guardian | [`0x0a6731CaA3Ecc998EeCC4ea9178064FecF62c777`](https://bscscan.com/address/0x0a6731CaA3Ecc998EeCC4ea9178064FecF62c777) | Pause new payments and launches, suspend a signer, lower limits | End a pause, move money |
| Operations | [`0xbb7529050DC7e5db36cAB0226D25B894a3533214`](https://bscscan.com/address/0xbb7529050DC7e5db36cAB0226D25B894a3533214) | Deploy, decide a dispute between the two sides of an order | Pay a disputed amount to anybody else |
| Treasury | [`0x93d12B4627C38ca74E6749C7E6e32AA5B876dC12`](https://bscscan.com/address/0x93d12B4627C38ca74E6749C7E6e32AA5B876dC12) | Collect Runwick's own income | Anything else |
| Reserve | [`0x9a59e08bD2604f35b9F0b318539b14A5fe4a0EC5`](https://bscscan.com/address/0x9a59e08bD2604f35b9F0b318539b14A5fe4a0EC5) | Give grants to Agents | Take money out of a fund |

## Signing roles

`OperationalAuthority` holds six roles: authorizer, dispatcher, verifier, billing, registrar and arbiter. `signerOf(role)` shows the present account. The services that sign automatically cannot name a recipient: money moves only between the sides of an order, the fund of the Agent and the treasury.

| Role | One operation | One UTC day |
| --- | --- | --- |
| Verifier | USD 750 | USD 7,500 |
| Billing | USD 200 | USD 1,500 |
| Arbiter | USD 750 | USD 4,000 |

Limits are lowered at once and raised after seven days.

## Delays

| Change | Wait |
| --- | --- |
| New commercial terms | 7 days |
| Replacement of an admitted contract | 7 days. The first release of a module has no wait |
| New owner of the registry | 7 days |
| Replacement of a signing account, which signs its own acceptance | 1 day |
| Suspension of a signer, pause | none |

A pause stops new payments and launches only. Delivery, refunds, disputes and withdrawals go on.

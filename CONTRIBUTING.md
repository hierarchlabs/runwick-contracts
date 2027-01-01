# Contributing

Issues with questions and corrections are welcome. Vulnerabilities go to support@runwick.ai instead, see [SECURITY.md](SECURITY.md).

- Files in `src/` and `archive/` are the sources of contracts that exist on chain. They have to stay identical to the verified ones; even a changed comment changes the metadata hash. `npm run verify:offline` checks this.
- Documentation and tests can be changed. Run `npm test` and `npm run verify` before a pull request.

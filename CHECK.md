# ETH2030 public-01 backend

- [x] Gate the adapter on explicit profile, Ethereum chain type, chain ID and genesis.
- [x] Preserve frames, receipts, fee budget, nonce sequence, roles and header commitments.
- [x] Index current and displaced inclusions and fix deployment classification.
- [x] Bind Mode 3 and Mode 5 data to transaction IDs and per-block commitments.
- [x] Fetch metadata, optionally retain proof bytes and cross-check a canonical beacon root.
- [x] Exercise PostgreSQL replay, reorg, restart, failure and HTTP API paths.
- [ ] Confirm retained proof bytes and Lighthouse/Dora agreement against two live finalized blocks.
- [ ] Qualify genesis-to-head catch-up and trace, token and contract calls before rollout.
- [x] Implement the [frontend pages](https://github.com/fyInALT/blockscout-frontend/pull/1) in the separate frontend repository.
- [ ] Qualify the paired production images and public navigation with live indexed data.

## Public-01 proof conflicts

- [x] Reproduce conflicting Dora responses and distinguish temporary unavailability.
- [x] Test HTTP handling, durable mismatch, recovery, and branch changes.
- [x] Replay public-01 transactions and proof bytes.

## Follow-up review

- [x] Exercise ETH2030 RPC errors through the production HTTP transport.
- [x] Preserve source-specific recovery requirements across outages and restarts.
- [x] Re-run the relevant suites and public capture replays, then review rollout gaps.

# ETH2030 public-01 backend

Local integration candidate based on Blockscout v12.2.0 at `3326adfa878e0b929e85bea4e052c4ab1084cd46`. The profile is off by default. No node, gateway, database or signing state on public-01 was modified.

## Staging setup

Use a new PostgreSQL database, the Ethereum build and the upstream Blockscout configuration for the API and indexer. Apply the regular repo migrations including `20261223090000`. Before the first sync, run the additional nonce SQL exactly once on **the new public-01 database**. It changes column types and can rewrite tables. Never run it on a shared explorer.

```bash
psql -v ON_ERROR_STOP=1 "${DATABASE_URL:?new public-01 DB}" -f apps/explorer/priv/eth2030/public01.sql
export CHAIN_TYPE=ethereum CHAIN_ID=8288002
export ETH2030_PROFILE=eth2030-8288-p0-v6
export ETHEREUM_JSONRPC_VARIANT=geth
export ETHEREUM_JSONRPC_HTTP_URL="${INDEX_RPC:?private archive EL URL}"
export ETHEREUM_JSONRPC_RECEIPTS_BY_BLOCK=true
export ETHEREUM_JSONRPC_MAX_RECEIPTS_BY_BLOCK=2048
export INDEXER_CATCHUP_BLOCKS_BATCH_SIZE=2 INDEXER_CATCHUP_BLOCKS_CONCURRENCY=1
export INDEXER_DISABLE_INTERNAL_TRANSACTIONS_FETCHER=true
export INDEXER_DISABLE_PENDING_TRANSACTIONS_FETCHER=true
export BLOCK_RANGES=17040..17047
```

These are staging overrides for an existing Blockscout installation. The API and indexer must share the profile and database. Only the indexer starts a proof worker. Ensure every EL URL, including any fallback, serves the same genesis. Keep the initial range isolated. For full qualification use a fresh database without the range restriction. Select the private archive EL for indexing. The public gateway is suitable for bounded read-only checks only.

The default worker calls `eth_getBlockAggregation8288([executionHash,false])`. Set `ETH2030_FETCH_PROOF_BYTES=true` only with a private endpoint that explicitly permits the second argument to be true. A denied request falls back to metadata. For optional consensus checks set both `ETH2030_BEACON_URL` and `ETH2030_DORA_URL` to internal base URLs. The worker requires a canonical header, finalized Dora view, matching execution hash and number, both commitments, and byte equality with the Lighthouse payload envelope. No parent beacon root substitution is allowed. Polling and retries run outside the import transaction. A lease expires after 90 seconds. Writes require the same lease and canonical block hash.

## API contract

- `GET /api/v2/transactions/{hash}` includes `frame_transaction` in the transaction types and an `eth2030` object with the original frame data, resolved Mode 5 entries, signing hash, fee budget, nonce sequence, payer and ordered frame results. List rows use a smaller projection. Treat `nonceSeq` as an exact hex quantity. A null outer recipient is valid.
- `GET /api/v2/blocks/{hash}` includes `eth2030` header commitments, slot, counts and proof metadata. The signed signature delta in bytes is `5646 × uniqueClaims − proofBytes`. This excludes inline witnesses and framing. Negative results are valid.
- `GET /api/v2/blocks/{hash}/eth2030/proof` returns an octet stream only when stored bytes match the canonical commitment. Missing data, a metadata-only response or a displaced block returns 404. This route never calls an EL or prover.
- `empty`, `pending`, `unavailable`, `metadata_matched`, `bytes_matched` and `mismatch` are distinct. Metadata establishes the dependency set and the EL-reported length. Byte matching checks Keccak-256 against the header. A populated `beaconRoot` additionally records consensus cross-checks. No state denotes independent cryptographic verification or GPU attribution.

## Evidence on 2026-12-23 UTC

PostgreSQL 16, Elixir 1.20.5 and OTP 29.1.2. The targeted RPC, indexer, explorer and Phoenix suites passed 44, 38, 167 and 151 cases respectively (400 total). This covered the relevant umbrella applications in test mode. The unrelated NFT media application needs FFmpeg development headers to compile on this host. The web suite uses ChromeDriver and the upstream CI account setting.

```bash
# After configuring a dedicated migrated TEST_DATABASE_URL and installing locked dependencies
export MIX_ENV=test
(cd apps/ethereum_jsonrpc && mix test test/ethereum_jsonrpc/{block,blocks,receipt,transaction,transactions,receipts}_test.exs)
(cd apps/indexer && mix test test/indexer/{eth2030,block/fetcher/receipts,transform/addresses}_test.exs)
(cd apps/explorer && mix test test/explorer/chain/{address,transaction,block,import/runner/{addresses,transactions,blocks}}_test.exs)
(cd apps/block_scout_web && ACCOUNT_ENABLED=true mix test test/block_scout_web/{views/api/v2/{block,transaction}_view,controllers/api/v2/{transaction,block,eth2030}_controller}_test.exs)
```

An additional local capture replay imported genesis through height 2, then 17040–17047 twice (64 transactions both times). The union of nine nonempty samples produced 144 transactions, 144 payers and 288 frame results. These are sampled ranges, not a contiguous sync. The committed fixtures include the 17046–17047 pair, 17047 receipts and public aggregation response. The separate P0 vectors cover mixed and duplicate claims with a real v6 proof. Dora and Lighthouse responses in unit tests are simulated.

| Data source | Unique claims | Proof bytes | Signature delta | Binding |
| --- | ---: | ---: | ---: | --- |
| P0 mixed test vector | 16 | 167632 | -77296 | Bytes matched offline |
| public-01 block 17047 | 16 | 167824 | -77488 | Metadata matched |
| public-01 block 17469 | 16 | 167664 | -77328 | Metadata matched |

At 08:51:23 UTC the finalized tag and height 17469 both returned `0x204117b1a77f41cb68e88e7c689fc0d6de900440b639be8301cf21d0191f3abd`, 16 transactions and 3,249 execution block bytes. A separate capture replay passed the database, worker and API checks for that hash. The public gateway rejected raw proofs with HTTP 403. SSH to the client timed out during the banner exchange. A no-sender identity precompile call still returned -32015. Keep the rollout gates in [CHECK.md](CHECK.md) open.

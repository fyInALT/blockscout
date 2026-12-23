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

## Proof conflicts on public-01

This follow-up targets the `eth2030` integration branch. It needs no new migration. A Dora or Lighthouse HTTP 409, malformed success response, contradictory summary or wrong proof binding now produces `mismatch`. A 404, pending finality or a transport outage still permits an EL-only result when no conflict is known. The worker checks the view before requesting a proof and the proof before requesting the envelope.

A mismatch clears downloadable bytes in the same lease- and canonicality-checked database update. Retry requirements live in the existing proof JSON and stay out of API v2. A raw-proof conflict cannot recover through metadata alone. A conflict observed with consensus checks enabled needs a successful finalized cross-check. Keep the original sources available for retries. Do not clear a mismatch by resetting the database.

PostgreSQL 16 regression runs on 2026-12-23 passed 44 RPC, 42 indexer, 167 explorer and 151 web cases. Two additional API replays used fresh public EL transactions and receipts, aggregation metadata, Dora views and proof downloads. Each sample had 16 transactions and 32 frame results. The replays exercised metadata, conflict, outage and recovery through the worker and HTTP endpoints. Downloads returned 404 during conflict and returned the original bytes after recovery.

| EL height | Beacon slot | Proof bytes | Keccak-256 |
| --- | --- | ---: | --- |
| 19741 | 19783 | 168080 | `0xaf6d117b1519e8f4bfd87ebec04f29cf172870dcf94238787b364b8222eb1559` |
| 19749 | 19791 | 168432 | `0x6066e57fe3c9738a67d1074925738358cb68491a091623068559bb77b5380c08` |

The private Lighthouse header and envelope responses were simulated from the public data. The separate ETH2030 v6 verifier accepted both proofs against the claims reconstructed from the transactions. Blockscout itself checks bindings only. The live Lighthouse comparison, continuous indexing and production rollout remain open.

## Follow-up review on 2026-12-23 UTC

The worker recognizes the four binding errors emitted by [the deployed EL](https://github.com/alt-research/eth2030/blob/c4b7c49ee9a40c4291736555cf913266d01d35df/pkg/rpc/ethapi/dependency8288.go) even when JSON-RPC uses HTTP 200. A non-JSON 409 or malformed success on the aggregation method also quarantines the block. A transient storage read failure or denied raw request still allows fallback. A healthy consensus response cannot clear an EL conflict during an EL outage. A raw EL conflict needs fresh EL bytes. If EL metadata and Dora disagree about length, both sources must agree on retry.

The [RC3 Lighthouse response](https://github.com/alt-research/lighthouse/blob/61e72a585211ebd75ed4d1596380ffa41f8412e9/consensus/types/src/execution/execution_payload.rs) must name the expected header slot, payload slot and execution height as decimal strings. The worker checks Dora's envelope root and any supplied builder bid. Recognized missing body or envelope responses and unknown canonicality permit an EL-only result only when the available fields agree. No Dora proof is fetched until canonicality and finality are established.

On PostgreSQL 16, 426 targeted cases passed across RPC (44), HTTP transport (17), indexer (47), explorer (167) and web (151). Add `mix test test/ethereum_jsonrpc/http/` in `apps/ethereum_jsonrpc` to the commands above. Three additional local API replays covered 19741, 19749 and the full finalized window 20086–20093. The last window had four empty blocks, 64 transactions and 128 frame results. Two imports preserved the same rows. Empty blocks returned 404 on the proof route. All four nonempty downloads matched the captured bytes and the independent v6 verifier accepted each proof against its reconstructed claims. The EL and Dora captures were real. The private Lighthouse responses were simulated from the captures using the RC3 wire fields.

| EL height | Beacon slot | Proof bytes | Keccak-256 |
| --- | --- | --- | --- |
| 20087 | 20129 | 166672 | `0xf42d7e4c75f742b5a8bb26df983220de7b38afc59d72cfb01c42385fa2dbc709` |
| 20089 | 20131 | 166864 | `0x6f9f271992fa863fedc7fffae474d26c8e2d3b3eac4706b20b03ab8e6ef03caf` |
| 20091 | 20133 | 167056 | `0x1e142051b7f84ebd0a592df124e47d63b0fa4382c8899033339bf206e1e1f946` |
| 20093 | 20135 | 168240 | `0x11c7873410be5d8ac8ee216f5c5ca53a9c17fce90f79f7c63922215cd35f0d9c` |

### Public rollout gates

1. Include this fix in [backend #1](https://github.com/fyInALT/blockscout/pull/1) before building. Pin backend and [frontend](https://github.com/fyInALT/blockscout-frontend/pull/1) image digests. Use the fresh, migrated database and private archive RPC configuration above.
2. After [EL #236](https://github.com/alt-research/eth2030/pull/236) is deployed, repeat calls with no funded sender on both ELs. Check latest, historical number and canonical hash reads with identity calldata and a deployed ERC-20. The gateway still returned -32015 at latest during this review.
3. Run unrestricted genesis-to-head sync. Check receipts, address balances, proof queue lag, recovery after an indexer restart and canonical reorg handling on staging. Track at least two finalized epochs. Keep pending and internal transaction fetchers disabled until separately qualified.
4. On two newly finalized nonempty blocks compare the original Lighthouse responses with Dora and the EL. Check API proof downloads and frontend links using `NEXT_PUBLIC_HAS_BEACON_CHAIN=true` and `NEXT_PUBLIC_ETH2030_DORA_URL`. Verify that a displaced block loses its download. Never expose private RPCs.
5. Standard address transaction lists filter by outer sender, recipient and creation address. Payer-only and frame-target activity requires a separate role index or a documented UI limitation.

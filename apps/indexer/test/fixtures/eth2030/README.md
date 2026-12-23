The 17046 and 17047 blocks and the 17047 receipts are a read-only public-01
RPC capture from 2026-12-23. The vectors and aggregate proof are separate
ETH2030 P0 test data from alt-research/eth2030 at 9d5c76d3 under
pkg/research/public8288/fixtures. Both files match the corresponding Dora
RC3 fixtures byte for byte. The proof is NOT a proof for block 17047.

The public gateway later exposed aggregation metadata. aggregation.json is
the result of eth_getBlockAggregation8288 for the same 17047 hash with the
second argument set to false. The gateway explicitly disallowed raw bytes.

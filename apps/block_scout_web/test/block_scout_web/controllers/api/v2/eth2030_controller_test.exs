# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.ETH2030ControllerTest do
  use BlockScoutWeb.ConnCase, async: false
  alias EthereumJSONRPC.ETH2030
  alias Explorer.Repo
  alias Indexer.Block.Fetcher.Receipts

  @dir Path.expand("../../../../../../indexer/test/fixtures/eth2030", __DIR__)
  defp fixture(name), do: File.read!(Path.join(@dir, name <> ".json")) |> Jason.decode!()

  setup do
    old = Application.get_env(:ethereum_jsonrpc, :eth2030_profile)
    Application.put_env(:ethereum_jsonrpc, :eth2030_profile, ETH2030.profile())

    on_exit(fn ->
      if old,
        do: Application.put_env(:ethereum_jsonrpc, :eth2030_profile, old),
        else: Application.delete_env(:ethereum_jsonrpc, :eth2030_profile)
    end)

    :ok
  end

  test "public-01 API returns the actual inclusion without classifying a frame as deployment", %{conn: conn} do
    b = fixture("17047")
    decoded = EthereumJSONRPC.Blocks.from_responses([%{id: 1, result: b}], %{1 => %{}})
    rs = Enum.map(fixture("receipts"), &EthereumJSONRPC.Receipt.elixir_to_params(EthereumJSONRPC.Receipt.to_elixir(&1)))
    ts = Receipts.put(decoded.transactions_params, rs) |> Enum.map(&Map.put(&1, :block_consensus, true))
    bs = Enum.map(decoded.blocks_params, &Map.put(&1, :consensus, true))
    addresses = Indexer.Transform.Addresses.extract_addresses(%{blocks: bs, transactions: ts})

    assert {:ok, _} =
             Explorer.Chain.import(%{
               addresses: %{params: addresses},
               blocks: %{params: bs},
               transactions: %{params: ts}
             })

    tx = hd(ts)
    view = conn |> get("/api/v2/transactions/" <> tx.hash) |> json_response(200)
    assert "frame_transaction" in view["transaction_types"]
    refute "contract_creation" in view["transaction_types"]
    assert view["eth2030"]["payer"] == tx.from_address_hash
    assert length(view["eth2030"]["frameResults"]) == 2
    block = conn |> get("/api/v2/blocks/" <> b["hash"]) |> json_response(200)
    assert block["eth2030"]["uniqueClaims"] == 16
    assert block["eth2030"]["proof"]["status"] == "pending"

    metadata = fixture("aggregation")

    rpc = fn "eth_getBlockAggregation8288", [key, raw] ->
      assert key == b["hash"]
      if raw, do: {:error, :forbidden}, else: {:ok, metadata}
    end

    assert Indexer.ETH2030.Worker.process_one(rpc, nil) == "metadata_matched"
    updated = conn |> get("/api/v2/blocks/" <> b["hash"]) |> json_response(200)

    assert updated["eth2030"]["proof"] == %{
             "proofBytes" => 167_824,
             "signatureByteDelta" => -77_488,
             "status" => "metadata_matched"
           }

    assert get(conn, "/api/v2/blocks/#{b["hash"]}/eth2030/proof").status == 404

    Repo.query!("UPDATE blocks SET eth2030_retry_at = NULL")
    conflict = fn :beacon, _ -> {:error, :conflict} end
    assert Indexer.ETH2030.Worker.process_one(rpc, conflict) == "mismatch"
    quarantined = conn |> get("/api/v2/blocks/" <> b["hash"]) |> json_response(200)
    assert quarantined["eth2030"]["proof"] == %{"status" => "mismatch"}
    assert get(conn, "/api/v2/blocks/#{b["hash"]}/eth2030/proof").status == 404
  end

  test "only canonical hash-bound bytes may be downloaded", %{conn: conn} do
    bytes = "sample"
    h = ETH2030.hex(ExKeccak.hash_256(bytes))

    block =
      insert(:block,
        consensus: true,
        eth2030: %{"dependencyProofHash" => h},
        eth2030_proof: %{"status" => "bytes_matched"}
      )

    path = "/api/v2/blocks/#{block.hash}/eth2030/proof"
    assert get(conn, path).status == 404
    Repo.query!("UPDATE blocks SET eth2030_proof_bytes = $1 WHERE hash = $2", [bytes, block.hash.bytes])
    assert response(get(conn, path), 200) == bytes
    Repo.query!("UPDATE blocks SET consensus=false WHERE hash=$1", [block.hash.bytes])
    assert get(conn, path).status == 404
  end
end

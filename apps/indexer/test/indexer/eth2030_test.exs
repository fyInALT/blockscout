# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.ETH2030Test do
  use Explorer.DataCase, async: false
  alias EthereumJSONRPC.{Blocks, ETH2030, Receipt, Transaction}
  alias EthereumJSONRPC.ETH2030.Claims
  alias Explorer.Chain
  alias Indexer.Block.Fetcher.Receipts
  alias Indexer.ETH2030.{Proof, Worker}

  @dir Path.expand("../fixtures/eth2030", __DIR__)
  @genesis "0x877c98ab8270e784505e0b135bba22b1d0db6b12bdd31f3054c18a7e26fecffd"
  defp fixture(name), do: File.read!(Path.join(@dir, name <> ".json")) |> Jason.decode!()

  setup do
    raw = Application.get_env(:indexer, :eth2030_raw_proofs)
    Application.put_env(:indexer, :eth2030_raw_proofs, true)
    prev = Application.get_env(:ethereum_jsonrpc, :eth2030_profile)
    Application.put_env(:ethereum_jsonrpc, :eth2030_profile, ETH2030.profile())

    on_exit(fn ->
      if is_nil(raw),
        do: Application.delete_env(:indexer, :eth2030_raw_proofs),
        else: Application.put_env(:indexer, :eth2030_raw_proofs, raw)

      if prev,
        do: Application.put_env(:ethereum_jsonrpc, :eth2030_profile, prev),
        else: Application.delete_env(:ethereum_jsonrpc, :eth2030_profile)
    end)

    :ok
  end

  defp parse(blocks) do
    batch = Enum.with_index(blocks, fn block, i -> %{id: i, result: block} end)
    Blocks.from_responses(batch, Map.new(batch, fn q -> {q.id, %{}} end))
  end

  defp import_blocks(blocks, receipts) do
    p = parse(blocks)
    assert p.errors == []
    rs = Enum.map(receipts, &Receipt.elixir_to_params(Receipt.to_elixir(&1)))

    txs =
      Receipts.put(p.transactions_params, rs) |> Enum.map(&Map.put(&1, :block_consensus, true))

    bs = Enum.map(p.blocks_params, &Map.put(&1, :consensus, true))
    addresses = Indexer.Transform.Addresses.extract_addresses(%{blocks: bs, transactions: txs})

    assert {:ok, _} =
             Chain.import(%{
               addresses: %{params: addresses},
               blocks: %{params: bs},
               transactions: %{params: txs}
             })

    txs
  end

  test "network identity, default-off isolation and reserved nonce space" do
    assert :ok =
             ETH2030.check_network!(fn
               "eth_chainId", [] ->
                 {:ok, "0x7e7702"}

               "eth_getBlockByNumber", ["0x0", false] ->
                 {:ok, %{"number" => "0x0", "hash" => @genesis}}
             end)

    assert_raise ArgumentError, fn -> ETH2030.check_network!(fn _, _ -> {:ok, "0x1"} end) end

    assert_raise ArgumentError, fn ->
      ETH2030.check_network!(fn
        "eth_chainId", [] -> {:ok, "0x7e7702"}
        _, _ -> {:ok, %{"number" => "0x0", "hash" => "0x00"}}
      end)
    end

    tx = hd(fixture("17047")["transactions"])

    for change <- [
          %{"nonceKeys" => ["0x1"]},
          %{"chainId" => "0x1"},
          %{"nonceSeq" => "0x10000000000000000"}
        ] do
      assert_raise MatchError, fn -> Transaction.to_elixir(Map.merge(tx, change)) end
    end

    Application.delete_env(:ethereum_jsonrpc, :eth2030_profile)
    refute Map.has_key?(Transaction.to_elixir(tx), :eth2030)
    legacy = Map.put(tx, "nonce", "0x11")
    params = Transaction.elixir_to_params(Transaction.to_elixir(legacy))
    assert params.nonce == 17
    refute Map.has_key?(params, :eth2030)
  end

  test "real RPC pair imports once, with ordered frames, receipts and commitments" do
    blocks = [fixture("17046"), fixture("17047")]

    for _ <- 1..2 do
      [tx | _] = import_blocks(blocks, fixture("receipts"))
      assert tx.nonce == 8351 and tx.eth2030["nonceSeq"] == "0x209f"
      assert length(tx.eth2030["claims"]) == 1
      assert tx.eth2030["payer"] == tx.from_address_hash
      assert tx.eth2030["fees"]["maxFee"] == "0x3b9aca00"
      assert tx.gas_price == 2
    end

    assert Repo.aggregate(Chain.Block, :count) == 2
    assert Repo.get_by!(Chain.Block, number: 17047).eth2030["uniqueClaims"] == 16
    assert Repo.get_by!(Chain.Block, number: 17046).eth2030["uniqueClaims"] == 0
    assert Repo.aggregate(Chain.Transaction, :count) == 16
    assert Enum.all?(Repo.all(Chain.Transaction), &(length(&1.eth2030["frameResults"]) == 2))

    assert Repo.aggregate(
             Chain.Transaction.apply_filter_by_type_to_transactions(Chain.Transaction, [
               :contract_creation
             ]),
             :count
           ) == 0

    assert Repo.aggregate(
             Chain.Transaction.apply_filter_by_type_to_transactions(Chain.Transaction, [
               :frame_transaction
             ]),
             :count
           ) == 16
  end

  test "no mixing receipts or stale claims from another inclusion" do
    b = fixture("17047")
    [tx | _] = parse([b]).transactions_params
    receipt = hd(fixture("receipts"))

    for change <- [
          %{"blockHash" => @genesis},
          %{"blockNumber" => "0x1"},
          %{"transactionIndex" => "0x1"},
          %{"frameResults" => []}
        ] do
      params = Map.merge(receipt, change) |> Receipt.to_elixir() |> Receipt.elixir_to_params()
      assert_raise ArgumentError, fn -> Receipts.put([tx], [params]) end
    end

    assert_raise ArgumentError, fn -> parse([Map.put(b, "transactions", [])]) end
    assert_raise ArgumentError, fn -> parse([Map.put(b, "blockDepsHash", @genesis)]) end
    [first | other] = b["transactions"]
    bad = put_in(first, ["fees", "maxFee"], "0x1")
    assert_raise ArgumentError, fn -> parse([Map.put(b, "transactions", [bad | other])]) end
  end

  test "displaced receipts survive a fork, remine and canonical return" do
    block = fixture("17047")
    receipts = fixture("receipts")
    [tx | _] = import_blocks([block], receipts)
    alt = ETH2030.hex(ExKeccak.hash_256("fork"))
    other_payer = "0x" <> String.duplicate("22", 20)

    other =
      block
      |> Map.put("hash", alt)
      |> Map.update!("transactions", fn ts -> Enum.map(ts, &Map.put(&1, "blockHash", alt)) end)

    updated = Enum.map(receipts, &Map.merge(&1, %{"blockHash" => alt, "payer" => other_payer}))
    import_blocks([other], updated)
    assert Repo.get!(Chain.Transaction, tx.hash).eth2030["payer"] == other_payer

    assert Repo.query!("SELECT count(*) FROM eth2030_displaced WHERE block_hash = $1", [
             ETH2030.bytes!(block["hash"], 32)
           ]).rows == [[16]]

    import_blocks([block], receipts)
    assert Repo.get!(Chain.Transaction, tx.hash).eth2030["payer"] == tx.from_address_hash
    assert Repo.aggregate(Chain.Transaction, :count) == 16
  end

  defp q(bytes),
    do: "0x" <> (:binary.decode_unsigned(bytes) |> Integer.to_string(16) |> String.downcase())

  defp frame([mode, flags, target, [gas, state], value, data]) do
    %{
      "mode" => q(mode),
      "flags" => q(flags),
      "target" => if(target != "", do: ETH2030.hex(target)),
      "limits" => %{"execution" => q(gas), "state" => q(state)},
      "value" => q(value),
      "data" => ETH2030.hex(data)
    }
  end

  # The P0 vectors have their own chain ID. Exercise the wire projection below
  # the RPC network gate, never replay them as public-01 transactions.
  defp vector(v) do
    <<6, payload::binary>> = Base.decode16!(v["wire"], case: :lower)
    [chain, [], nonce, sender, frames, [max, tip], blobs] = ExRLP.decode(payload)

    fields =
      Claims.transaction(%{
        "chainId" => q(chain),
        "nonceSeq" => q(nonce),
        "sender" => ETH2030.hex(sender),
        "frames" => Enum.map(frames, &frame/1),
        "fees" => %{"maxFee" => q(max), "maxPriorityFeePerGas" => q(tip)},
        "blobVersionedHashes" => Enum.map(blobs, &ETH2030.hex/1),
        "hash" => "0x" <> v["tx_hash"]
      })

    assert fields["signingHash"] == "0x" <> String.slice(v["hash40"], 0, 64)
    %{eth2030: fields}
  end

  defp bundle do
    vs = fixture("vectors")
    txs = Enum.map(vs["cases"], &vector/1)
    rows = for t <- txs, c <- t.eth2030["claims"], do: ETH2030.bytes!(c["dependency"], 90)
    union = Enum.uniq(rows) |> Enum.sort() |> IO.iodata_to_binary()
    proof = File.read!(Path.join(@dir, "v6.proof"))
    deps = "0x" <> vs["block_deps_hash"]
    digest = "0x" <> vs["dependency_proof_hash"]
    counts = Claims.block(txs, deps, digest)
    assert counts == %{"declarations" => 19, "uniqueClaims" => 16, "inlineProofs" => 2}

    h =
      Map.merge(counts, %{
        "blockDepsHash" => deps,
        "dependencyProofHash" => digest,
        "slotNumber" => "0xa",
        "profile" => ETH2030.profile()
      })

    b = %{hash: ETH2030.hex(ExKeccak.hash_256("fixture")), number: 10, header: h}

    response =
      Map.merge(h, %{
        "blockHash" => b.hash,
        "blockNumber" => "0xa",
        "declarations" => "0x13",
        "inlineProofs" => "0x2",
        "uniqueClaims" => "0x10",
        "dependencies" => ETH2030.hex(union),
        "proofAvailable" => true,
        "dependencyProof" => ETH2030.hex(proof),
        "proofBytes" => q(:binary.encode_unsigned(byte_size(proof)))
      })

    {b, response, proof}
  end

  test "mixed Mode 3/5 P0 vectors and real v6 proof bindings" do
    {b, r, proof} = bundle()
    assert {:ok, ^proof, nil} = Proof.fetch(b, fn _, _ -> {:ok, r} end, nil)

    for change <- [
          %{"profile" => "legacy"},
          %{"blockHash" => @genesis},
          %{"dependencies" => "0x"},
          %{"declarations" => "0x10"},
          %{"proofBytes" => "0x100001"},
          %{"proofBytes" => "0x1", "dependencyProof" => "0x00"}
        ] do
      assert Proof.fetch(b, fn _, _ -> {:ok, Map.merge(r, change)} end, nil) == :mismatch
    end
  end

  test "queue handles restart after lease, unavailable EL, reorg during RPC and signed savings" do
    {b, r, proof} = bundle()
    insert(:block, hash: b.hash, number: b.number, consensus: true, eth2030: b.header)

    rpc = fn "eth_getBlockAggregation8288", [hash, true] ->
      assert hash == b.hash
      {:ok, r}
    end

    retry = fn -> Repo.query!("UPDATE blocks SET eth2030_retry_at = NULL, consensus = TRUE") end
    assert Worker.process_one(fn _, _ -> {:error, :denied} end, nil) == "unavailable"
    assert Worker.process_one(rpc, nil) == :idle
    retry.()
    assert_raise RuntimeError, fn -> Worker.process_one(fn _, _ -> raise "crash" end, nil) end
    assert Worker.process_one(rpc, nil) == :idle
    retry.()

    assert Worker.process_one(
             fn _, _ ->
               Repo.query!("UPDATE blocks SET consensus = false")
               {:ok, r}
             end,
             nil
           ) == :stale

    assert Worker.process_one(rpc, nil) == :idle
    retry.()
    assert Worker.process_one(rpc, nil) == "bytes_matched"
    assert Worker.process_one(rpc, nil) == :idle

    assert Repo.query!("SELECT eth2030_proof_bytes, eth2030_proof->>'signatureByteDelta' FROM blocks WHERE consensus").rows ==
             [[proof, "-77296"]]
  end

  defp consensus_responses(block, r, proof) do
    h = block.header
    root = ETH2030.hex(ExKeccak.hash_256("beacon"))

    view = %{
      "execution_hash" => block.hash,
      "execution_number" => 10,
      "root" => root,
      "envelope_root" => root,
      "slot" => 10,
      "profile" => ETH2030.profile(),
      "orphaned" => false,
      "finalized" => true,
      "payload_available" => true,
      "payload_canonical" => "canonical",
      "aggregation" => %{
        "status" => "aggregate",
        "claim_count" => 16,
        "dependencies_hash" => h["blockDepsHash"],
        "proof_hash" => h["dependencyProofHash"],
        "proof_bytes" => byte_size(proof)
      },
      "commitments" => %{
        "status" => "match",
        "committed_dependencies_hash" => h["blockDepsHash"],
        "committed_proof_hash" => h["dependencyProofHash"]
      }
    }

    envelope = %{
      "data" => %{
        "message" => %{
          "beacon_block_root" => root,
          "payload" => %{
            "block_hash" => block.hash,
            "slot_number" => "10",
            "block_number" => "10",
            "dependency_proof" => r["dependencyProof"]
          }
        }
      }
    }

    responses = %{
      {:beacon, "/eth/v1/beacon/headers/10"} => %{
        "data" => %{"root" => root, "canonical" => true, "header" => %{"message" => %{"slot" => "10"}}}
      },
      {:dora, "/slot/#{root}/pqc?format=json"} => view,
      {:proof, "/slot/#{root}/pqc/proof"} => proof,
      {:beacon, "/eth/v1/beacon/execution_payload_envelopes/#{root}"} => envelope
    }

    {responses, root}
  end

  test "EL commitment errors survive HTTP decoding and never fall back to another source" do
    {block, r, _} = bundle()
    bypass = Bypass.open()

    rpc = fn path ->
      fn method, params ->
        request = EthereumJSONRPC.request(%{id: 1, method: method, params: params})

        EthereumJSONRPC.HTTP.json_rpc(request,
          http: EthereumJSONRPC.HTTP.HTTPoison,
          urls: ["http://127.0.0.1:#{bypass.port}/#{path}"],
          http_options: []
        )
      end
    end

    forbidden = fn _, _ -> flunk("EL conflict must not fall through to consensus") end

    for {msg, i} <-
          Enum.with_index([
            "wrong block identity",
            "invalid public frame",
            "dependency commitment mismatch",
            "proof commitment mismatch"
          ]) do
      path = "error-#{i}"

      Bypass.expect_once(bypass, "POST", "/" <> path, fn conn ->
        Plug.Conn.resp(conn, 200, Jason.encode!(%{id: 1, jsonrpc: "2.0", error: %{code: -32603, message: msg}}))
      end)

      assert :mismatch = Proof.fetch(block, rpc.(path), forbidden)
    end

    Bypass.expect_once(bypass, "POST", "/conflict", fn conn -> Plug.Conn.resp(conn, 409, "conflict") end)
    assert :mismatch = Proof.fetch(block, rpc.("conflict"), forbidden)

    for {invalid, i} <-
          Enum.with_index(["not json", "{}", ~s({"result":null,"error":{"code":-32601,"message":"denied"}})]) do
      path = "malformed-#{i}"
      Bypass.expect_once(bypass, "POST", "/" <> path, fn conn -> Plug.Conn.resp(conn, 200, invalid) end)
      assert :mismatch = Proof.fetch(block, rpc.(path), forbidden)
    end

    Bypass.expect_once(bypass, "POST", "/wrapped", fn conn ->
      Plug.Conn.resp(conn, 500, Jason.encode!(%{error: %{code: -32603, message: "proof commitment mismatch"}}))
    end)

    assert :mismatch = Proof.fetch(block, rpc.("wrapped"), forbidden)

    Bypass.stub(bypass, "POST", "/denied", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case Jason.decode!(body)["params"] do
        [_, true] -> Plug.Conn.resp(conn, 403, Jason.encode!(%{error: %{code: -32601, message: "denied"}}))
        [_, false] -> Plug.Conn.resp(conn, 200, Jason.encode!(%{result: Map.delete(r, "dependencyProof")}))
      end
    end)

    assert {:metadata, _} = Proof.fetch(block, rpc.("denied"), nil)

    assert :unavailable =
             Proof.fetch(block, fn _, _ -> {:error, %{code: -32603, message: "retained proof read failed"}} end, nil)
  end

  test "a healthy consensus source cannot clear an unresolved EL proof conflict" do
    {block, r, proof} = bundle()
    {responses, _} = consensus_responses(block, r, proof)
    insert(:block, hash: block.hash, number: block.number, consensus: true, eth2030: block.header)
    consensus = fn kind, path -> Map.fetch(responses, {kind, path}) end
    bad = fn _, _ -> {:ok, Map.put(r, "dependencyProof", "0x")} end
    assert Worker.process_one(bad, consensus) == "mismatch"

    for retry <- [
          fn _, _ -> {:error, :timeout} end,
          fn
            _, [_, true] -> {:error, :denied}
            _, [_, false] -> {:ok, Map.delete(r, "dependencyProof")}
          end
        ] do
      Repo.query!("UPDATE blocks SET eth2030_retry_at=NULL")
      assert Worker.process_one(retry, consensus) == "mismatch"
      assert Repo.query!("SELECT eth2030_proof_bytes FROM blocks").rows == [[nil]]
    end

    Repo.query!("UPDATE blocks SET eth2030_retry_at=NULL")
    assert Worker.process_one(fn _, _ -> {:ok, r} end, consensus) == "bytes_matched"
  end

  test "a length disagreement requires fresh EL metadata as well as consensus bytes" do
    {block, r, proof} = bundle()
    {responses, _} = consensus_responses(block, r, proof)
    insert(:block, hash: block.hash, number: block.number, consensus: true, eth2030: block.header)
    consensus = fn kind, path -> Map.fetch(responses, {kind, path}) end
    metadata = Map.delete(r, "dependencyProof")

    rpc = fn data ->
      fn
        _, [_, true] -> {:error, :denied}
        _, [_, false] -> {:ok, data}
      end
    end

    wrong = Map.put(metadata, "proofBytes", "0x1")
    assert Worker.process_one(rpc.(wrong), consensus) == "mismatch"
    Repo.query!("UPDATE blocks SET eth2030_retry_at=NULL")
    assert Worker.process_one(fn _, _ -> {:error, :timeout} end, consensus) == "mismatch"
    Repo.query!("UPDATE blocks SET eth2030_retry_at=NULL")
    assert Worker.process_one(rpc.(metadata), consensus) == "bytes_matched"
  end

  test "Dora conflicts take precedence over EL bytes, metadata and incomplete downloads" do
    {block, r, proof} = bundle()
    {responses, root} = consensus_responses(block, r, proof)
    view = {:dora, "/slot/#{root}/pqc?format=json"}
    proof_path = {:proof, "/slot/#{root}/pqc/proof"}
    envelope = {:beacon, "/eth/v1/beacon/execution_payload_envelopes/#{root}"}
    raw = fn _, _ -> {:ok, r} end

    public = fn
      _, [_, true] -> {:error, :denied}
      _, [_, false] -> {:ok, Map.delete(r, "dependencyProof")}
    end

    for rpc <- [raw, public],
        {keys, value} <- [
          {["commitments", "status"], "mismatch"},
          {["commitments", "header_hash"], @genesis},
          {["aggregation", "dependency_count"], 100},
          {["aggregation", "inline_count"], 100},
          {["commitments", "public_summary"], "mismatch"},
          {["commitments", "committed_proof_hash"], @genesis},
          {["execution_hash"], @genesis},
          {["aggregation", "proof_bytes"], 0}
        ] do
      broken = put_in(responses, [view | keys], value)

      get = fn
        :proof, _ -> flunk("conflicting view must stop the download")
        kind, path -> Map.fetch(broken, {kind, path})
      end

      assert :mismatch = Proof.fetch(block, rpc, get)
    end

    get = fn data ->
      fn kind, path ->
        case Map.fetch(data, {kind, path}) do
          :error -> {:error, :unavailable}
          response -> response
        end
      end
    end

    bad = responses |> Map.put(proof_path, <<1>>) |> Map.delete(envelope)
    assert :mismatch = Proof.fetch(block, raw, get.(bad))

    bad =
      responses
      |> put_in([view, "aggregation", "proof_bytes"], byte_size(proof) + 1)
      |> Map.delete(proof_path)

    assert :mismatch = Proof.fetch(block, public, get.(bad))

    pending_conflict =
      responses
      |> put_in([view, "finalized"], false)
      |> put_in([view, "commitments", "public_summary"], "mismatch")

    assert :mismatch = Proof.fetch(block, raw, get.(pending_conflict))
    assert {:metadata, _} = Proof.fetch(block, public, get.(Map.delete(responses, proof_path)))
    absent = put_in(responses, [view, "commitments"], %{"status" => "unavailable"})
    assert {:metadata, _} = Proof.fetch(block, public, get.(absent))

    assert :mismatch =
             Proof.fetch(block, raw, get.(put_in(absent, [view, "commitments", "committed_proof_hash"], @genesis)))

    assert :mismatch = Proof.fetch(block, fn _, [_, true] -> {:error, :conflict} end, nil)
  end

  test "Lighthouse header and envelope must name the requested slot and execution height" do
    {block, r, proof} = bundle()
    {responses, root} = consensus_responses(block, r, proof)
    rpc = fn _, _ -> {:ok, r} end
    header = {:beacon, "/eth/v1/beacon/headers/10"}
    envelope = {:beacon, "/eth/v1/beacon/execution_payload_envelopes/#{root}"}

    for key <- [
          [header, "data", "header", "message", "slot"],
          [envelope, "data", "message", "payload", "slot_number"],
          [envelope, "data", "message", "payload", "block_number"]
        ],
        bad <- [nil, "11"] do
      broken = put_in(responses, key, bad)

      get = fn kind, path ->
        if hd(key) == header and kind == :dora, do: flunk("wrong header must stop the lookup")
        Map.fetch(broken, {kind, path})
      end

      assert :mismatch = Proof.fetch(block, rpc, get)
    end
  end

  test "Dora outages are retryable only when all available binding fields agree" do
    {block, r, proof} = bundle()
    {responses, root} = consensus_responses(block, r, proof)
    key = {:dora, "/slot/#{root}/pqc?format=json"}
    view = responses[key]

    waiting = %{
      "profile" => ETH2030.profile(),
      "root" => root,
      "slot" => 10,
      "orphaned" => false,
      "finalized" => false,
      "payload_available" => false,
      "payload_canonical" => "unavailable",
      "envelope_root" => "",
      "execution_number" => 0,
      "execution_hash" => "",
      "builder_bid" => %{"block_hash" => block.hash, "slot" => 10},
      "error" => "Execution payload envelope is unavailable; retry after it arrives"
    }

    missing =
      waiting
      |> Map.delete("builder_bid")
      |> Map.merge(%{"slot" => 0, "payload_canonical" => "", "error" => "Retained beacon block is unavailable"})

    unknown = Map.put(view, "payload_canonical", "unavailable")

    get = fn data ->
      fn
        :dora, _ -> {:ok, data}
        :proof, _ -> flunk("must not download proof before canonicality is established")
        kind, path -> Map.fetch(responses, {kind, path})
      end
    end

    raw = fn _, _ -> {:ok, r} end

    for data <- [missing, waiting, unknown, put_in(unknown, ["commitments", "status"], "unavailable")] do
      assert {:ok, ^proof, nil} = Proof.fetch(block, raw, get.(data))
      assert :unavailable = Proof.fetch(block, fn _, _ -> {:error, :pruned} end, get.(data))
    end

    for data <- [
          Map.put(missing, "root", @genesis),
          Map.put(waiting, "execution_hash", @genesis),
          Map.put(waiting, "error", "Execution envelope does not bind to the requested beacon root"),
          Map.put(waiting, "commitments", %{"status" => "mismatch"}),
          put_in(waiting, ["builder_bid", "block_hash"], @genesis),
          put_in(unknown, ["commitments", "public_summary"], "mismatch"),
          Map.put(unknown, "envelope_root", @genesis),
          Map.put(unknown, "payload_canonical", "orphaned")
        ] do
      assert :mismatch = Proof.fetch(block, raw, get.(data))
    end
  end

  test "HTTP conflict is distinct from temporary absence across all consensus endpoints" do
    {block, r, proof} = bundle()
    {responses, _} = consensus_responses(block, r, proof)
    rpc = fn _, _ -> {:ok, r} end
    bypass = Bypass.open()
    url = "http://127.0.0.1:#{bypass.port}"
    client = Proof.consensus_client({url, url})

    Bypass.stub(bypass, "GET", "/conflict", fn conn ->
      Plug.Conn.resp(conn, 409, "Unbound public proof")
    end)

    Bypass.stub(bypass, "GET", "/missing", fn conn -> Plug.Conn.resp(conn, 404, "Not found") end)
    Bypass.stub(bypass, "GET", "/invalid", fn conn -> Plug.Conn.resp(conn, 200, "not JSON") end)

    for key <- Map.keys(responses) do
      get = fn route ->
        fn kind, path ->
          if {kind, path} == key,
            do: client.(kind, route),
            else: Map.fetch(responses, {kind, path})
        end
      end

      assert :mismatch = Proof.fetch(block, rpc, get.("/conflict"))
      assert :mismatch = Proof.fetch(block, rpc, get.("/invalid"))
      assert {:ok, ^proof, nil} = Proof.fetch(block, rpc, get.("/missing"))
    end
  end

  test "a denied raw retry cannot clear a proof conflict with metadata alone" do
    {block, r, _} = bundle()
    insert(:block, hash: block.hash, number: block.number, consensus: true, eth2030: block.header)
    retry = fn -> Repo.query!("UPDATE blocks SET eth2030_retry_at=NULL") end
    assert Worker.process_one(fn _, _ -> {:ok, Map.put(r, "dependencyProof", "0x")} end, nil) == "mismatch"
    retry.()

    denied = fn
      _, [_, true] -> {:error, :denied}
      _, [_, false] -> {:ok, Map.delete(r, "dependencyProof")}
    end

    assert Worker.process_one(denied, nil) == "mismatch"
    Application.put_env(:indexer, :eth2030_raw_proofs, false)
    retry.()
    assert Worker.process_one(denied, nil) == "mismatch"
    Application.put_env(:indexer, :eth2030_raw_proofs, true)
    retry.()
    assert Worker.process_one(fn _, _ -> {:ok, r} end, nil) == "bytes_matched"
  end

  test "queue quarantines even cached bytes until a complete recheck resolves the conflict" do
    {block, r, proof} = bundle()
    {responses, root} = consensus_responses(block, r, proof)
    insert(:block, hash: block.hash, number: block.number, consensus: true, eth2030: block.header)
    rpc = fn _, _ -> {:ok, r} end
    retry = fn -> Repo.query!("UPDATE blocks SET eth2030_retry_at=NULL") end

    read = fn ->
      Repo.query!(
        "SELECT eth2030_proof->>'status',eth2030_proof_bytes,eth2030_proof->>'beaconRoot' FROM blocks WHERE consensus"
      ).rows
    end

    assert Worker.process_one(rpc, nil) == "bytes_matched"
    retry.()

    displaced = fn _, _ ->
      Repo.query!("UPDATE blocks SET consensus=false")
      {:error, :conflict}
    end

    assert Worker.process_one(rpc, displaced) == :stale
    Repo.query!("UPDATE blocks SET consensus=true")
    assert read.() == [["bytes_matched", proof, nil]]
    retry.()
    assert Worker.process_one(rpc, fn _, _ -> {:error, :conflict} end) == "mismatch"
    assert read.() == [["mismatch", nil, nil]]

    for client <- [nil, fn _, _ -> {:error, :unavailable} end] do
      retry.()
      assert Worker.process_one(rpc, client) == "mismatch"
      assert read.() == [["mismatch", nil, nil]]
    end

    retry.()

    assert Worker.process_one(rpc, fn kind, path -> Map.fetch(responses, {kind, path}) end) ==
             "bytes_matched"

    assert read.() == [["bytes_matched", proof, root]]
  end

  test "Dora fallback requires a finalized canonical root and matching envelope bytes" do
    {block, r, proof} = bundle()
    {responses, root} = consensus_responses(block, r, proof)
    rpc = fn _, _ -> {:error, :pruned} end
    get = fn map -> fn kind, path -> Map.fetch(map, {kind, path}) end end
    assert {:ok, ^proof, ^root} = Proof.fetch(block, rpc, get.(responses))

    assert :mismatch =
             Proof.fetch(
               block,
               fn _, _ -> {:ok, Map.put(r, "blockHash", @genesis)} end,
               get.(responses)
             )

    for {kind, key, value} <- [
          {:dora, ["root"], @genesis},
          {:dora, ["orphaned"], true},
          {:dora, ["execution_hash"], @genesis},
          {:dora, ["commitments", "committed_proof_hash"], @genesis},
          {:beacon, ["data", "message", "beacon_block_root"], @genesis},
          {:beacon, ["data", "message", "payload", "dependency_proof"], "0x"}
        ] do
      path =
        if kind == :dora,
          do: "/slot/#{root}/pqc?format=json",
          else: "/eth/v1/beacon/execution_payload_envelopes/#{root}"

      assert :mismatch =
               Proof.fetch(block, rpc, get.(put_in(responses, [{kind, path} | key], value)))
    end

    pending = put_in(responses, [{:dora, "/slot/#{root}/pqc?format=json"}, "finalized"], false)
    assert :unavailable = Proof.fetch(block, rpc, get.(pending))
  end

  test "recoverable unavailable proof is distinct from a substituted proof" do
    {b, r, _} = bundle()
    pruned = r |> Map.drop(["dependencyProof", "proofBytes"]) |> Map.put("proofAvailable", false)
    assert :unavailable = Proof.fetch(b, fn _, _ -> {:ok, pruned} end, nil)

    assert :mismatch =
             Proof.fetch(b, fn _, _ -> {:ok, Map.put(r, "proofAvailable", false)} end, nil)
  end

  test "a full-width nonce survives numeric persistence without changing ordinary integer results" do
    for table <- ["addresses", "transactions"] do
      Repo.query!("ALTER TABLE #{table} ALTER COLUMN nonce TYPE numeric(20,0)")
    end

    max = 18_446_744_073_709_551_615
    address = insert(:address, nonce: max)
    tx = insert(:transaction, nonce: max, from_address: address)
    assert Repo.get!(Chain.Address, address.hash).nonce == max
    assert Repo.get!(Chain.Transaction, tx.hash).nonce == max
    assert Repo.one(from(t in Chain.Transaction, where: t.nonce == ^max)).hash == tx.hash
  end

  test "receipt batch cannot silently overwrite a duplicate hash" do
    [tx | _] = parse([fixture("17047")]).transactions_params
    receipt = hd(fixture("receipts")) |> Receipt.to_elixir() |> Receipt.elixir_to_params()
    assert_raise ArgumentError, fn -> Receipts.put([tx], [receipt, receipt]) end
  end

  test "startup validates network before the first worker request, then resumes without re-downloading" do
    for table <- ["addresses", "transactions"] do
      Repo.query!("ALTER TABLE #{table} ALTER COLUMN nonce TYPE numeric(20,0)")
    end

    {b, r, _} = bundle()
    insert(:block, hash: b.hash, number: b.number, consensus: true, eth2030: b.header)
    parent = self()
    Mox.set_mox_global()

    Mox.stub(EthereumJSONRPC.Mox, :json_rpc, fn
      %{method: "eth_chainId"}, _ ->
        send(parent, :network)
        {:ok, "0x7e7702"}

      %{method: "eth_getBlockByNumber", params: ["0x0", false]}, _ ->
        {:ok, %{"number" => "0x0", "hash" => @genesis}}

      %{method: "eth_getBlockAggregation8288", params: [key, true]}, _ ->
        send(parent, {:proof, key})
        {:ok, r}
    end)

    args = [transport: EthereumJSONRPC.Mox, transport_options: [url: "http://localhost"]]

    for run <- [1, 2] do
      pid = start_supervised!({Worker, args})
      assert_receive :network
      :sys.get_state(pid)

      if run == 1 do
        assert_receive {:proof, hash}
        assert hash == b.hash
      else
        refute_received {:proof, _}
      end

      assert Repo.get!(Chain.Block, b.hash).eth2030_proof["status"] == "bytes_matched"
      stop_supervised!(Worker)
    end
  end

  test "real public gateway metadata preserves the signed delta without exposing proof bytes" do
    import_blocks([fixture("17047")], fixture("receipts"))
    r = fixture("aggregation")
    Application.put_env(:indexer, :eth2030_raw_proofs, false)

    rpc = fn "eth_getBlockAggregation8288", [hash, false] ->
      assert r["blockHash"] == hash
      {:ok, r}
    end

    assert Worker.process_one(rpc, nil) == "metadata_matched"

    assert Repo.one(Chain.Block).eth2030_proof == %{
             "status" => "metadata_matched",
             "proofBytes" => 167_824,
             "signatureByteDelta" => -77488
           }

    Repo.query!("UPDATE blocks SET eth2030_retry_at=NULL")
    assert Worker.process_one(rpc, nil) == :idle
    Application.put_env(:indexer, :eth2030_raw_proofs, true)

    assert Worker.process_one(
             fn
               _, [_, true] -> {:error, :forbidden}
               method, params -> rpc.(method, params)
             end,
             nil
           ) == "metadata_matched"

    assert Repo.query!("SELECT eth2030_proof_bytes FROM blocks").rows == [[nil]]
  end
end

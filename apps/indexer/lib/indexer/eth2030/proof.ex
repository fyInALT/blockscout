# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.ETH2030.Proof do
  @moduledoc """
  Bind retained proof bytes to one execution block. The optional consensus
  source additionally requires agreement of Dora and the Lighthouse envelope.
  """
  alias EthereumJSONRPC.ETH2030
  import ETH2030, only: [bytes!: 2, hex: 1, quantity: 1]

  @max_bytes 1_048_576

  def raw_proofs?, do: Application.get_env(:indexer, :eth2030_raw_proofs, false) == true

  # Transport failures and pruned data are retryable. A response that claims
  # a different identity must never be hidden by falling back to another node.
  def fetch(block, rpc, consensus) do
    {result, _el} = fetch_with_source(block, rpc, consensus)
    result
  end

  # Keep the EL observation separate. Consensus bytes may be usable during
  # an outage, but cannot prove that an earlier EL conflict has cleared.
  def fetch_with_source(block, rpc, consensus) do
    el = fetch_el(block, rpc, raw_proofs?())
    {combine(block, el, consensus), el}
  end

  defp combine(block, el, consensus) do
    case {el, consensus} do
      {:mismatch, _} ->
        :mismatch

      {result, nil} ->
        result

      {result, get} ->
        case from_consensus(block, get, result) do
          :unavailable ->
            result

          {:ok, proof, root}
          when result in [:unavailable, {:ok, proof, nil}, {:metadata, byte_size(proof)}] ->
            {:ok, proof, root}

          _ ->
            :mismatch
        end
    end
  rescue
    _ in [ArgumentError, MatchError, FunctionClauseError, KeyError, BadMapError] -> :mismatch
  end

  # Exact integrity errors emitted by eth2030's eth_getBlockAggregation8288.
  # Other -32603 errors include retryable storage failures.
  @conflicts [
    "wrong block identity",
    "invalid public frame",
    "dependency commitment mismatch",
    "proof commitment mismatch"
  ]

  defp fetch_el(block, rpc, raw?) do
    case rpc.("eth_getBlockAggregation8288", [block.hash, raw?]) do
      {:ok, response} when is_map(response) -> from_el(block, response, raw?)
      {:ok, nil} -> :unavailable
      {:error, :conflict} -> :mismatch
      {:error, %{code: -32603, message: message}} when message in @conflicts -> :mismatch
      {:error, %{"error" => %{"code" => -32603, "message" => message}}} when message in @conflicts -> :mismatch
      {:error, _} when raw? -> fetch_el(block, rpc, false)
      {:error, _} -> :unavailable
      _ -> :mismatch
    end
  rescue
    _ in [ArgumentError, MatchError, FunctionClauseError, KeyError, BadMapError] -> :mismatch
  end

  defp from_el(%{hash: hash, number: number, header: h}, response, raw?) do
    true =
      response["profile"] == ETH2030.profile() and response["blockHash"] == hash and
        quantity(response["blockNumber"]) == number

    true = Enum.all?(~w(blockDepsHash dependencyProofHash), &(response[&1] == h[&1]))

    true =
      Enum.all?(~w(declarations inlineProofs uniqueClaims), &(quantity(response[&1]) == h[&1]))

    union = bytes!(response["dependencies"], 90 * h["uniqueClaims"])
    true = hex(ExKeccak.hash_256(union)) == h["blockDepsHash"]

    case response["proofAvailable"] do
      false ->
        true = is_nil(response["dependencyProof"]) and is_nil(response["proofBytes"])
        :unavailable

      true ->
        n = quantity(response["proofBytes"])
        true = n in 1..@max_bytes

        if raw? do
          proof = bytes!(response["dependencyProof"], n)
          true = hex(ExKeccak.hash_256(proof)) == h["dependencyProofHash"]
          {:ok, proof, nil}
        else
          true = is_nil(response["dependencyProof"])
          {:metadata, n}
        end

      _ ->
        :mismatch
    end
  end

  # Validate each successful response before attempting the next request.
  # A later timeout must never mask a conflict already visible in the view.
  defp from_consensus(%{hash: hash, number: number, header: h}, get, el) do
    slot = quantity(h["slotNumber"])

    # RC3 Lighthouse serializes slot and block_number as quoted uint64s.
    beacon_slot = Integer.to_string(slot)
    execution_number = Integer.to_string(number)

    with {:ok,
          %{"data" => %{"canonical" => true, "root" => root, "header" => %{"message" => %{"slot" => ^beacon_slot}}}}} <-
           get.(:beacon, "/eth/v1/beacon/headers/#{slot}"),
         _ = bytes!(root, 32),
         {:ok, view} <- get.(:dora, "/slot/#{root}/pqc?format=json"),
         {:ok, n} <- check_view(view, root, slot, hash, number, h, el),
         {:ok, proof} <- get.(:proof, "/slot/#{root}/pqc/proof"),
         true <-
           is_binary(proof) and byte_size(proof) == n and
             hex(ExKeccak.hash_256(proof)) == h["dependencyProofHash"],
         {:ok, envelope} <- get.(:beacon, "/eth/v1/beacon/execution_payload_envelopes/#{root}") do
      %{
        "data" => %{
          "message" => %{
            "beacon_block_root" => ^root,
            "payload" =>
              %{
                "block_hash" => ^hash,
                "slot_number" => ^beacon_slot,
                "block_number" => ^execution_number
              } = payload
          }
        }
      } = envelope

      true = proof == bytes!(payload["dependency_proof"], n)
      {:ok, proof, root}
    else
      {:error, :conflict} -> :mismatch
      {:error, _} -> :unavailable
      _ -> :mismatch
    end
  end

  # Dora can return HTTP 200 before it has the beacon body or envelope.
  # Only its explicit missing-data shapes are retryable. An invalid envelope
  # is also payload_available=false and must remain a conflict.
  defp check_view(%{"payload_available" => false} = view, root, slot, hash, _number, _h, _el) do
    %{
      "root" => ^root,
      "orphaned" => false,
      "execution_number" => 0,
      "execution_hash" => "",
      "envelope_root" => ""
    } = view

    true = view["profile"] == ETH2030.profile() and is_boolean(view["finalized"])
    true = is_nil(view["aggregation"]) and is_nil(view["commitments"])
    true = matching_bid?(view["builder_bid"], slot, hash)

    case {view["error"], view["slot"], view["payload_canonical"]} do
      {"Retained beacon block is unavailable", 0, ""} ->
        {:error, :unavailable}

      {"Beacon block body is unavailable", s, "unavailable"} when s in [0, slot] ->
        {:error, :unavailable}

      {"Execution payload envelope is unavailable; retry after it arrives", ^slot, "unavailable"} ->
        {:error, :unavailable}

      _ ->
        :mismatch
    end
  end

  defp check_view(view, root, slot, hash, number, h, el) do
    %{
      "root" => ^root,
      "slot" => ^slot,
      "execution_hash" => ^hash,
      "execution_number" => ^number,
      "orphaned" => false,
      "finalized" => finalized,
      "payload_available" => true,
      "payload_canonical" => canonical,
      "commitments" => %{"status" => status} = c,
      "aggregation" => %{"status" => "aggregate"} = a
    } = view

    true = canonical in ["canonical", "unavailable"] and is_boolean(finalized)
    true = view["envelope_root"] == root and matching_bid?(view["builder_bid"], slot, hash)
    true = status in ["match", "unavailable"]
    true = c["public_summary"] in [nil, "match", "unavailable"]
    true = c["header_hash"] in [nil, "", hash]
    true = a["profile"] in [nil, ETH2030.profile()]
    true = a["dependency_count"] in [nil, h["declarations"]] and a["inline_count"] in [nil, h["inlineProofs"]]
    true = view["profile"] == ETH2030.profile() and a["claim_count"] == h["uniqueClaims"]

    true =
      a["dependencies_hash"] == h["blockDepsHash"] and a["proof_hash"] == h["dependencyProofHash"]

    n = a["proof_bytes"]
    true = is_integer(n) and n in 1..@max_bytes
    true = matches_size?(el, n)

    case status do
      "unavailable" ->
        true = c["committed_dependencies_hash"] in [nil, "", h["blockDepsHash"]]
        true = c["committed_proof_hash"] in [nil, "", h["dependencyProofHash"]]
        {:error, :unavailable}

      "match" ->
        true =
          c["committed_dependencies_hash"] == h["blockDepsHash"] and
            c["committed_proof_hash"] == h["dependencyProofHash"]

        if finalized and canonical == "canonical", do: {:ok, n}, else: {:error, :pending}
    end
  end

  defp matching_bid?(nil, _, _), do: true
  defp matching_bid?(%{"block_hash" => hash, "slot" => slot}, slot, hash), do: true
  defp matching_bid?(_, _, _), do: false

  defp matches_size?(:unavailable, _), do: true
  defp matches_size?({:metadata, length}, n), do: length == n
  defp matches_size?({:ok, proof, nil}, n), do: byte_size(proof) == n

  def consensus_client(nil), do: nil

  def consensus_client({beacon, dora}) do
    fn kind, path ->
      base = if kind == :beacon, do: beacon, else: dora
      accept = if kind == :proof, do: "application/octet-stream", else: "application/json"

      case HTTPoison.get(base <> path, [{"Accept", accept}],
             timeout: 3000,
             recv_timeout: 8000,
             follow_redirect: false
           ) do
        {:ok, %{status_code: 200, body: data}} when kind == :proof ->
          {:ok, data}

        {:ok, %{status_code: 200, body: data}} ->
          case Jason.decode(data) do
            {:ok, decoded} -> {:ok, decoded}
            {:error, _} -> {:error, :conflict}
          end

        {:ok, %{status_code: 409}} ->
          {:error, :conflict}

        _ ->
          {:error, :unavailable}
      end
    end
  end
end

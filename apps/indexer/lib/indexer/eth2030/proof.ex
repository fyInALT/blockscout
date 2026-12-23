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
    el = fetch_el(block, rpc, raw_proofs?())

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

  defp fetch_el(block, rpc, raw?) do
    case rpc.("eth_getBlockAggregation8288", [block.hash, raw?]) do
      {:ok, response} when is_map(response) -> from_el(block, response, raw?)
      {:ok, nil} -> :unavailable
      {:error, :conflict} -> :mismatch
      {:error, _} when raw? -> fetch_el(block, rpc, false)
      {:error, _} -> :unavailable
      _ -> :mismatch
    end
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

    with {:ok, %{"data" => %{"canonical" => true, "root" => root}}} <-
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
            "payload" => %{"block_hash" => ^hash} = payload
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

  defp check_view(view, root, slot, hash, number, h, el) do
    %{
      "root" => ^root,
      "slot" => ^slot,
      "execution_hash" => ^hash,
      "execution_number" => ^number,
      "orphaned" => false,
      "finalized" => finalized,
      "payload_available" => true,
      "payload_canonical" => "canonical",
      "commitments" => %{"status" => status} = c,
      "aggregation" => %{"status" => "aggregate"} = a
    } = view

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

        true = is_boolean(finalized)
        if finalized, do: {:ok, n}, else: {:error, :pending}
    end
  end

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

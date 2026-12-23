# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.ETH2030.Worker do
  @moduledoc """
  One bounded, database-backed proof queue per indexer. A lease survives a
  crash. Writes require the same hash, lease and canonical branch. No network
  call runs inside a database transaction or a block import.
  """
  use GenServer
  require Logger
  alias EthereumJSONRPC.ETH2030
  alias Explorer.Repo
  alias Indexer.ETH2030.Proof

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(args) do
    rpc = fn method, params ->
      EthereumJSONRPC.json_rpc(
        EthereumJSONRPC.request(%{id: 1, method: method, params: params}),
        args
      )
    end

    ETH2030.check_network!(rpc)

    result =
      Repo.query!("""
        SELECT count(*) FROM information_schema.columns WHERE table_schema = current_schema()
        AND table_name IN ('addresses','transactions') AND column_name = 'nonce' AND numeric_precision = 20
        AND data_type = 'numeric' AND numeric_scale = 0
      """)

    unless result.rows == [[2]],
      do: raise("Prepare the public-01 nonce columns with apps/explorer/priv/eth2030/public01.sql")

    client = Proof.consensus_client(Application.get_env(:indexer, :eth2030_consensus))
    send(self(), :poll)
    {:ok, {rpc, client}}
  end

  @impl true
  def handle_info(:poll, {rpc, consensus} = state) do
    delay = if process_one(rpc, consensus) == :idle, do: 2000, else: 100
    Process.send_after(self(), :poll, delay)
    {:noreply, state}
  rescue
    e ->
      Logger.warning("ETH2030 proof queue retry after #{inspect(e.__struct__)}")
      Process.send_after(self(), :poll, 5000)
      {:noreply, state}
  end

  @lease """
    UPDATE blocks b SET eth2030_retry_at = timezone('utc', now()) + interval '90 seconds'
    WHERE b.hash = (
      SELECT hash FROM blocks
      WHERE consensus AND eth2030 IS NOT NULL AND eth2030->>'uniqueClaims' <> '0'
        AND ((eth2030_proof_bytes IS NULL AND ($2 OR eth2030_proof->>'status' IS DISTINCT FROM 'metadata_matched'))
             OR ($1 AND eth2030_proof->>'beaconRoot' IS NULL))
        AND (eth2030_retry_at IS NULL OR eth2030_retry_at <= timezone('utc', now()))
      ORDER BY eth2030_retry_at NULLS FIRST, number DESC LIMIT 1 FOR UPDATE SKIP LOCKED
    )
    RETURNING hash, number, eth2030, eth2030_retry_at, eth2030_proof
  """
  def process_one(rpc, consensus) do
    case Repo.query!(@lease, [not is_nil(consensus), Proof.raw_proofs?()]).rows do
      [] ->
        :idle

      [[key, number, header, lease, previous]] ->
        block = %{hash: ETH2030.hex(key), number: number, header: header}
        observations = Proof.fetch_with_source(block, rpc, consensus)
        {metadata, proof, retry} = reconcile(previous, observations, header, consensus)

        result =
          Repo.query!(
            """
            UPDATE blocks SET eth2030_proof = $3, eth2030_proof_bytes = $4,
              eth2030_retry_at = timezone('utc', now()) + $5::integer * interval '1 second'
            WHERE hash = $1 AND consensus AND eth2030_retry_at = $2
              AND ($4::bytea IS NOT NULL OR eth2030_proof_bytes IS NULL OR $6)
            """,
            [key, lease, metadata, proof, retry, metadata["status"] == "mismatch"]
          )

        if result.num_rows == 1, do: metadata["status"], else: :stale
    end
  end

  # A transport failure, a restart with consensus disabled or an EL-only
  # retry cannot clear an observed consensus conflict. Store the requirement
  # with the block so it survives worker restarts and lease expiration.
  defp reconcile(previous, {result, el}, header, consensus) do
    prior = match?(%{"status" => "mismatch"}, previous)

    requires_consensus =
      (prior and previous["consensusRequired"] == true) or not is_nil(consensus)

    requires_bytes = (prior and previous["bytesRequired"] == true) or Proof.raw_proofs?()
    el_required = el_requirement(previous, result, el)

    el_recovered =
      is_nil(el_required) or match?({:ok, _, _}, el) or (el_required == "metadata" and match?({:metadata, _}, el))

    confirmed = match?({:ok, _, root} when is_binary(root), result)

    cond do
      result == :mismatch ->
        Logger.error("ETH2030 proof binding mismatch")

        {%{
           "status" => "mismatch",
           "consensusRequired" => requires_consensus,
           "bytesRequired" => requires_bytes,
           "elRequired" => el_required
         }, nil, 600}

      prior and
          (not el_recovered or result == :unavailable or (requires_consensus and not confirmed) or
             (requires_bytes and match?({:metadata, _}, result))) ->
        {previous, nil, 600}

      true ->
        metadata(result, header)
    end
  end

  # With metadata alone a length conflict cannot be attributed to either
  # endpoint. Recheck both without demanding private EL bytes from a gateway.
  # A raw EL conflict always needs a raw EL retry, even after reconfiguration.
  defp el_requirement(previous, result, el) do
    prior = previous["elRequired"]

    cond do
      prior == "bytes" or (el == :mismatch and Proof.raw_proofs?()) -> "bytes"
      el == :mismatch or (result == :mismatch and match?({:metadata, _}, el)) -> "metadata"
      true -> prior
    end
  end

  defp metadata({:ok, proof, root}, h) do
    n = byte_size(proof)

    {%{
       "status" => "bytes_matched",
       "proofBytes" => n,
       "beaconRoot" => root,
       "signatureByteDelta" => 5646 * h["uniqueClaims"] - n
     }, proof, 60}
  end

  defp metadata({:metadata, n}, h) do
    {%{
       "status" => "metadata_matched",
       "proofBytes" => n,
       "signatureByteDelta" => 5646 * h["uniqueClaims"] - n
     }, nil, 120}
  end

  defp metadata(:unavailable, _), do: {%{"status" => "unavailable"}, nil, 300}
end

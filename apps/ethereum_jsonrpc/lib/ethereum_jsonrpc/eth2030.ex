# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.ETH2030 do
  @moduledoc """
  Opt-in public-01 RPC projection. Keep the signed representation separate from
  the ordinary transaction columns. Only the reserved empty nonce space maps
  one-to-one to a sender and sequence.
  """

  alias EthereumJSONRPC.ETH2030.Claims

  @profile "eth2030-8288-p0-v6"
  @genesis "0x877c98ab8270e784505e0b135bba22b1d0db6b12bdd31f3054c18a7e26fecffd"
  @chain_id "0x7e7702"
  @headers ~w(slotNumber blockAccessListHash blockDepsHash dependencyProofHash)
  @fields ~w(sender nonceSeq nonceKeys frames fees blobVersionedHashes chainId)
  @receipts ~w(blockHash blockNumber transactionHash transactionIndex payer frameResults effectiveGasPrice)

  def profile, do: @profile

  def enabled?, do: Application.get_env(:ethereum_jsonrpc, :eth2030_profile) == @profile

  def check_network!(rpc) do
    with {:ok, @chain_id} <- rpc.("eth_chainId", []),
         {:ok, %{"hash" => @genesis, "number" => "0x0"}} <- rpc.("eth_getBlockByNumber", ["0x0", false]) do
      :ok
    else
      _ -> raise ArgumentError, "ETH2030 requires the public-01 chain ID and genesis"
    end
  end

  def transaction(converted, %{"type" => "0x6"} = tx) do
    if enabled?() do
      %{"chainId" => @chain_id, "nonceKeys" => [], "nonceSeq" => seq, "sender" => sender, "from" => sender} = tx
      true = is_nil(tx["nonce"]) and is_nil(tx["to"]) and tx["signatures"] in [nil, []]
      nonce = quantity(seq)
      true = nonce < 18_446_744_073_709_551_616
      fields = Map.take(tx, @fields) |> Map.merge(Claims.transaction(tx))
      converted |> Map.put("nonce", nonce) |> Map.put(:eth2030, fields)
    else
      converted
    end
  end

  def transaction(converted, _), do: converted

  def block(converted, raw) do
    if enabled?() do
      if raw["number"] == "0x0" and raw["hash"] != @genesis, do: raise(ArgumentError, "unexpected genesis")

      case raw do
        # A websocket newHeads notification has no body.
        header when not is_map_key(header, "transactions") ->
          converted

        %{"blockDepsHash" => deps, "dependencyProofHash" => proof} when is_binary(deps) and is_binary(proof) ->
          bytes!(proof, 32)
          fields = Map.take(raw, @headers) |> Map.put("profile", @profile)
          txs = Map.fetch!(raw, "transactions")

          if txs == [] and converted["gasUsed"] != 0 do
            raise ArgumentError, "public-01 RPC omitted a nonempty block body"
          end

          # Header-only requests carry hashes. Never derive an empty union from those.
          if Enum.all?(txs, &is_map/1) do
            projected = Map.fetch!(converted, "transactions")

            Enum.each(Enum.with_index(projected), fn {tx, i} ->
              true =
                tx["blockHash"] == raw["hash"] and tx["transactionIndex"] == i and
                  tx["blockNumber"] == converted["number"]
            end)

            Map.put(converted, :eth2030, Map.merge(fields, Claims.block(projected, deps, proof)))
          else
            true = Enum.all?(txs, &is_binary/1)
            converted
          end

        %{"number" => "0x0"} ->
          converted

        _ ->
          raise ArgumentError, "missing public-01 block commitments"
      end
    else
      converted
    end
  end

  def receipt(converted, %{"type" => "0x6"} = raw) do
    if enabled?(), do: Map.put(converted, :eth2030_receipt, Map.take(raw, @receipts)), else: converted
  end

  def receipt(converted, _), do: converted

  def params(params, %{eth2030: data}), do: Map.put(params, :eth2030, data)
  def params(params, %{eth2030_receipt: data}), do: Map.put(params, :eth2030_receipt, data)
  def params(params, _), do: params

  def merge(%{eth2030: fields} = tx, %{eth2030_receipt: receipt} = params) do
    %{"payer" => payer, "frameResults" => results} = receipt
    bytes!(payer, 20)

    Enum.each(results, fn result ->
      true = result["status"] in ["0x0", "0x1", "0x2"]
      quantity(result["gasUsed"])
      quantity(result["stateGasUsed"])
    end)

    unless receipt["blockHash"] == tx.block_hash and receipt["transactionHash"] == tx.hash and
             quantity(receipt["blockNumber"]) == tx.block_number and quantity(receipt["transactionIndex"]) == tx.index and
             length(results) == length(fields["frames"]) and is_nil(params[:created_contract_address_hash]) do
      raise ArgumentError, "public-01 transaction and receipt inclusion mismatch"
    end

    tx |> Map.merge(Map.delete(params, :eth2030_receipt)) |> Map.put(:eth2030, Map.merge(fields, receipt))
  end

  def merge(%{eth2030: _}, _), do: raise(ArgumentError, "missing frame receipt")
  def merge(_, %{eth2030_receipt: _}), do: raise(ArgumentError, "unexpected frame receipt")
  def merge(tx, receipt), do: Map.merge(tx, receipt)

  def quantity("0x0"), do: 0

  def quantity("0x" <> raw) when byte_size(raw) in 1..64 do
    true = String.match?(raw, ~r/^[1-9a-f][0-9a-f]*\z/)
    String.to_integer(raw, 16)
  end

  def bytes!("0x" <> hex, size) when byte_size(hex) == size * 2, do: Base.decode16!(hex, case: :mixed)
  def hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end

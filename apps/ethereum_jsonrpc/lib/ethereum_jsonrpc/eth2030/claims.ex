# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.ETH2030.Claims do
  @moduledoc """
  Projects the public-01 seven-field type-6 envelope. Checks identity and
  commitment bindings only. This is not an execution or v6 proof verifier.
  """
  import EthereumJSONRPC.ETH2030, only: [quantity: 1, hex: 1, bytes!: 2]
  import ExKeccak, only: [hash_256: 1]

  @verifier 0x81A3

  def transaction(tx) do
    frames = tx["frames"]
    true = length(frames) in 1..64
    {inline, rest} = Enum.split_while(frames, &(&1["mode"] == "0x3"))
    {deps, execution} = Enum.split_while(rest, &(&1["mode"] == "0x5"))
    true = Enum.all?(execution, &(&1["mode"] not in ["0x3", "0x5"]))
    {elided, proofs} = Enum.map(frames, &frame/1) |> Enum.unzip()
    blobs = Enum.map(tx["blobVersionedHashes"] || [], &bytes!(&1, 32))
    fee = tx["fees"]

    payload = [
      quantity(tx["chainId"]),
      [],
      quantity(tx["nonceSeq"]),
      bytes!(tx["sender"], 20),
      elided,
      [quantity(fee["maxFee"]), quantity(fee["maxPriorityFeePerGas"])],
      blobs
    ]

    signing = hash_256(<<6>> <> ExRLP.encode(payload))
    digests = proofs |> Enum.reject(&is_nil/1) |> Enum.map(&hash_256/1) |> IO.iodata_to_binary()
    id = hash_256(<<6>> <> ExRLP.encode([signing, hash_256(digests)]))
    if bytes!(tx["hash"], 32) != id, do: raise(ArgumentError, "frame transaction ID mismatch")

    entries = deps |> Enum.with_index(length(inline)) |> Enum.flat_map(&dependencies(&1, signing))
    %{"signingHash" => hex(signing), "claims" => entries, "inlineProofs" => length(inline)}
  end

  defp frame(f) do
    mode = quantity(f["mode"])
    target = if is_nil(f["target"]), do: "", else: bytes!(f["target"], 20)
    limits = [quantity(f["limits"]["execution"]), quantity(f["limits"]["state"])]
    flags = quantity(f["flags"])
    value = quantity(f["value"])
    "0x" <> raw = f["data"]
    data = Base.decode16!(raw, case: :mixed)

    {field, proof} =
      case mode do
        3 ->
          <<k, m, key::binary-size(k), msg::binary-size(m), proof::binary>> = data
          true = k in 32..64 and m in 32..64 and :binary.decode_unsigned(key) != 0
          true = flags == 0 and value == 0 and target != "" and List.last(limits) == 0

          if target == <<@verifier::160>> do
            true = k == 36 and m == 32 and byte_size(proof) == 5646 and hd(limits) >= 21_300
          end

          {[<<k, m, key::binary, msg::binary>>, byte_size(proof)], proof}

        5 ->
          n = div(byte_size(data), 90)
          true = n in 1..256 and byte_size(data) == n * 90
          true = target == "" and flags == 0 and value == 0 and limits == [3000 * n, 0]
          {data, nil}

        _ ->
          {data, nil}
      end

    {[mode, flags, target, limits, value, field], proof}
  end

  defp dependencies({%{"data" => "0x" <> raw}, frame}, signing) do
    rows = for <<row::binary-size(90) <- Base.decode16!(raw, case: :mixed)>>, do: row

    Enum.with_index(rows, fn row, index ->
      <<@verifier::160, 36, 32, key::binary-size(36), msg::binary-size(32)>> = row
      true = key != <<0::288>>
      resolved = if msg == <<0::256>>, do: signing, else: msg

      %{
        "frameIndex" => frame,
        "entryIndex" => index,
        "dependency" => hex(<<@verifier::160, 36, 32, key::binary, resolved::binary>>)
      }
    end)
  end

  def block(txs, deps_hash, proof_hash) do
    frames = for %{eth2030: fields} <- txs, do: fields
    entries = for f <- frames, c <- f["claims"], do: bytes!(c["dependency"], 90)
    union = entries |> Enum.uniq() |> Enum.sort()

    unless hash_256(IO.iodata_to_binary(union)) == bytes!(deps_hash, 32) and
             union == [] == (bytes!(proof_hash, 32) == hash_256("")) do
      raise ArgumentError, "public-01 dependency commitment mismatch"
    end

    %{
      "declarations" => length(entries),
      "uniqueClaims" => length(union),
      "inlineProofs" => Enum.sum(Enum.map(frames, & &1["inlineProofs"]))
    }
  end
end

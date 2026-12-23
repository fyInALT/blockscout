# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.ETH2030Controller do
  use BlockScoutWeb, :controller
  alias EthereumJSONRPC.ETH2030
  alias Explorer.Repo

  @doc "Downloads one retained proof by canonical execution hash. Never fetch from a node on demand."
  def proof(conn, %{"hash" => hash}) do
    with true <- ETH2030.enabled?(),
         "0x" <> hex when byte_size(hex) == 64 <- hash,
         {:ok, key} <- Base.decode16(hex, case: :mixed),
         %{rows: [[proof, commitment]]} <-
           Repo.replica().query!(
             """
                SELECT eth2030_proof_bytes, eth2030->>'dependencyProofHash'
                FROM blocks WHERE hash = $1 AND consensus AND eth2030_proof->>'status' = 'bytes_matched'
             """,
             [key]
           ),
         true <- is_binary(proof) and byte_size(proof) in 1..1_048_576,
         ^commitment <- ETH2030.hex(ExKeccak.hash_256(proof)) do
      conn
      |> put_resp_content_type("application/octet-stream", nil)
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(200, proof)
    else
      _ -> send_resp(conn, 404, "")
    end
  end
end

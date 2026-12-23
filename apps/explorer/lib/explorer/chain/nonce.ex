# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Nonce do
  @moduledoc "Expose integers for both upstream int4 and public-01 numeric(20,0) nonce columns."
  use Ecto.Type
  def type, do: :integer
  def cast(value), do: Ecto.Type.cast(:integer, value)
  def dump(value), do: Ecto.Type.dump(:integer, value)
  def load(%Decimal{} = value), do: {:ok, Decimal.to_integer(value)}
  def load(value), do: Ecto.Type.load(:integer, value)
end

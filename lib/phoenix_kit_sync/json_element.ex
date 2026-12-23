defmodule PhoenixKitSync.JsonElement do
  @moduledoc false
  # One JSON value that is a list, as an element of a `jsonb[]` parameter. Bare,
  # Postgrex would read the list as another dimension of the array. Written as
  # the value itself by whichever JSON library the host gave Postgrex.

  @enforce_keys [:value]
  defstruct [:value]

  @type t :: %__MODULE__{value: list()}

  defimpl JSON.Encoder do
    def encode(%{value: value}, encoder), do: encoder.(value, encoder)
  end

  if Code.ensure_loaded?(Jason.Encoder) do
    defimpl Jason.Encoder do
      def encode(%{value: value}, opts), do: Jason.Encoder.encode(value, opts)
    end
  end
end

defmodule PhoenixKitSync.Json do
  @moduledoc false
  # What the built-in `JSON` module does not offer: an encode and a decode that
  # answer instead of raising. Everything else calls
  # `JSON` directly.

  @doc "`{:error, exception}` for a term JSON cannot carry (not UTF-8, no encoder)."
  @spec encode(term()) :: {:ok, String.t()} | {:error, Exception.t()}
  def encode(term) do
    {:ok, JSON.encode!(term)}
  rescue
    error in [ErlangError, Protocol.UndefinedError] -> {:error, error}
  end

  @doc """
  `JSON.decode/1` for a body from outside. That one raises `SystemLimitError`
  for an integer of more than a million digits; here it is an error like any
  other text that cannot be read.
  """
  @spec decode(binary()) :: {:ok, term()} | {:error, term()}
  def decode(text) do
    JSON.decode(text)
  rescue
    SystemLimitError -> {:error, :number_too_large}
  end
end

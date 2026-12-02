defmodule PalmSync4Mac.Utils.Iso88591 do
  @moduledoc """
  The R5 lossy ISO-8859-1 encoder, shared by every string the sync writes
  to the device.

  Palm devices have no UTF-8: the Date Book's text fields, the category
  names in the AppInfo block — every written string is ISO-8859-1. When a
  character has no ISO-8859-1 form, the contract's R5 decision replaces it
  with one '?' per character and still writes the string: a mangled but
  visible event (or calendar name) beats a missing one, and the
  :lossy_substitution warning the callers collect makes the distortion
  findable. The old fallback — writing the unconverted string — was named
  a contract violation by the ratified contract and is gone.

  The substitution encodes fragment by fragment, so the result is a valid
  ISO-8859-1 binary by construction — the "re-encode must succeed" guarantee
  is structural. ISO-8859-1 is a single-byte codepage, so callers may cut
  the encoded bytes freely: a byte cut can never split a source character.
  """

  @doc """
  Encodes a string to ISO-8859-1, substituting '?' for every character
  without an ISO-8859-1 form.

  Returns the encoded binary and whether any substitution was needed (the
  caller's signal to collect a :lossy_substitution warning).
  """
  @spec encode_lossy(String.t()) :: {encoded :: binary(), lossy? :: boolean()}
  def encode_lossy(string) when is_binary(string) do
    case Codepagex.from_string(string, :iso_8859_1) do
      {:ok, encoded} -> {encoded, false}
      {:error, _} -> {substitute_unconvertible(string), true}
    end
  end

  defp substitute_unconvertible(string) do
    string
    |> String.codepoints()
    |> Enum.map(fn char ->
      case Codepagex.from_string(char, :iso_8859_1) do
        {:ok, encoded} -> encoded
        {:error, _} -> "?"
      end
    end)
    |> IO.iodata_to_binary()
  end
end

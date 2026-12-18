defmodule PalmSync4Mac.Utils.Iso88591Test do
  @moduledoc """
  Direct unit tests for the R5 lossy ISO-8859-1 encoder. Until now the
  encoder was exercised only indirectly through the converter's 58 string
  tests; these tests pin the encoder's own contract on its own inputs —
  the pass-through, the per-character substitution, and the lossy flag
  the callers collect — so a Codepagex or dependency change breaks here
  first, with the failing case named in the encoder's terms.
  """

  use ExUnit.Case, async: true

  alias PalmSync4Mac.Utils.Iso88591

  describe "encode_lossy/1 — strings Latin-1 holds whole" do
    test "pure ASCII passes through byte for byte with no substitution" do
      assert {"Gym Night", false} = Iso88591.encode_lossy("Gym Night")
    end

    test "the empty string encodes to the empty string" do
      assert {"", false} = Iso88591.encode_lossy("")
    end

    test "Western European accents encode to their single Latin-1 bytes" do
      # The source strings are UTF-8, so the accented characters arrive
      # as two-byte sequences; Latin-1 holds each as ONE byte (é = 0xE9,
      # ü = 0xFC). No substitution, no lossy flag.
      assert {"Caf\xE9", false} = Iso88591.encode_lossy("Café")
      assert {"M\xFCnchen", false} = Iso88591.encode_lossy("München")
    end

    test "the Latin-1 high range (0xA0-0xFF) encodes without substitution" do
      # Nbsp (0xA0), inverted question mark (0xBF) and the like live in
      # Latin-1 even though they are not ASCII.
      assert {"\xA0\xBF", false} = Iso88591.encode_lossy("\u00A0\u00BF")
    end

    test "the Euro sign is NOT in ISO-8859-1 and substitutes" do
      # The Euro lives in ISO-8859-15 (Latin-9), not Latin-1 — a common
      # confusion this test exists to prevent.
      assert {"?", true} = Iso88591.encode_lossy("€")
    end
  end

  describe "encode_lossy/1 — the per-character substitution" do
    test "one '?' per CHARACTER, never one per source byte" do
      # 東京 is two characters, six UTF-8 bytes: the substitution counts
      # characters, so the result is two question marks.
      assert {"??", true} = Iso88591.encode_lossy("東京")
    end

    test "an emoji substitutes one '?'" do
      # U+1F4C5 is a single codepoint outside the BMP; the codepoint
      # walk handles it like any other character.
      assert {"?", true} = Iso88591.encode_lossy("📅")
    end

    test "a mixed string keeps the Latin-1 parts and substitutes the rest" do
      # The café half survives with its accent byte; only the CJK
      # character turns into a question mark.
      assert {"Caf\xE9 ? Night", true} = Iso88591.encode_lossy("Café 東 Night")
    end

    test "the substituted result is valid single-byte Latin-1 by construction" do
      # The fragment-by-fragment substitution can only emit Latin-1 bytes
      # or '?', so every output byte stays under 0x100 — the structural
      # guarantee the 15-byte cut and the NIF's strcpy rely on.
      {:ok, encoded, true} = wrap(Iso88591.encode_lossy("Café 東 📅"))

      assert encoded == "Caf\xE9 ? ?"
      assert Enum.all?(for(<<byte <- encoded>>, do: byte), &(&1 < 0x100))
    end
  end

  # encode_lossy returns a tuple, not a with-else — the helper exists only
  # so the one structural test can destructure without shadowing the
  # plain assert shapes the other tests use.
  defp wrap({encoded, lossy}), do: {:ok, encoded, lossy}
end

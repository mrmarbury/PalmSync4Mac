defmodule PalmSync4Mac.Comms.Pidlp.CategorySlotTest do
  @moduledoc """
  Tests for the CategorySlot mirror struct (one Palm category slot: 16 exist
  per database, slot 0 is "Unfiled") and for the NIF read/write surface the
  category matching law needs: read_datebook_prefs/1, read_app_info/2 and
  write_app_info/4 must exist as loaded functions before the sync worker
  (a later task) can wire them.
  """

  use ExUnit.Case, async: false

  alias PalmSync4Mac.Comms.Pidlp
  alias PalmSync4Mac.Comms.Pidlp.CategorySlot

  describe "CategorySlot struct" do
    test "defaults describe an empty Unfiled slot" do
      slot = %CategorySlot{}

      assert slot.name == ""
      assert slot.id == 0
      assert slot.renamed == false
    end

    test "carries raw device name bytes untouched" do
      # Category names are ISO-8859-1 on the device; the NIF returns the raw
      # bytes and every encoding decision belongs to Elixir. A 0xE9 byte must
      # survive the struct field without conversion.
      slot = %CategorySlot{name: "Caf" <> <<0xE9>>, id: 7, renamed: true}

      assert slot.name == "Caf" <> <<0xE9>>
      assert slot.id == 7
      assert slot.renamed == true
    end
  end

  describe "NIF surface export" do
    test "read_datebook_prefs/1, read_app_info/2 and write_app_info/4 are exported" do
      Code.ensure_loaded?(Pidlp) || Code.ensure_loaded(Pidlp)

      assert function_exported?(Pidlp, :read_datebook_prefs, 1)
      assert function_exported?(Pidlp, :read_app_info, 2)
      assert function_exported?(Pidlp, :write_app_info, 4)
    end
  end
end

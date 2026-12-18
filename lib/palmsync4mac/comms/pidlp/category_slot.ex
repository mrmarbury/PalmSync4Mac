defmodule PalmSync4Mac.Comms.Pidlp.CategorySlot do
  @moduledoc """
  Elixir struct that mirrors one Palm category slot.

  Every Palm database heads its AppInfo block with the same 16-slot
  category list (pilot-link pi-appinfo.h): 15 name bytes plus a null, a
  unique category ID per slot, and a renamed flag. Slot 0 is "Unfiled"
  by device convention and always carries ID 0.

  The `name` field holds raw device bytes. Palm devices encode text as
  ISO-8859-1, and the NIF deliberately returns the bytes untouched —
  every encoding or decoding decision belongs to Elixir, never to C.
  """

  use TypedStruct

  typedstruct do
    plugin(TypedStructLens)
    plugin(TypedStructNimbleOptions)

    field(:name, String.t(),
      default: "",
      doc: "Category name, 15 bytes max on the device; empty string marks an unused slot"
    )

    field(:id, non_neg_integer(),
      default: 0,
      doc: "Unique category ID the device stores for this slot (0 for Unfiled and empty slots)"
    )

    field(:renamed, boolean(),
      default: false,
      doc: "Device flag: the slot's name changed since the last time the device saw a sync"
    )
  end
end

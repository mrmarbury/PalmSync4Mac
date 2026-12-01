defmodule PalmSync4Mac.Entity.EventKit.RecurrenceRuleType do
  @moduledoc """
  A map-or-nil recurrence rule stored as its JSON text, with nil stored as a
  real SQL NULL.

  This type exists to work around a nil-encoding defect in the installed
  ecto_sqlite3: the adapter dumps `:map` columns through
  `Ecto.Adapters.SQLite3.Codec.json_encode/1`, and that function — unlike
  every other encoder in the same file, which all start with a
  `nil -> {:ok, nil}` clause — falls through to `Jason.encode!(nil)` and
  stores the four bytes of text `null` for a nil value. The write and read
  round-trip hides the problem (Jason decodes the text back to nil), but a
  SQL comparison sees a non-NULL text column, so Ash's NULL-safe
  `is_distinct_from` in CalendarEvent's upsert condition evaluates
  `'null' IS DISTINCT FROM NULL` as TRUE. Every re-sync of every non-recurring
  event would then rewrite the row and bump its version, defeating the
  stale-detection that keeps unchanged events from being rewritten to the
  Palm device on every autosync tick.

  Declaring the storage as :string keeps nil on the plain string dump path,
  where Ecto's nil handling stores a real SQL NULL — and the upsert
  comparison then correctly treats a stored no-rule and a bound no-rule as
  NOT distinct. A rule map is encoded here with the same Jason encoder the
  :map column path would have used, so the stored bytes are identical for
  rule objects, and ash_sqlite's structural per-key JSON comparison
  (json_type/json_each, insensitive to key order) still applies when a map
  is bound against the column. Rows written before this type existed hold
  the text 'null' for no-rule events; cast_stored decodes that back to nil,
  so those rows load correctly, though they will register as changed exactly
  once when first compared against a NULL bind.
  """

  use Ash.Type

  @impl true
  def storage_type(_), do: :string

  @impl true
  def matches_type?(value, _), do: is_nil(value) or (is_map(value) and not is_struct(value))

  # Accepts the same input shapes as Ash.Type.Map: nil for no rule, the rule
  # map itself (string keys, fixed literal set as the Swift port serialized
  # it), or that same JSON as a binary (filters and code interfaces may pass
  # parameters as strings). Structs are rejected outright — a struct cannot
  # be JSON-encoded, and the rule is always a plain map by the time it
  # reaches storage.
  @impl true
  def cast_input(nil, _), do: {:ok, nil}

  def cast_input(value, _) when is_map(value) and not is_struct(value), do: {:ok, value}

  def cast_input(value, _) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      {:ok, nil} -> {:ok, nil}
      _ -> :error
    end
  end

  def cast_input(_, _), do: :error

  # Loads the stored JSON text back into the plain map the converter's
  # RecurrenceMapper consumes. A legacy 'null' text (see the moduledoc) decodes
  # to nil here, so pre-existing rows read as "no rule" exactly like new ones.
  @impl true
  def cast_stored(nil, _), do: {:ok, nil}

  def cast_stored(value, _) when is_map(value), do: {:ok, value}

  def cast_stored(value, _) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> :error
    end
  end

  def cast_stored(_, _), do: :error

  # nil must produce a plain SQL NULL (the entire point of this type), and a
  # map is encoded to the same JSON text the :map column path would have
  # stored. Encoding failures — a map holding something Jason cannot
  # serialize — surface as an :error tuple, never a raise.
  @impl true
  def dump_to_native(nil, _), do: {:ok, nil}

  def dump_to_native(value, _) when is_map(value) and not is_struct(value) do
    {:ok, Jason.encode!(value)}
  rescue
    ArgumentError -> :error
  end

  def dump_to_native(_, _), do: :error
end

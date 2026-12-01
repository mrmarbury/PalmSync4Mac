defmodule PalmSync4Mac.Entity.EventKit.CalendarEventRecurrenceTest do
  @moduledoc """
  Tests for the CalendarEvent classification fields — is_all_day,
  recurrence_rule, exception_dates, multi_recurrence_rule — that the sync
  converter's decision tree consumes. Two things must hold: the port payload
  shapes store verbatim (the recurrence rule is kept EXACTLY as the Swift
  port serialized it, nils included), and each of the four fields trips the
  create_or_update upsert condition on its own. Apple does not reliably
  surface a recurrence edit through last_modified, so without these
  comparisons a changed rule would never propagate to the device — that is
  the entire reason the fields are part of the condition.
  """

  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.Repo

  # The canonical single-rule object exactly as the Swift port serializes it:
  # fixed literal string keys, absent rule parts as null (nil after the JSON
  # decode). Storage must not normalize this shape in any way — the
  # RecurrenceMapper reads it back and every key must survive.
  @canonical_rule %{
    "frequency" => "weekly",
    "interval" => 2,
    "days_of_the_week" => [%{"week" => 0, "day" => "MO"}, %{"week" => 0, "day" => "FR"}],
    "days_of_the_month" => [],
    "days_of_the_year" => [],
    "weeks_of_the_year" => [],
    "months" => [],
    "set_positions" => [],
    "count" => nil,
    "until" => nil
  }

  @other_rule Map.merge(@canonical_rule, %{"frequency" => "daily", "interval" => 1})

  setup do
    :ok = Sandbox.checkout(Repo)
    :ok
  end

  # The production path (CalendarEventWorker) always sets every mirror
  # argument, so these helpers do too — a NULL bind is only for legacy seed
  # fixtures and makes a conflicting upsert go stale by design.
  defp create_event(overrides \\ %{}) do
    attrs =
      Map.merge(defaults(), overrides)

    attrs
    |> base_changeset()
    |> Ash.create()
  end

  defp upsert_event(apple_id, overrides) do
    attrs =
      defaults()
      |> Map.merge(overrides)
      |> Map.put(:apple_event_id, apple_id)

    attrs
    |> base_changeset()
    |> Ash.create()
  end

  defp defaults do
    now = DateTime.utc_now()

    %{
      source: "apple",
      title: "Classification Test #{System.unique_integer()}",
      start_date: now,
      end_date: DateTime.add(now, 3600, :second),
      last_modified: now,
      calendar_name: "Calendar",
      apple_event_id: "rec-test-#{System.unique_integer()}",
      alarms_seconds: [],
      is_all_day: false,
      recurrence_rule: nil,
      exception_dates: [],
      multi_recurrence_rule: false
    }
  end

  defp base_changeset(attrs) do
    CalendarEvent
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_argument(:new_last_modified, attrs.last_modified)
    |> Ash.Changeset.set_argument(:new_alarms_seconds, attrs.alarms_seconds)
    |> Ash.Changeset.set_argument(:new_is_all_day, attrs.is_all_day)
    |> Ash.Changeset.set_argument(:new_recurrence_rule, attrs.recurrence_rule)
    |> Ash.Changeset.set_argument(:new_exception_dates, attrs.exception_dates)
    |> Ash.Changeset.set_argument(:new_multi_recurrence_rule, attrs.multi_recurrence_rule)
    |> Ash.Changeset.for_create(:create_or_update, attrs)
  end

  describe "storage of the classification fields" do
    test "is_all_day round-trips" do
      {:ok, event} = create_event(%{is_all_day: true})
      assert event.is_all_day == true
    end

    test "recurrence_rule is stored exactly as the port serialized it" do
      {:ok, event} = create_event(%{recurrence_rule: @canonical_rule})

      assert event.recurrence_rule == @canonical_rule
      # The nil-absent parts are data, not noise: the whole point of storing
      # the canonical object verbatim is that the RecurrenceMapper can treat
      # a missing key and a null key identically.
      assert event.recurrence_rule["count"] == nil
      assert event.recurrence_rule["until"] == nil
    end

    test "no recurrence rule is stored as nil, not an empty map" do
      {:ok, event} = create_event(%{recurrence_rule: nil})
      assert event.recurrence_rule == nil
    end

    test "exception dates cast from YYYY-MM-DD strings to dates" do
      {:ok, event} = create_event(%{exception_dates: ["2026-12-25", "2027-01-01"]})

      assert event.exception_dates == [~D[2026-12-25], ~D[2027-01-01]]
    end

    test "multi_recurrence_rule round-trips" do
      {:ok, event} = create_event(%{multi_recurrence_rule: true})
      assert event.multi_recurrence_rule == true
    end
  end

  describe "upsert change detection — each field trips the condition alone" do
    # Every test in this describe block keeps last_modified IDENTICAL: the
    # stored row and the upsert carry the same value, so only the field under
    # test can make the upsert condition true. That is the re-sync contract.

    test "changed recurrence_rule updates and bumps the version" do
      {:ok, event} = create_event(%{recurrence_rule: @canonical_rule})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          recurrence_rule: @other_rule
        })

      assert updated.id == event.id
      assert updated.recurrence_rule == @other_rule
      assert updated.version == event.version + 1
    end

    test "a rule appearing on a previously plain event updates (nil != rule)" do
      {:ok, event} = create_event(%{recurrence_rule: nil})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          recurrence_rule: @canonical_rule
        })

      assert updated.id == event.id
      assert updated.recurrence_rule == @canonical_rule
      assert updated.version == event.version + 1
    end

    test "a rule removed from a repeating event updates (rule != nil)" do
      {:ok, event} = create_event(%{recurrence_rule: @canonical_rule})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          recurrence_rule: nil
        })

      assert updated.id == event.id
      assert updated.recurrence_rule == nil
      assert updated.version == event.version + 1
    end

    test "changed exception_dates updates and bumps the version" do
      {:ok, event} = create_event(%{exception_dates: []})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          exception_dates: ["2026-12-25", "2027-01-01"]
        })

      assert updated.id == event.id
      assert updated.exception_dates == [~D[2026-12-25], ~D[2027-01-01]]
      assert updated.version == event.version + 1
    end

    test "changed is_all_day updates and bumps the version" do
      {:ok, event} = create_event(%{is_all_day: false})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          is_all_day: true
        })

      assert updated.id == event.id
      assert updated.is_all_day == true
      assert updated.version == event.version + 1
    end

    test "changed multi_recurrence_rule updates and bumps the version" do
      {:ok, event} =
        create_event(%{multi_recurrence_rule: false, recurrence_rule: @canonical_rule})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          recurrence_rule: @canonical_rule,
          multi_recurrence_rule: true
        })

      assert updated.id == event.id
      assert updated.multi_recurrence_rule == true
      assert updated.version == event.version + 1
    end

    test "identical values with the same last_modified stay stale (no version bump)" do
      {:ok, event} =
        create_event(%{recurrence_rule: @canonical_rule, exception_dates: ["2026-12-25"]})

      result =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          recurrence_rule: @canonical_rule,
          exception_dates: ["2026-12-25"],
          is_all_day: false,
          multi_recurrence_rule: false
        })

      assert {:error, %Ash.Error.Invalid{}} = result

      # Nothing was written — the stored row is untouched.
      {:ok, rows} = Ash.read(CalendarEvent)
      stored = Enum.find(rows, &(&1.id == event.id))
      assert stored.version == event.version
    end
  end

  describe "regression — the extended condition keeps the old clauses honest" do
    test "alarm-only change still updates with identical classification fields" do
      {:ok, event} = create_event(%{alarms_seconds: [-900], recurrence_rule: @canonical_rule})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: event.last_modified,
          alarms_seconds: [-1800],
          recurrence_rule: @canonical_rule
        })

      assert updated.alarms_seconds == [-1800]
    end

    test "a newer last_modified still updates on its own" do
      {:ok, event} = create_event(%{recurrence_rule: @canonical_rule})

      {:ok, updated} =
        upsert_event(event.apple_event_id, %{
          last_modified: DateTime.add(event.last_modified, 60, :second),
          recurrence_rule: @canonical_rule
        })

      assert DateTime.compare(updated.last_modified, event.last_modified) == :gt
    end
  end
end

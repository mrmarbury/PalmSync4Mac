defmodule PalmSync4Mac.EventKit.SeriesExceptionsTest do
  @moduledoc """
  The series-exceptions derivation (amend 78ae68b): exception dates are
  derived fresh on every sync from the events the fetch returns, and the
  derived set REPLACES the stored set — never accumulates. Two sources:
  edited occurrences arrive as detached events (is_detached true,
  identifier `<series-id>/RID=<number>`) whose occurrence_date is the
  originally scheduled date, linked to the series by prefix ONLY when the
  prefix is the identifier of an event the same fetch returned; and
  deleted occurrences leave no trace, detected by expanding the series'
  stored rule across the fetch window and diffing against the occurrence
  dates the fetch actually returned — window-scoped only. An unlinkable
  detached event is never an exception source; it syncs standalone with
  a Logger warning naming it.

  All local-date math runs against TMTime's system-tz path with the zone
  pinned to UTC, so payload instants map to the same calendar dates on
  any host. The window below is today Dec 2 through Dec 15 inclusive
  (interval 13: 14 fetch days).
  """

  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.EventKit.SeriesExceptions
  alias PalmSync4Mac.Utils.TMTime

  @today ~D[2026-12-02]
  @interval 13
  @series_id "SER-111"

  @daily %{
    "frequency" => "daily",
    "interval" => 1,
    "days_of_the_week" => [],
    "days_of_the_month" => [],
    "days_of_the_year" => [],
    "weeks_of_the_year" => [],
    "months" => [],
    "set_positions" => [],
    "count" => nil,
    "until" => nil
  }

  setup do
    :ok = Sandbox.checkout(PalmSync4Mac.Repo)

    # The derivation resolves Mac-local dates through TMTime's system-tz
    # path (the E2 resolution); pinning the zone keeps every payload
    # instant's local date deterministic on any host.
    patch(TMTime, :system_tz, fn -> "UTC" end)

    :ok
  end

  # The fetch window: today through today + interval, inclusive — the
  # same 14 days the Swift port's predicate covers for interval 13.
  defp window_dates, do: Enum.to_list(Date.range(@today, Date.add(@today, @interval)))

  defp at_utc(%Date{} = date, hour) do
    {:ok, naive} = NaiveDateTime.new(date, Time.new!(hour, 0, 0))
    naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()
  end

  # A payload event exactly as the Swift port serializes it (string keys,
  # ISO8601 UTC instants). The e1-impl-a payload always carries
  # is_detached and occurrence_date; a stale binary omits them, which the
  # nil-safe clauses below also pin.
  defp payload(id, date, overrides \\ %{}) do
    Map.merge(
      %{
        "apple_event_id" => id,
        "title" => "Deriver Test",
        "source" => "apple",
        "last_modified" => at_utc(~D[2026-12-01], 8),
        "start_date" => at_utc(date, 10),
        "end_date" => at_utc(date, 11),
        "calendar_name" => "Calendar",
        "deleted" => false,
        "alarms_seconds" => [],
        "is_all_day" => false,
        "recurrence_rule" => @daily,
        "exception_dates" => [],
        "multi_recurrence_rule" => false,
        "is_detached" => false,
        "occurrence_date" => nil
      },
      overrides
    )
  end

  # One payload event per in-window occurrence of the series, minus the
  # given dates — the realistic shape: a fetch returns EVERY occurrence
  # the series still has inside the window.
  defp series_events(missing \\ []) do
    window_dates()
    |> Kernel.--(missing)
    |> Enum.map(&payload(@series_id, &1))
  end

  # A detached (edited) occurrence: its own event with the series'
  # identifier plus the /RID= suffix, is_detached set, and occurrence_date
  # holding the ORIGINALLY scheduled date (the slot the series no longer
  # shows). The start may sit on the same day at another time, or
  # anywhere else.
  defp detached_event(occurrence_date, overrides \\ %{}) do
    payload(
      @series_id <> "/RID=818931600",
      ~D[2026-12-06],
      Map.merge(
        %{
          "is_detached" => true,
          "occurrence_date" => at_utc(occurrence_date, 10)
        },
        overrides
      )
    )
  end

  defp seed_series_row(start_date, exception_dates) do
    {:ok, _row} =
      CalendarEvent
      |> Ash.Changeset.for_create(:create_or_update, %{
        source: "apple",
        title: "Deriver Test",
        start_date: start_date,
        end_date: DateTime.add(start_date, 3600, :second),
        last_modified: ~U[2026-11-20 08:00:00Z],
        calendar_name: "Calendar",
        apple_event_id: @series_id,
        recurrence_rule: @daily,
        exception_dates: exception_dates
      })
      |> Ash.create()

    :ok
  end

  describe "derive/3 — edited occurrences (detached events)" do
    test "a detached edit contributes its occurrence date as the series' exception" do
      # The series shows every window slot except the edited one; the
      # detached event carries the originally scheduled date.
      events = series_events([~D[2026-12-06]]) ++ [detached_event(~D[2026-12-06])]

      assert SeriesExceptions.derive(events, @interval, @today) ==
               %{@series_id => ["2026-12-06"]}
    end

    test "a detached occurrence moved away from its original date still contributes the ORIGINAL slot" do
      # occurrence_date is the originally scheduled date — Dec 5 — while
      # the edit's own start (what the standalone record shows) sits days
      # later.
      events =
        series_events([~D[2026-12-05]]) ++
          [detached_event(~D[2026-12-05], %{"start_date" => at_utc(~D[2026-12-11], 15)})]

      assert SeriesExceptions.derive(events, @interval, @today) ==
               %{@series_id => ["2026-12-05"]}
    end

    test "a detached occurrence moved from before the window still contributes its original date" do
      # The detached source is not window-scoped: the original slot sits
      # before today, but the series must still stop showing it.
      events = series_events() ++ [detached_event(~D[2026-11-20])]

      assert SeriesExceptions.derive(events, @interval, @today) ==
               %{@series_id => ["2026-11-20"]}
    end

    test "a detached event with a JSON-null occurrence_date is skipped, never an exception source" do
      events = series_events([~D[2026-12-06]]) ++ [detached_event(~D[2026-12-06])]

      events =
        Enum.map(events, fn
          %{"is_detached" => true} = det -> %{det | "occurrence_date" => nil}
          other -> other
        end)

      # Without the detached signal the slot is still absent from the
      # plain fetch, so the absence diff alone carries it.
      assert SeriesExceptions.derive(events, @interval, @today) ==
               %{@series_id => ["2026-12-06"]}
    end

    test "an unlinkable /RID= event is never an exception source and logs a warning naming it" do
      orphan =
        payload("ORPHAN-999/RID=42", ~D[2026-12-06], %{
          "is_detached" => true,
          "occurrence_date" => at_utc(~D[2026-12-06], 10)
        })

      events = series_events() ++ [orphan]

      log =
        capture_log(fn ->
          # The orphan is no series' exception source: the intact series
          # derives an empty set, and no map key ever holds the orphan.
          assert SeriesExceptions.derive(events, @interval, @today) == %{@series_id => []}
        end)

      assert log =~ "ORPHAN-999/RID=42"
    end
  end

  describe "derive/3 — deleted occurrences (the absence diff)" do
    test "a predicted-but-absent occurrence inside the window becomes an exception date" do
      assert SeriesExceptions.derive(series_events([~D[2026-12-09]]), @interval, @today) ==
               %{@series_id => ["2026-12-09"]}
    end

    test "a predicted occurrence merely outside the window is never claimed deleted" do
      # The series runs forever, so the rule predicts dates well past the
      # window end (Dec 15) — none of them may become exceptions.
      assert SeriesExceptions.derive(series_events(), @interval, @today) == %{@series_id => []}
    end

    test "deleting the earliest in-window occurrence is caught via the stored row's anchor" do
      # Dec 2 is today's occurrence and the earliest the fetch still had
      # before the user deleted it: after the delete, the earliest
      # fetched occurrence is Dec 3, so only the STORED row's earlier
      # start date can anchor the expansion that predicts Dec 2 at all.
      seed_series_row(~U[2026-11-25 10:00:00Z], [])

      assert SeriesExceptions.derive(series_events([~D[2026-12-02]]), @interval, @today) ==
               %{@series_id => ["2026-12-02"]}
    end

    test "a stale stored exception date self-heals when the occurrence is observed again" do
      # A wrong entry from one sync — a transient fetch gap — must
      # disappear on the next sync that sees the occurrence: the fetch
      # now returns every slot, so the derived set is empty and REPLACES
      # the stale stored set.
      seed_series_row(~U[2026-11-25 10:00:00Z], [~D[2026-12-06]])

      assert SeriesExceptions.derive(series_events(), @interval, @today) == %{@series_id => []}
    end
  end

  describe "derive/3 — nil-safe and drift shapes" do
    test "a multi-rule series gets no absence diff: the single stored rule is a partial series" do
      # Expanding the first rule of a two-rule series would predict
      # occurrences the second rule owns — garbage. Only the detached
      # source still applies.
      events =
        series_events([~D[2026-12-09]])
        |> Enum.map(&Map.put(&1, "multi_recurrence_rule", true))
        |> Kernel.++([detached_event(~D[2026-12-06])])

      assert SeriesExceptions.derive(events, @interval, @today) ==
               %{@series_id => ["2026-12-06"]}
    end

    test "an event with a /RID= suffix but is_detached false is its own plain identifier" do
      events =
        series_events() ++
          [payload("OTHER-222/RID=5", ~D[2026-12-06], %{"recurrence_rule" => nil})]

      # The suffixed id is never stripped for a non-detached event: it
      # is simply an event of its own, and no exception is derived for
      # anything.
      assert SeriesExceptions.derive(events, @interval, @today) == %{@series_id => []}
    end

    test "a fetch from a stale port binary (no classification keys, no detach signals) derives nothing" do
      events = [
        %{
          "apple_event_id" => "PLAIN-333",
          "title" => "Stale Binary Event",
          "source" => "apple",
          "last_modified" => at_utc(~D[2026-12-01], 8),
          "start_date" => at_utc(~D[2026-12-06], 10),
          "end_date" => at_utc(~D[2026-12-06], 11),
          "calendar_name" => "Calendar",
          "deleted" => false,
          "alarms_seconds" => []
        }
      ]

      assert SeriesExceptions.derive(events, @interval, @today) == %{}
    end

    test "a series without a rule never appears in the derived map" do
      events = Enum.map(series_events(), &Map.put(&1, "recurrence_rule", nil))

      assert SeriesExceptions.derive(events, @interval, @today) == %{}
    end
  end
end

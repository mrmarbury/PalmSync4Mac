defmodule PalmSync4Mac.EventKit.CalendarEventWorkerTest do
  @moduledoc """
  Tests for CalendarEventWorker.sync_calendar/2 alarm cleaning: raw Apple
  alarm offsets are cleaned once at the write path — positives discarded,
  defaults substituted — and the cleaned list becomes BOTH the stored
  attribute and the `new_alarms_seconds` upsert condition argument.
  """
  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.EventKit.CalendarEventWorker
  alias PalmSync4Mac.EventKit.PortHandler
  alias PalmSync4Mac.Repo

  setup do
    :ok = Sandbox.checkout(Repo)

    # Set the default-substitution config explicitly (restoring the prior
    # value afterwards) instead of relying implicitly on config/config.exs —
    # mirrors how datebook_appointment_test.exs manages :pick_alarm.
    prior_default = Application.get_env(:palm_sync_4_mac, :default_alarm_seconds)
    Application.put_env(:palm_sync_4_mac, :default_alarm_seconds, 600)

    on_exit(fn ->
      Application.put_env(:palm_sync_4_mac, :default_alarm_seconds, prior_default)
    end)

    # The worker sends itself :auto_sync from init/1. The real PortHandler is
    # not running in MIX_ENV=test (start_event_kit_sup: false), so patch
    # get_events/2 with an empty event list BEFORE start_link — init's sync is
    # then deterministically harmless — and drain it with :sys.get_state/1 so
    # every test starts from a quiet worker.
    patch(PortHandler, :get_events, fn _interval, _calendar -> {:ok, %{"events" => []}} end)

    pid =
      start_supervised!(%{
        id: CalendarEventWorker,
        start: {CalendarEventWorker, :start_link, [[], 13]}
      })

    :ok = Sandbox.allow(Repo, self(), pid)
    :sys.get_state(pid)

    {:ok, pid: pid}
  end

  # Fixture shaped like the real Swift port payload (ISO8601 date strings,
  # string keys). `source` is added by PortHandler.normalize_response_data/1.
  defp event_fixture(apple_event_id, alarms_seconds) do
    now = DateTime.utc_now()

    %{
      "apple_event_id" => apple_event_id,
      "title" => "Worker Test Event",
      "source" => "apple",
      "last_modified" => DateTime.to_iso8601(now),
      "start_date" => DateTime.to_iso8601(now),
      "end_date" => DateTime.to_iso8601(DateTime.add(now, 3600, :second)),
      "calendar_name" => "Calendar",
      "deleted" => false,
      "alarms_seconds" => alarms_seconds
    }
  end

  # The canonical single-rule object exactly as the Swift port serializes
  # it (fixed literal string keys, null for absent parts). See
  # calendar_event_recurrence_test.exs for the storage-side twin.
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

  # Full classification payload as the current Swift port binary sends it —
  # including the "calendar_timezone" key the port still emits but no
  # resource attribute exists for (engineer decision: macOS EventKit has no
  # calendar-timezone API, so the field was removed from the contract). The
  # worker must let that key pass through harmlessly; ingestion still
  # succeeds. Every key can be overridden for the per-test scenarios.
  defp classification_event_fixture(apple_event_id, overrides \\ %{}) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        "apple_event_id" => apple_event_id,
        "title" => "Classification Worker Test",
        "source" => "apple",
        "last_modified" => DateTime.to_iso8601(now),
        "start_date" => DateTime.to_iso8601(now),
        "end_date" => DateTime.to_iso8601(DateTime.add(now, 3600, :second)),
        "calendar_name" => "Calendar",
        "deleted" => false,
        "alarms_seconds" => [],
        "is_all_day" => true,
        "recurrence_rule" => @canonical_rule,
        "exception_dates" => ["2026-12-25", "2027-01-01"],
        "multi_recurrence_rule" => false,
        "calendar_timezone" => "America/New_York"
      },
      overrides
    )
  end

  defp unique_apple_id(prefix), do: "worker-test-#{prefix}-#{System.unique_integer()}"

  defp sync_once(pid, events) do
    patch(PortHandler, :get_events, fn _interval, _calendar -> {:ok, %{"events" => events}} end)
    send(pid, :auto_sync)
    # Barrier: the :sys.get_state system message is queued after :auto_sync, so
    # it is only answered once the whole sync (writes included) has completed.
    :sys.get_state(pid)
    :ok
  end

  defp fetch_event(apple_event_id) do
    {:ok, rows} = Ash.read(CalendarEvent)
    Enum.find(rows, &(&1.apple_event_id == apple_event_id))
  end

  # The pinned derivation window and the series identifier used by the
  # classification-ingestion describe, the derivation describe below, and
  # the fixtures at the end of this file. Attributes must precede their
  # first use in the module body, so they sit above every describe.
  @derive_today ~D[2026-12-02]
  @series_id "SER-222"

  describe "sync_calendar/2 alarm cleaning" do
    # A mixed offset list exercises the whole cleaning path at once:
    # positives are discarded, the cleaned list is stored, and the very
    # same list is used as the new_alarms_seconds upsert argument — a
    # re-sync of the unchanged event must therefore be rejected as
    # stale, not silently updated.
    test "mixed offsets keep only the valid ones in both attrs and upsert arg", %{pid: pid} do
      apple_id = unique_apple_id("mixed")
      event = event_fixture(apple_id, [-600, 300])

      sync_once(pid, [event])

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.alarms_seconds == [-600]

      log =
        capture_log(fn -> sync_once(pid, [event]) end)

      assert log =~ "Failed to create or update calendar event"
      assert fetch_event(apple_id).alarms_seconds == [-600]
    end

    # A missing "alarms_seconds" key means "no alarm": stored as [] and NO
    # default is inserted — nil-to-[] handling is the worker's job, since
    # an absent key carries no "the user wanted an alarm" signal.
    test "missing alarms_seconds key stores [] without inserting a default", %{pid: pid} do
      apple_id = unique_apple_id("missing")
      event = event_fixture(apple_id, nil) |> Map.drop(["alarms_seconds"])

      sync_once(pid, [event])

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.alarms_seconds == []
    end

    # An explicitly empty alarm list is a positive "user has no alarm"
    # statement, so no default may be smuggled in.
    test "explicit empty alarm list stays [] with no default", %{pid: pid} do
      apple_id = unique_apple_id("empty")
      sync_once(pid, [event_fixture(apple_id, [])])

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.alarms_seconds == []
    end

    # The user did set alarms, they were just all unrepresentable
    # (positive); exactly the configured default is stored so the event
    # keeps having an alarm.
    test "all-positive offsets substitute the default alarm", %{pid: pid} do
      apple_id = unique_apple_id("all-positive")
      sync_once(pid, [event_fixture(apple_id, [300, 600])])

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.alarms_seconds == [-600]
    end

    # Valid (non-positive) offsets need no processing at all: stored
    # as-is in original order, no default inserted.
    test "valid-only offsets are stored unchanged with no default", %{pid: pid} do
      apple_id = unique_apple_id("valid-only")
      sync_once(pid, [event_fixture(apple_id, [-3600, -60])])

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.alarms_seconds == [-3600, -60]
    end

    # Offset 0 is valid user intent ("alarm at event start"): kept —
    # only positives are discarded.
    test "zero offset is a valid alarm and is kept", %{pid: pid} do
      apple_id = unique_apple_id("zero")
      sync_once(pid, [event_fixture(apple_id, [0, 300])])

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.alarms_seconds == [0]
    end

    # The Swift port normally delivers a list of integers here, but a
    # stale port binary or protocol drift could deliver anything else. A
    # malformed payload must degrade to "no alarms" plus a debug note and
    # never crash the worker — a crash would abort the sync of every
    # remaining calendar and repeat on the next autosync tick.
    test "a non-list alarms_seconds payload stores [] without crashing the worker", %{pid: pid} do
      binary_id = unique_apple_id("non-list-binary")
      map_id = unique_apple_id("non-list-map")
      good_id = unique_apple_id("non-list-after")

      log =
        capture_log([level: :debug], fn ->
          sync_once(pid, [
            event_fixture(binary_id, "stale binary"),
            event_fixture(map_id, %{"drifted" => true}),
            event_fixture(good_id, [-600])
          ])
        end)

      # Both malformed events are still upserted — with no alarms.
      assert fetch_event(binary_id).alarms_seconds == []
      assert fetch_event(map_id).alarms_seconds == []

      # The loop continued past the bad payloads and the worker survived.
      assert fetch_event(good_id).alarms_seconds == [-600]
      assert log =~ "is not a list"
      assert log =~ ~s(got "stale binary")
      assert log =~ ~s(got %{"drifted" => true})
      assert Process.alive?(pid)
    end
  end

  describe "sync_calendar/2 cleaning log level" do
    # Discarding offsets and substituting defaults are routine data
    # bookkeeping, not sync progress: the messages must be visible at
    # :debug level...
    test "discard and substitution messages appear at debug level", %{pid: pid} do
      mixed_id = unique_apple_id("log-mixed")
      positive_id = unique_apple_id("log-positive")

      log =
        capture_log([level: :debug], fn ->
          sync_once(pid, [event_fixture(mixed_id, [-600, 300])])
          sync_once(pid, [event_fixture(positive_id, [300, 600])])
        end)

      assert log =~ "Discarded 1 positive alarm offset(s)"
      assert log =~ "Discarded 2 positive alarm offset(s)"
      assert log =~ "All alarm offsets positive"
      assert log =~ "substituted default alarm"
    end

    # ...and never at :info or above (an :info capture sees the sync
    # happen but no alarm cleaning messages).
    test "cleaning messages do not appear at info level", %{pid: pid} do
      positive_id = unique_apple_id("log-info")

      log =
        capture_log([level: :info], fn ->
          sync_once(pid, [event_fixture(positive_id, [300, 600])])
        end)

      # Sanity: the sync itself ran and was captured at :info.
      assert log =~ "Autosyncing Calendars"

      refute log =~ "positive alarm offset"
      refute log =~ "substituted default alarm"
    end
  end

  describe "sync_calendar/2 stale upsert rescue" do
    # Unchanged events (same last_modified + same cleaned alarms
    # re-synced) are rejected by the upsert condition and rescued by the
    # existing warning branch; that rescue must survive the cleaning
    # change unchanged.
    test "stale re-sync is rescued with the existing warning, row intact", %{pid: pid} do
      apple_id = unique_apple_id("stale")
      event = event_fixture(apple_id, [-600])

      sync_once(pid, [event])
      assert fetch_event(apple_id).alarms_seconds == [-600]

      log =
        capture_log(fn -> sync_once(pid, [event]) end)

      assert log =~ "Failed to create or update calendar event"

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.alarms_seconds == [-600]
      assert Process.alive?(pid)
    end
  end

  describe "sync_calendar/2 classification payload ingestion" do
    # The full current port payload, "calendar_timezone" key included. The
    # four classification keys must land in the stored attributes AND in
    # the new_* upsert mirror arguments — the stale re-sync below proves
    # the mirrors carry the same cleaned values the attributes got.
    #
    # The series-exceptions amendment changed what a rule-carrying event
    # stores: exception_dates on the wire are always empty on real macOS
    # (no EXDATE surface), and the DERIVED set replaces whatever the wire
    # carried — so this test pins the replacement with a pinned window.
    test "stores all four classification fields, the derived set replacing the wire's exception dates",
         %{pid: pid} do
      apple_id = unique_apple_id("full-payload")

      patch(PalmSync4Mac.EventKit.SeriesExceptions, :local_today, fn -> @derive_today end)
      patch(PalmSync4Mac.Utils.TMTime, :system_tz, fn -> "UTC" end)

      # One occurrence of the series inside the pinned window (Dec 2, a
      # Wednesday); the canonical MO/FR rule anchored there predicts
      # Dec 4 and Dec 14 inside the window — both absent from the fetch.
      sync_once(pid, [
        classification_event_fixture(apple_id, %{
          "start_date" => "2026-12-02T10:00:00Z",
          "end_date" => "2026-12-02T11:00:00Z",
          "exception_dates" => ["2026-12-25", "2027-01-01"]
        })
      ])

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.is_all_day == true
      assert row.recurrence_rule == @canonical_rule

      # The derived set REPLACES the wire's dates for a series — never
      # merges with them.
      assert row.exception_dates == [~D[2026-12-04], ~D[2026-12-14]]
      assert row.multi_recurrence_rule == false
    end

    test "an identical re-sync goes stale (cleaned values reached the mirror args)", %{pid: pid} do
      apple_id = unique_apple_id("rec-stale")
      fixed = DateTime.to_iso8601(~U[2026-12-01 12:00:00Z])
      event = classification_event_fixture(apple_id, %{"last_modified" => fixed})

      sync_once(pid, [event])
      refute is_nil(fetch_event(apple_id))

      log =
        capture_log(fn -> sync_once(pid, [event]) end)

      assert log =~ "Failed to create or update calendar event"
      assert Process.alive?(pid)
    end

    test "a changed recurrence rule re-syncs without a last_modified bump", %{pid: pid} do
      apple_id = unique_apple_id("rec-change")
      fixed = DateTime.to_iso8601(~U[2026-12-01 12:00:00Z])

      sync_once(pid, [classification_event_fixture(apple_id, %{"last_modified" => fixed})])
      first = fetch_event(apple_id)
      refute is_nil(first)

      changed_rule = Map.merge(@canonical_rule, %{"frequency" => "daily", "interval" => 1})

      sync_once(
        pid,
        [
          classification_event_fixture(apple_id, %{
            "last_modified" => fixed,
            "recurrence_rule" => changed_rule
          })
        ]
      )

      updated = fetch_event(apple_id)
      assert updated.recurrence_rule == changed_rule
      assert updated.version > first.version
    end
  end

  describe "sync_calendar/2 classification cleaning (drifted or stale port payloads)" do
    # The Swift port normally sends a boolean, a rule object or null, a
    # list of YYYY-MM-DD strings, and a boolean. Protocol drift or a stale
    # port binary could deliver anything else: each malformed shape must
    # degrade to its safe default with a debug note and never crash the
    # worker — a crash would abort the sync of every remaining calendar
    # and repeat on the next autosync tick.
    test "a non-boolean is_all_day stores false with a debug note", %{pid: pid} do
      apple_id = unique_apple_id("bad-allday")

      log =
        capture_log([level: :debug], fn ->
          sync_once(pid, [classification_event_fixture(apple_id, %{"is_all_day" => "yes"})])
        end)

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.is_all_day == false
      assert log =~ "is_all_day"
      assert log =~ ~s(got "yes")
    end

    test "a non-map recurrence_rule stores nil with a debug note", %{pid: pid} do
      apple_id = unique_apple_id("bad-rule")

      log =
        capture_log([level: :debug], fn ->
          sync_once(
            pid,
            [
              classification_event_fixture(apple_id, %{
                "recurrence_rule" => "FREQ=WEEKLY;BYDAY=MO"
              })
            ]
          )
        end)

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.recurrence_rule == nil
      assert log =~ "recurrence_rule"
      assert log =~ ~s(got "FREQ=WEEKLY;BYDAY=MO")
    end

    # The rule is stripped because the subject here is the cleaner's
    # non-list rescue: a rule-carrying event would have its whole
    # exception_dates replaced by the DERIVED set (the series-exceptions
    # law), and the cleaner's output would never reach the row. Rule-less
    # events are the ones whose cleaned value is stored verbatim.
    test "a non-list exception_dates stores [] with a debug note", %{pid: pid} do
      apple_id = unique_apple_id("bad-exceptions")

      log =
        capture_log([level: :debug], fn ->
          sync_once(pid, [
            classification_event_fixture(apple_id, %{
              "recurrence_rule" => nil,
              "exception_dates" => "2026-12-25"
            })
          ])
        end)

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.exception_dates == []
      assert log =~ "exception_dates"
      assert log =~ ~s(got "2026-12-25")
    end

    test "a non-boolean multi_recurrence_rule stores false with a debug note", %{pid: pid} do
      apple_id = unique_apple_id("bad-multi")

      log =
        capture_log([level: :debug], fn ->
          sync_once(pid, [
            classification_event_fixture(apple_id, %{"multi_recurrence_rule" => "true"})
          ])
        end)

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.multi_recurrence_rule == false
      assert log =~ "multi_recurrence_rule"
      assert log =~ ~s(got "true")
    end

    # One malformed event must not stop the loop: the good event behind it
    # still syncs in the same pass, and the worker process survives.
    test "malformed shapes degrade and the loop continues past them", %{pid: pid} do
      bad_allday = unique_apple_id("batch-allday")
      bad_rule = unique_apple_id("batch-rule")
      good = unique_apple_id("batch-good")

      sync_once(pid, [
        classification_event_fixture(bad_allday, %{"is_all_day" => 1}),
        classification_event_fixture(bad_rule, %{"recurrence_rule" => [:not, :a, :map]}),
        classification_event_fixture(good)
      ])

      assert fetch_event(bad_allday).is_all_day == false
      assert fetch_event(bad_rule).recurrence_rule == nil
      assert fetch_event(good).is_all_day == true
      assert Process.alive?(pid)
    end

    # A port binary older than the classification payload has none of the
    # four keys: nil already means the safe default for every one of them,
    # so the event stores the defaults with no debug noise at all.
    test "missing classification keys store defaults silently (old port binary)", %{pid: pid} do
      apple_id = unique_apple_id("legacy")
      legacy = event_fixture(apple_id, []) |> Map.drop(["alarms_seconds"])

      log =
        capture_log([level: :debug], fn -> sync_once(pid, [legacy]) end)

      row = fetch_event(apple_id)
      refute is_nil(row)
      assert row.is_all_day == false
      assert row.recurrence_rule == nil
      assert row.exception_dates == []
      assert row.multi_recurrence_rule == false

      # The field names can't be grepped here — the SQL debug logging of the
      # INSERT itself contains every column name — so the cleaner's
      # distinctive message tails prove silence instead.
      refute log =~ "is not a boolean"
      refute log =~ "is not a rule object"
      refute log =~ "storing no exception dates"
    end

    # A list of dates with one unparseable string is not a SHAPE problem the
    # cleaner can fix — it is a cast failure at the attribute. The existing
    # rescue branch handles it: the worker survives, the event is skipped
    # this round (no row), and the next sync retries it. The rule is
    # stripped for the same reason as the non-list test above: a series
    # would have its exception_dates REPLACED by the derived set, and the
    # garbage list would never reach the cast this test exercises.
    test "an unparseable date string inside exception_dates is rescued without a crash", %{
      pid: pid
    } do
      apple_id = unique_apple_id("bad-date")
      good = unique_apple_id("after-bad-date")

      log =
        capture_log(fn ->
          sync_once(pid, [
            classification_event_fixture(apple_id, %{
              "recurrence_rule" => nil,
              "exception_dates" => ["2026-13-45"]
            }),
            classification_event_fixture(good)
          ])
        end)

      assert is_nil(fetch_event(apple_id))
      refute is_nil(fetch_event(good))
      assert log =~ "Failed to create or update calendar event"
      assert Process.alive?(pid)
    end
  end

  describe "sync_calendar/2 — series exception derivation (amend 78ae68b)" do
    # The derivation law is window-scoped and fresh on every sync, so the
    # tests pin the window's today (patching the deriver's clock read) and
    # the system timezone — the payload instants' Mac-local dates are
    # then deterministic on any host. Window below: Dec 2 through Dec 15
    # (interval 13 = 14 fetch days), matching the worker's start_link
    # interval from the shared setup.
    setup do
      patch(PalmSync4Mac.EventKit.SeriesExceptions, :local_today, fn -> @derive_today end)
      patch(PalmSync4Mac.Utils.TMTime, :system_tz, fn -> "UTC" end)
      :ok
    end

    test "a detached edit lands as the series' exception date and as its own standalone row",
         %{pid: pid} do
      detached_id = @series_id <> "/RID=818931600"

      detached =
        series_payload(~D[2026-12-06], %{
          "apple_event_id" => detached_id,
          "title" => "Series Test (edited)",
          "is_detached" => true,
          "occurrence_date" => at_utc(~D[2026-12-06], 10)
        })

      sync_once(pid, series_fetch([~D[2026-12-06]]) ++ [detached])

      # The series row gained the originally scheduled slot as its
      # exception date — the series no longer shows the original slot.
      row = fetch_event(@series_id)
      refute is_nil(row)
      assert row.exception_dates == [~D[2026-12-06]]

      # The detached edit is its own record: its own row under its own
      # verbatim apple_event_id, standalone, with no exception dates.
      edit = fetch_event(detached_id)
      refute is_nil(edit)
      assert edit.title == "Series Test (edited)"
      assert edit.exception_dates == []
    end

    test "a deleted occurrence (absent from the fetch) lands as the series' exception date",
         %{pid: pid} do
      sync_once(pid, series_fetch([~D[2026-12-09]]))

      row = fetch_event(@series_id)
      refute is_nil(row)
      assert row.exception_dates == [~D[2026-12-09]]
    end

    test "an intact series derives an empty set: beyond-window predictions are never claimed",
         %{pid: pid} do
      sync_once(pid, series_fetch())

      row = fetch_event(@series_id)
      refute is_nil(row)
      assert row.exception_dates == []
    end

    test "a stale derived exception self-heals when the fetch observes the occurrence again",
         %{pid: pid} do
      sync_once(pid, series_fetch([~D[2026-12-06]]))

      row = fetch_event(@series_id)
      assert row.exception_dates == [~D[2026-12-06]]
      first_version = row.version

      # The transient gap is gone: the occurrence is back in the fetch,
      # and the derived set REPLACES the stored set — never accumulates.
      sync_once(pid, series_fetch())

      row = fetch_event(@series_id)
      assert row.exception_dates == []
      assert row.version > first_version
    end

    test "an unlinkable /RID= event syncs standalone with a warning and no exception anywhere",
         %{pid: pid} do
      orphan_id = "ORPHAN-333/RID=42"

      orphan =
        series_payload(~D[2026-12-06], %{
          "apple_event_id" => orphan_id,
          "is_detached" => true,
          "occurrence_date" => at_utc(~D[2026-12-06], 10)
        })

      log =
        capture_log(fn ->
          sync_once(pid, series_fetch() ++ [orphan])
        end)

      # Standalone: its own row, intact series, warning naming the event.
      refute is_nil(fetch_event(orphan_id))
      assert fetch_event(@series_id).exception_dates == []
      assert fetch_event(orphan_id).exception_dates == []
      assert log =~ orphan_id

      {:ok, rows} = Ash.read(CalendarEvent)
      assert Enum.all?(rows, &(&1.exception_dates == []))
    end
  end

  # --- Fixtures for the series exception derivation describe above ---

  @derive_interval 13

  @daily_rule %{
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

  defp at_utc(%Date{} = date, hour) do
    {:ok, naive} = NaiveDateTime.new(date, Time.new!(hour, 0, 0))
    naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()
  end

  defp window_dates,
    do: Enum.to_list(Date.range(@derive_today, Date.add(@derive_today, @derive_interval)))

  # A port payload for one occurrence of the series, with the e1-impl-a
  # fields the derivation reads (is_detached, occurrence_date) always
  # present like the current port binary sends them.
  defp series_payload(date, overrides \\ %{}) do
    Map.merge(
      %{
        "apple_event_id" => @series_id,
        "title" => "Series Test",
        "source" => "apple",
        "last_modified" => at_utc(~D[2026-12-01], 8),
        "start_date" => at_utc(date, 10),
        "end_date" => at_utc(date, 11),
        "calendar_name" => "Calendar",
        "deleted" => false,
        "alarms_seconds" => [],
        "is_all_day" => false,
        "recurrence_rule" => @daily_rule,
        "exception_dates" => [],
        "multi_recurrence_rule" => false,
        "is_detached" => false,
        "occurrence_date" => nil
      },
      overrides
    )
  end

  # Every in-window occurrence the series still has, minus the given
  # dates — the realistic fetch shape.
  defp series_fetch(missing \\ []),
    do: window_dates() |> Kernel.--(missing) |> Enum.map(&series_payload/1)
end

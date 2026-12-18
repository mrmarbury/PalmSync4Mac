defmodule PalmSync4Mac.Pilot.SyncWorker.AppointmentWorkerTest do
  @moduledoc """
  Tests for AppointmentWorker.sync_to_palm — the per-device sync logic that
  uses the EkCalendarDatebookSyncStatus join table to track which events have
  been synced to each Palm device.
  """
  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias PalmSync4Mac.Comms.Pidlp.CategorySlot
  alias PalmSync4Mac.Comms.Pidlp.PilotSysInfo
  alias PalmSync4Mac.Comms.Pidlp.TM
  alias PalmSync4Mac.Entity.Device.PalmUser
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.Entity.SyncStatus.EkCalendarDatebookSyncStatus
  alias PalmSync4Mac.Pilot.SyncWorker.AppointmentWorker

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(PalmSync4Mac.Repo)

    {:ok, palm_user} =
      PalmUser
      |> Ash.Changeset.for_create(:create_or_update, %{
        username: "test_user_#{System.unique_integer()}",
        password_length: 0,
        user_id: System.unique_integer(),
        viewer_id: 0,
        last_sync_pc: 0,
        last_sync_date: DateTime.utc_now() |> DateTime.to_unix()
      })
      |> Ash.create()

    {:ok, calendar_event} =
      CalendarEvent
      |> Ash.Changeset.for_create(:create_or_update, %{
        source: "apple",
        title: "Test Event #{System.unique_integer()}",
        start_date: DateTime.utc_now(),
        end_date: DateTime.add(DateTime.utc_now(), 3600, :second),
        last_modified: DateTime.utc_now(),
        calendar_name: "Calendar",
        apple_event_id: "test-apple-id-#{System.unique_integer()}"
      })
      |> Ash.create()

    {:ok, pid} = AppointmentWorker.start_link(%AppointmentWorker{client_sd: 42})
    Ecto.Adapters.SQL.Sandbox.allow(PalmSync4Mac.Repo, self(), pid)

    # Baseline device surface for the per-sync reads this task wires in:
    # no stored day frame (the fixture events are timed, so the R2 gate
    # never fires for them) and a clean category block — slot 0 "Unfiled"
    # by device convention, the other 15 slots free — so the fixture
    # events' "Calendar" name creates into the first free slot. Tests
    # that care about a specific frame or list patch their own.
    patch(PalmSync4Mac.Comms.Pidlp, :read_datebook_prefs, fn _sd -> {:missing, 42} end)

    patch(PalmSync4Mac.Comms.Pidlp, :read_app_info, fn _sd, _db ->
      {:ok, _sd, empty_device_slots(), 3}
    end)

    patch(PalmSync4Mac.Comms.Pidlp, :write_app_info, fn _sd, _db, _slots, _last_unique_id ->
      {:ok, 42, 0}
    end)

    on_exit(fn ->
      try do
        case Process.whereis(AppointmentWorker) do
          nil -> :ok
          pid -> GenServer.stop(pid, :normal, 5000)
        end
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, palm_user: palm_user, calendar_event: calendar_event}
  end

  # A clean 16-slot category block: slot 0 is "Unfiled" with its fixed ID 0
  # (device convention), every other slot empty. last_unique_id 3 is what
  # a real device that has seen a few categories reports.
  defp empty_device_slots do
    [%CategorySlot{name: "Unfiled", id: 0, renamed: false}] ++
      List.duplicate(%CategorySlot{name: "", id: 0, renamed: false}, 15)
  end

  # A device list holding the given names in slots 1..n (slot 0 stays
  # Unfiled). IDs run 1..n so a fixture name can be matched to a known id.
  defp device_slots_with(names) do
    named =
      names
      |> Enum.with_index(1)
      |> Enum.map(fn {name, id} -> %CategorySlot{name: name, id: id, renamed: false} end)

    named ++ List.duplicate(%CategorySlot{name: "", id: 0, renamed: false}, 15 - length(named))
  end

  # A device list with every slot taken: the no-free-slot fallback case.
  defp full_device_slots do
    names = ["Unfiled" | Enum.map(1..15, &"Filled #{&1}")]

    Enum.with_index(names, 0)
    |> Enum.map(fn {name, id} -> %CategorySlot{name: name, id: id, renamed: false} end)
  end

  describe "list_unsynced_for_device/1" do
    test "returns events with no join row (new events)", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      {:ok, results} = AppointmentWorker.list_unsynced_for_device(palm_user.id)
      event_ids = Enum.map(results, fn {event, _rec_id} -> event.id end)
      assert calendar_event.id in event_ids
    end

    test "warns when the device has zero join rows but still returns all events", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      # Zero join rows means every event comes back unsynced with rec_id=0:
      # correct right after onboarding (full clean push) but also the visible
      # symptom of lost sync status. The warning is warn-only — the results
      # are identical either way, so only the log distinguishes the cases.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, results} = AppointmentWorker.list_unsynced_for_device(palm_user.id)
          event_ids = Enum.map(results, fn {event, _rec_id} -> event.id end)
          assert calendar_event.id in event_ids
        end)

      assert log =~ "has no ek_calendar_datebook_sync_status rows"
      assert log =~ "Expected on first sync after onboarding"
      assert log =~ "sync status data may have been lost"

      # Once the device carries at least one join row, the amplifier stays
      # quiet — the warning fires only in the genuinely ambiguous case.
      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: palm_user.id,
        calendar_event_id: calendar_event.id,
        rec_id: 5,
        last_synced_version: calendar_event.version,
        last_sync_success: true
      })
      |> Ash.create()

      quiet =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _results} = AppointmentWorker.list_unsynced_for_device(palm_user.id)
        end)

      refute quiet =~ "has no ek_calendar_datebook_sync_status rows"
    end

    test "returns events with join row rec_id=0 after failed sync attempt", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: palm_user.id,
        calendar_event_id: calendar_event.id,
        rec_id: 0,
        last_synced_version: 1,
        last_sync_success: false
      })
      |> Ash.create()

      {:ok, results} = AppointmentWorker.list_unsynced_for_device(palm_user.id)
      event_ids = Enum.map(results, fn {event, _rec_id} -> event.id end)
      assert calendar_event.id in event_ids
    end

    test "returns events when version > last_synced_version (event updated)", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: palm_user.id,
        calendar_event_id: calendar_event.id,
        rec_id: 5,
        last_synced_version: -1,
        last_sync_success: true
      })
      |> Ash.create()

      assert calendar_event.version > -1

      {:ok, results} = AppointmentWorker.list_unsynced_for_device(palm_user.id)
      event_ids = Enum.map(results, fn {event, _rec_id} -> event.id end)
      assert calendar_event.id in event_ids
    end

    test "excludes events already synced with matching version", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: palm_user.id,
        calendar_event_id: calendar_event.id,
        rec_id: 5,
        last_synced_version: calendar_event.version,
        last_sync_success: true
      })
      |> Ash.create()

      {:ok, results} = AppointmentWorker.list_unsynced_for_device(palm_user.id)
      event_ids = Enum.map(results, fn {event, _rec_id} -> event.id end)
      refute calendar_event.id in event_ids
    end

    test "does not return events from a different palm_user_id", %{
      calendar_event: calendar_event
    } do
      {:ok, other_user} =
        PalmUser
        |> Ash.Changeset.for_create(:create_or_update, %{
          username: "other_user_#{System.unique_integer()}",
          password_length: 0,
          user_id: System.unique_integer(),
          viewer_id: 0,
          last_sync_pc: 0,
          last_sync_date: DateTime.utc_now() |> DateTime.to_unix()
        })
        |> Ash.create()

      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: other_user.id,
        calendar_event_id: calendar_event.id,
        rec_id: 5,
        last_synced_version: calendar_event.version,
        last_sync_success: true
      })
      |> Ash.create()

      {:ok, results} = AppointmentWorker.list_unsynced_for_device(other_user.id)
      event_ids = Enum.map(results, fn {event, _rec_id} -> event.id end)
      refute calendar_event.id in event_ids
    end
  end

  describe "sync_to_palm/2 — join row creation" do
    test "creates join row with rec_id on success", %{palm_user: palm_user} do
      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      result = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})
      assert result == {:ok, %{warnings: [], failed: []}}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      synced = Enum.find(rows, &(&1.palm_user_id == palm_user.id))
      assert synced.rec_id == 42
      assert synced.last_sync_success == true
    end

    test "creates join row with rec_id=0 on NIF write failure", %{palm_user: palm_user} do
      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        {:error, 42, -1, "write failed"}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      result = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})
      assert result == {:ok, %{warnings: [], failed: []}}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      failed = Enum.find(rows, &(&1.palm_user_id == palm_user.id))
      assert failed.rec_id == 0
      assert failed.last_sync_success == false
    end

    test "creates failed join rows for ALL pending events when open_db fails", %{
      palm_user: palm_user
    } do
      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:error, 42, -1, "db open failed"}
      end)

      # A DatebookDB open failure (old device) fails every pending join row
      # but does not stop the worker with a named error — the
      # :calendar_db_unavailable law belongs to the CalendarDB path only,
      # where the database's absence has a known operator remediation.
      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      failed = Enum.find(rows, &(&1.palm_user_id == palm_user.id))
      assert failed.rec_id == 0
      assert failed.last_sync_success == false
    end

    test "a converter :unsupported_recurrence_rule creates a failed join row, the writeable events still sync",
         %{
           palm_user: palm_user,
           calendar_event: calendar_event
         } do
      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      # A multi-rule event: the converter stops it with the named error
      # (amended branch 1.2 — a second recurrence rule has no device
      # representation), the worker records the failure in the join row
      # (rec_id 0, retried next sync), and the plain fixture event in the
      # same batch still writes and gets its rec_id.
      {:ok, multi_rule_event} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Multi Rule #{System.unique_integer()}",
          start_date: DateTime.utc_now(),
          end_date: DateTime.add(DateTime.utc_now(), 3600, :second),
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "multi-rule-#{System.unique_integer()}",
          recurrence_rule: %{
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
          },
          multi_recurrence_rule: true
        })
        |> Ash.create()

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)

      failed =
        Enum.find(rows, &(&1.calendar_event_id == multi_rule_event.id))

      assert failed.rec_id == 0
      assert failed.last_sync_success == false

      written = Enum.find(rows, &(&1.calendar_event_id == calendar_event.id))
      assert written.rec_id == 42
      assert written.last_sync_success == true
    end

    test "returns an empty summary when no unsynced events exist", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: palm_user.id,
        calendar_event_id: calendar_event.id,
        rec_id: 5,
        last_synced_version: calendar_event.version,
        last_sync_success: true
      })
      |> Ash.create()

      result = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})
      assert result == {:ok, %{warnings: [], failed: []}}
    end

    # Gate D-2 is no longer plumbing: the rom_version now routes the whole
    # write path. A 5.2+ device opens CalendarDB-PDat and writes through
    # the CalendarDB record NIF — the Datebook path must never run.
    test "a 5.2+ rom_version opens CalendarDB-PDat and writes the calendar path", %{
      palm_user: palm_user
    } do
      test_pid = self()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, name ->
        send(test_pid, {:open_db, name})
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_calendar_record, fn _sd, _db, _apt ->
        send(test_pid, :calendar_write)
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        send(test_pid, :datebook_write)
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      sys_info = %PilotSysInfo{rom_version: 0x05040000, prod_id: "Palm TX"}

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, sys_info)

      assert_received {:open_db, "CalendarDB-PDat"}
      assert_received :calendar_write
      refute_received :datebook_write

      # The written record landed with the device-assigned rec_id.
      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      written = Enum.find(rows, &(&1.calendar_event_id != nil && &1.rec_id == 42))
      assert written.last_sync_success == true
    end
  end

  describe "list_unsynced_for_device/1 — the sync window" do
    test "an event whose end date is in the past is excluded from the push list", %{
      palm_user: palm_user
    } do
      {:ok, past_event} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Already Over #{System.unique_integer()}",
          start_date: DateTime.add(DateTime.utc_now(), -7_200, :second),
          end_date: DateTime.add(DateTime.utc_now(), -3_600, :second),
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "past-#{System.unique_integer()}"
        })
        |> Ash.create()

      assert {:ok, unsynced} = AppointmentWorker.list_unsynced_for_device(palm_user.id)

      assert Enum.find(unsynced, fn {event, _rec_id} -> event.id == past_event.id end) == nil
    end

    test "an event excluded by the window gets no join row — it never reaches the write path", %{
      palm_user: palm_user
    } do
      {:ok, past_event} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Already Over #{System.unique_integer()}",
          start_date: DateTime.add(DateTime.utc_now(), -7_200, :second),
          end_date: DateTime.add(DateTime.utc_now(), -3_600, :second),
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "past-#{System.unique_integer()}"
        })
        |> Ash.create()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # Exclusion is not an error and not a failure: the window exists to
      # keep the number of device records small, so the excluded event
      # simply leaves no trace in the join table.
      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == past_event.id)) == nil
    end

    # The canonical rule object exactly as the Swift port serializes it,
    # local to this describe because the amended window tests are the
    # only consumers here.
    defp rule(overrides \\ %{}) do
      Map.merge(
        %{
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
        },
        overrides
      )
    end

    defp create_series_event(id, recurrence_rule, start_date, end_date) do
      CalendarEvent
      |> Ash.Changeset.for_create(:create_or_update, %{
        source: "apple",
        title: "Series #{id}",
        start_date: start_date,
        end_date: end_date,
        last_modified: DateTime.utc_now(),
        calendar_name: "Calendar",
        apple_event_id: "window-#{id}",
        recurrence_rule: recurrence_rule
      })
      |> Ash.create()
    end

    # The amended window law (VERIFY ruling 2, 2026-12-18): a push
    # candidate that carries a recurrence rule windows on the RULE's
    # repeat end, not the stored end instant — the stored instant of a
    # series row comes from one fetched occurrence, and once it passes
    # the old window excluded the series permanently, so occurrence
    # deletes and rule edits never re-wrote the device record.
    test "a rule-carrying event whose stored end instant is past stays in the window when the rule has no end",
         %{palm_user: palm_user} do
      {:ok, series} =
        create_series_event(
          "forever",
          rule(),
          ~U[2026-01-05 10:00:00Z],
          ~U[2026-01-05 11:00:00Z]
        )

      assert {:ok, unsynced} = AppointmentWorker.list_unsynced_for_device(palm_user.id)

      assert Enum.find(unsynced, fn {event, _rec_id} -> event.id == series.id end) != nil
    end

    test "a rule-carrying event with a future UNTIL stays in the window",
         %{palm_user: palm_user} do
      {:ok, series} =
        create_series_event(
          "until-future",
          rule(%{"until" => "2030-06-30"}),
          ~U[2026-01-05 10:00:00Z],
          ~U[2026-01-05 11:00:00Z]
        )

      assert {:ok, unsynced} = AppointmentWorker.list_unsynced_for_device(palm_user.id)

      assert Enum.find(unsynced, fn {event, _rec_id} -> event.id == series.id end) != nil
    end

    test "a rule-carrying event whose UNTIL has passed is excluded and gets no join row",
         %{palm_user: palm_user} do
      {:ok, series} =
        create_series_event(
          "until-past",
          rule(%{"until" => "2026-06-30"}),
          ~U[2026-01-05 10:00:00Z],
          ~U[2026-01-05 11:00:00Z]
        )

      assert {:ok, unsynced} = AppointmentWorker.list_unsynced_for_device(palm_user.id)
      assert Enum.find(unsynced, fn {event, _rec_id} -> event.id == series.id end) == nil

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == series.id)) == nil
    end

    test "a rule-carrying event whose computed COUNT end has passed is excluded",
         %{palm_user: palm_user} do
      # Three daily occurrences from 2026-01-05: the last is 2026-01-07,
      # long past — the series is over, so the window may exclude it.
      {:ok, series} =
        create_series_event(
          "count-past",
          rule(%{"count" => 3}),
          ~U[2026-01-05 10:00:00Z],
          ~U[2026-01-05 11:00:00Z]
        )

      assert {:ok, unsynced} = AppointmentWorker.list_unsynced_for_device(palm_user.id)

      assert Enum.find(unsynced, fn {event, _rec_id} -> event.id == series.id end) == nil
    end

    # The interpretation flagged for VERIFY: a rule the mapper cannot
    # classify has no computable repeat end, so it falls to the law's
    # no-end case (the device horizon) and stays in the window — the
    # candidate then reaches the converter, which refuses it with the
    # named error and the failed join row. Windowing it out would
    # silently suppress the branch-1.2 refusal collectable the
    # classification tree mandates.
    test "a rule the mapper cannot classify stays in the window so the refusal collectable keeps surfacing",
         %{palm_user: palm_user} do
      {:ok, series} =
        create_series_event(
          "unrepresentable",
          rule(%{"set_positions" => [1]}),
          ~U[2026-01-05 10:00:00Z],
          ~U[2026-01-05 11:00:00Z]
        )

      assert {:ok, unsynced} = AppointmentWorker.list_unsynced_for_device(palm_user.id)

      assert Enum.find(unsynced, fn {event, _rec_id} -> event.id == series.id end) != nil
    end

    test "sync_expired set to true includes past events in the push list", %{
      palm_user: palm_user
    } do
      {:ok, past_event} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Already Over #{System.unique_integer()}",
          start_date: DateTime.add(DateTime.utc_now(), -7_200, :second),
          end_date: DateTime.add(DateTime.utc_now(), -3_600, :second),
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "past-#{System.unique_integer()}"
        })
        |> Ash.create()

      Application.put_env(:palm_sync_4_mac, :sync_expired, true)
      on_exit(fn -> Application.put_env(:palm_sync_4_mac, :sync_expired, false) end)

      assert {:ok, unsynced} = AppointmentWorker.list_unsynced_for_device(palm_user.id)

      assert Enum.find(unsynced, fn {event, _rec_id} -> event.id == past_event.id end) != nil
    end
  end

  describe "list_unsynced_for_device/1 — the deleted exclusion" do
    test "a deleted event never reaches the push list", %{palm_user: palm_user} do
      test_pid = self()

      {:ok, deleted_event} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Gone #{System.unique_integer()}",
          start_date: DateTime.utc_now(),
          end_date: DateTime.add(DateTime.utc_now(), 3600, :second),
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "deleted-#{System.unique_integer()}",
          deleted: true
        })
        |> Ash.create()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, apt ->
        send(test_pid, {:write, apt.description})

        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # The contract violation this test would catch: a deleted event
      # reaching the write path. Nothing may carry its headline, and the
      # join table must hold no row for it.
      refute_received {:write, "Gone " <> _}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == deleted_event.id)) == nil
    end
  end

  describe "sync_to_palm/2 — the version split (Gate D-2)" do
    test "an old rom_version opens DatebookDB and writes the datebook path", %{
      palm_user: palm_user
    } do
      test_pid = self()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, name ->
        send(test_pid, {:open_db, name})
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        send(test_pid, :datebook_write)
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_calendar_record, fn _sd, _db, _apt ->
        send(test_pid, :calendar_write)
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      sys_info = %PilotSysInfo{rom_version: 0x04000000, prod_id: "Palm m515"}

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, sys_info)

      assert_received {:open_db, "DatebookDB"}
      assert_received :datebook_write
      refute_received :calendar_write
    end

    test "rom_version exactly 0x05020000 is already the CalendarDB path", %{
      palm_user: palm_user
    } do
      test_pid = self()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, name ->
        send(test_pid, {:open_db, name})
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_calendar_record, fn _sd, _db, _apt ->
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      sys_info = %PilotSysInfo{rom_version: 0x05020000, prod_id: "Tungsten"}

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, sys_info)

      assert_received {:open_db, "CalendarDB-PDat"}
    end

    test "a CalendarDB open failure stops the worker with :calendar_db_unavailable and never falls back",
         %{palm_user: palm_user} do
      test_pid = self()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, name ->
        send(test_pid, {:open_db, name})
        {:error, 42, -1, "db open failed"}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        send(test_pid, :datebook_write)
        {:ok, 42, 100, 42}
      end)

      sys_info = %PilotSysInfo{rom_version: 0x05040000, prod_id: "Palm TX"}

      log =
        capture_log(fn ->
          assert {:error, :calendar_db_unavailable} =
                   AppointmentWorker.sync_to_palm(palm_user.id, sys_info)
        end)

      # The one database open attempted was CalendarDB-PDat; the law
      # forbids the DatebookDB fallback, and the error message carries the
      # operator remediation (the Garnet Calendar app creates its database
      # lazily on first launch, so it can genuinely be missing).
      assert_received {:open_db, "CalendarDB-PDat"}
      refute_received {:open_db, "DatebookDB"}
      refute_received :datebook_write
      assert log =~ "Start the Calendar application once on the device"

      # Every pending event got a failed join row so the next sync
      # retries them.
      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)

      assert Enum.all?(rows, fn row ->
               row.palm_user_id != palm_user.id or
                 (row.rec_id == 0 and row.last_sync_success == false)
             end)
    end
  end

  describe "sync_to_palm/2 — the sync summary (A3)" do
    # The converter resolves Mac-local dates through TMTime's system-tz
    # path; pinning the zone keeps the summary's date payloads
    # deterministic on any host.
    setup do
      patch(PalmSync4Mac.Utils.TMTime, :system_tz, fn -> "UTC" end)
      :ok
    end

    test "a converter warning collects into the summary", %{palm_user: palm_user} do
      {:ok, lossy_event} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Board ✓ Review",
          start_date: ~U[2030-06-01 10:00:00Z],
          end_date: ~U[2030-06-01 11:00:00Z],
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "lossy-#{System.unique_integer()}"
        })
        |> Ash.create()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, _apt ->
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, %{warnings: warnings, failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # The collectable payload law: the warning entry carries the flag
      # plus the full stored CalendarEvent that triggered it — the event
      # the worker read, which must be the very event that was seeded.
      assert Enum.any?(warnings, fn
               %{flag: :lossy_substitution, event: %CalendarEvent{} = warned} ->
                 warned.id == lossy_event.id and warned.title == "Board ✓ Review"

               _ ->
                 false
             end)
    end

    test "converter failures collect into the summary's failed list", %{palm_user: palm_user} do
      {:ok, multi_rule_event} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Multi Rule #{System.unique_integer()}",
          start_date: ~U[2030-06-01 10:00:00Z],
          end_date: ~U[2030-06-01 11:00:00Z],
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "multi-rule-#{System.unique_integer()}",
          recurrence_rule: %{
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
          },
          multi_recurrence_rule: true
        })
        |> Ash.create()

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name ->
        {:ok, 42, 1}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, %{warnings: [], failed: failed}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # The collectable payload law: the failed entry is the converter's
      # {:error, reason, event} tuple — the full stored CalendarEvent
      # travels with the named reason, so a UI can show and repair the
      # appointment without re-fetching it.
      assert Enum.any?(failed, fn
               {:error, :unsupported_recurrence_rule, %CalendarEvent{} = failed_event} ->
                 failed_event.id == multi_rule_event.id and
                   failed_event.multi_recurrence_rule == true

               _ ->
                 false
             end)
    end
  end

  describe "sync_to_palm/2 — the day frame read" do
    # All-day events are the only consumers of the day frame, so these
    # fixtures pin the Mac-local conversion by fixing UTC instants under
    # the UTC zone.
    setup do
      patch(PalmSync4Mac.Utils.TMTime, :system_tz, fn -> "UTC" end)
      :ok
    end

    defp create_all_day_event(calendar_name) do
      CalendarEvent
      |> Ash.Changeset.for_create(:create_or_update, %{
        source: "apple",
        title: "All Day #{System.unique_integer()}",
        start_date: ~U[2030-06-01 00:00:00Z],
        end_date: ~U[2030-06-02 00:00:00Z],
        last_modified: DateTime.utc_now(),
        calendar_name: calendar_name,
        apple_event_id: "all-day-#{System.unique_integer()}",
        is_all_day: true
      })
      |> Ash.create()
    end

    test "the Date Book day frame is read exactly once per sync", %{palm_user: palm_user} do
      test_pid = self()

      patch(PalmSync4Mac.Comms.Pidlp, :read_datebook_prefs, fn sd ->
        send(test_pid, :prefs_read)
        {:ok, sd, 9, 18}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)
      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received :prefs_read
      refute_received :prefs_read
    end

    test "an available day frame reaches the converter: the all-day record runs Day Start to Day End",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, all_day_event} = create_all_day_event("Calendar")

      patch(PalmSync4Mac.Comms.Pidlp, :read_datebook_prefs, fn sd -> {:ok, sd, 9, 18} end)

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, apt ->
        send(test_pid, {:write, apt})
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:write, apt}
      assert apt.begin.tm_hour == 9
      assert apt.begin.tm_min == 0
      assert apt.begin.tm_mday == 1
      assert apt.end.tm_hour == 18
      assert apt.end.tm_min == 0

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      row = Enum.find(rows, &(&1.calendar_event_id == all_day_event.id))
      assert row.rec_id == 42
      assert row.last_sync_success == true
    end

    test "a missing day frame stops the all-day candidate while the timed candidate in the same sync still writes",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      {:ok, all_day_event} = create_all_day_event("Calendar")

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, apt ->
        send(self(), {:write, apt})
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      log =
        capture_log(fn ->
          assert {:ok, %{warnings: [], failed: failed}} =
                   AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

          assert Enum.any?(failed, fn
                   {:error, :day_frame_unavailable, %CalendarEvent{} = stopped_event} ->
                     stopped_event.id == all_day_event.id and
                       String.starts_with?(stopped_event.title, "All Day ")

                   _ ->
                     false
                 end)
        end)

      assert log =~ "day frame"

      # The timed candidate in the same batch is unaffected by the frame.
      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      timed = Enum.find(rows, &(&1.calendar_event_id == calendar_event.id))
      assert timed.rec_id == 42
      assert timed.last_sync_success == true

      # The stopped all-day candidate keeps rec_id 0 for the next sync.
      stopped = Enum.find(rows, &(&1.calendar_event_id == all_day_event.id))
      assert stopped.rec_id == 0
      assert stopped.last_sync_success == false
    end

    test "a failed day-frame read has the same shape as a missing one", %{palm_user: palm_user} do
      test_pid = self()

      {:ok, _all_day_event} = create_all_day_event("Calendar")

      patch(PalmSync4Mac.Comms.Pidlp, :read_datebook_prefs, fn sd ->
        send(test_pid, :prefs_read)
        {:error, sd, -1, "dlp read failed"}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)
      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      assert {:ok, %{failed: failed}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received :prefs_read

      assert Enum.any?(failed, fn
               {:error, :day_frame_unavailable, %CalendarEvent{title: "All Day " <> _}} -> true
               _ -> false
             end)
    end
  end

  describe "sync_to_palm/2 — categories" do
    setup do
      patch(PalmSync4Mac.Utils.TMTime, :system_tz, fn -> "UTC" end)
      :ok
    end

    defp create_event_in_calendar(calendar_name, title) do
      CalendarEvent
      |> Ash.Changeset.for_create(:create_or_update, %{
        source: "apple",
        title: title,
        start_date: ~U[2030-06-01 10:00:00Z],
        end_date: ~U[2030-06-01 11:00:00Z],
        last_modified: DateTime.utc_now(),
        calendar_name: calendar_name,
        apple_event_id: "cat-#{System.unique_integer()}"
      })
      |> Ash.create()
    end

    # Marks the shared-setup fixture event as already synced so the batch
    # contains only this test's events — the write captures below then
    # observe exactly the records under test.
    defp mark_fixture_synced(palm_user_id, calendar_event) do
      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: palm_user_id,
        calendar_event_id: calendar_event.id,
        rec_id: 5,
        last_synced_version: calendar_event.version,
        last_sync_success: true
      })
      |> Ash.create()
    end

    defp patch_standard_writes(test_pid) do
      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, apt ->
        send(test_pid, {:write, apt})
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)
    end

    test "an existing category is matched byte-for-byte and its id rides the record", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, _event} = create_event_in_calendar("Work", "Matched Event")

      patch(PalmSync4Mac.Comms.Pidlp, :read_app_info, fn _sd, _db ->
        {:ok, _sd, device_slots_with(["Work"]), 7}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_app_info, fn _sd, _db, _slots, _last ->
        send(test_pid, :app_info_written)
        {:ok, 42, 0}
      end)

      patch_standard_writes(test_pid)

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:write, apt}
      assert apt.category == 1
      # The name matched an existing slot: the category block is untouched.
      refute_received :app_info_written
    end

    test "a new calendar creates its category once per sync, even for several events", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, _first} = create_event_in_calendar("Personal", "First Event")
      {:ok, _second} = create_event_in_calendar("Personal", "Second Event")

      # The batched write-back is asserted through the write_app_info
      # patch: exactly one call carrying the mutated 16-slot list.
      patch(PalmSync4Mac.Comms.Pidlp, :write_app_info, fn _sd, _db, slots, last_unique_id ->
        send(test_pid, {:app_info, slots, last_unique_id})
        {:ok, 42, 0}
      end)

      patch_standard_writes(test_pid)

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # Both records carry the same freshly created category id.
      assert_received {:write, first_apt}
      assert_received {:write, second_apt}
      assert first_apt.category == second_apt.category
      assert first_apt.category > 0

      # The category block is written back exactly once, with the new
      # slot in place (renamed flag set, unique id bumped from 3),
      # slot 0 untouched.
      assert_received {:app_info, slots, last_unique_id}
      personal = Enum.find(slots, &(&1.name == "Personal"))
      assert personal.id == 4
      assert personal.renamed == true
      assert last_unique_id == 4
      assert Enum.at(slots, 0).name == "Unfiled"
      refute_received {:app_info, _, _}
    end

    test "a device reporting lastUniqueID 127 wraps the next created category id to 1", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, _event} = create_event_in_calendar("Wrap Calendar", "Wrap Event")

      patch(PalmSync4Mac.Comms.Pidlp, :read_app_info, fn _sd, _db ->
        {:ok, _sd, empty_device_slots(), 127}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_app_info, fn _sd, _db, slots, last_unique_id ->
        send(test_pid, {:app_info, slots, last_unique_id})
        {:ok, 42, 0}
      end)

      patch_standard_writes(test_pid)

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:write, apt}

      # The device's category id counter is one byte that wraps at 127 to
      # 1 (mirroring the Date Book's own category-creating tools): a
      # device at the ceiling still gets new categories, and the write
      # back carries the wrapped counter so the device and the join stay
      # in step.
      assert apt.category == 1

      assert_received {:app_info, slots, last_unique_id}
      wrapped = Enum.find(slots, &(&1.name == "Wrap Calendar"))
      assert wrapped.id == 1
      assert wrapped.renamed == true
      assert last_unique_id == 1
    end

    test "a full category list writes Unfiled, logs, and returns the collectable warning",
         %{
           palm_user: palm_user,
           calendar_event: calendar_event
         } do
      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, event} = create_event_in_calendar("Brand New", "Overflow Event")

      patch(PalmSync4Mac.Comms.Pidlp, :read_app_info, fn _sd, _db ->
        {:ok, _sd, full_device_slots(), 127}
      end)

      patch_standard_writes(self())

      test_pid = self()

      log =
        capture_log(fn ->
          {:ok, summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})
          send(test_pid, {:summary, summary})
        end)

      assert_received {:summary, %{warnings: warnings, failed: []}}

      assert_received {:write, apt}
      assert apt.category == 0

      # VERIFY ruling 5 (2026-12-18): the no-free-slot fallback returns
      # the collectable warning IN ADDITION to the Logger warning — a UI
      # will exist, and the user must see that the event landed in
      # Unfiled and why. The entry follows the collectable payload law:
      # the :unfiled_fallback flag plus the full calendar event.
      assert [%{flag: :unfiled_fallback, event: %CalendarEvent{} = warned}] = warnings
      assert warned.id == event.id
      assert warned.calendar_name == "Brand New"
      assert log =~ "Unfiled"
    end

    test "two calendar names that cut to the same 15 bytes share one category", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      # Both names encode to more than 15 bytes and share their first 15.
      {:ok, _first} = create_event_in_calendar("Long Calendar Name Alpha", "Alpha Event")
      {:ok, _second} = create_event_in_calendar("Long Calendar Name Beta", "Beta Event")

      patch(PalmSync4Mac.Comms.Pidlp, :write_app_info, fn _sd, _db, slots, last_unique_id ->
        send(test_pid, {:app_info, slots, last_unique_id})
        {:ok, 42, 0}
      end)

      patch_standard_writes(test_pid)

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:write, first_apt}
      assert_received {:write, second_apt}

      # One shared category, one creation, one write-back — the cut name
      # on the device is the shared 15-byte prefix.
      assert first_apt.category == second_apt.category
      assert_received {:app_info, slots, _last}
      named = Enum.filter(slots, &(&1.name != "" and &1.name != "Unfiled"))
      assert length(named) == 1
      assert hd(named).name == "Long Calendar N"
      refute_received {:app_info, _, _}
    end

    test "the category list is read exactly once per sync", %{palm_user: palm_user} do
      test_pid = self()

      {:ok, _first} = create_event_in_calendar("Once Only", "First Event")
      {:ok, _second} = create_event_in_calendar("Once Only", "Second Event")

      patch(PalmSync4Mac.Comms.Pidlp, :read_app_info, fn _sd, _db ->
        send(test_pid, :app_info_read)
        {:ok, _sd, empty_device_slots(), 3}
      end)

      patch_standard_writes(test_pid)

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received :app_info_read
      refute_received :app_info_read
    end

    test "the category byte rides the CalendarDB write path too", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, _event} = create_event_in_calendar("Work", "Calendar Path Event")

      patch(PalmSync4Mac.Comms.Pidlp, :read_app_info, fn _sd, _db ->
        {:ok, _sd, device_slots_with(["Work"]), 7}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_calendar_record, fn _sd, _db, apt ->
        send(test_pid, {:write, apt})
        {:ok, 42, 100, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      sys_info = %PilotSysInfo{rom_version: 0x05040000, prod_id: "Palm TX"}

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, sys_info)

      assert_received {:write, apt}
      assert apt.category == 1
    end

    test "an unconvertible calendar name substitutes '?', warns, and uses the substituted slot name",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, tokyo_event} = create_event_in_calendar("東京 Office", "Tokyo Event")

      patch(PalmSync4Mac.Comms.Pidlp, :write_app_info, fn _sd, _db, slots, last_unique_id ->
        send(test_pid, {:app_info, slots, last_unique_id})
        {:ok, 42, 0}
      end)

      patch_standard_writes(test_pid)

      assert {:ok, %{warnings: warnings, failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # The calendar name needed '?' substitution: the event syncs, the
      # slot receives the substituted name, and the summary carries the
      # lossy warning for the event (the flag the catalog already
      # documents — no new one).
      # The category pass follows the same collectable payload law: the
      # warning entry carries the flag plus the full event.
      assert Enum.any?(warnings, fn
               %{flag: :lossy_substitution, event: %CalendarEvent{} = warned} ->
                 warned.id == tokyo_event.id and warned.calendar_name == "東京 Office"

               _ ->
                 false
             end)

      assert_received {:app_info, slots, _last}
      created = Enum.find(slots, &(&1.name != "" and &1.name != "Unfiled"))
      assert created.name == "?? Office"

      assert_received {:write, apt}
      assert apt.category == created.id
    end
  end

  describe "sync_to_palm/2 — the deletion pass" do
    setup do
      patch(PalmSync4Mac.Utils.TMTime, :system_tz, fn -> "UTC" end)
      :ok
    end

    defp seed_join_row(palm_user_id, event, rec_id) do
      EkCalendarDatebookSyncStatus
      |> Ash.Changeset.for_create(:create_or_update, %{
        palm_user_id: palm_user_id,
        calendar_event_id: event.id,
        rec_id: rec_id,
        last_synced_version: event.version,
        last_sync_success: true
      })
      |> Ash.create()
    end

    defp create_deleted_event(title, opts \\ []) do
      CalendarEvent
      |> Ash.Changeset.for_create(
        :create_or_update,
        Map.merge(
          %{
            source: "apple",
            title: title,
            start_date: ~U[2030-06-01 10:00:00Z],
            end_date: ~U[2030-06-01 11:00:00Z],
            last_modified: DateTime.utc_now(),
            calendar_name: "Calendar",
            apple_event_id: "deleted-#{System.unique_integer()}",
            deleted: true
          },
          Map.new(opts)
        )
      )
      |> Ash.create()
    end

    defp patch_device_calls(test_pid) do
      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

      patch(PalmSync4Mac.Comms.Pidlp, :delete_record, fn _sd, _db, rec_id ->
        send(test_pid, {:delete, rec_id})
        {:ok, 42, 0}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, apt ->
        send(test_pid, {:write, apt})
        # An in-place rewrite returns the same record id it was given.
        {:ok, 42, 100, apt.rec_id}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)
    end

    test "a deleted event with a join row gets its device record deleted and the join row destroyed",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)
      {:ok, deleted_event} = create_deleted_event("Cancelled Gig")
      seed_join_row(palm_user.id, deleted_event, 123)

      patch_device_calls(test_pid)

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:delete, 123}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == deleted_event.id)) == nil
    end

    test "the device answering record not found is a success: the join row is destroyed and a warning logged",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      mark_fixture_synced(palm_user.id, calendar_event)
      {:ok, deleted_event} = create_deleted_event("Vanished Gig")
      seed_join_row(palm_user.id, deleted_event, 77)

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

      patch(PalmSync4Mac.Comms.Pidlp, :delete_record, fn _sd, _db, _rec_id ->
        {:not_found, 42}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      log =
        capture_log(fn ->
          assert {:ok, %{failed: []}} =
                   AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})
        end)

      # The law demands BOTH: the not-found answer removes the join row
      # like a success, AND the warning is logged — the missing record can
      # mean a device reset or an on-device edit, and the log is the only
      # trace that distinguishes those from a clean delete.
      assert log =~ "record not found"

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == deleted_event.id)) == nil
    end

    test "a failed delete keeps the join row and the next sync retries it",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)
      {:ok, deleted_event} = create_deleted_event("Stubborn Gig")
      seed_join_row(palm_user.id, deleted_event, 55)

      patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

      patch(PalmSync4Mac.Comms.Pidlp, :delete_record, fn _sd, _db, _rec_id ->
        {:error, 42, -1, "dlp delete failed"}
      end)

      patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)

      # First sync: the delete fails — the join row must survive so the
      # next sync finds the pair again.
      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      kept = Enum.find(rows, &(&1.calendar_event_id == deleted_event.id))
      assert kept.rec_id == 55

      # Second sync with a working device: the retry deletes the record.
      patch(PalmSync4Mac.Comms.Pidlp, :delete_record, fn _sd, _db, rec_id ->
        send(test_pid, {:delete, rec_id})
        {:ok, 42, 0}
      end)

      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:delete, 55}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == deleted_event.id)) == nil
    end

    test "a deleted event whose join row holds rec_id 0 gets its join row cleaned with no device call",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)
      {:ok, deleted_event} = create_deleted_event("Never Written")
      seed_join_row(palm_user.id, deleted_event, 0)

      patch_device_calls(test_pid)

      assert {:ok, %{failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # rec_id 0 means no device record ever existed: no delete call, the
      # join row simply goes.
      refute_received {:delete, _rec_id}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == deleted_event.id)) == nil
    end

    test "a past deleted event still gets its device record deleted — the deletion pass ignores the sync window",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      {:ok, past_deleted} =
        create_deleted_event("Long Past Gig",
          start_date: ~U[2026-01-01 10:00:00Z],
          end_date: ~U[2026-01-01 11:00:00Z]
        )

      seed_join_row(palm_user.id, past_deleted, 66)

      patch_device_calls(test_pid)

      # sync_expired is false: the write window would exclude this event,
      # but the deletion law has no date qualifier — a past deleted event
      # must not leave an orphaned device record.
      assert {:ok, _summary} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:delete, 66}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == past_deleted.id)) == nil
    end

    test "the deletion pass runs even when nothing needs writing", %{
      palm_user: palm_user,
      calendar_event: calendar_event
    } do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)
      {:ok, deleted_event} = create_deleted_event("Only A Deletion")
      seed_join_row(palm_user.id, deleted_event, 88)

      patch_device_calls(test_pid)

      # No unsynced write candidates at all — only the pending deletion.
      # The sync must still open the database and run the deletion pass
      # instead of taking the empty-batch shortcut.
      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:delete, 88}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == deleted_event.id)) == nil
    end

    test "deleting a recurring series deletes its one device record exactly once and never re-writes it",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      daily_rule = %{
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

      {:ok, series} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Weekly Standup Series",
          start_date: ~U[2030-06-01 10:00:00Z],
          end_date: ~U[2030-06-01 11:00:00Z],
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "series-delete-#{System.unique_integer()}",
          recurrence_rule: daily_rule,
          exception_dates: []
        })
        |> Ash.create()

      seed_join_row(palm_user.id, series, 123)

      # The user deletes the whole series in Apple Calendar: the event row
      # turns deleted (nothing else changes).
      CalendarEvent
      |> Ash.Changeset.for_create(:create_or_update, %{
        source: "apple",
        title: "Weekly Standup Series",
        start_date: ~U[2030-06-01 10:00:00Z],
        end_date: ~U[2030-06-01 11:00:00Z],
        last_modified: DateTime.utc_now(),
        calendar_name: "Calendar",
        apple_event_id: series.apple_event_id,
        recurrence_rule: daily_rule,
        exception_dates: [],
        deleted: true
      })
      |> Ash.create()

      patch_device_calls(test_pid)

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      # A recurring series is ONE device record: deleted exactly once,
      # never handed to the write path (the never-push law), and the join
      # row goes with it.
      assert_received {:delete, 123}
      refute_received {:delete, _other}
      refute_received {:write, _apt}

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.find(rows, &(&1.calendar_event_id == series.id)) == nil
    end

    test "deleting one occurrence of a series re-writes the record in place under its rec_id with the exception date",
         %{palm_user: palm_user, calendar_event: calendar_event} do
      test_pid = self()

      mark_fixture_synced(palm_user.id, calendar_event)

      daily_rule = %{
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

      {:ok, series} =
        CalendarEvent
        |> Ash.Changeset.for_create(:create_or_update, %{
          source: "apple",
          title: "Daily Standup Series",
          start_date: ~U[2030-06-01 10:00:00Z],
          end_date: ~U[2030-06-01 11:00:00Z],
          last_modified: DateTime.utc_now(),
          calendar_name: "Calendar",
          apple_event_id: "series-occurrence-#{System.unique_integer()}",
          recurrence_rule: daily_rule,
          exception_dates: []
        })
        |> Ash.create()

      seed_join_row(palm_user.id, series, 123)

      # The user deletes ONE occurrence: Apple does not delete the event —
      # it updates the series with a new exception date, which bumps the
      # version. The sync must re-write the SAME device record under its
      # existing rec_id, now carrying the occurrence in the exception list.
      CalendarEvent
      |> Ash.Changeset.for_create(:create_or_update, %{
        source: "apple",
        title: "Daily Standup Series",
        start_date: ~U[2030-06-01 10:00:00Z],
        end_date: ~U[2030-06-01 11:00:00Z],
        last_modified: DateTime.utc_now(),
        calendar_name: "Calendar",
        apple_event_id: series.apple_event_id,
        recurrence_rule: daily_rule,
        exception_dates: [~D[2030-06-02]]
      })
      |> Ash.create()

      patch_device_calls(test_pid)

      assert {:ok, %{warnings: [], failed: []}} =
               AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      assert_received {:write, apt}
      assert apt.rec_id == 123
      assert [%TM{tm_mday: 2, tm_mon: 5, tm_year: 130}] = apt.exceptions_actual
      refute_received {:delete, _rec_id}

      # The join row survives the in-place rewrite and keeps the rec_id.
      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      row = Enum.find(rows, &(&1.calendar_event_id == series.id))
      assert row.rec_id == 123
      assert row.last_sync_success == true
    end
  end

  # --- E2E fixtures for the series-exceptions describe below ---

  # The E1 cycle drives BOTH halves of the sync: the real ingestion
  # worker (a real CalendarEventWorker GenServer with a patched port
  # fetch) derives and stores the exception dates, then the appointment
  # worker converts and writes. The window pins to Dec 2..Dec 15
  # (interval 13) and the zone to UTC so every date is deterministic.
  @e2e_today ~D[2026-12-02]
  @e2e_interval 13
  @e2e_series_id "E2E-SER-777"

  @e2e_daily %{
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

  defp e2e_at_utc(%Date{} = date, hour) do
    {:ok, naive} = NaiveDateTime.new(date, Time.new!(hour, 0, 0))
    naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()
  end

  defp e2e_window_dates,
    do: Enum.to_list(Date.range(@e2e_today, Date.add(@e2e_today, @e2e_interval)))

  # One port payload per in-window occurrence of the E2E series, shaped
  # exactly like the current Swift port binary sends it.
  defp e2e_payload(date, overrides \\ %{}) do
    Map.merge(
      %{
        "apple_event_id" => @e2e_series_id,
        "title" => "E2E Series",
        "source" => "apple",
        "last_modified" => e2e_at_utc(~D[2026-12-01], 8),
        "start_date" => e2e_at_utc(date, 10),
        "end_date" => e2e_at_utc(date, 11),
        "calendar_name" => "Calendar",
        "deleted" => false,
        "alarms_seconds" => [],
        "is_all_day" => false,
        "recurrence_rule" => @e2e_daily,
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
  defp e2e_series_fetch(missing \\ []),
    do: e2e_window_dates() |> Kernel.--(missing) |> Enum.map(&e2e_payload/1)

  defp e2e_start_ingestion_worker do
    patch(PalmSync4Mac.EventKit.SeriesExceptions, :local_today, fn -> @e2e_today end)
    patch(PalmSync4Mac.Utils.TMTime, :system_tz, fn -> "UTC" end)

    patch(
      PalmSync4Mac.EventKit.PortHandler,
      :get_events,
      fn _interval, _calendar -> {:ok, %{"events" => []}} end
    )

    {:ok, pid} =
      start_supervised(%{
        id: PalmSync4Mac.EventKit.CalendarEventWorker,
        start: {PalmSync4Mac.EventKit.CalendarEventWorker, :start_link, [[], @e2e_interval]}
      })

    :ok = Sandbox.allow(PalmSync4Mac.Repo, self(), pid)
    :sys.get_state(pid)
    pid
  end

  # One ingestion cycle with the given fetch payload, barriered so the
  # stored rows are settled when it returns.
  defp e2e_ingest(pid, events) do
    patch(
      PalmSync4Mac.EventKit.PortHandler,
      :get_events,
      fn _interval, _calendar -> {:ok, %{"events" => events}} end
    )

    send(pid, :auto_sync)
    :sys.get_state(pid)
    :ok
  end

  # The device write path for the E2E cycle: like the shared
  # patch_device_calls, but a NEW record (rec_id 0) is assigned a fresh
  # device id while an in-place re-write echoes the rec_id it was given.
  # The struct forwarded to the test carries the RESOLVED id (what the
  # device would know after the write), so a test can prove the second
  # cycle re-writes the record the first one created by comparing the
  # two writes' rec_ids — the submitted struct of a new record is always
  # 0 and could never prove reuse.
  defp e2e_patch_device_writes(test_pid) do
    patch(PalmSync4Mac.Comms.Pidlp, :open_db, fn _sd, _card, _mode, _name -> {:ok, 42, 1} end)

    patch(PalmSync4Mac.Comms.Pidlp, :write_datebook_record, fn _sd, _db, apt ->
      id = if apt.rec_id == 0, do: 100 + System.unique_integer(), else: apt.rec_id
      send(test_pid, {:write, %{apt | rec_id: id}})
      {:ok, 42, 100, id}
    end)

    patch(PalmSync4Mac.Comms.Pidlp, :close_db, fn _sd, _db -> {:ok, 42} end)
  end

  # Drain every write message the sync produced (the sync call has
  # already returned when this runs, so the mailbox only holds writes).
  defp e2e_drain_writes(acc \\ []) do
    receive do
      {:write, apt} -> e2e_drain_writes([apt | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  describe "sync_to_palm/2 — the E1 series-exceptions cycle end to end (amend 78ae68b)" do
    # The push window law compares the stored rows' end dates against the
    # real clock, and the E2E series row collapses at its FIRST in-window
    # occurrence (every later occurrence carries the same last_modified,
    # so the upsert goes stale and the row keeps the first fetch day's
    # instants) — a time of day the wall clock may already be past, which
    # would window-exclude the series record and make these tests pass
    # only in the morning. The sync_expired flag is the law's own
    # sanctioned testing hook (config.exs documents it as testing and edge
    # cases only): it makes the push list deterministic around the clock.
    setup do
      Application.put_env(:palm_sync_4_mac, :sync_expired, true)
      on_exit(fn -> Application.put_env(:palm_sync_4_mac, :sync_expired, false) end)
      :ok
    end

    test "a detached edit becomes the series' exception and its own standalone device record",
         %{palm_user: palm_user} do
      cal_pid = e2e_start_ingestion_worker()

      detached_id = @e2e_series_id <> "/RID=818931600"

      detached =
        e2e_payload(~D[2026-12-06], %{
          "apple_event_id" => detached_id,
          "title" => "E2E Series (edited)",
          "start_date" => e2e_at_utc(~D[2026-12-06], 12),
          "end_date" => e2e_at_utc(~D[2026-12-06], 13),
          "is_detached" => true,
          "occurrence_date" => e2e_at_utc(~D[2026-12-06], 10)
        })

      e2e_ingest(cal_pid, e2e_series_fetch([~D[2026-12-06]]) ++ [detached])

      test_pid = self()
      e2e_patch_device_writes(test_pid)

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      apts = e2e_drain_writes()
      series_apt = Enum.find(apts, &(&1.description == "E2E Series"))
      edit_apt = Enum.find(apts, &(&1.description == "E2E Series (edited)"))
      refute is_nil(series_apt)
      refute is_nil(edit_apt)

      # The series record carries the originally scheduled slot as its
      # one exception — the series no longer shows the original slot —
      # while the edit shows standalone at its own time.
      assert series_apt.exceptions_actual == [%TM{tm_year: 126, tm_mon: 11, tm_mday: 6}]
      assert edit_apt.exceptions_actual == []
      assert edit_apt.begin.tm_mday == 6
      assert edit_apt.begin.tm_hour == 12

      # Both landed on the device under their own join rows.
      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)
      assert Enum.all?(rows, &(&1.rec_id != 0 and &1.last_sync_success == true))
    end

    test "a deleted in-window occurrence rides the series record; beyond-window predictions are never claimed",
         %{palm_user: palm_user} do
      cal_pid = e2e_start_ingestion_worker()

      # Dec 9 was deleted (absent from the fetch); the daily-forever rule
      # also predicts occurrences past the window end (Dec 15), which
      # must NOT be claimed.
      e2e_ingest(cal_pid, e2e_series_fetch([~D[2026-12-09]]))

      test_pid = self()
      e2e_patch_device_writes(test_pid)

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      [series_apt] = for apt <- e2e_drain_writes(), apt.description == "E2E Series", do: apt

      assert series_apt.exceptions_actual == [%TM{tm_year: 126, tm_mon: 11, tm_mday: 9}]
    end

    test "an exception derived from a transient gap self-heals, re-writing the record in place",
         %{palm_user: palm_user} do
      cal_pid = e2e_start_ingestion_worker()

      e2e_ingest(cal_pid, e2e_series_fetch([~D[2026-12-06]]))

      test_pid = self()
      e2e_patch_device_writes(test_pid)

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      [first_apt] = for apt <- e2e_drain_writes(), apt.description == "E2E Series", do: apt
      assert first_apt.exceptions_actual == [%TM{tm_year: 126, tm_mon: 11, tm_mday: 6}]

      # The occurrence is back in the fetch: the derived set replaces the
      # stored set, the row's version bumps, and the next sync re-writes
      # the SAME device record without the exception.
      e2e_ingest(cal_pid, e2e_series_fetch())

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      [second_apt] = for apt <- e2e_drain_writes(), apt.description == "E2E Series", do: apt

      assert second_apt.exceptions_actual == []
      assert second_apt.rec_id == first_apt.rec_id
    end

    test "an unlinkable /RID= event syncs standalone with a warning and no exception on any record",
         %{palm_user: palm_user} do
      cal_pid = e2e_start_ingestion_worker()

      orphan_id = "E2E-ORPHAN-888/RID=42"

      orphan =
        e2e_payload(~D[2026-12-06], %{
          "apple_event_id" => orphan_id,
          "title" => "E2E Orphan",
          "is_detached" => true,
          "occurrence_date" => e2e_at_utc(~D[2026-12-06], 10)
        })

      log =
        capture_log(fn -> e2e_ingest(cal_pid, e2e_series_fetch() ++ [orphan]) end)

      assert log =~ orphan_id

      test_pid = self()
      e2e_patch_device_writes(test_pid)

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      apts = e2e_drain_writes()
      orphan_apt = Enum.find(apts, &(&1.description == "E2E Orphan"))
      series_apt = Enum.find(apts, &(&1.description == "E2E Series"))
      refute is_nil(orphan_apt)
      refute is_nil(series_apt)

      # The orphan is no series' exception source: its record is
      # standalone, and the intact series carries no exceptions.
      assert orphan_apt.exceptions_actual == []
      assert series_apt.exceptions_actual == []

      assert Enum.all?(apts, &(&1.exceptions_actual == []))
    end
  end

  # The F1 regression the VERIFY review demanded: the whole cycle under
  # the DEFAULT window (no sync_expired override in this describe). The
  # series row collapses at its first in-window occurrence — Dec 2,
  # 10:00-11:00 UTC — an instant the real wall clock is already past, so
  # the OLD window excluded the row permanently: the series never synced
  # at all, and a later occurrence delete could not re-write a record
  # that was never written. The amended window law (f227c4b) keeps a
  # rule-carrying row in the window through the rule's repeat end — the
  # device horizon for a forever rule — so the series syncs once and the
  # occurrence delete re-writes the SAME device record in place.
  describe "sync_to_palm/2 — the F1 default-window series regression (amend f227c4b)" do
    test "a synced series whose first occurrence's instant has passed still re-writes its device record after an occurrence delete",
         %{palm_user: palm_user} do
      cal_pid = e2e_start_ingestion_worker()

      e2e_ingest(cal_pid, e2e_series_fetch())

      test_pid = self()
      e2e_patch_device_writes(test_pid)

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      [first_apt] = for apt <- e2e_drain_writes(), apt.description == "E2E Series", do: apt
      assert first_apt.exceptions_actual == []

      # The occurrence delete: Dec 9 is absent from the next fetch, the
      # ingestion derives it as the series' exception, the stored row's
      # version bumps — and the amended window still lists the row, so
      # the sync re-writes the SAME device record carrying the exception.
      e2e_ingest(cal_pid, e2e_series_fetch([~D[2026-12-09]]))

      assert {:ok, %{failed: []}} = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})

      [second_apt] = for apt <- e2e_drain_writes(), apt.description == "E2E Series", do: apt

      assert second_apt.exceptions_actual == [%TM{tm_year: 126, tm_mon: 11, tm_mday: 9}]
      assert second_apt.rec_id == first_apt.rec_id
    end
  end
end

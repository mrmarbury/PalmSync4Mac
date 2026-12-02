defmodule PalmSync4Mac.Pilot.SyncWorker.AppointmentWorkerTest do
  @moduledoc """
  Tests for AppointmentWorker.sync_to_palm — the per-device sync logic that
  uses the EkCalendarDatebookSyncStatus join table to track which events have
  been synced to each Palm device.
  """
  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureLog

  alias PalmSync4Mac.Comms.Pidlp.PilotSysInfo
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
      {:ok, _lossy_event} =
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

      assert %{flag: :lossy_substitution, headline: "Board ✓ Review", date: ~D[2030-06-01]} in warnings
    end

    test "converter failures collect into the summary's failed list", %{palm_user: palm_user} do
      {:ok, _multi_rule_event} =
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

      assert Enum.any?(failed, fn
               %{
                 reason: :unsupported_recurrence_rule,
                 headline: "Multi Rule " <> _,
                 date: ~D[2030-06-01]
               } ->
                 true

               _ ->
                 false
             end)
    end
  end
end

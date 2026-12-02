defmodule PalmSync4Mac.Pilot.SyncWorker.AppointmentWorkerTest do
  @moduledoc """
  Tests for AppointmentWorker.sync_to_palm — the per-device sync logic that
  uses the EkCalendarDatebookSyncStatus join table to track which events have
  been synced to each Palm device.
  """
  use ExUnit.Case, async: false
  use Patch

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
      assert result == :ok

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
      assert result == :ok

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

      result = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})
      assert result == :ok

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

      result = AppointmentWorker.sync_to_palm(palm_user.id, %PilotSysInfo{})
      assert result == :ok

      {:ok, rows} = Ash.read(EkCalendarDatebookSyncStatus)

      failed =
        Enum.find(rows, &(&1.calendar_event_id == multi_rule_event.id))

      assert failed.rec_id == 0
      assert failed.last_sync_success == false

      written = Enum.find(rows, &(&1.calendar_event_id == calendar_event.id))
      assert written.rec_id == 42
      assert written.last_sync_success == true
    end

    test "returns :ok when no unsynced events exist", %{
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
      assert result == :ok
    end

    # Gate D-2 will use rom_version for version-branching (CalendarDB vs DatebookDB)
    test "sync_to_palm/2 accepts PilotSysInfo with specific rom_version (plumbing for D-2)", %{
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

      sys_info = %PilotSysInfo{rom_version: 0x05040000, prod_id: "Palm TX"}

      result = AppointmentWorker.sync_to_palm(palm_user.id, sys_info)
      assert result == :ok
    end
  end
end

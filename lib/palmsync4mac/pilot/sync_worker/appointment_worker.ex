defmodule PalmSync4Mac.Pilot.SyncWorker.AppointmentWorker do
  @moduledoc """
  Sync Worker to sync Apple calendar dates/Palm appointments.
  Uses EkCalendarDatebookSyncStatus join table for per-device sync tracking.

  Gate D-2: the sys_info injected by MainWorker routes the device database —
  Palm OS 5.2+ (rom_version >= 0x05020000) syncs through CalendarDB-PDat and
  the CalendarDB write path, older devices through DatebookDB and the
  DateBook v1 path. A CalendarDB that fails to open stops this worker with
  {:error, :calendar_db_unavailable} — no DatebookDB fallback, failed join
  rows for every pending event, and the operator remediation in the log.

  The reply is the sync summary {:ok, %{warnings: [...], failed: [...]}}:
  the converter's collectable warnings and the per-event failure payloads
  as plain %{reason, headline, date} maps. Per-event failures also land in
  their join rows (rec_id 0, retried next sync) — the summary is reporting,
  not the retry mechanism.
  """

  use GenServer

  require Logger
  require Ash.Query

  alias PalmSync4Mac.Comms.Pidlp
  alias PalmSync4Mac.Comms.Pidlp.DatebookAppointment
  alias PalmSync4Mac.Comms.Pidlp.PilotSysInfo
  alias PalmSync4Mac.Dlp.OpenDbMode
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.Entity.SyncStatus.EkCalendarDatebookSyncStatus

  # The device database law's one rule: Palm OS 5.2 and newer keep the
  # calendar in CalendarDB-PDat (the Garnet Calendar application's
  # database) and write through the CalendarDB record path; older devices
  # use DatebookDB and the DateBook v1 path. The threshold is inclusive —
  # 0x05020000 itself is a 5.2 device.
  @calendar_rom_min 0x05020000
  @calendar_db "CalendarDB-PDat"
  @datebook_db "DatebookDB"

  defstruct client_sd: -1

  def start_link(worker_info \\ %__MODULE__{}) do
    GenServer.start_link(__MODULE__, worker_info, name: __MODULE__)
  end

  @doc """
  Main sync entry point. palm_user_id and sys_info are injected as the last two arguments
  by MainWorker after pre_sync extracts them.
  """
  def sync_to_palm(palm_user_id, %PilotSysInfo{} = sys_info) do
    GenServer.call(__MODULE__, {:sync_to_palm, palm_user_id, sys_info})
  end

  @impl true
  def init(worker_info) do
    Logger.info("Started #{__MODULE__} for #{worker_info.client_sd}")
    {:ok, worker_info}
  end

  @impl true
  def handle_call({:sync_to_palm, palm_user_id, sys_info}, _from, state) do
    Logger.info("Syncing to Palm for palm_user_id: #{palm_user_id}")

    case list_unsynced_for_device(palm_user_id) do
      {:ok, []} ->
        Logger.info("No unsynced events for palm_user_id: #{palm_user_id}")
        {:reply, {:ok, empty_summary()}, state}

      {:ok, calendar_events} ->
        reply =
          write_records(calendar_events, state.client_sd, palm_user_id, device_kind(sys_info))

        {:reply, reply, state}

      {:error, reason} ->
        Logger.error("Failed to query unsynced events: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  @doc """
  Lists CalendarEvents that need syncing for a specific Palm device.

  Returns events that match all of these conditions:
  1. Not excluded by the sync window: by default an event whose end date
     is in the past is not a push candidate — exclusion is not an error
     and leaves no join row; the sync_expired flag overrides the window.
  2. Not carrying the deleted flag — a deleted event must never reach the
     write path.
  3. Join-row state (the original conditions): no join row exists yet
     (new event, will use rec_id=0), rec_id == 0 (previous write failed,
     retry), or version > last_synced_version (event updated, keep the rec_id).
  """
  def list_unsynced_for_device(palm_user_id) do
    with {:ok, all_events} <- Ash.read(CalendarEvent),
         {:ok, sync_statuses} <- read_sync_statuses(palm_user_id) do
      # A palm_user with zero join rows means every event will come back as
      # unsynced with rec_id=0 — the correct behavior only right after
      # onboarding or a re-onboarding join reset, when a full clean push is
      # exactly what the device needs. It would ALSO be the visible symptom
      # of the join table silently losing data, so leave a breadcrumb here
      # instead of changing the behavior: this is the amplifier's decision
      # point and the log is the only way to tell the two cases apart after
      # the fact.
      if sync_statuses == [] do
        Logger.warning(
          "palm_user #{palm_user_id} has no ek_calendar_datebook_sync_status rows; " <>
            "returning all #{length(all_events)} calendar events for a full push. " <>
            "Expected on first sync after onboarding; if this is NOT a freshly " <>
            "onboarded or re-onboarded device, the sync status data may have been lost."
        )
      end

      synced_map =
        sync_statuses
        |> Enum.map(fn status -> {status.calendar_event_id, status} end)
        |> Map.new()

      unsynced =
        all_events
        |> apply_sync_window()
        |> Enum.reject(&deleted?/1)
        |> Enum.filter(&unsynced?(synced_map, &1))
        |> Enum.map(fn event -> {event, rec_id_for(synced_map, event)} end)

      {:ok, unsynced}
    end
  end

  # The sync window law: by default the push list excludes events whose end
  # date is already past — the window exists to keep the number of device
  # records small, so a full lifetime of stale history never lands on the
  # device. The sync_expired flag (see its DANGEROUS FLAG documentation in
  # config/config.exs — testing and edge cases only) returns every event
  # regardless of date.
  defp apply_sync_window(events) do
    if Application.get_env(:palm_sync_4_mac, :sync_expired, false) do
      events
    else
      now = DateTime.utc_now()
      Enum.filter(events, &(DateTime.compare(&1.end_date, now) != :lt))
    end
  end

  # The deletion law's push exclusion: a deleted event is never a push
  # candidate — a deleted event reaching the write path is a contract
  # violation. The attribute is nullable, so only an explicit true counts
  # as deleted.
  defp deleted?(%CalendarEvent{deleted: deleted}), do: deleted == true

  defp unsynced?(synced_map, event) do
    case Map.get(synced_map, event.id) do
      nil -> true
      %{rec_id: 0} -> true
      %{last_synced_version: v} when v < event.version -> true
      _ -> false
    end
  end

  defp rec_id_for(synced_map, event) do
    case Map.get(synced_map, event.id) do
      %{rec_id: id} -> id
      _ -> 0
    end
  end

  defp read_sync_statuses(palm_user_id) do
    EkCalendarDatebookSyncStatus
    |> Ash.Query.filter(palm_user_id == ^palm_user_id)
    |> Ash.read()
  end

  defp device_kind(%PilotSysInfo{rom_version: rom_version}) when rom_version >= @calendar_rom_min,
    do: :calendar

  defp device_kind(%PilotSysInfo{}), do: :datebook

  defp db_name(:calendar), do: @calendar_db
  defp db_name(:datebook), do: @datebook_db

  # The version split's write side: each device kind writes through its own
  # record NIF. Both share the wire shape, but the record layouts differ
  # (the CalendarDB path carries the native location field, for example),
  # so the paths must never be mixed.
  defp write_record(client_sd, db_handle, appointment, :calendar),
    do: Pidlp.write_calendar_record(client_sd, db_handle, appointment)

  defp write_record(client_sd, db_handle, appointment, :datebook),
    do: Pidlp.write_datebook_record(client_sd, db_handle, appointment)

  defp write_records(calendar_events, client_sd, palm_user_id, device_kind) do
    mode = OpenDbMode.build([:read, :write])

    case Pidlp.open_db(client_sd, 0, mode, db_name(device_kind)) do
      {:ok, _client_sd, db_handle} ->
        summary =
          write_all(calendar_events, client_sd, db_handle, palm_user_id, device_kind)

        Pidlp.close_db(client_sd, db_handle)
        {:ok, summary}

      {:error, _client_sd, _result, message} ->
        # Every pending event gets a failed join row so the next sync
        # retries them; nothing pending is lost either way.
        Enum.each(calendar_events, fn {%CalendarEvent{} = event, _rec_id} ->
          upsert_join_row(palm_user_id, event.id, 0, event.version, false)
        end)

        if device_kind == :calendar do
          # The CalendarDB law: no fallback to DatebookDB. The Garnet
          # Calendar application creates its database lazily on first
          # launch, which is why the database can genuinely be missing on a
          # 5.2+ device — and why the remediation is to open the app once.
          Logger.error(
            "CalendarDB-PDat did not open on this Palm OS 5.2+ device (#{message}); " <>
              "stopping the sync for this worker. " <>
              "Start the Calendar application once on the device and sync again."
          )

          {:error, :calendar_db_unavailable}
        else
          Logger.error("Failed to open DatebookDB: #{message}; failing all pending join rows")
          {:ok, empty_summary()}
        end
    end
  end

  # Every push candidate converts and writes; the summary collects the
  # converter's collectable warnings and the per-event failure payloads
  # (A3 plain maps: %{reason, headline, date}) for the caller's report.
  defp write_all(calendar_events, client_sd, db_handle, palm_user_id, device_kind) do
    ctx = conversion_ctx(device_kind)

    results =
      Enum.map(calendar_events, fn {event, rec_id} ->
        convert_and_write(event, rec_id, client_sd, db_handle, palm_user_id, ctx, device_kind)
      end)

    %{
      warnings:
        results
        |> Enum.filter(&match?({:ok, _}, &1))
        |> Enum.flat_map(fn {:ok, warnings} -> warnings end),
      failed: for({:error, payload} <- results, do: payload)
    }
  end

  # One push candidate: convert, then either write it and update the join
  # row on the NIF result, or — when the converter stopped with a named
  # error (a missing day frame, an unrepresentable recurrence, an
  # out-of-range date) — log the payload and record the failure in the
  # join row. rec_id stays 0 and the next sync retries; the failure
  # clears by itself once the event or the device read is fixed.
  defp convert_and_write(event, rec_id, client_sd, db_handle, palm_user_id, ctx, device_kind) do
    case DatebookAppointment.from_calendar_event(event, rec_id, ctx) do
      {:ok, datebook_appointment, warnings} ->
        write_record_and_update_join(
          {event, datebook_appointment},
          client_sd,
          db_handle,
          palm_user_id,
          device_kind
        )

        {:ok, warnings}

      {:error, payload} ->
        Logger.warning(
          "Not writing event #{inspect(payload.headline)} on #{payload.date}: " <>
            inspect(payload.reason)
        )

        upsert_join_row(palm_user_id, event.id, 0, event.version, false)
        {:error, %{reason: payload.reason, headline: payload.headline, date: payload.date}}
    end
  end

  # The per-sync conversion context. The device kind comes from the
  # rom_version split (Gate D-2) and drives the converter's note/location
  # assembly. The day-frame hours stay nil in this task — reading them over
  # the NIF surface is the next task — so the converter's R2 gate stops
  # every all-day push candidate with :day_frame_unavailable (failed join
  # row, retried next sync) until that lands; timed events convert and
  # write normally meanwhile. That is the law-compliant interim: no
  # factory-default frame would ever be guessed.
  defp conversion_ctx(device_kind) do
    %{device_kind: device_kind, day_start_hour: nil, day_end_hour: nil}
  end

  defp empty_summary, do: %{warnings: [], failed: []}

  # Each write attempt creates or updates a join row to track sync status
  defp write_record_and_update_join(
         {%CalendarEvent{} = calendar_event, %DatebookAppointment{} = datebook_appointment},
         client_sd,
         db_handle,
         palm_user_id,
         device_kind
       ) do
    case write_record(client_sd, db_handle, datebook_appointment, device_kind) do
      {:ok, _client_sd, _result, rec_id} ->
        Logger.info("Wrote #{datebook_appointment.description} to Palm, rec_id: #{rec_id}")

        upsert_join_row(palm_user_id, calendar_event.id, rec_id, calendar_event.version, true)

      {:error, _client_sd, _result, message} ->
        Logger.error("Error writing #{datebook_appointment.description} to Palm: #{message}")

        upsert_join_row(palm_user_id, calendar_event.id, 0, calendar_event.version, false)
    end
  end

  defp upsert_join_row(palm_user_id, calendar_event_id, rec_id, last_synced_version, success) do
    EkCalendarDatebookSyncStatus
    |> Ash.Changeset.for_create(:create_or_update, %{
      palm_user_id: palm_user_id,
      calendar_event_id: calendar_event_id,
      rec_id: rec_id,
      last_synced_version: last_synced_version,
      last_sync_success: success
    })
    |> Ash.create()
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.error("Failed to upsert join row: #{inspect(reason)}")
    end
  end
end

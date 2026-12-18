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
  the converter's collectable warnings and the category warnings as
  %{flag, event} maps (the flag plus the full stored event, per the
  collectable payload law), and the per-event failures as
  {:error, reason, event} tuples (the converter's named error plus the
  full event, so a future UI can show and repair without a re-fetch).
  Per-event failures also land in their join rows (rec_id 0, retried
  next sync) — the summary is reporting, not the retry mechanism.
  """

  use GenServer

  require Logger
  require Ash.Query

  alias PalmSync4Mac.Comms.Pidlp
  alias PalmSync4Mac.Comms.Pidlp.CategorySlot
  alias PalmSync4Mac.Comms.Pidlp.DatebookAppointment
  alias PalmSync4Mac.Comms.Pidlp.PilotSysInfo
  alias PalmSync4Mac.Dlp.OpenDbMode
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.Entity.SyncStatus.EkCalendarDatebookSyncStatus
  alias PalmSync4Mac.EventKit.RecurrenceMapper
  alias PalmSync4Mac.Utils.Iso88591
  alias PalmSync4Mac.Utils.TMTime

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

    with {:ok, calendar_events} <- list_unsynced_for_device(palm_user_id),
         {:ok, deletions} <- pending_deletions(palm_user_id) do
      if calendar_events == [] and deletions == [] do
        Logger.info(
          "No unsynced events and no pending deletions for palm_user_id: #{palm_user_id}"
        )

        {:reply, {:ok, empty_summary()}, state}
      else
        reply =
          write_records(
            calendar_events,
            deletions,
            state.client_sd,
            palm_user_id,
            device_kind(sys_info)
          )

        {:reply, reply, state}
      end
    else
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
  #
  # For a push candidate that carries a recurrence rule, the candidate's
  # end date under this law is the RULE's repeat end (amend f227c4b,
  # VERIFY ruling 2, 2026-12-18): the UNTIL date, the computed COUNT end,
  # or the device horizon 2031-12-31 when the rule has no end. A collapsed
  # series row keeps the instants of one fetched occurrence, so windowing
  # on the stored end instant would exclude a synced series permanently
  # once that instant passes — occurrence deletes and rule edits would
  # never re-write the device record.
  #
  # A rule the mapper cannot classify has no computable repeat end; it
  # falls to the law's no-end case (the device horizon) and stays in the
  # window, so the converter's branch-1.2 refusal collectable keeps
  # surfacing instead of the candidate silently vanishing behind the
  # window. Interpretation flagged for VERIFY.
  defp apply_sync_window(events) do
    if Application.get_env(:palm_sync_4_mac, :sync_expired, false) do
      events
    else
      now = DateTime.utc_now()
      Enum.filter(events, &in_window?(&1, now))
    end
  end

  # The rule-less candidate keeps the plain instant comparison.
  defp in_window?(%CalendarEvent{recurrence_rule: nil} = event, now) do
    DateTime.compare(event.end_date, now) != :lt
  end

  # The rule-carrying candidate windows on the rule's repeat end. Both the
  # rule's base (the event's begin) and the window's "today" come from the
  # Mac-local broken-down time — the same TMTime frame the converter
  # derives every span date from (the E2 resolution) — so the date
  # comparison is like for like.
  defp in_window?(%CalendarEvent{recurrence_rule: rule} = event, now) when is_map(rule) do
    case RecurrenceMapper.repeat_end(rule, device_local_date(event.start_date)) do
      {:ok, repeat_end} ->
        Date.compare(repeat_end, device_local_date(now)) != :lt

      :unrepresentable ->
        true
    end
  end

  defp device_local_date(%DateTime{} = instant) do
    tm = TMTime.unix_to_tm(DateTime.to_unix(instant))
    Date.new!(tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday)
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

  # The deletion pass's input: deleted events that carry a join row for
  # this device. The pass runs regardless of the sync window — the
  # deletion law has no date qualifier, and a past deleted event must not
  # leave an orphaned device record. The push-list exclusion already
  # guarantees a deleted event never reaches the write path, so the join
  # row is the only thing tying a device record to a deleted event.
  defp pending_deletions(palm_user_id) do
    with {:ok, all_events} <- Ash.read(CalendarEvent),
         {:ok, sync_statuses} <- read_sync_statuses(palm_user_id) do
      rows = Map.new(sync_statuses, &{&1.calendar_event_id, &1})

      deletions =
        all_events
        |> Enum.filter(&(&1.deleted == true))
        |> Enum.flat_map(&join_row_pair(rows, &1))

      {:ok, deletions}
    end
  end

  defp join_row_pair(rows, event) do
    case Map.get(rows, event.id) do
      %{} = join_row -> [{event, join_row}]
      nil -> []
    end
  end

  # The deletion law's join-row lifecycle, one deleted event at a time.
  # A recurring series is ONE device record, so deleting the CalendarEvent
  # deletes that one record — nothing else is needed. (A single deleted
  # occurrence is not a deleted event at all: Apple updates the series
  # with a new exception date and a version bump, and the ordinary update
  # path re-writes the record in place under its existing rec_id.)
  defp deletion_pass(client_sd, db_handle, deletions) do
    Enum.each(deletions, fn {event, join_row} ->
      if join_row.rec_id == 0 do
        # rec_id 0 means the event never successfully landed on the device
        # (a failed or skipped write left the row at its default), so
        # there is no device record to delete: clean the join row and
        # move on.
        destroy_join_row(join_row, event)
      else
        delete_device_record(client_sd, db_handle, event, join_row)
      end
    end)
  end

  defp delete_device_record(client_sd, db_handle, event, join_row) do
    case Pidlp.delete_record(client_sd, db_handle, join_row.rec_id) do
      {:ok, _client_sd, _result} ->
        # The device record is gone; the join row must go with it, or the
        # next sync would try to delete a phantom record.
        destroy_join_row(join_row, event)

      {:not_found, _client_sd} ->
        # The law: the device answering "record not found" is a
        # success-shaped outcome — the record is already gone, so the
        # join row is removed — and the law also demands the warning,
        # because a missing record can mean a device reset or an on-device
        # edit, and the log is the only trace that distinguishes those
        # from a clean delete.
        Logger.warning(
          "The device reported record not found for #{inspect(event.title)} " <>
            "(rec_id #{join_row.rec_id}); treating the delete as success and removing the join row"
        )

        destroy_join_row(join_row, event)

      {:error, _client_sd, _result, message} ->
        # Any other failure keeps the join row untouched: the event stays
        # deleted and the row keeps its rec_id, so the next sync finds the
        # pair again and retries the delete automatically.
        Logger.error(
          "Failed to delete the device record for #{inspect(event.title)} " <>
            "(rec_id #{join_row.rec_id}): #{message}; the join row stays and the next sync retries"
        )
    end
  end

  # Removing the join row ends the device's association with the event. A
  # failed destroy only logs: the row then survives with its rec_id, and
  # the next sync's deletion pass retries the (idempotent) device delete
  # and this cleanup together.
  defp destroy_join_row(join_row, event) do
    case Ash.destroy(join_row) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to remove the join row for #{inspect(event.title)}: " <>
            inspect(reason) <> "; the next sync retries"
        )
    end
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

  defp write_records(calendar_events, deletions, client_sd, palm_user_id, device_kind) do
    mode = OpenDbMode.build([:read, :write])

    case Pidlp.open_db(client_sd, 0, mode, db_name(device_kind)) do
      {:ok, _client_sd, db_handle} ->
        # The pinned per-sync flow, one open serving both passes: the
        # deletion pass first (it needs only the handle), then the write
        # pass machinery — day frame, categories, writes, the batched
        # category flush — then close.
        deletion_pass(client_sd, db_handle, deletions)

        ctx = conversion_ctx(device_kind, read_day_frame(client_sd))

        case read_categories(client_sd, db_handle, calendar_events, palm_user_id) do
          {:ok, categories} ->
            {summary, categories} =
              write_all(
                calendar_events,
                client_sd,
                db_handle,
                palm_user_id,
                device_kind,
                ctx,
                categories
              )

            flush_categories(client_sd, db_handle, categories)
            Pidlp.close_db(client_sd, db_handle)
            {:ok, summary}

          :unavailable ->
            Pidlp.close_db(client_sd, db_handle)
            {:ok, empty_summary()}
        end

      {:error, _client_sd, _result, message} ->
        # Every pending event gets a failed join row so the next sync
        # retries them; nothing pending is lost either way.
        fail_all_pending(calendar_events, palm_user_id)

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

  defp fail_all_pending(calendar_events, palm_user_id) do
    Enum.each(calendar_events, fn {%CalendarEvent{} = event, _rec_id} ->
      upsert_join_row(palm_user_id, event.id, 0, event.version, false)
    end)
  end

  # The day-frame law: Day Start and Day End are read ONCE per sync from
  # the Date Book preferences of the connected device. The NIF already
  # folds every unusable shape (absent preference, the no-preference wire
  # answer, an unexpected struct version, a transport error) into
  # :missing / :error — both mean "no frame", and R2 forbids guessing
  # one: the ctx carries nil hours and the converter's pre-tree gate
  # then stops every all-day push candidate with :day_frame_unavailable
  # (logged, join row rec_id 0, retried next sync). Timed events never
  # consult the frame and are unaffected.
  defp read_day_frame(client_sd) do
    case Pidlp.read_datebook_prefs(client_sd) do
      {:ok, _client_sd, day_start_hour, day_end_hour} ->
        {day_start_hour, day_end_hour}

      {:missing, _client_sd} ->
        Logger.warning(
          "No usable Date Book day frame on the device; all-day events are skipped this " <>
            "sync and retried next sync. Timed events are unaffected."
        )

        :unavailable

      {:error, _client_sd, _result, message} ->
        Logger.warning(
          "Reading the Date Book day frame failed (#{message}); all-day events are skipped " <>
            "this sync and retried next sync. Timed events are unaffected."
        )

        :unavailable
    end
  end

  defp conversion_ctx(device_kind, {day_start_hour, day_end_hour}) do
    %{device_kind: device_kind, day_start_hour: day_start_hour, day_end_hour: day_end_hour}
  end

  defp conversion_ctx(device_kind, :unavailable) do
    %{device_kind: device_kind, day_start_hour: nil, day_end_hour: nil}
  end

  # The category list is the law's match table — every written record must
  # carry the category matching its calendar's name. If the list cannot be
  # read, no record can carry a truthful category: writing Unfiled instead
  # would be PERMANENT (the join row marks the event synced, and no later
  # sync re-categorizes an unchanged event). So the pass fails every
  # pending join row — nothing written this round, everything retried next
  # sync — the same shape as the DatebookDB open failure; no new error
  # atom is invented for an unnamed transport fault.
  defp read_categories(client_sd, db_handle, calendar_events, palm_user_id) do
    case Pidlp.read_app_info(client_sd, db_handle) do
      {:ok, _client_sd, slots, last_unique_id} ->
        {:ok, %{slots: slots, last_unique_id: last_unique_id, dirty?: false, cache: %{}}}

      {:error, _client_sd, _result, message} ->
        Logger.error(
          "Failed to read the device category block (#{message}); " <>
            "failing all pending events so nothing is written with an untruthful category"
        )

        fail_all_pending(calendar_events, palm_user_id)
        :unavailable
    end
  end

  # Every push candidate converts, resolves its calendar's category, then
  # writes; the summary collects the converter's collectable warnings plus
  # the category warnings and the per-event failure payloads (A3: warnings
  # as %{flag, event} maps, failures as {:error, reason, event} tuples —
  # the ratified collectable shapes, not the mapper's internal
  # headline-and-date forms). The category state threads
  # through the reduce so the list mutations of the whole pass batch into
  # ONE write-back. Per-event failures still land in their join rows
  # (rec_id 0) — the summary is reporting, not the retry mechanism.
  defp write_all(
         calendar_events,
         client_sd,
         db_handle,
         palm_user_id,
         device_kind,
         ctx,
         categories
       ) do
    {results, categories} =
      Enum.reduce(calendar_events, {[], categories}, fn {event, rec_id}, {results, categories} ->
        case DatebookAppointment.from_calendar_event(event, rec_id, ctx) do
          {:ok, appointment, warnings} ->
            # The category resolves only for a record that will actually be
            # written: a calendar whose every event fails conversion this
            # sync leaves the device category block untouched.
            {category, category_warnings, categories} = resolve_category(categories, event)
            appointment = %{appointment | category: category}

            write_record_and_update_join(
              {event, appointment},
              client_sd,
              db_handle,
              palm_user_id,
              device_kind
            )

            {[{:ok, warnings ++ category_warnings} | results], categories}

          {:error, reason, failed_event} ->
            Logger.warning(
              "Not writing event #{inspect(failed_event.title)} on #{event_local_date(failed_event)}: " <>
                inspect(reason)
            )

            upsert_join_row(palm_user_id, event.id, 0, event.version, false)

            # The collectable payload law: the failed entry is the
            # converter's {:error, reason, event} tuple, carried whole so
            # a future UI can show and repair the event without a re-fetch.
            {[{:error, reason, failed_event} | results], categories}
        end
      end)

    summary = %{
      warnings:
        results
        |> Enum.reverse()
        |> Enum.filter(&match?({:ok, _}, &1))
        |> Enum.flat_map(fn {:ok, warnings} -> warnings end),
      failed:
        results
        |> Enum.reverse()
        |> Enum.filter(&match?({:error, _, _}, &1))
    }

    {summary, categories}
  end

  # The Categories law, one calendar at a time. The Apple calendar name is
  # written to the device as a category, so the global encoding law covers
  # it: R5 lossy ISO-8859-1 substitution first — a substituted name
  # collects the already-cataloged :lossy_substitution warning for the
  # current event — then the 15-BYTE cut on the encoded name (the device
  # slot holds 15 bytes plus its null, and the single-byte codepage makes
  # the cut clean). Matching is byte-for-byte: no case folding, no
  # trimming. Two Apple calendars whose names cut to the same 15 bytes
  # share one Palm category — the cache turns the second lookup into a
  # hit instead of a second creation.
  defp resolve_category(categories, %CalendarEvent{} = event) do
    {encoded, lossy?} = Iso88591.encode_lossy(event.calendar_name || "")
    name = cut_15_bytes(encoded)

    # The collectable payload law: the category warning carries its flag
    # plus the full event, like every other warning the summary reports.
    warnings =
      if lossy? do
        [%{flag: :lossy_substitution, event: event}]
      else
        []
      end

    {id, fallback_warnings, categories} = category_id_for(name, event, categories)
    {id, warnings ++ fallback_warnings, categories}
  end

  # Returns the category id, the fallback warning (empty except in the
  # no-free-slot case), and the threaded category state.
  defp category_id_for(name, event, %{cache: cache} = categories) do
    matched = match_slot(categories.slots, name)
    free = free_slot(categories.slots)

    cond do
      name == "" ->
        # A calendar with no name cannot hold a category slot — an empty
        # slot name is indistinguishable from a free slot on the device.
        # Only reachable through port drift; Unfiled keeps the record
        # truthful rather than corrupting the block. Drift-only, so the
        # Logger warning alone carries it.
        Logger.warning(
          "Calendar of #{inspect(event.title)} carries no name; writing the record as Unfiled"
        )

        {0, [], categories}

      Map.has_key?(cache, name) ->
        {Map.fetch!(cache, name), [], categories}

      matched != nil ->
        {matched.id, [], %{categories | cache: Map.put(cache, name, matched.id)}}

      free != nil ->
        # free_slot yields {existing, index}.
        {id, categories} = create_category(elem(free, 1), name, categories)
        {id, [], categories}

      true ->
        # The law's fallback: all 16 slots taken — write Unfiled, log a
        # warning, AND return the collectable :unfiled_fallback warning
        # carrying the full event (VERIFY ruling 5, 2026-12-18: a UI will
        # exist; the user must see that the event landed in Unfiled and
        # why — an event in Unfiled with no user-visible cause is the
        # law's failure shape). The Logger warning stays.
        Logger.warning(
          "No free category slot for the calendar of #{inspect(event.title)} " <>
            "(#{inspect(name)}); writing the record as Unfiled"
        )

        {0, [%{flag: :unfiled_fallback, event: event}], categories}
    end
  end

  # Byte-for-byte match over the occupied slots — an empty name holds no
  # category, so empty slots never match.
  defp match_slot(slots, name),
    do: Enum.find(slots, fn slot -> slot.name != "" and slot.name == name end)

  # The first free slot, never slot 0: "Unfiled" owns it by device
  # convention and overwriting it would be catastrophic.
  defp free_slot(slots) do
    slots
    |> Enum.with_index()
    |> Enum.find(fn {slot, index} -> index > 0 and slot.name == "" end)
  end

  # Creating a category: the name goes into the first free slot, the
  # slot's rename flag is set so the device knows the name changed, and
  # the unique ID comes from the block's lastUniqueID bump — pi-appinfo.h
  # documents the device's own IDs as 0..127 with 0 fixed to Unfiled, so
  # the classic bump wraps 127 back to 1 (the same wrap pilot-link's
  # category-creating tools use). The mutation is batched in memory; ONE
  # write-back per sync carries the whole 16-slot list back, and the
  # in-memory list and cache update immediately so a second event of the
  # same calendar resolves to the same slot without a second creation.
  defp create_category(index, name, %{slots: slots, last_unique_id: last_unique_id} = categories) do
    id = next_unique_id(last_unique_id)
    slot = %CategorySlot{name: name, id: id, renamed: true}

    updated =
      categories
      |> Map.put(:slots, List.replace_at(slots, index, slot))
      |> Map.put(:last_unique_id, id)
      |> Map.put(:dirty?, true)
      |> Map.update!(:cache, &Map.put(&1, name, id))

    {id, updated}
  end

  defp next_unique_id(last_unique_id) when last_unique_id >= 127, do: 1
  defp next_unique_id(last_unique_id), do: last_unique_id + 1

  defp cut_15_bytes(name) when byte_size(name) > 15, do: binary_part(name, 0, 15)
  defp cut_15_bytes(name), do: name

  # ONE write-back per sync: the whole pass's in-memory mutations land in
  # a single write_app_info call carrying the full 16-slot list and the
  # bumped lastUniqueID (the NIF preserves the app-specific tail
  # byte-for-byte and refuses short lists). An untouched block is never
  # written. A failed write-back is logged loudly, and the already-written
  # records of THIS sync keep a dangling category byte: their slot never
  # landed on the device, so until the slot exists they show under no
  # category the device can name. The heal is deterministic and needs no
  # code here: the failed write also means the device's lastUniqueID never
  # advanced, so the next sync's re-read reports the same free-slot layout
  # and the same lastUniqueID, the slot creation runs again and recreates
  # the category with the SAME id — at which point the dangling bytes of
  # every already-written record point at a real, correctly named slot.
  # Only a write-back that fails on every sync forever (a deep transport
  # fault) leaves the dangle in place, and that is logged loudly here.
  defp flush_categories(_client_sd, _db_handle, %{dirty?: false}), do: :ok

  defp flush_categories(client_sd, db_handle, categories) do
    case Pidlp.write_app_info(client_sd, db_handle, categories.slots, categories.last_unique_id) do
      {:ok, _client_sd, _result} ->
        :ok

      {:error, _client_sd, _result, message} ->
        Logger.error(
          "Failed to write the device category block back (#{message}); " <>
            "created categories may be missing until the next sync"
        )

        :ok
    end
  end

  # The summary payloads carry the event's Mac-local date — the same
  # system-tz conversion the converter uses, never the raw UTC date.
  defp event_local_date(%CalendarEvent{} = event) do
    event.start_date
    |> DateTime.to_unix()
    |> TMTime.unix_to_tm()
    |> then(&Date.new!(&1.tm_year + 1900, &1.tm_mon + 1, &1.tm_mday))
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

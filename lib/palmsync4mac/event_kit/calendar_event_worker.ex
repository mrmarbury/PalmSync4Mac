defmodule PalmSync4Mac.EventKit.CalendarEventWorker do
  @moduledoc """
  This module is responsible for retrieving and storing calendar events retrieved through the PortHandler.
  """
  use GenServer

  require Logger

  alias PalmSync4Mac.EventKit.SeriesExceptions
  alias PalmSync4Mac.Utils.AlarmPicker

  # defaults
  @calendars []
  @interval 13

  def start_link(calendars \\ @calendars, interval \\ @interval)
      when is_list(calendars) and is_integer(interval) do
    GenServer.start_link(__MODULE__, [calendars: calendars, interval: interval], name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Logger.info(
      "#{__MODULE__} started - Starting Autosync for Calendars #{Enum.join(opts[:calendars], ",")} with interval #{opts[:interval]}"
    )

    Process.send(self(), :auto_sync, [])
    {:ok, opts}
  end

  @impl true
  def handle_info(:auto_sync, state) do
    Logger.info("Autosyncing Calendars")

    synced_cals = state[:calendars]
    sync_interval = state[:interval]

    case synced_cals do
      [] ->
        Logger.info("Fetching all Events)")
        sync_calendar(nil, sync_interval)

      _ ->
        Logger.info("Fetching Events for: #{Enum.join(synced_cals, ", ")}")

        Enum.each(synced_cals, fn cal ->
          sync_calendar(cal, sync_interval)
        end)
    end

    schedule_sync()
    {:noreply, state}
  end

  defp schedule_sync do
    Process.send_after(self(), :auto_sync, :timer.minutes(1))
  end

  ### Business Logic

  defp sync_calendar(calendar, interval) do
    default = Application.fetch_env!(:palm_sync_4_mac, :default_alarm_seconds)

    case PalmSync4Mac.EventKit.PortHandler.get_events(interval, calendar) do
      {:ok, data} ->
        # The series-exceptions law: derive every recurring series'
        # exception dates fresh from THIS fetch before the upsert loop
        # runs. The derived set replaces whatever the rows stored — never
        # accumulates — and landing it is what makes the upsert condition
        # re-write the series (exception_dates is part of the stale check)
        # so the device record picks the dates up on the next write pass.
        # All unmodified occurrences of a series share one apple_event_id,
        # so the loop collapses them into one row and every plain-id
        # upsert below carries the same derived set.
        derived = SeriesExceptions.derive(data["events"], interval)

        Enum.each(data["events"], fn cal_date ->
          {raw_alarms, cleaned} = clean_event_alarms(cal_date, default)
          log_alarm_cleaning(cal_date["apple_event_id"], raw_alarms)
          classification = clean_event_classification(cal_date)
          classification = derived_exceptions(derived, cal_date, classification)

          try do
            PalmSync4Mac.Entity.EventKit.CalendarEvent
            |> Ash.Changeset.new()
            |> Ash.Changeset.set_argument(:new_last_modified, cal_date["last_modified"])
            |> Ash.Changeset.set_argument(:new_alarms_seconds, cleaned)
            |> Ash.Changeset.set_argument(:new_is_all_day, classification.is_all_day)
            |> Ash.Changeset.set_argument(:new_recurrence_rule, classification.recurrence_rule)
            |> Ash.Changeset.set_argument(:new_exception_dates, classification.exception_dates)
            |> Ash.Changeset.set_argument(
              :new_multi_recurrence_rule,
              classification.multi_recurrence_rule
            )
            |> Ash.Changeset.for_create(
              :create_or_update,
              event_params(cal_date, cleaned, classification)
            )
            |> Ash.create!()
          rescue
            # upserts throw when the resource is stale. Which in this case means that nothing has
            # changed and we dont need to update. So for now we rescue and log
            reason ->
              Logger.warning("Failed to create or update calendar event: #{inspect(reason)}")
          end
        end)

      {:error, reason} ->
        Logger.error("Error syncing calendar events: #{inspect(reason)}")
    end
  end

  # A recurring series' exceptions are DERIVED, never taken from the
  # wire (macOS has no exception surface to send): the fetch's port value
  # is always empty, and the derived set overwrites it. Events the
  # derivation has no entry for (plain events, rule-less payloads from a
  # stale port binary) keep the classification cleaner's verdict.
  defp derived_exceptions(derived, cal_date, classification) do
    case Map.fetch(derived, cal_date["apple_event_id"]) do
      {:ok, dates} -> %{classification | exception_dates: dates}
      :error -> classification
    end
  end

  # Trust boundary for the port payload: the Swift port normally delivers
  # alarm offsets as a list of integers, but protocol drift or a stale port
  # binary could produce anything else. A malformed value must degrade to
  # "no alarms" with a debug note — never crash the worker, which would
  # abort the sync of every remaining calendar. A nil key already means
  # "no alarms" and stays silent. Returns the raw (made-safe) list for the
  # debug logging alongside the cleaned list, so a non-list payload is
  # treated exactly like "no alarms" everywhere downstream.
  defp clean_event_alarms(cal_date, default) do
    case cal_date["alarms_seconds"] do
      nil ->
        {[], []}

      raw when is_list(raw) ->
        {raw, AlarmPicker.clean(raw, default: default)}

      raw ->
        Logger.debug(
          "alarms_seconds for event #{inspect(cal_date["apple_event_id"])} is not a list " <>
            "(got #{inspect(raw)}); storing no alarms"
        )

        {[], []}
    end
  end

  # The attribute params sent to create_or_update. Built from the raw payload
  # with the cleaned values merged over their keys, so a degraded payload
  # stores exactly what the upsert mirror arguments compare against. Two
  # port keys are dropped because no resource attribute exists for them:
  # the port still sends "calendar_timezone" (engineer decision: macOS
  # EventKit exposes no calendar-timezone API, so the field was removed
  # from the contract), and the e1-impl-a payload's "is_detached" and
  # "occurrence_date" carry the detached-occurrence signals the exception
  # DERIVATION consumes (SeriesExceptions.derive/3) — they are derivation
  # inputs, not stored state, so Ash >= 3.37 would reject them as
  # NoSuchInput if they reached the changeset.
  defp event_params(cal_date, cleaned_alarms, classification) do
    cal_date
    |> Map.merge(%{
      "alarms_seconds" => cleaned_alarms,
      "is_all_day" => classification.is_all_day,
      "recurrence_rule" => classification.recurrence_rule,
      "exception_dates" => classification.exception_dates,
      "multi_recurrence_rule" => classification.multi_recurrence_rule
    })
    |> Map.drop(["calendar_timezone", "is_detached", "occurrence_date"])
  end

  # Trust boundary for the port payload's classification keys, mirroring
  # clean_event_alarms/2. The Swift port normally delivers a boolean, a rule
  # object or null, a list of YYYY-MM-DD strings, and a boolean — but a port
  # binary older than the classification payload omits all four keys, and
  # protocol drift could deliver anything else. A malformed value degrades
  # to the same safe default a missing key already means (false, nil, [],
  # false) with a debug note; a missing key IS that default and stays
  # silent. The cleaned values feed both the stored attributes and the
  # new_* upsert mirror arguments, so a degraded payload goes stale on
  # re-sync exactly the way it stores. Nothing here raises: a crash would
  # abort the sync of every remaining calendar and repeat on the next
  # autosync tick.
  defp clean_event_classification(cal_date) do
    event_id = cal_date["apple_event_id"]

    %{
      is_all_day: clean_is_all_day(cal_date["is_all_day"], event_id),
      recurrence_rule: clean_recurrence_rule(cal_date["recurrence_rule"], event_id),
      exception_dates: clean_exception_dates(cal_date["exception_dates"], event_id),
      multi_recurrence_rule:
        clean_multi_recurrence_rule(cal_date["multi_recurrence_rule"], event_id)
    }
  end

  # Date strings inside exception_dates are deliberately NOT validated here:
  # the {:array, :date} attribute cast catches an unparseable entry as a
  # changeset error, which the existing rescue branch turns into a skipped
  # event (retried next sync) instead of silently dropping one occurrence
  # from a recurring event.
  defp clean_exception_dates(nil, _event_id), do: []

  defp clean_exception_dates(raw, _event_id) when is_list(raw), do: raw

  defp clean_exception_dates(raw, event_id) do
    Logger.debug(
      "exception_dates for event #{inspect(event_id)} is not a list " <>
        "(got #{inspect(raw)}); storing no exception dates"
    )

    []
  end

  # A plain map is the port's serialized rule object and is stored verbatim
  # (fixed literal keys, nils included) — the converter's RecurrenceMapper
  # reads it back from the stored resource. Structs are excluded: they are
  # not JSON-encodable and would fail at the :map dump, so they degrade to
  # "no rule" like any other malformed shape.
  defp clean_recurrence_rule(nil, _event_id), do: nil

  defp clean_recurrence_rule(raw, _event_id) when is_map(raw) and not is_struct(raw), do: raw

  defp clean_recurrence_rule(raw, event_id) do
    Logger.debug(
      "recurrence_rule for event #{inspect(event_id)} is not a rule object " <>
        "(got #{inspect(raw)}); storing no recurrence rule"
    )

    nil
  end

  defp clean_is_all_day(nil, _event_id), do: false

  defp clean_is_all_day(raw, _event_id) when is_boolean(raw), do: raw

  defp clean_is_all_day(raw, event_id) do
    Logger.debug(
      "is_all_day for event #{inspect(event_id)} is not a boolean " <>
        "(got #{inspect(raw)}); storing false"
    )

    false
  end

  defp clean_multi_recurrence_rule(nil, _event_id), do: false

  defp clean_multi_recurrence_rule(raw, _event_id) when is_boolean(raw), do: raw

  defp clean_multi_recurrence_rule(raw, event_id) do
    Logger.debug(
      "multi_recurrence_rule for event #{inspect(event_id)} is not a boolean " <>
        "(got #{inspect(raw)}); storing false"
    )

    false
  end

  # Cleaning events (discarded positives, default substitution) are routine
  # data bookkeeping, not sync progress: they log at :debug level only so
  # they never pollute the default :info sync output.
  defp log_alarm_cleaning(apple_event_id, raw_alarms) do
    positive_count = Enum.count(raw_alarms, &(&1 > 0))

    if positive_count > 0 do
      Logger.debug(
        "Discarded #{positive_count} positive alarm offset(s) for event #{inspect(apple_event_id)}"
      )
    end

    if raw_alarms != [] and Enum.all?(raw_alarms, &(&1 > 0)) do
      Logger.debug(
        "All alarm offsets positive for event #{inspect(apple_event_id)}, substituted default alarm"
      )
    end
  end
end

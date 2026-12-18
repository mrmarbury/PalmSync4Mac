defmodule PalmSync4Mac.EventKit.SeriesExceptions do
  @moduledoc """
  Derives the exception dates of recurring series from the events one
  fetch returned — fresh on every sync, with the derived set REPLACING
  the stored set (the amended series-exceptions law, 2026-12-02).

  macOS EventKit carries no exception or EXDATE surface; the only
  observable signals are the detached-event identifier and the absence
  of a predicted occurrence, so the derivation reads exactly those:

    - An **edited occurrence** arrives as its own fetched event with
      `is_detached` set and an identifier of the form
      `<series-identifier>/RID=<number>`. The system links it to its
      series by stripping the `/RID=...` suffix, and accepts the match
      only when the prefix is the identifier of an event the same fetch
      returned — never a guessed link. The detached event's
      `occurrence_date` is the originally scheduled date, which becomes
      one of the series' exception dates; the detached event itself
      syncs standalone under its own verbatim identifier (the plain
      upsert path already gives it its own row).

    - A **deleted occurrence** leaves no trace: the series rule is
      unchanged and the date is simply absent from the fetch. The
      derivation detects it by expansion — `RecurrenceMapper.occurrence_dates/3`
      expands the series' rule (as this fetch delivers it) across the
      fetch window, and every predicted occurrence date the fetch does
      not return becomes an exception date. The diff applies only
      inside the window: a predicted occurrence outside it is never
      claimed deleted.

  Because the derived set is rebuilt from scratch each sync and
  replaces the stored set, a wrong entry from one sync — a transient
  fetch gap, an expansion mismatch — disappears on the next sync that
  sees the occurrence. The replacement lands through the ordinary
  `create_or_update` upsert: `exception_dates` is part of its
  staleness condition, so a changed derived set forces the row update
  and bumps the version, and the write pass re-writes the device record
  in place under its existing rec_id.

  An **unlinkable** detached event — one whose identifier prefix matches
  no fetched event — is never an exception source; it still syncs
  standalone, and the derivation logs a Logger warning naming it (a
  Logger warning only, per the law's letter — no new UI collectable).

  Nil-safety: a series with no rule gets no absence diff (and can
  never appear in the derived map — it has no occurrences to except); a
  detached event with a JSON-null `occurrence_date` contributes
  nothing; a fetch from a port binary older than the e1-impl-a payload
  (no `is_detached`, no `occurrence_date`, no classification keys)
  derives nothing at all. Nothing here raises on drift: a malformed
  event degrades to "no signal" so one bad payload can never abort the
  sync of every remaining event.

  The anchor of the expansion is the EARLIER of the series' stored row's
  start date and the earliest occurrence the fetch returned. The stored
  anchor matters because the upsert collapse freezes a series' row at
  the first occurrence it ever saw (unchanged re-syncs go stale), and
  the frozen anchor is what lets the diff see a deleted occurrence that
  predates everything this fetch returned. When a rule edit resets the
  anchor, the derivation effects are deterministic for a given stored
  base: the expansion runs the fresh rule's own arithmetic from whatever
  base the stored row and the fetch supply, and the fresh-replacement
  clause swaps the whole stored exception set for the newly derived one —
  a one-sync mismatch cancels by construction on the next derivation, it
  is not repaired by any code here. The base-dependent shapes where a
  stored base could distort the expansion (monthly-by-date days 29-31,
  a yearly February 29) are refused outright by the mapper's
  representability gate (VERIFY ruling 1, 2026-12-18), so they never
  reach the expansion at all.
  """

  require Logger
  require Ash.Query

  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.EventKit.RecurrenceMapper
  alias PalmSync4Mac.Utils.TMTime

  # The observed macOS encoding of a detached occurrence's identifier:
  # the series identifier plus the recurrence id. It is an observed
  # encoding, not a documented Apple contract — the prefix-must-match
  # guard is the containment.
  @rid_suffix "/RID="

  @doc """
  Derives every fetched recurring series' exception dates as
  `YYYY-MM-DD` strings, keyed by the series' plain apple_event_id,
  sorted and deduplicated. Series with nothing derived map to an empty
  list — the empty entry is what makes the replacement erase a stale
  stored set. `today` pins the fetch window's start (the port fetches
  from today's local midnight); it defaults to the Mac-local clock.
  """
  @spec derive([map()], non_neg_integer(), Date.t()) :: %{
          optional(String.t()) => [String.t()]
        }
  def derive(events, interval, today \\ local_today())
      when is_list(events) and is_integer(interval) and interval >= 0 and is_struct(today, Date) do
    window_end = Date.add(today, interval)

    plain = events |> Enum.reject(&detached?/1) |> Enum.filter(&binary_id?/1)
    plain_ids = plain |> Enum.map(& &1["apple_event_id"]) |> MapSet.new()
    groups = Enum.group_by(plain, & &1["apple_event_id"])
    detached = Enum.filter(events, &detached?/1)

    {linked, unlinkable} = link_detached(detached, plain_ids)
    stored = stored_anchors(Map.keys(groups))

    derived =
      groups
      |> Enum.filter(fn {_id, group} -> first_rule(group) != nil end)
      |> Enum.map(fn {id, group} ->
        {id, series_exceptions(id, group, today, window_end, stored, linked)}
      end)
      |> Map.new()

    warn_unlinkable(unlinkable)

    derived
  end

  @doc """
  The Mac-local date the fetch window starts at. The Swift port fetches
  from today's local midnight, so the derivation's window must begin at
  the same local date — never `Date.utc_today/0`, which is wrong on a
  Mac whose local day differs from the UTC day.
  """
  @spec local_today() :: Date.t()
  def local_today do
    DateTime.utc_now()
    |> DateTime.to_unix()
    |> TMTime.unix_to_tm()
    |> then(&Date.new!(&1.tm_year + 1900, &1.tm_mon + 1, &1.tm_mday))
  end

  ## Detached events — the edited-occurrence source

  # A detached occurrence is identified by BOTH signals the probe
  # observed: is_detached set AND the /RID= marker in the identifier.
  # Either signal alone (a stale binary's missing key, drift) makes the
  # event plain, so nothing is ever linked on a guess.
  defp detached?(%{"is_detached" => true, "apple_event_id" => id})
       when is_binary(id),
       do: String.contains?(id, @rid_suffix)

  defp detached?(_), do: false

  defp binary_id?(%{"apple_event_id" => id}), do: is_binary(id)
  defp binary_id?(_), do: false

  # Links every detached event to its series, or reports it as
  # unlinkable. The link is accepted ONLY when the stripped prefix is
  # the identifier of an event this fetch returned; a detached event
  # whose occurrence_date is JSON-null contributes nothing but still
  # syncs standalone through the plain upsert path.
  defp link_detached(detached, plain_ids) do
    Enum.reduce(detached, {%{}, []}, &link_one(&1, plain_ids, &2))
  end

  defp link_one(event, plain_ids, {linked, unlinkable}) do
    id = event["apple_event_id"]
    prefix = series_prefix(id)

    if MapSet.member?(plain_ids, prefix) do
      case local_date(event["occurrence_date"]) do
        nil -> {linked, unlinkable}
        date -> {Map.update(linked, prefix, [date], &[date | &1]), unlinkable}
      end
    else
      {linked, [id | unlinkable]}
    end
  end

  # The identifier of the series a detached event belongs to: everything
  # before the first /RID= marker.
  defp series_prefix(id), do: id |> String.split(@rid_suffix) |> List.first()

  defp warn_unlinkable([]), do: :ok

  defp warn_unlinkable(ids) do
    Logger.warning(
      "Detached calendar event(s) #{inspect(Enum.sort(ids))} match no event " <>
        "the fetch returned; syncing them standalone without exception derivation"
    )
  end

  ## The absence diff — the deleted-occurrence source

  # One series' derived set: the union of its linked detached events'
  # originally scheduled dates and the predicted-but-absent window
  # dates, sorted and deduplicated so the same set compares equal
  # across syncs (the upsert condition is list equality).
  defp series_exceptions(id, group, window_start, window_end, stored, linked) do
    rule = first_rule(group)
    multi? = Enum.any?(group, &(&1["multi_recurrence_rule"] == true))
    returned = group |> returned_dates() |> MapSet.new()

    absence =
      if multi? do
        # A multi-rule series carries one stored rule of several —
        # expanding it would predict occurrences the other rules own.
        # Only the detached source still applies.
        []
      else
        absence_diff(id, rule, window_start, window_end, stored, returned)
      end

    (Map.get(linked, id, []) ++ absence)
    |> Enum.uniq()
    |> Enum.sort(Date)
    |> Enum.map(&Date.to_iso8601/1)
  end

  defp absence_diff(nil, _id, _window_start, _window_end, _stored, _returned), do: []

  defp absence_diff(id, rule, window_start, window_end, stored, returned) do
    anchor = anchor_date(id, returned, stored)

    if is_nil(anchor) do
      # Every payload instant was unparseable drift — no anchor, no
      # expansion, no guessed exceptions.
      []
    else
      case RecurrenceMapper.occurrence_dates(rule, anchor, window_end) do
        {:ok, dates} ->
          Enum.filter(dates, &in_window?(&1, window_start, window_end)) --
            MapSet.to_list(returned)

        :unrepresentable ->
          # The rule the device cannot hold still carries exceptions the
          # detached source can name; the absence diff simply cannot
          # expand it.
          []
      end
    end
  end

  # The expansion anchors at the EARLIER of the stored row's start date
  # and the earliest occurrence this fetch returned. The stored anchor
  # is frozen by the upsert collapse's stale-skip and reaches back
  # before the window, which is what catches a deleted occurrence older
  # than everything the fetch still has; the fetched anchor covers
  # series seen for the first time.
  defp anchor_date(id, returned, stored) do
    earliest =
      returned
      |> MapSet.to_list()
      |> Enum.sort(Date)
      |> List.first()

    earlier_of(Map.get(stored, id), earliest)
  end

  defp earlier_of(nil, b), do: b
  defp earlier_of(a, nil), do: a
  defp earlier_of(a, b), do: if(Date.compare(a, b) == :gt, do: b, else: a)

  # The Mac-local dates of the occurrences the fetch returned for the
  # series — the same system-tz conversion the converter uses (E2), so
  # payload instants and device dates can never disagree.
  defp returned_dates(group) do
    group
    |> Enum.map(&local_date(&1["start_date"]))
    |> Enum.reject(&is_nil/1)
  end

  # The first serialized rule object among the group's events: every
  # occurrence of a series carries the same rule, so the first map
  # found is the series' rule. Structs and other drift shapes are not
  # rule objects (mirroring the ingestion cleaner's gate).
  defp first_rule(group) do
    Enum.find_value(group, fn event ->
      rule = event["recurrence_rule"]
      if is_map(rule) and not is_struct(rule), do: rule
    end)
  end

  defp in_window?(date, window_start, window_end) do
    Date.compare(date, window_start) != :lt and Date.compare(date, window_end) != :gt
  end

  ## Stored anchors

  # The stored row of every fetched series, keyed by apple_event_id,
  # holding its Mac-local start date. A read failure degrades to "no
  # stored anchors" — the derivation still runs on fetch-anchored
  # expansion, and whatever mismatch that produces cancels by
  # construction on the next derivation (the fresh-replacement clause
  # swaps the whole stored set for the newly derived one; no code
  # repairs anything), so the sync must not abort over it.
  defp stored_anchors([]), do: %{}

  defp stored_anchors(ids) do
    query = Ash.Query.filter(CalendarEvent, apple_event_id in ^ids)

    case Ash.read(query) do
      {:ok, rows} ->
        Map.new(rows, fn row -> {row.apple_event_id, local_date_of_dt(row.start_date)} end)

      {:error, reason} ->
        Logger.warning(
          "Failed to read stored series anchors (#{inspect(reason)}); " <>
            "deriving on fetch-anchored expansion"
        )

        %{}
    end
  end

  ## Local dates (the E2 resolution — Mac system timezone, never raw UTC)

  defp local_date_of_dt(%DateTime{} = dt),
    do: dt |> DateTime.to_unix() |> TMTime.unix_to_tm() |> date_of_tm()

  # A payload instant string to its Mac-local date. Date-only strings
  # (drift) parse as themselves; anything unparseable is no signal.
  defp local_date(nil), do: nil

  defp local_date(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt |> DateTime.to_unix() |> TMTime.unix_to_tm() |> date_of_tm()
      {:error, _} -> Date.from_iso8601(value) |> ok_or_nil()
    end
  end

  defp local_date(_), do: nil

  defp ok_or_nil({:ok, date}), do: date
  defp ok_or_nil({:error, _}), do: nil

  defp date_of_tm(tm),
    do: Date.new!(tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday)
end

defmodule PalmSync4Mac.EventKit.RecurrenceMapper do
  @moduledoc """
  Classifies one stored recurrence rule (the canonical object the Swift
  port serialized for a single EKRecurrenceRule — see
  CalendarEvent.recurrence_rule) into the Palm Date Book repeat fields,
  or refuses it with the named error when the device cannot hold the rule
  without distortion.

  This module implements branch 1 of the contract's classification decision
  tree: the representability split between branches 1.1 and 1.2 lives in
  `classify/3`, and the repeat-end arithmetic (COUNT, UNTIL, forever)
  implements the 'Encoding and byte limits' date-word law. It is pure: no
  NIF calls, no repository, no process state. The multi-RRULE case
  (EventKit exposing more than one rule) is NOT classified here — the
  converter reads the stored multi_recurrence_rule marker and stops the
  write before this module runs.

  The caller passes the rule only when the event carries one; passing nil
  is a programming error and raises FunctionClauseError, because "no rule"
  is branch 2/3 of the decision tree (a plain or all-day record), not an
  unrepresentable rule.

  Reporting shapes: this module's returns carry its INTERNAL diagnostic
  forms — errors as %{reason, headline, date}, warnings as
  %{flag, headline, date}. The converter (DatebookAppointment) re-wraps
  both into the ratified collectable shapes before they leave the sync:
  errors as {:error, reason, event}, warnings as %{flag, event} (the
  collectable payload law — the UI collects the full stored event, never
  the mapper's internal headline-and-date detail).
  """

  alias PalmSync4Mac.Comms.Pidlp.DayOfMonthType
  alias PalmSync4Mac.Comms.Pidlp.RepeatType

  # The device date word holds 1904 through 2031 (7 bits of year counted
  # from 1904, 4 bits of month, 5 bits of day — verified against the
  # pilot-link pack/unpack code). Every date this module emits stays inside
  # the range on both ends: a repeat end beyond 2031 clamps to the last
  # device date, and an end before 1904 (only reachable through imported
  # calendar-file drift) clamps to the first.
  @device_min ~D[1904-01-01]
  @device_max ~D[2031-12-31]

  # Weekday codes as the port serializes them (RFC 5545 BYDAY naming,
  # uppercase). The list position IS the Palm bitmap slot: Sunday first,
  # matching the Sun-Sat order of the record's repeatDays byte and the
  # device's Sunday week start.
  @weekday_codes ~w(SU MO TU WE TH FR SA)

  @type repeat_fields :: %{
          repeat_type: integer(),
          repeat_frequency: integer(),
          repeat_days: list(integer()),
          repeat_day: integer(),
          repeat_weekstart: integer(),
          repeat_forever: boolean(),
          repeat_end: Date.t()
        }

  @type warning :: %{
          flag: :count_clamped | :repeat_end_clamped,
          headline: String.t(),
          date: Date.t()
        }

  @type unsupported :: %{
          reason: :unsupported_recurrence_rule,
          headline: String.t(),
          date: Date.t()
        }

  @spec classify(rule :: map(), base :: Date.t(), headline :: String.t()) ::
          {:ok, repeat_fields(), [warning()]} | {:error, unsupported()}
  def classify(rule, base, headline)
      when is_map(rule) and is_struct(base, Date) and is_binary(headline) do
    with {:ok, family} <- representable_family(rule, base),
         {:ok, forever?, repeat_end, warnings} <- end_fields(rule, base, family, headline) do
      {:ok, to_fields(family, forever?, repeat_end), warnings}
    else
      :error ->
        # Branch 1.2: nothing is written, and the failed join row keeps
        # rec_id 0 so the next sync retries — the failure clears by itself
        # once the user fixes the event. The payload below is the MAPPER'S
        # internal form (named reason plus the headline and base date it
        # diagnosed); the converter re-wraps it into the ratified
        # collectable shape {:error, reason, event} — the UI payload is
        # the full stored event, per the collectable payload law, and the
        # headline and date never leave this module's boundary.
        {:error, %{reason: :unsupported_recurrence_rule, headline: headline, date: base}}
    end
  end

  @doc """
  Predicts the occurrence dates of one stored recurrence rule from its base
  date through the given horizon date, inclusive — the fetch-window
  expansion the ingestion-side exception derivation diffs against. This is
  the same family arithmetic and the same COUNT/UNTIL end semantics
  `classify/3` writes to the device, exposed as a date list instead of
  device repeat fields: a rule that ends stops predicting at its last
  occurrence, and a rule the device cannot hold reports
  `:unrepresentable` instead of guessing, which callers treat as "no
  expansion" rather than an error. A horizon before the base expands to
  nothing.
  """
  @spec occurrence_dates(map(), Date.t(), Date.t()) :: {:ok, [Date.t()]} | :unrepresentable
  def occurrence_dates(rule, base, through)
      when is_map(rule) and is_struct(base, Date) and is_struct(through, Date) do
    with {:ok, family} <- representable_family(rule, base),
         # The headline below is only ever baked into warnings this call
         # discards: the converter reports the clamps to the user when it
         # classifies the same rule for writing.
         {:ok, forever?, repeat_end, _warnings} <- end_fields(rule, base, family, "") do
      # A rule with an end stops predicting at its last occurrence (the
      # same inclusive end classify/3 writes); a forever rule predicts
      # through the whole horizon. Both cap at whichever end comes first.
      limit = if forever?, do: through, else: earlier_date(repeat_end, through)

      {:ok,
       family
       |> occurrence_stream(base)
       |> Stream.take_while(&(Date.compare(&1, limit) != :gt))
       |> Enum.to_list()}
    else
      :error -> :unrepresentable
    end
  end

  @doc """
  The sync-window repeat end of one stored recurrence rule from its base
  date: the UNTIL date, the computed COUNT end, or 2031-12-31 (the device
  horizon) when the rule has no end. This is the amended sync-window law's
  single query into the mapper (VERIFY ruling 2, 2026-12-18): a push
  candidate that carries a rule windows on this date instead of its stored
  end instant, because a collapsed series row keeps the instants of one
  fetched occurrence and the instant passes while the rule still repeats.
  It runs on the same family arithmetic and the same end machinery
  `classify/3` writes to the device — one expansion engine, never a second
  one. A rule the mapper cannot classify answers `:unrepresentable`
  (the convention `occurrence_dates/3` set): the caller treats that as
  "no computable end" — the law's no-end case — rather than guessing.
  """
  @spec repeat_end(map(), Date.t()) :: {:ok, Date.t()} | :unrepresentable
  def repeat_end(rule, base) when is_map(rule) and is_struct(base, Date) do
    with {:ok, family} <- representable_family(rule, base),
         # The headline below is only ever baked into warnings this call
         # discards: the converter reports the clamps to the user when it
         # classifies the same rule for writing.
         {:ok, forever?, repeat_end, _warnings} <- end_fields(rule, base, family, "") do
      # A forever rule is the law's "no end" case: the window horizon is
      # the last date the device can hold. end_fields answers forever with
      # the base date (the field form the device record needs), so the
      # translation to the horizon happens here, at the window boundary.
      if forever?, do: {:ok, @device_max}, else: {:ok, repeat_end}
    else
      :error -> :unrepresentable
    end
  end

  ## Representability — decision tree branch 1.1 vs 1.2

  # The rule families the Date Book can hold. The interval travels inside
  # every family because it becomes the repeat frequency byte. The selector
  # shapes are per family: weekly carries a weekday bitmap, monthly-by-day
  # one ordinal weekday, monthly-by-date one day number, yearly nothing
  # (it repeats the base date).
  @typep family ::
           {:daily, interval :: pos_integer()}
           | {:weekly, pos_integer(), [weekday_index :: 0..6]}
           | {:monthly_by_day, pos_integer(), ordinal :: -1 | 1..4, 0..6}
           | {:monthly_by_date, pos_integer(), day :: 1..31}
           | {:yearly, pos_integer()}

  @spec representable_family(map(), Date.t()) :: {:ok, family()} | :error
  defp representable_family(rule, base) do
    with {:ok, interval} <- interval(rule["interval"]),
         :ok <- reject_global_selectors(rule) do
      family_fields(rule, base, interval)
    end
  end

  # The frequency byte is one byte: an interval above 255 cannot be written.
  # EventKit guarantees an interval of at least 1, so anything below it (or
  # not an integer at all) is protocol drift and is classified, not assumed.
  defp interval(interval) when is_integer(interval) and interval in 1..255,
    do: {:ok, interval}

  defp interval(_), do: :error

  # BYSETPOS, day-of-the-year and week-of-the-year selectors have no Date
  # Book representation for ANY frequency, so they are rejected before the
  # per-family shapes are examined.
  defp reject_global_selectors(rule) do
    if empty?(rule["set_positions"]) and empty?(rule["days_of_the_year"]) and
         empty?(rule["weeks_of_the_year"]) do
      :ok
    else
      :error
    end
  end

  defp empty?(nil), do: true
  defp empty?([]), do: true
  defp empty?(_), do: false

  # A daily rule repeats every Nth day, full stop. EventKit's daily
  # initializer carries no day selectors, so any selector on a daily rule
  # is drift that would distort the plain daily cadence if it were ignored
  # — the global law forbids writing approximate data, so the rule is
  # refused instead.
  defp family_fields(%{"frequency" => "daily"} = rule, _base, interval) do
    if empty?(rule["days_of_the_week"]) and empty?(rule["days_of_the_month"]) and
         empty?(rule["months"]) do
      {:ok, {:daily, interval}}
    else
      :error
    end
  end

  # A weekly rule selects weekdays. Ordinal BYDAY entries (a week number
  # other than 0/null) belong to monthly-by-day only — "first Monday of
  # every week" is not a weekly cadence, and the bitmap cannot encode an
  # ordinal, so such a rule is refused. Plain entries select days into the
  # 7-slot Sun-Sat bitmap; an empty selection repeats the event's own
  # weekday (EventKit's "every week" semantics), because an all-zero
  # bitmap would repeat on no day at all.
  defp family_fields(%{"frequency" => "weekly"} = rule, base, interval) do
    if empty?(rule["days_of_the_month"]) and empty?(rule["months"]) do
      case weekday_selection(rule["days_of_the_week"], base) do
        {:ok, weekdays} -> {:ok, {:weekly, interval, weekdays}}
        :error -> :error
      end
    else
      :error
    end
  end

  # A monthly rule is either by-day (one ordinal weekday) or by-date (one
  # day of the month) — never both (a union of the two selectors is
  # neither pure form), never none (nothing selected), and never scoped to
  # months (EventKit's monthly initializers take no months).
  defp family_fields(%{"frequency" => "monthly"} = rule, _base, interval) do
    cond do
      not empty?(rule["months"]) ->
        :error

      not empty?(rule["days_of_the_week"]) and not empty?(rule["days_of_the_month"]) ->
        :error

      not empty?(rule["days_of_the_week"]) ->
        monthly_by_day(rule["days_of_the_week"], interval)

      not empty?(rule["days_of_the_month"]) ->
        monthly_by_date(rule["days_of_the_month"], interval)

      true ->
        :error
    end
  end

  # A yearly rule must repeat ONE date — and since the Date Book's yearly
  # repeat replays the record's own begin date, that date can only be the
  # base date. Month and day-of-month selectors are acceptable exactly when
  # they resolve to the base date (BYMONTH alone leaves the day to the
  # start date, BYMONTHDAY alone leaves the month to it); any other
  # selector combination — a different month, a different day, several
  # values, or any weekday entry — describes a date the device cannot
  # replay from the record and is refused.
  #
  # VERIFY ruling 1 (2026-12-18) refuses a February 29 base outright:
  # the device replays the record's begin date and DateDB.c CLAMPS it to
  # February 28 in non-leap years, so the device would show a phantom
  # occurrence in every non-leap year while the Apple series, which only
  # occurs in leap years, shows none. The day selectors already resolve
  # against the base date above, so the refusal needs only the base
  # itself. Apple-faithful support is ticketed as #55.
  defp family_fields(%{"frequency" => "yearly"} = rule, base, interval) do
    if representable_yearly_base?(rule, base) do
      {:ok, {:yearly, interval}}
    else
      :error
    end
  end

  # Any other frequency string — hourly, minutely (defensive: EventKit
  # cannot produce them through its rule initializers, but imported
  # calendar files could), or an unrecognized value — has no Date Book
  # repeat type. This clause also catches a rule without a frequency key.
  # It closes the family_fields/3 group: an ungrouped second definition
  # of the same name/arity emits a compile warning and leaves room for a
  # future clause to slip in between the two groups unnoticed.
  defp family_fields(_rule, _base, _interval), do: :error

  # The yearly shape check on its own because the clause family is the
  # one with two compound conditions (month and day-of-month selectors
  # resolving to the base date) plus the ruling-1 February 29 refusal.
  defp representable_yearly_base?(rule, base) do
    months = rule["months"]
    month_days = rule["days_of_the_month"]

    months_base? = empty?(months) or (is_list(months) and months == [base.month])
    days_base? = empty?(month_days) or (is_list(month_days) and month_days == [base.day])

    feb29_base? = base.month == 2 and base.day == 29

    not feb29_base? and empty?(rule["days_of_the_week"]) and months_base? and days_base?
  end

  # The ordinal semantics are EKRecurrenceDayOfWeek.weekNumber, verified
  # against the macOS EventKit headers by the Swift port task (not assumed
  # from iOS documentation): 0 means every such weekday, positive 1-4 mean
  # the first through fourth, -1 means the LAST week of the month counted
  # from the end. Only 1-4 and -1 have a DayOfMonthType slot; 0 ("every
  # Tuesday of the month") and anything above fourth or below -1 do not.
  defp monthly_by_day([%{"week" => ordinal, "day" => code}], interval)
       when ordinal in [1, 2, 3, 4, -1] and code in @weekday_codes,
       do: {:ok, {:monthly_by_day, interval, ordinal, weekday_index_of_code(code)}}

  defp monthly_by_day(_, _), do: :error

  # Exactly one day of the month. VERIFY ruling 1 (2026-12-18) caps the
  # representable days at 1..28: the Palm DateDB.c repeat paths do not
  # SKIP a month that lacks the selected day — they CLAMP it to the
  # month end — so a BYMONTHDAY=31 series would show phantom
  # occurrences on the 30th (and on February's last day) that the Apple
  # series, which skips those months, does not have. The rule is
  # refused outright; future support that mirrors the Apple expansion
  # is ticketed as #55. Days 1..28 exist in every month, February
  # included, so they repeat without distortion. Negative values count
  # from the month end in RFC terms and have no Palm form.
  defp monthly_by_date([day], interval) when is_integer(day) and day in 1..28,
    do: {:ok, {:monthly_by_date, interval, day}}

  defp monthly_by_date(_, _), do: :error

  defp weekday_selection(nil, base), do: {:ok, [weekday_index(base)]}
  defp weekday_selection([], base), do: {:ok, [weekday_index(base)]}

  defp weekday_selection(entries, _base) do
    entries
    |> Enum.reduce_while({:ok, []}, fn
      entry, {:ok, acc} when is_map(entry) and not is_struct(entry) ->
        # Matching the entry as a map pattern requires BOTH keys to be
        # present — the port always serializes week (0 for plain entries)
        # and day together, so a missing key is drift. A present "week" of
        # 0 or null is the plain-weekday form; any other ordinal on a
        # weekly rule, or an unknown weekday code, is refused.
        case entry do
          %{"week" => week, "day" => code} when week in [0, nil] and code in @weekday_codes ->
            {:cont, {:ok, [weekday_index_of_code(code) | acc]}}

          _ ->
            {:halt, :error}
        end

      _entry, {:ok, _acc} ->
        {:halt, :error}
    end)
    |> case do
      {:ok, weekdays} -> {:ok, weekdays |> Enum.reverse() |> Enum.uniq()}
      :error -> :error
    end
  end

  ## Repeat end — COUNT, UNTIL, forever

  @spec end_fields(map(), Date.t(), family(), String.t()) ::
          {:ok, boolean(), Date.t(), [warning()]} | :error
  defp end_fields(rule, base, family, headline) do
    count = rule["count"]
    until = rule["until"]

    cond do
      # EventKit's recurrence end is exclusive-or (a date end has no count,
      # a count end has no date) and RFC 5545 forbids carrying both. A rule
      # with both is drift and is refused rather than guessed at.
      not is_nil(count) and not is_nil(until) ->
        :error

      # COUNT: the repeat end is the date of the Nth occurrence.
      not is_nil(count) ->
        if is_integer(count) and count >= 1 do
          count_end(family, base, count, headline)
        else
          :error
        end

      # UNTIL: the repeat end is the end date itself.
      is_binary(until) ->
        until_end(until, base, headline)

      is_nil(until) ->
        {:ok, true, base, []}

      true ->
        :error
    end
  end

  defp count_end(family, base, n, headline) do
    case nth_occurrence(family, base, n) do
      # The count runs past the last device date: the repeat end clamps to
      # 2031-12-31 and the warning tells the user their series continues
      # on the Mac beyond what the device can show (engineer decision R4).
      nil ->
        {:ok, false, @device_max, [%{flag: :count_clamped, headline: headline, date: base}]}

      date ->
        {:ok, false, date, []}
    end
  end

  defp until_end(until, base, headline) do
    case Date.from_iso8601(until) do
      {:ok, date} ->
        cond do
          Date.compare(date, @device_max) == :gt ->
            {:ok, false, @device_max,
             [%{flag: :repeat_end_clamped, headline: headline, date: base}]}

          Date.compare(date, @device_min) == :lt ->
            {:ok, false, @device_min,
             [%{flag: :repeat_end_clamped, headline: headline, date: base}]}

          true ->
            {:ok, false, date, []}
        end

      # Date.from_iso8601/1 returns {:ok, date} | {:error, reason} —
      # there is no bare :error arm to catch, and this clause already
      # covers every failing value.
      {:error, _reason} ->
        :error
    end
  end

  ## Nth-occurrence arithmetic (COUNT ends)

  # Every enumerator returns the date of the Nth occurrence, or nil when
  # the Nth occurrence lies beyond the last device date. All enumerators
  # only ever consider candidates from the base date forward, matching how
  # a recurrence series is anchored to its first occurrence. The streams
  # themselves live in occurrence_stream/2 so the fetch-window expansion
  # (occurrence_dates/3) enumerates the very same sequence — one expansion
  # engine, never a second one.

  defp nth_occurrence(family, base, n) do
    family
    |> occurrence_stream(base)
    |> Stream.take_while(&(Date.compare(&1, @device_max) != :gt))
    |> Enum.at(n - 1)
  end

  # The base-anchored occurrence sequence of one rule family, unbounded:
  # candidates strictly before the base are dropped (the base is the
  # series' first occurrence), and months/years that cannot hold the
  # selected day simply produce no candidate.
  @spec occurrence_stream(family(), Date.t()) :: Enumerable.t()
  defp occurrence_stream({:daily, interval}, base),
    do: Stream.iterate(base, &Date.add(&1, interval))

  defp occurrence_stream({:weekly, interval, weekdays}, base) do
    week_anchor = sunday_start(base)

    Stream.iterate(0, &(&1 + 1))
    |> Stream.flat_map(fn week ->
      week_start = Date.add(week_anchor, 7 * interval * week)

      weekdays
      |> Enum.sort()
      |> Enum.map(&Date.add(week_start, &1))
    end)
    |> Stream.drop_while(&(Date.compare(&1, base) == :lt))
  end

  defp occurrence_stream({:monthly_by_day, interval, ordinal, weekday}, base) do
    month_stream(base, interval)
    |> Stream.map(fn {year, month} -> ordinal_weekday_date(year, month, ordinal, weekday) end)
    |> Stream.drop_while(&(Date.compare(&1, base) == :lt))
  end

  defp occurrence_stream({:monthly_by_date, interval, day}, base) do
    month_stream(base, interval)
    |> Stream.map(fn {year, month} -> Date.new(year, month, day) end)
    # Days are capped at 28 by the representability split (VERIFY ruling
    # 1), so every month on the grid can hold the selected day; the
    # filter stays as drift defense — a malformed rule slipping a
    # 29-31 past the gate produces no occurrence rather than a clamp.
    |> Stream.filter(&match?({:ok, _date}, &1))
    |> Stream.map(fn {:ok, date} -> date end)
    |> Stream.drop_while(&(Date.compare(&1, base) == :lt))
  end

  defp occurrence_stream({:yearly, interval}, base) do
    Stream.iterate(0, &(&1 + 1))
    |> Stream.map(&shift_years(base, &1 * interval))
    # A February 29 base is refused outright (VERIFY ruling 1), so a
    # year without the base date cannot reach this stream from a real
    # rule; the filter stays as drift defense — a slipped Feb 29 base
    # produces no occurrence in non-leap years rather than a clamp.
    |> Stream.filter(& &1)
  end

  # The month grid every interval-th month from the base month, as
  # {year, month} pairs — the anchor a monthly series counts from.
  defp month_stream(base, interval) do
    Stream.iterate({base.year, base.month}, fn {year, month} ->
      total = year * 12 + (month - 1) + interval
      {div(total, 12), rem(total, 12) + 1}
    end)
  end

  # Whichever of the two dates comes first on the calendar.
  defp earlier_date(a, b), do: if(Date.compare(a, b) == :gt, do: b, else: a)

  defp shift_years(base, years) do
    case Date.new(base.year + years, base.month, base.day) do
      {:ok, date} -> date
      {:error, :invalid_date} -> nil
    end
  end

  # The date of the ordinal-th (1..4) or last (-1) weekday of a month.
  # Every month is at least 28 days long, so the first through fourth
  # weekday always exists; -1 counts from the month end per the EventKit
  # weekNumber semantics.
  defp ordinal_weekday_date(year, month, ordinal, weekday) when ordinal in 1..4 do
    first = Date.new!(year, month, 1)
    forward = rem(weekday - weekday_index(first) + 7, 7)
    Date.add(first, forward + (ordinal - 1) * 7)
  end

  defp ordinal_weekday_date(year, month, -1, weekday) do
    last_day = Date.days_in_month(Date.new!(year, month, 1))
    last = Date.new!(year, month, last_day)
    back = rem(weekday_index(last) - weekday + 7, 7)
    Date.add(last, -back)
  end

  ## Field assembly

  @spec to_fields(family(), boolean(), Date.t()) :: repeat_fields()
  defp to_fields(family, forever?, repeat_end) do
    {repeat_type, repeat_days, repeat_day, interval} = fields_of(family)

    %{
      repeat_type: repeat_type,
      repeat_frequency: interval,
      repeat_days: repeat_days,
      repeat_day: repeat_day,
      # The Date Book's week starts on Sunday (slot 0 of its own repeat
      # bitmap); EventKit carries no configurable week start to map.
      repeat_weekstart: 0,
      repeat_forever: forever?,
      repeat_end: repeat_end
    }
  end

  defp fields_of({:daily, interval}),
    do: {RepeatType.Daily.value(), zeroed_bitmap(), DayOfMonthType.FirstSun.value(), interval}

  defp fields_of({:weekly, interval, weekdays}),
    do: {RepeatType.Weekly.value(), bitmap(weekdays), DayOfMonthType.FirstSun.value(), interval}

  defp fields_of({:monthly_by_day, interval, ordinal, weekday}),
    do:
      {RepeatType.MonthlyByDay.value(), zeroed_bitmap(), day_of_month_type(ordinal, weekday),
       interval}

  defp fields_of({:monthly_by_date, interval, day}),
    do: {RepeatType.MonthlyByDate.value(), zeroed_bitmap(), day, interval}

  defp fields_of({:yearly, interval}),
    do: {RepeatType.Yearly.value(), zeroed_bitmap(), DayOfMonthType.FirstSun.value(), interval}

  # The weekly bitmap: slot per weekday, Sunday first, 1 for a selected
  # day — the exact shape the wire packs into the record's repeatDays
  # byte (pilot-link writes each slot as a 0/1 flag).
  defp bitmap(weekdays) do
    Enum.map(0..6, fn slot -> if slot in weekdays, do: 1, else: 0 end)
  end

  defp zeroed_bitmap, do: [0, 0, 0, 0, 0, 0, 0]

  # The DayOfMonthType layout is the wire layout of pi-datebook.h,
  # which the Elixir enum mirrors exactly (dom1stSun=0 ..
  # domLastSat=34, renumbered 0-based by the engineer's fix-d ruling
  # of 2026-12-18): week-group major, weekday minor. The week groups
  # are First=0 through Fourth=3 and Last=4, and the weekday slot is
  # the Sunday=0 bitmap index the device decodes with byte % 7 — so
  # the slot arithmetic below does no +1: ordinal weeks 1..4 map to
  # groups 0..3 ((ordinal - 1) * 7) and Last maps to group 4 (28).
  defp day_of_month_type(-1, weekday), do: 4 * 7 + weekday
  defp day_of_month_type(ordinal, weekday), do: (ordinal - 1) * 7 + weekday

  ## Weekday helpers

  # Date.day_of_week is ISO (Monday=1..Sunday=7); the Palm bitmap is
  # Sunday-based, so Sunday (7) folds to slot 0.
  defp weekday_index(date), do: rem(Date.day_of_week(date), 7)

  defp sunday_start(date), do: Date.add(date, -weekday_index(date))

  defp weekday_index_of_code(code), do: Enum.find_index(@weekday_codes, &(&1 == code))
end

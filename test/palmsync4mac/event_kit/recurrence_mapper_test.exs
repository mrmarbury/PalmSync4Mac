defmodule PalmSync4Mac.EventKit.RecurrenceMapperTest do
  @moduledoc """
  The RecurrenceMapper turns a stored recurrence_rule (the canonical object
  the Swift port serialized) into the Palm Date Book repeat fields, and
  refuses — with the named error — every rule the device cannot hold
  without distortion. These tests encode the contract's classification
  decision tree branch 1.1 (representable) and 1.2 (unrepresentable) and
  the 'Encoding and byte limits' section (date word 1904-2031, frequency
  byte 1-255) example by example, then pin the invariants with properties:
  the frequency byte is always bounded, the repeat end never leaves the
  device date range, and the Nth-occurrence arithmetic agrees with a
  brute-force day-by-day expansion.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias PalmSync4Mac.Comms.Pidlp.DayOfMonthType
  alias PalmSync4Mac.Comms.Pidlp.RepeatType
  alias PalmSync4Mac.EventKit.RecurrenceMapper

  @headline "Gym Night"
  @device_min ~D[1904-01-01]
  @device_max ~D[2031-12-31]

  # 2026-11-30 is a Monday (anchor: 2026-12-02 is a Wednesday), and 2026-01-01
  # is a Thursday — every hand-computed fixture below derives from those two
  # facts so the weekday arithmetic in the expectations is checkable by hand.
  @base_monday ~D[2026-11-30]

  # The canonical rule object exactly as the Swift port serializes it: fixed
  # literal keys, absent parts as nil. Every fixture overrides from this.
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

  defp byday(week, day), do: %{"week" => week, "day" => day}

  defp assert_error(rule, base) do
    assert {:error, %{reason: :unsupported_recurrence_rule, headline: @headline, date: base}} ==
             RecurrenceMapper.classify(rule, base, @headline)
  end

  describe "representable rules — branch 1.1 field encoding" do
    test "daily forever: base pair fields zeroed, repeat_end is the base date" do
      assert {:ok, fields, []} =
               RecurrenceMapper.classify(rule(), @base_monday, @headline)

      assert fields == %{
               repeat_type: RepeatType.Daily.value(),
               repeat_frequency: 1,
               repeat_days: [0, 0, 0, 0, 0, 0, 0],
               repeat_day: DayOfMonthType.FirstSun.value(),
               repeat_weekstart: 0,
               repeat_forever: true,
               repeat_end: @base_monday
             }
    end

    test "daily with interval 3 carries the interval as the frequency byte" do
      assert {:ok, fields, []} =
               RecurrenceMapper.classify(rule(%{"interval" => 3}), @base_monday, @headline)

      assert fields.repeat_type == RepeatType.Daily.value()
      assert fields.repeat_frequency == 3
      assert fields.repeat_forever
    end

    test "weekly Monday/Wednesday/Friday lands in the Sun-Sat repeat_days bitmap" do
      weekly =
        rule(%{
          "frequency" => "weekly",
          "days_of_the_week" => [byday(0, "MO"), byday(0, "WE"), byday(0, "FR")]
        })

      assert {:ok, fields, []} = RecurrenceMapper.classify(weekly, @base_monday, @headline)

      assert fields.repeat_type == RepeatType.Weekly.value()
      assert fields.repeat_days == [0, 1, 0, 1, 0, 1, 0]
      assert fields.repeat_forever
    end

    test "weekly with duplicate plain entries collapses into the same bitmap" do
      weekly =
        rule(%{
          "frequency" => "weekly",
          "days_of_the_week" => [byday(0, "MO"), byday(0, "MO")]
        })

      assert {:ok, fields, []} = RecurrenceMapper.classify(weekly, @base_monday, @headline)
      assert fields.repeat_days == [0, 1, 0, 0, 0, 0, 0]
    end

    test "weekly with a null week ordinal is a plain weekday entry (null == 0)" do
      weekly =
        rule(%{
          "frequency" => "weekly",
          "days_of_the_week" => [%{"week" => nil, "day" => "MO"}]
        })

      assert {:ok, fields, []} = RecurrenceMapper.classify(weekly, @base_monday, @headline)
      assert fields.repeat_days == [0, 1, 0, 0, 0, 0, 0]
    end

    test "weekly with no weekday selection repeats the base date's weekday" do
      # EventKit's "every week" rule carries no BYDAY entries and repeats on
      # the event's own weekday; an all-zero Palm bitmap would repeat on no
      # day at all, so the base weekday fills the bitmap.
      weekly = rule(%{"frequency" => "weekly"})

      assert {:ok, fields, []} = RecurrenceMapper.classify(weekly, @base_monday, @headline)
      assert fields.repeat_days == [0, 1, 0, 0, 0, 0, 0]
    end

    test "monthly-by-day encodes second Tuesday into repeat_day" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(2, "TU")]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(monthly, ~D[2026-01-13], @headline)

      assert fields.repeat_type == RepeatType.MonthlyByDay.value()
      assert fields.repeat_day == DayOfMonthType.SecondTue.value()
      assert fields.repeat_days == [0, 0, 0, 0, 0, 0, 0]
      assert fields.repeat_forever
    end

    test "monthly-by-day encodes the last weekday (week -1 per EventKit EKRecurrenceDayOfWeek)" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(-1, "FR")]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(monthly, ~D[2026-01-23], @headline)

      assert fields.repeat_day == DayOfMonthType.LastFri.value()
    end

    test "monthly-by-date encodes the selected day number in repeat_day" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_month" => [15]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(monthly, ~D[2026-01-15], @headline)

      assert fields.repeat_type == RepeatType.MonthlyByDate.value()
      assert fields.repeat_day == 15
      assert fields.repeat_days == [0, 0, 0, 0, 0, 0, 0]
    end

    test "yearly with no selectors repeats the base date" do
      yearly = rule(%{"frequency" => "yearly"})

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(yearly, ~D[2026-05-17], @headline)

      assert fields.repeat_type == RepeatType.Yearly.value()
      assert fields.repeat_frequency == 1
      assert fields.repeat_forever
      assert fields.repeat_end == ~D[2026-05-17]
    end

    test "yearly with month and day-of-month selectors matching the base date is the same rule" do
      # FREQ=YEARLY;BYMONTH=5;BYMONTHDAY=17 over a May 17 event selects
      # exactly the base date every year — the device's yearly repeat of the
      # base date represents it without distortion.
      yearly =
        rule(%{
          "frequency" => "yearly",
          "months" => [5],
          "days_of_the_month" => [17]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(yearly, ~D[2026-05-17], @headline)

      assert fields.repeat_type == RepeatType.Yearly.value()
      assert fields.repeat_forever
    end

    test "yearly with only the month selector matching the base month is representable" do
      # BYMONTH alone leaves the day-of-month to DTSTART, so over a May 17
      # event it still repeats May 17 every year.
      yearly = rule(%{"frequency" => "yearly", "months" => [5]})

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(yearly, ~D[2026-05-17], @headline)

      assert fields.repeat_type == RepeatType.Yearly.value()
    end
  end

  describe "COUNT end — the Nth occurrence becomes the repeat end" do
    test "daily interval 3, count 2: end is base + 3 days" do
      daily = rule(%{"count" => 2, "interval" => 3})

      assert {:ok, fields, []} = RecurrenceMapper.classify(daily, @base_monday, @headline)

      refute fields.repeat_forever
      assert fields.repeat_end == ~D[2026-12-03]
    end

    test "weekly Mon only, count 3, interval 1: end is the third Monday" do
      weekly =
        rule(%{"frequency" => "weekly", "count" => 3, "days_of_the_week" => [byday(0, "MO")]})

      assert {:ok, fields, []} = RecurrenceMapper.classify(weekly, @base_monday, @headline)
      assert fields.repeat_end == ~D[2026-12-14]
    end

    test "weekly Tue+Thu, count 3, interval 2: skips the off week" do
      # Base Monday 2026-11-30. The base week (Sunday 11-29) holds Tue 12-01
      # and Thu 12-03; the next ON week (interval 2, Sunday 12-13) holds Tue
      # 12-15 and Thu 12-17. Third occurrence: 2026-12-15.
      weekly =
        rule(%{
          "frequency" => "weekly",
          "count" => 3,
          "interval" => 2,
          "days_of_the_week" => [byday(0, "TU"), byday(0, "TH")]
        })

      assert {:ok, fields, []} = RecurrenceMapper.classify(weekly, @base_monday, @headline)
      assert fields.repeat_end == ~D[2026-12-15]
    end

    test "monthly-by-day last Saturday, count 3: correct across February" do
      # Base 2026-01-31 IS the last Saturday of January. Last Saturdays:
      # Jan 31, Feb 28 (2026 is not a leap year), Mar 28.
      monthly =
        rule(%{
          "frequency" => "monthly",
          "count" => 3,
          "days_of_the_week" => [byday(-1, "SA")]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(monthly, ~D[2026-01-31], @headline)

      assert fields.repeat_end == ~D[2026-03-28]
    end

    test "monthly-by-day fourth Friday, count 2: February still has a fourth Friday" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "count" => 2,
          "days_of_the_week" => [byday(4, "FR")]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(monthly, ~D[2026-01-23], @headline)

      assert fields.repeat_end == ~D[2026-02-27]
    end

    test "monthly-by-day second Tuesday, count 2, interval 1" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "count" => 2,
          "days_of_the_week" => [byday(2, "TU")]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(monthly, ~D[2026-01-13], @headline)

      assert fields.repeat_end == ~D[2026-02-10]
    end

    test "monthly-by-date day 15, count 2, interval 2" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "count" => 2,
          "interval" => 2,
          "days_of_the_month" => [15]
        })

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(monthly, ~D[2026-01-15], @headline)

      assert fields.repeat_end == ~D[2026-03-15]
    end

    test "yearly count 3, interval 1" do
      yearly = rule(%{"frequency" => "yearly", "count" => 3})

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(yearly, ~D[2026-05-17], @headline)

      assert fields.repeat_end == ~D[2028-05-17]
    end

    test "yearly count 2, interval 2" do
      yearly = rule(%{"frequency" => "yearly", "count" => 2, "interval" => 2})

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(yearly, ~D[2026-05-17], @headline)

      assert fields.repeat_end == ~D[2028-05-17]
    end

    test "a count whose Nth occurrence is exactly 2031-12-31 does not warn" do
      # 2029 intervening days from 2030-01-01: 729 days land exactly on the
      # last device date — inside the range, no clamp, no warning.
      daily = rule(%{"count" => 730})

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(daily, ~D[2030-01-01], @headline)

      assert fields.repeat_end == @device_max
    end

    test "a count whose Nth occurrence is beyond the range clamps with :count_clamped" do
      # 300 occurrences every 7 days from 2026-12-01 ends far past 2031.
      daily = rule(%{"count" => 300, "interval" => 7})

      assert {:ok, fields, [warning]} =
               RecurrenceMapper.classify(daily, ~D[2026-12-01], @headline)

      assert fields.repeat_end == @device_max
      refute fields.repeat_forever
      assert warning == %{flag: :count_clamped, headline: @headline, date: ~D[2026-12-01]}
    end

    test "count 1 ends on the base date itself" do
      daily = rule(%{"count" => 1})

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(daily, @base_monday, @headline)

      assert fields.repeat_end == @base_monday
      refute fields.repeat_forever
    end
  end

  describe "UNTIL end — the end date becomes the repeat end" do
    test "an in-range until is the repeat end, no warning" do
      daily = rule(%{"until" => "2030-06-30"})

      assert {:ok, fields, []} = RecurrenceMapper.classify(daily, @base_monday, @headline)

      refute fields.repeat_forever
      assert fields.repeat_end == ~D[2030-06-30]
    end

    test "an until beyond 2031 clamps to the last device date with :repeat_end_clamped" do
      daily = rule(%{"until" => "2035-01-01"})

      assert {:ok, fields, [warning]} =
               RecurrenceMapper.classify(daily, @base_monday, @headline)

      assert fields.repeat_end == @device_max
      refute fields.repeat_forever
      assert warning == %{flag: :repeat_end_clamped, headline: @headline, date: @base_monday}
    end

    test "an until before 1904 clamps to the first device date with :repeat_end_clamped" do
      # Only reachable through imported ICS drift, but the date word law is
      # symmetric: no emitted date may leave 1904-2031 on either end.
      daily = rule(%{"until" => "1899-12-31"})

      assert {:ok, fields, [warning]} =
               RecurrenceMapper.classify(daily, @base_monday, @headline)

      assert fields.repeat_end == @device_min
      assert warning.flag == :repeat_end_clamped
    end

    test "an until exactly on the last device date does not warn" do
      daily = rule(%{"until" => "2031-12-31"})

      assert {:ok, fields, []} =
               RecurrenceMapper.classify(daily, @base_monday, @headline)

      assert fields.repeat_end == @device_max
    end
  end

  describe "unrepresentable rules — branch 1.2, the named error with headline and date" do
    test "hourly frequency (defensive: EventKit cannot produce it)" do
      assert_error(rule(%{"frequency" => "hourly"}), @base_monday)
    end

    test "minutely frequency (defensive)" do
      assert_error(rule(%{"frequency" => "minutely"}), @base_monday)
    end

    test "an unrecognized frequency string" do
      assert_error(rule(%{"frequency" => "biweekly"}), @base_monday)
    end

    test "interval above 255 (frequency byte law)" do
      assert_error(rule(%{"interval" => 256}), @base_monday)
    end

    test "interval far above 255" do
      assert_error(rule(%{"interval" => 10_000}), @base_monday)
    end

    test "interval zero (EventKit guarantees >= 1; anything else is drift)" do
      assert_error(rule(%{"interval" => 0}), @base_monday)
    end

    test "negative interval" do
      assert_error(rule(%{"interval" => -2}), @base_monday)
    end

    test "non-integer interval" do
      assert_error(rule(%{"interval" => "2"}), @base_monday)
    end

    test "any BYSETPOS selector (set_positions)" do
      assert_error(rule(%{"set_positions" => [1]}), @base_monday)
    end

    test "BYDAY ordinal 5 — E4: above fourth has no Palm representation" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(5, "TU")]
        })

      assert_error(monthly, ~D[2026-01-13])
    end

    test "BYDAY ordinal -2 — E4: only -1 (last) counts from the end" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(-2, "SA")]
        })

      assert_error(monthly, ~D[2026-01-31])
    end

    test "BYDAY ordinal -53" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(-53, "MO")]
        })

      assert_error(monthly, @base_monday)
    end

    test "weekly rule carrying an ordinal BYDAY entry (ordinals belong to monthly-by-day)" do
      weekly =
        rule(%{
          "frequency" => "weekly",
          "days_of_the_week" => [byday(1, "MO"), byday(0, "WE")]
        })

      assert_error(weekly, @base_monday)
    end

    test "weekly rule carrying the last-weekday ordinal" do
      weekly =
        rule(%{
          "frequency" => "weekly",
          "days_of_the_week" => [byday(-1, "MO")]
        })

      assert_error(weekly, @base_monday)
    end

    test "more than one BYDAY ordinal: 2nd and 4th Tuesday" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(2, "TU"), byday(4, "TU")]
        })

      assert_error(monthly, ~D[2026-01-13])
    end

    test "monthly-by-day with a plain (week 0) entry — every-Tuesday has no Palm form" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(0, "TU")]
        })

      assert_error(monthly, ~D[2026-01-13])
    end

    test "monthly-by-day with a null week ordinal — same as plain" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [%{"week" => nil, "day" => "TU"}]
        })

      assert_error(monthly, ~D[2026-01-13])
    end

    test "more than one BYMONTHDAY value" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_month" => [15, 20]
        })

      assert_error(monthly, ~D[2026-01-15])
    end

    test "BYMONTHDAY zero is not a day of the month" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_month" => [0]
        })

      assert_error(monthly, ~D[2026-01-15])
    end

    test "BYMONTHDAY 32 is not a day of the month" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_month" => [32]
        })

      assert_error(monthly, ~D[2026-01-15])
    end

    test "negative BYMONTHDAY counts from the month end in RFC, Palm has no form" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_month" => [-1]
        })

      assert_error(monthly, ~D[2026-01-31])
    end

    # VERIFY ruling 1 (2026-12-18): the Palm Date Book does not SKIP
    # months that lack the selected day. The DateDB.c repeat paths clamp
    # the day to the month end, so a BYMONTHDAY=31 series would show
    # phantom occurrences — on the 30th, and on February's last day —
    # that the Apple series does not have. The mapper refuses these
    # shapes outright; future support that mirrors the Apple expansion
    # is ticketed as #55. Before the ruling these tests lived in the
    # branch-1.1 COUNT describe and pinned Apple's skip convention as
    # representable truth.
    test "monthly-by-date base day 31 — the device clamps, never skips" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "count" => 3,
          "days_of_the_month" => [31]
        })

      assert_error(monthly, ~D[2026-01-31])
    end

    test "monthly-by-date base day 30" do
      monthly = rule(%{"frequency" => "monthly", "days_of_the_month" => [30]})
      assert_error(monthly, ~D[2026-04-30])
    end

    test "monthly-by-date base day 29" do
      monthly = rule(%{"frequency" => "monthly", "days_of_the_month" => [29]})
      assert_error(monthly, ~D[2026-01-29])
    end

    # Same ruling, the yearly family: the device's yearly repeat replays
    # the record's own begin date, and DateDB.c clamps a Feb 29 begin to
    # Feb 28 in non-leap years — three phantom occurrences per non-leap
    # year that the Apple series (which skips them) does not have.
    test "yearly on a February 29 base — forever and counted forms alike" do
      assert_error(rule(%{"frequency" => "yearly"}), ~D[2028-02-29])
      assert_error(rule(%{"frequency" => "yearly", "count" => 2}), ~D[2028-02-29])
    end

    test "yearly on February 29 is refused for every leap-year base in the device range" do
      for year <- 1904..2031, Date.leap_year?(Date.new!(year, 1, 1)) do
        assert_error(rule(%{"frequency" => "yearly"}), Date.new!(year, 2, 29))
      end
    end

    test "monthly rule mixing by-day and by-date selectors is neither pure form" do
      monthly =
        rule(%{
          "frequency" => "monthly",
          "days_of_the_week" => [byday(2, "TU")],
          "days_of_the_month" => [15]
        })

      assert_error(monthly, ~D[2026-01-13])
    end

    test "monthly rule with no selector at all selects nothing" do
      assert_error(rule(%{"frequency" => "monthly"}), ~D[2026-01-15])
    end

    test "monthly rule with a months selector (EventKit monthly has no months)" do
      monthly = rule(%{"frequency" => "monthly", "months" => [1], "days_of_the_month" => [15]})
      assert_error(monthly, ~D[2026-01-15])
    end

    test "daily rule with weekday selectors distorts the daily cadence" do
      daily = rule(%{"days_of_the_week" => [byday(0, "MO")]})
      assert_error(daily, @base_monday)
    end

    test "daily rule with day-of-month selectors" do
      daily = rule(%{"days_of_the_month" => [15]})
      assert_error(daily, @base_monday)
    end

    test "weekly rule with day-of-month selectors" do
      weekly = rule(%{"frequency" => "weekly", "days_of_the_month" => [15]})
      assert_error(weekly, @base_monday)
    end

    test "weekly rule with a months selector" do
      weekly = rule(%{"frequency" => "weekly", "months" => [1]})
      assert_error(weekly, @base_monday)
    end

    test "days-of-the-year selectors (also for the yearly family)" do
      yearly = rule(%{"frequency" => "yearly", "days_of_the_year" => [45]})
      assert_error(yearly, ~D[2026-05-17])
    end

    test "weeks-of-the-year selectors" do
      yearly = rule(%{"frequency" => "yearly", "weeks_of_the_year" => [7]})
      assert_error(yearly, ~D[2026-05-17])
    end

    test "yearly rule with month and weekday combination" do
      yearly =
        rule(%{
          "frequency" => "yearly",
          "months" => [5],
          "days_of_the_week" => [byday(3, "MO")]
        })

      assert_error(yearly, ~D[2026-05-17])
    end

    test "yearly rule with a weekday selector alone is not a single date" do
      yearly = rule(%{"frequency" => "yearly", "days_of_the_week" => [byday(3, "MO")]})
      assert_error(yearly, ~D[2026-05-17])
    end

    test "yearly rule with months selecting a different month than the base" do
      yearly = rule(%{"frequency" => "yearly", "months" => [6]})
      assert_error(yearly, ~D[2026-05-17])
    end

    test "yearly rule with two months does not repeat one date" do
      yearly = rule(%{"frequency" => "yearly", "months" => [5, 6]})
      assert_error(yearly, ~D[2026-05-17])
    end

    test "yearly rule with a day-of-month other than the base day" do
      yearly = rule(%{"frequency" => "yearly", "days_of_the_month" => [18]})
      assert_error(yearly, ~D[2026-05-17])
    end

    test "both COUNT and UNTIL set (EventKit is exclusive-or; RFC forbids the pair)" do
      daily = rule(%{"count" => 3, "until" => "2030-06-30"})
      assert_error(daily, @base_monday)
    end

    test "count of zero (EventKit guarantees a positive occurrence count)" do
      assert_error(rule(%{"count" => 0}), @base_monday)
    end

    test "negative count" do
      assert_error(rule(%{"count" => -3}), @base_monday)
    end

    test "non-integer count" do
      assert_error(rule(%{"count" => "5"}), @base_monday)
    end

    test "unparseable until string" do
      assert_error(rule(%{"until" => "sometime"}), @base_monday)
    end

    test "non-string until" do
      assert_error(rule(%{"until" => 12_345}), @base_monday)
    end

    test "an unknown weekday code in a weekly rule" do
      weekly = rule(%{"frequency" => "weekly", "days_of_the_week" => [byday(0, "XX")]})
      assert_error(weekly, @base_monday)
    end

    test "a BYDAY entry missing the week key (the port always sends both)" do
      weekly = rule(%{"frequency" => "weekly", "days_of_the_week" => [%{"day" => "MO"}]})
      assert_error(weekly, @base_monday)
    end
  end

  describe "properties — invariants over arbitrary representable rules" do
    @weekday_codes ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    # Bases stay inside the device range with a day <= 28 so every generated
    # (year, month, day) triple is a valid date without month-length checks.
    defp base_gen do
      gen all(
            y <- integer(1904..2031),
            m <- integer(1..12),
            d <- integer(1..28)
          ) do
        Date.new!(y, m, d)
      end
    end

    # A rule the laws classify as representable, across all five families
    # with arbitrary intervals, selectors, and end conditions.
    defp representable_gen do
      gen all(
            family <- member_of([:daily, :weekly, :monthly_by_day, :monthly_by_date, :yearly]),
            interval <- integer(1..255),
            base <- base_gen(),
            ordinal <- member_of([1, 2, 3, 4, -1]),
            weekday <- member_of(@weekday_codes),
            # Capped at 28 because VERIFY ruling 1 refuses monthly-by-date
            # days 29, 30 and 31 outright — the device clamps them to the
            # month end (phantom occurrences), so they are not
            # representable and never reach the oracle below. Day 28
            # exists in every month, February included. The refusal has
            # its own property below; the brute-force oracle no longer
            # encodes Apple's skip convention as truth, it encodes the
            # law.
            month_day <- integer(1..28),
            week_days <- list_of(member_of(@weekday_codes), max_length: 7, uniq?: true),
            count <- integer(1..300),
            until_year <- integer(1900..2150),
            until_month <- integer(1..12),
            until_day <- integer(1..28),
            end_kind <- member_of([:forever, :count, :until])
          ) do
        rule =
          case family do
            :daily ->
              rule(%{"interval" => interval})

            :weekly ->
              rule(%{
                "frequency" => "weekly",
                "interval" => interval,
                "days_of_the_week" => Enum.map(week_days, &byday(0, &1))
              })

            :monthly_by_day ->
              rule(%{
                "frequency" => "monthly",
                "interval" => interval,
                "days_of_the_week" => [byday(ordinal, weekday)]
              })

            :monthly_by_date ->
              rule(%{
                "frequency" => "monthly",
                "interval" => interval,
                "days_of_the_month" => [month_day]
              })

            :yearly ->
              rule(%{"frequency" => "yearly", "interval" => interval})
          end

        rule =
          case end_kind do
            :forever ->
              rule

            :count ->
              %{rule | "count" => count}

            :until ->
              %{
                rule
                | "until" => Date.new!(until_year, until_month, until_day) |> Date.to_iso8601()
              }
          end

        %{rule: rule, base: base, family: family, interval: interval}
      end
    end

    property "the frequency byte is the rule interval and never leaves 1..255" do
      check all(%{rule: rule, base: base, interval: interval} <- representable_gen()) do
        assert {:ok, fields, _warnings} = RecurrenceMapper.classify(rule, base, @headline)
        assert fields.repeat_frequency == interval
        assert fields.repeat_frequency in 1..255
      end
    end

    property "repeat_end never leaves the device date range 1904-2031" do
      check all(%{rule: rule, base: base} <- representable_gen()) do
        assert {:ok, fields, _warnings} = RecurrenceMapper.classify(rule, base, @headline)

        assert Date.compare(fields.repeat_end, @device_min) in [:eq, :gt]
        assert Date.compare(fields.repeat_end, @device_max) in [:eq, :lt]
      end
    end

    # VERIFY ruling 1: monthly-by-date days 29-31 are refused for EVERY
    # interval, base and end condition — the property form of the
    # example tests above, holding over the whole shape space the
    # generator no longer produces.
    property "monthly-by-date rules selecting day 29, 30 or 31 are refused (the law, not the Apple skip)" do
      check all(
              day <- integer(29..31),
              base <- base_gen(),
              end_kind <- member_of([:forever, :count, :until])
            ) do
        monthly = rule(%{"frequency" => "monthly", "days_of_the_month" => [day]})

        monthly =
          case end_kind do
            :forever -> monthly
            :count -> %{monthly | "count" => 3}
            :until -> %{monthly | "until" => "2030-06-30"}
          end

        assert {:error, %{reason: :unsupported_recurrence_rule, headline: @headline, date: base}} ==
                 RecurrenceMapper.classify(monthly, base, @headline)
      end
    end

    property "Nth-occurrence computation agrees with a brute-force day-by-day expansion" do
      check all(
              %{rule: rule, base: base} <- representable_gen(),
              count <- integer(1..25)
            ) do
        counted = %{rule | "count" => count, "until" => nil}

        assert {:ok, fields, warnings} = RecurrenceMapper.classify(counted, base, @headline)

        nth = nth_occurrence_oracle(counted, base, count)

        if nth == nil or Date.compare(nth, @device_max) == :gt do
          # The count runs past the last device date: clamped end plus the
          # :count_clamped warning, and repeat_forever stays false.
          assert fields.repeat_end == @device_max
          assert [%{flag: :count_clamped}] = warnings
          refute fields.repeat_forever
        else
          assert fields.repeat_end == nth
          assert warnings == []
          refute fields.repeat_forever
        end
      end
    end

    # An independent occurrence expansion: scan day by day from the base and
    # test each date directly against the rule, with no shared code with the
    # mapper. The scan is capped at the last device date; nil means the Nth
    # occurrence lies beyond it.
    defp nth_occurrence_oracle(rule, base, n) do
      rule
      |> matching_dates(base)
      |> Stream.take(n)
      |> Enum.at(n - 1)
    end

    defp matching_dates(rule, base) do
      Stream.iterate(base, &Date.add(&1, 1))
      |> Stream.take_while(&(Date.compare(&1, @device_max) != :gt))
      |> Stream.filter(&matches?(rule, base, &1))
    end

    defp matches?(%{"frequency" => "daily"} = rule, base, date) do
      diff = Date.diff(date, base)
      diff >= 0 and rem(diff, rule["interval"]) == 0
    end

    defp matches?(%{"frequency" => "weekly"} = rule, base, date) do
      selected = rule["days_of_the_week"] |> Enum.map(& &1["day"]) |> weekdays_or_base(base)

      weeks = div(Date.diff(sunday_start(date), sunday_start(base)), 7)

      date_day = weekday_index(date)

      Date.compare(date, base) != :lt and date_day in selected and
        rem(weeks, rule["interval"]) == 0
    end

    defp matches?(%{"frequency" => "monthly", "days_of_the_week" => [entry]} = rule, base, date) do
      ordinal = entry["week"]
      widx = weekday_index_of_code(entry["day"])

      months_diff = months_between(base, date)

      months_diff >= 0 and rem(months_diff, rule["interval"]) == 0 and
        date == ordinal_weekday_date(date.year, date.month, ordinal, widx)
    end

    defp matches?(
           %{"frequency" => "monthly", "days_of_the_month" => [day]} = rule,
           base,
           date
         ) do
      months_diff = months_between(base, date)

      months_diff >= 0 and rem(months_diff, rule["interval"]) == 0 and date.day == day
    end

    defp matches?(%{"frequency" => "yearly"} = rule, base, date) do
      years_diff = date.year - base.year

      years_diff >= 0 and rem(years_diff, rule["interval"]) == 0 and
        date.month == base.month and date.day == base.day
    end

    defp weekdays_or_base([], base), do: [weekday_index(base)]

    defp weekdays_or_base(codes, _base), do: Enum.map(codes, &weekday_index_of_code/1)

    defp weekday_index_of_code(code), do: Enum.find_index(@weekday_codes, &(&1 == code))

    # Date.day_of_week is ISO (Mon=1..Sun=7); the Palm bitmap is Sun=0..Sat=6.
    defp weekday_index(date), do: rem(Date.day_of_week(date), 7)

    defp sunday_start(date), do: Date.add(date, -weekday_index(date))

    defp months_between(base, date),
      do: date.year * 12 + date.month - (base.year * 12 + base.month)

    # The date of the ordinal-th (or last) weekday of a month, computed from
    # the month's calendar rather than reused from the mapper.
    defp ordinal_weekday_date(year, month, ordinal, widx) do
      first = Date.new!(year, month, 1)
      first_widx = weekday_index(first)

      case ordinal do
        -1 ->
          last_day = Date.days_in_month(Date.new!(year, month, 1))
          last = Date.new!(year, month, last_day)
          last_widx = weekday_index(last)
          back = rem(last_widx - widx + 7, 7)
          Date.add(last, -back)

        ordinal when ordinal in 1..4 ->
          offset = rem(widx - first_widx + 7, 7)
          Date.add(first, offset + (ordinal - 1) * 7)
      end
    end
  end

  ## Fetch-window expansion — the ingestion-side exception derivation

  # occurrence_dates/3 is the derivation half of the series-exceptions law
  # (amend 78ae68b): the ingestion path expands a series' stored rule
  # across the fetch window so a predicted occurrence the fetch does not
  # return can only mean the user deleted it. It must agree with the same
  # family arithmetic and the same COUNT/UNTIL end semantics classify/3
  # writes to the device — one expansion engine, never a second one.
  describe "occurrence_dates/3 — fetch-window expansion" do
    test "a daily forever rule predicts every interval-th day through the horizon" do
      assert {:ok, dates} =
               RecurrenceMapper.occurrence_dates(rule(), @base_monday, ~D[2026-12-13])

      assert dates == Enum.to_list(Date.range(~D[2026-11-30], ~D[2026-12-13]))
    end

    test "a weekly MO/FR rule predicts only the selected weekdays" do
      weekly =
        rule(%{
          "frequency" => "weekly",
          "days_of_the_week" => [byday(0, "MO"), byday(0, "FR")]
        })

      assert {:ok, dates} =
               RecurrenceMapper.occurrence_dates(weekly, @base_monday, ~D[2026-12-13])

      # 2026-11-30 is a Monday; the FR slot starts inside the same week.
      assert dates == [~D[2026-11-30], ~D[2026-12-04], ~D[2026-12-07], ~D[2026-12-11]]
    end

    test "a monthly by-date rule predicts the chosen day each interval-th month" do
      monthly = rule(%{"frequency" => "monthly", "days_of_the_month" => [15]})

      assert {:ok, dates} =
               RecurrenceMapper.occurrence_dates(monthly, ~D[2026-12-15], ~D[2027-03-01])

      assert dates == [~D[2026-12-15], ~D[2027-01-15], ~D[2027-02-15]]
    end

    test "a monthly by-day rule predicts the ordinal weekday each interval-th month" do
      monthly = rule(%{"frequency" => "monthly", "days_of_the_week" => [byday(2, "TU")]})

      # 2026-12-08 is the second Tuesday of December 2026 (Dec 1 was a
      # Tuesday); January's is the 12th, February 2027's the 9th.
      assert {:ok, dates} =
               RecurrenceMapper.occurrence_dates(monthly, ~D[2026-12-08], ~D[2027-02-20])

      assert dates == [~D[2026-12-08], ~D[2027-01-12], ~D[2027-02-09]]
    end

    test "a yearly rule predicts the base date each interval-th year" do
      yearly = rule(%{"frequency" => "yearly", "interval" => 1})

      assert {:ok, dates} =
               RecurrenceMapper.occurrence_dates(yearly, ~D[2026-06-15], ~D[2028-07-01])

      assert dates == [~D[2026-06-15], ~D[2027-06-15], ~D[2028-06-15]]
    end

    test "a COUNT rule stops expanding at its last occurrence even when the horizon is later" do
      counted = rule(%{"count" => 5})

      assert {:ok, dates} =
               RecurrenceMapper.occurrence_dates(counted, @base_monday, ~D[2026-12-31])

      assert dates == [
               ~D[2026-11-30],
               ~D[2026-12-01],
               ~D[2026-12-02],
               ~D[2026-12-03],
               ~D[2026-12-04]
             ]
    end

    test "a UNTIL rule stops expanding at the end date, inclusive" do
      untilled = rule(%{"until" => "2026-12-04"})

      assert {:ok, dates} =
               RecurrenceMapper.occurrence_dates(untilled, @base_monday, ~D[2026-12-31])

      assert dates == [
               ~D[2026-11-30],
               ~D[2026-12-01],
               ~D[2026-12-02],
               ~D[2026-12-03],
               ~D[2026-12-04]
             ]
    end

    test "an unrepresentable rule reports :unrepresentable instead of guessing" do
      assert :unrepresentable =
               RecurrenceMapper.occurrence_dates(
                 rule(%{"interval" => 300}),
                 @base_monday,
                 ~D[2026-12-13]
               )

      bysetpos = rule(%{"set_positions" => [1]})

      assert :unrepresentable =
               RecurrenceMapper.occurrence_dates(bysetpos, @base_monday, ~D[2026-12-13])
    end

    test "a horizon before the base date expands to nothing" do
      assert {:ok, []} =
               RecurrenceMapper.occurrence_dates(rule(), @base_monday, ~D[2026-11-29])
    end

    property "the window expansion agrees with the brute-force day-by-day oracle" do
      check all(
              %{rule: rule, base: base} <- representable_gen(),
              horizon_days <- integer(0..120)
            ) do
        # The oracle only ever scans inside the device date range; cap the
        # horizon the same way so the far edge compares like for like.
        through = min_date(Date.add(base, horizon_days), @device_max)
        forever = %{rule | "count" => nil, "until" => nil}

        assert {:ok, dates} = RecurrenceMapper.occurrence_dates(forever, base, through)

        expected =
          forever
          |> matching_dates(base)
          |> Stream.take_while(&(Date.compare(&1, through) != :gt))
          |> Enum.to_list()

        assert dates == expected
      end
    end

    defp min_date(a, b), do: if(Date.compare(a, b) == :gt, do: b, else: a)
  end

  ## The sync-window repeat end — the amended window law (f227c4b)

  # The window law (VERIFY ruling 2, 2026-12-18): a push candidate that
  # carries a recurrence rule windows on the RULE's repeat end, because
  # the stored end instant of a series row comes from one fetched
  # occurrence — once that instant passes, the old window would exclude
  # the series forever, and occurrence deletes and series edits would
  # never re-write the device record. repeat_end/2 is that law's one
  # query into the mapper: the same end machinery classify/3 uses
  # (UNTIL, the computed COUNT end, one engine, never a second), with
  # the no-end case answered as the device horizon 2031-12-31. A rule
  # the mapper cannot classify answers :unrepresentable — the same
  # convention occurrence_dates/3 set — and the WORKER treats that as
  # "no computable end" (the no-end case), so the candidate stays in
  # the window and the branch-1.2 refusal collectable keeps surfacing
  # instead of silently vanishing behind the window.
  describe "repeat_end/2 — the sync-window repeat end" do
    test "a rule with no end answers the device horizon 2031-12-31" do
      assert {:ok, @device_max} = RecurrenceMapper.repeat_end(rule(), @base_monday)
    end

    test "a UNTIL rule answers the UNTIL date itself" do
      assert {:ok, ~D[2030-06-30]} =
               RecurrenceMapper.repeat_end(rule(%{"until" => "2030-06-30"}), @base_monday)
    end

    test "a UNTIL beyond the device range clamps to the horizon" do
      assert {:ok, @device_max} =
               RecurrenceMapper.repeat_end(rule(%{"until" => "2035-01-01"}), @base_monday)
    end

    test "a COUNT rule answers the computed Nth-occurrence end" do
      assert {:ok, ~D[2026-12-02]} =
               RecurrenceMapper.repeat_end(rule(%{"count" => 3}), @base_monday)
    end

    test "a COUNT that runs past the last device date clamps to the horizon" do
      # 4000 daily occurrences from 2026-11-30 end far beyond 2031-12-31.
      assert {:ok, @device_max} =
               RecurrenceMapper.repeat_end(rule(%{"count" => 4000}), @base_monday)
    end

    test "an unrepresentable rule answers :unrepresentable, not a guess" do
      hourly = rule(%{"frequency" => "hourly"})
      assert :unrepresentable = RecurrenceMapper.repeat_end(hourly, @base_monday)

      # The ruling-1 refusal shapes answer the same way: their repeat
      # end is not computable because the rule never reaches the device.
      monthly_31 = rule(%{"frequency" => "monthly", "days_of_the_month" => [31]})
      assert :unrepresentable = RecurrenceMapper.repeat_end(monthly_31, ~D[2026-01-31])

      assert :unrepresentable =
               RecurrenceMapper.repeat_end(rule(%{"frequency" => "yearly"}), ~D[2028-02-29])
    end

    test "a malformed end condition answers :unrepresentable" do
      # count and until together is drift the classifier refuses; the
      # window query must not guess an end for it either.
      both = rule(%{"count" => 3, "until" => "2030-06-30"})
      assert :unrepresentable = RecurrenceMapper.repeat_end(both, @base_monday)
    end
  end
end

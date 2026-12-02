defmodule PalmSync4Mac.Comms.Pidlp.DatebookAppointmentTest do
  @moduledoc """
  The converter tests: DatebookAppointment.from_calendar_event/3 implements
  the datebook one-way parity contract's classification decision tree
  (branch 1 recurrence, branch 2 all-day, branch 3 timed), the R2 day-frame
  gate, the R5 lossy ISO-8859-1 substitution, the 255-byte description cap,
  the A5 device-range gate, the E2 Mac-system-timezone span arithmetic, and
  the repeat_end never-'now' latent bug fix. Every branch and both sides of
  every boundary has a test.

  All local-date assertions run against TMTime's system-tz path with the
  zone pinned to UTC (or Asia/Tokyo for the AC8 proof), so dates do not
  move with the host machine's timezone.
  """

  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureLog

  alias PalmSync4Mac.Comms.Pidlp.AlarmAdvanceUnit
  alias PalmSync4Mac.Comms.Pidlp.DatebookAppointment
  alias PalmSync4Mac.Comms.Pidlp.DayOfMonthType
  alias PalmSync4Mac.Comms.Pidlp.RepeatType
  alias PalmSync4Mac.Comms.Pidlp.TM
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.EventKit.RecurrenceMapper
  alias PalmSync4Mac.Utils.TMTime

  @start_date ~U[2026-11-30 10:00:00Z]
  @end_date ~U[2026-11-30 11:00:00Z]

  # The standard conversion context: a modern CalendarDB device with a
  # successfully read day frame (Day Start 8, Day End 17). Tests override
  # pieces per scenario.
  @ctx %{device_kind: :calendar, day_start_hour: 8, day_end_hour: 17}

  # 2026-11-30 is a Monday; 2026-01-01 is a Thursday. Every hand-computed
  # weekday in these fixtures derives from those two anchors.
  @monday_start ~U[2026-11-30 10:00:00Z]
  @overnight_start ~U[2026-11-30 23:00:00Z]
  @overnight_end ~U[2026-12-01 06:00:00Z]

  setup do
    prior_pick = Application.get_env(:palm_sync_4_mac, :pick_alarm)
    on_exit(fn -> Application.put_env(:palm_sync_4_mac, :pick_alarm, prior_pick) end)

    # The converter's span arithmetic flows through TMTime's system-tz
    # path (the E2 resolution: Mac system timezone, never raw UTC dates).
    # Pinning the zone here makes every local-date assertion deterministic
    # regardless of the host running the suite; the AC8 test re-pins it to
    # a positive-offset zone to prove the conversion itself.
    patch(TMTime, :system_tz, fn -> "UTC" end)

    :ok
  end

  defp put_pick(pick), do: Application.put_env(:palm_sync_4_mac, :pick_alarm, pick)

  defp build_event(overrides \\ []) do
    struct!(
      %CalendarEvent{
        title: "Test Event",
        start_date: @start_date,
        end_date: @end_date,
        alarms_seconds: []
      },
      overrides
    )
  end

  defp convert(event, ctx \\ @ctx, rec_id \\ 0),
    do: DatebookAppointment.from_calendar_event(event, rec_id, ctx)

  defp build_appointment(event, rec_id \\ 0, ctx \\ @ctx) do
    assert {:ok, %DatebookAppointment{} = appointment, _warnings} =
             DatebookAppointment.from_calendar_event(event, rec_id, ctx)

    appointment
  end

  defp alarm_triple(%DatebookAppointment{} = appointment),
    do: {appointment.alarm, appointment.alarm_advance, appointment.alarm_advance_units}

  # The canonical single-rule object exactly as the Swift port serializes
  # it; the recurrence tests override from this base.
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

  # A %TM{} at midnight of the given date — the shape the converter must
  # use for repeat ends and exception dates (tm_mon 0-based, tm_year since
  # 1900, mirroring the C struct tm).
  defp tm_date(year, month, day),
    do: %TM{tm_year: year - 1900, tm_mon: month - 1, tm_mday: day}

  defp at_hour(%TM{} = tm, hour), do: %{tm | tm_hour: hour}

  defp unix_tm(%DateTime{} = dt, tz \\ "UTC"),
    do: TMTime.unix_to_tm(DateTime.to_unix(dt), tz)

  defp all_day_event(start_dt, end_dt, overrides \\ []) do
    build_event(
      Keyword.merge(
        [is_all_day: true, start_date: start_dt, end_date: end_dt],
        overrides
      )
    )
  end

  ## Pre-tree day-frame gate (R2: no factory-default fallback)

  describe "from_calendar_event/3 day-frame gate" do
    test "an all-day event with no read day frame stops with :day_frame_unavailable" do
      event = all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-02 00:00:00Z])

      assert convert(event, %{device_kind: :calendar, day_start_hour: nil, day_end_hour: 17}) ==
               {:error,
                %{
                  reason: :day_frame_unavailable,
                  headline: "Test Event",
                  date: ~D[2026-12-01]
                }}
    end

    test "an all-day event with no day end hour is equally refused" do
      event = all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-02 00:00:00Z])

      assert convert(event, %{device_kind: :calendar, day_start_hour: 8, day_end_hour: nil}) ==
               {:error,
                %{reason: :day_frame_unavailable, headline: "Test Event", date: ~D[2026-12-01]}}
    end

    test "a timed event is NOT affected by a missing day frame" do
      put_pick(:last)

      assert {:ok, %DatebookAppointment{}, []} =
               convert(build_event(), %{
                 device_kind: :calendar,
                 day_start_hour: nil,
                 day_end_hour: nil
               })
    end

    test "the gate runs before the recurrence branch for an all-day recurring event" do
      patch(RecurrenceMapper, :classify, fn _rule, _base, _headline ->
        raise "the day-frame gate must stop all-day candidates before the tree runs"
      end)

      event =
        all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-02 00:00:00Z],
          recurrence_rule: rule(%{"frequency" => "yearly"})
        )

      assert convert(event, %{device_kind: :calendar, day_start_hour: nil, day_end_hour: nil}) ==
               {:error,
                %{reason: :day_frame_unavailable, headline: "Test Event", date: ~D[2026-12-01]}}
    end
  end

  ## Branch 1 — recurrence (rule 1 before rule 2 and 3)

  describe "from_calendar_event/3 branch 1.1 — representable recurrence" do
    test "a timed daily rule writes a repeat record ending forever at the base date" do
      put_pick(:last)

      event = build_event(recurrence_rule: rule(), start_date: @monday_start)

      assert {:ok, appointment, []} = convert(event)

      assert appointment.repeat_type == RepeatType.Daily.value()
      assert appointment.repeat_frequency == 1
      assert appointment.repeat_forever
      assert appointment.repeat_end == tm_date(2026, 11, 30)
      assert appointment.event == false
      assert appointment.begin == unix_tm(@monday_start)
      assert appointment.end == unix_tm(~U[2026-11-30 11:00:00Z])
      assert appointment.exceptions_count == 0
    end

    test "a weekly rule carries the mapper's bitmap and computed count end" do
      put_pick(:last)

      weekly =
        rule(%{
          "frequency" => "weekly",
          "days_of_the_week" => [%{"week" => 0, "day" => "MO"}],
          "count" => 2
        })

      assert {:ok, appointment, []} = convert(build_event(recurrence_rule: weekly))

      assert appointment.repeat_type == RepeatType.Weekly.value()
      assert appointment.repeat_days == [0, 1, 0, 0, 0, 0, 0]
      refute appointment.repeat_forever
      # Base Monday 2026-11-30, count 2: Nov 30 and Dec 7.
      assert appointment.repeat_end == tm_date(2026, 12, 7)
    end

    test "an all-day recurring event takes the day-frame pair, proving rule 1 runs before rule 2" do
      put_pick(:last)

      event =
        all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-02 00:00:00Z],
          recurrence_rule: rule(%{"frequency" => "yearly"})
        )

      assert {:ok, appointment, []} = convert(event)

      assert appointment.repeat_type == RepeatType.Yearly.value()
      # The base pair is rule 2's Day Start to Day End, not rule 3's event
      # times, and the record repeats it yearly.
      assert appointment.begin == at_hour(unix_tm(~U[2026-12-01 00:00:00Z]), 8)
      assert appointment.end == at_hour(unix_tm(~U[2026-12-01 00:00:00Z]), 17)
      assert appointment.event == false
    end

    test "a timed overnight recurring event fits one day and keeps its event pair" do
      put_pick(:last)

      event =
        build_event(
          recurrence_rule: rule(),
          start_date: @overnight_start,
          end_date: @overnight_end
        )

      assert {:ok, appointment, []} = convert(event)

      assert appointment.begin == unix_tm(@overnight_start)
      assert appointment.end == unix_tm(@overnight_end)
      assert appointment.event == false
      assert appointment.repeat_type == RepeatType.Daily.value()
    end

    test "every exception date of the series is written as a TM at midnight" do
      put_pick(:last)

      event =
        build_event(
          recurrence_rule: rule(),
          exception_dates: [~D[2026-12-05], ~D[2027-01-10]]
        )

      assert {:ok, appointment, []} = convert(event)

      assert appointment.exceptions_count == 2
      assert appointment.exceptions_actual == [tm_date(2026, 12, 5), tm_date(2027, 1, 10)]
    end

    test "an exception date beyond 2031 is skipped and logged, the rest are written" do
      put_pick(:last)

      event =
        build_event(
          recurrence_rule: rule(),
          exception_dates: [~D[2033-05-01], ~D[2026-12-05]]
        )

      log = capture_log(fn -> convert(event) end)
      assert log =~ "outside the device date range"

      assert {:ok, appointment, []} = convert(event)
      assert appointment.exceptions_count == 1
      assert appointment.exceptions_actual == [tm_date(2026, 12, 5)]
    end

    test "a mapper count clamp passes through as a collectable warning" do
      put_pick(:last)

      event = build_event(recurrence_rule: rule(%{"count" => 50_000}))

      assert {:ok, appointment, [warning]} = convert(event)

      assert appointment.repeat_end == tm_date(2031, 12, 31)
      assert warning == %{flag: :count_clamped, headline: "Test Event", date: ~D[2026-11-30]}
    end
  end

  describe "from_calendar_event/3 branch 1.2 — unrepresentable recurrence" do
    test "the multi-rule boolean stops the write before the mapper is ever called" do
      patch(RecurrenceMapper, :classify, fn _rule, _base, _headline ->
        raise "the multi-rule gate must refuse the event without classifying"
      end)

      event = build_event(recurrence_rule: rule(), multi_recurrence_rule: true)

      assert convert(event) ==
               {:error,
                %{
                  reason: :unsupported_recurrence_rule,
                  headline: "Test Event",
                  date: ~D[2026-11-30]
                }}
    end

    test "a mapper-unrepresentable rule passes its error payload through" do
      event = build_event(recurrence_rule: rule(%{"interval" => 300}))

      assert convert(event) ==
               {:error,
                %{
                  reason: :unsupported_recurrence_rule,
                  headline: "Test Event",
                  date: ~D[2026-11-30]
                }}
    end

    test "a recurring timed event that spans more than one day is refused" do
      event =
        build_event(
          recurrence_rule: rule(),
          start_date: ~U[2026-12-01 10:00:00Z],
          end_date: ~U[2026-12-03 12:00:00Z]
        )

      assert convert(event) ==
               {:error,
                %{
                  reason: :unsupported_recurrence_rule,
                  headline: "Test Event",
                  date: ~D[2026-12-01]
                }}
    end

    test "a recurring all-day event spanning several days is refused" do
      event =
        all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-03 00:00:00Z], recurrence_rule: rule())

      assert convert(event) ==
               {:error,
                %{
                  reason: :unsupported_recurrence_rule,
                  headline: "Test Event",
                  date: ~D[2026-12-01]
                }}
    end
  end

  ## Branch 2 — all-day (no rule)

  describe "from_calendar_event/3 branch 2.1 — single-day all-day" do
    test "begin is Day Start at minute 00, end is Day End, timeless flag stays false" do
      put_pick(:last)

      event = all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-02 00:00:00Z])

      assert {:ok, appointment, []} = convert(event)

      begin_tm = unix_tm(~U[2026-12-01 00:00:00Z])

      assert appointment.begin == %{begin_tm | tm_hour: 8, tm_min: 0, tm_sec: 0}
      assert appointment.end == %{begin_tm | tm_hour: 17, tm_min: 0, tm_sec: 0}
      assert appointment.event == false
      assert appointment.repeat_type == RepeatType.None.value()
    end

    test "the pair uses the ctx day frame, whatever the device's hours are" do
      put_pick(:last)

      event = all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-02 00:00:00Z])

      assert {:ok, appointment, []} =
               convert(event, %{device_kind: :calendar, day_start_hour: 9, day_end_hour: 18})

      assert appointment.begin.tm_hour == 9
      assert appointment.end.tm_hour == 18
    end

    test "a non-repeating record's repeat end is the begin date, never a 'now' default" do
      put_pick(:last)

      event = all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-02 00:00:00Z])

      assert {:ok, appointment, []} = convert(event)
      assert appointment.repeat_end == tm_date(2026, 12, 1)
    end
  end

  describe "from_calendar_event/3 branch 2.2 — multi-day all-day" do
    test "daily repeat at frequency 1 ends on the last day of the span" do
      put_pick(:last)

      # Apple serializes all-day ends exclusively: an event showing Dec 1
      # through Dec 3 ends at the Dec 4 midnight instant.
      event = all_day_event(~U[2026-12-01 00:00:00Z], ~U[2026-12-04 00:00:00Z])

      assert {:ok, appointment, []} = convert(event)

      assert appointment.begin == at_hour(unix_tm(~U[2026-12-01 00:00:00Z]), 8)
      assert appointment.end == at_hour(unix_tm(~U[2026-12-01 00:00:00Z]), 17)
      assert appointment.repeat_type == RepeatType.Daily.value()
      assert appointment.repeat_frequency == 1
      assert appointment.repeat_forever == false
      assert appointment.repeat_end == tm_date(2026, 12, 3)
      assert appointment.event == false
    end
  end

  ## Branch 3 — timed (no rule)

  describe "from_calendar_event/3 branch 3.1 — timed fits one day" do
    test "a plain same-date pair becomes a plain record with event flag false" do
      put_pick(:last)

      assert {:ok, appointment, []} = convert(build_event())

      assert appointment.begin == unix_tm(@start_date)
      assert appointment.end == unix_tm(@end_date)
      assert appointment.event == false
      assert appointment.repeat_type == RepeatType.None.value()
      assert appointment.repeat_frequency == 0
    end

    test "an overnight pair (end next date, end time before begin) still fits one day" do
      put_pick(:last)

      event = build_event(start_date: @overnight_start, end_date: @overnight_end)

      assert {:ok, appointment, []} = convert(event)

      assert appointment.begin == unix_tm(@overnight_start)
      assert appointment.end == unix_tm(@overnight_end)
      assert appointment.event == false
      assert appointment.repeat_type == RepeatType.None.value()
    end

    test "a zero-length event (start == end) is a plain record, not a timeless one" do
      # The old converter set the timeless flag when start == end. The
      # contract removes that: only branch 3.2 (a span beyond the overnight
      # convention) writes the timeless flag, and a zero-length pair fits
      # one day.
      put_pick(:last)

      event = build_event(start_date: @start_date, end_date: @start_date)

      assert {:ok, appointment, []} = convert(event)
      assert appointment.event == false
    end
  end

  describe "from_calendar_event/3 branch 3.2 — timed spans more than one day" do
    test "a next-date end AFTER the begin time becomes a timeless daily record with a warning" do
      put_pick(:last)

      event =
        build_event(
          start_date: ~U[2026-11-30 10:00:00Z],
          end_date: ~U[2026-12-01 12:00:00Z]
        )

      log =
        capture_log(fn ->
          assert {:ok, appointment, []} = convert(event)
          assert appointment.event == true
          assert appointment.repeat_type == RepeatType.Daily.value()
          assert appointment.repeat_frequency == 1
          assert appointment.repeat_forever == false
          assert appointment.repeat_end == tm_date(2026, 12, 1)
          assert appointment.begin == unix_tm(~U[2026-11-30 10:00:00Z])
        end)

      assert log =~ "spans more than one day"
    end

    test "a multi-day timed event ends its daily repeat on the last day" do
      put_pick(:last)

      event =
        build_event(
          start_date: ~U[2026-11-30 10:00:00Z],
          end_date: ~U[2026-12-02 12:00:00Z]
        )

      assert {:ok, appointment, []} = convert(event)

      assert appointment.event == true
      assert appointment.repeat_end == tm_date(2026, 12, 2)
    end
  end

  ## A5 — the device date range gate

  describe "from_calendar_event/3 device range gate" do
    test "an event beginning after 2031 stops with :date_out_of_device_range" do
      event =
        build_event(start_date: ~U[2033-06-01 10:00:00Z], end_date: ~U[2033-06-01 11:00:00Z])

      assert convert(event) ==
               {:error,
                %{reason: :date_out_of_device_range, headline: "Test Event", date: ~D[2033-06-01]}}
    end

    test "an event beginning before 1904 stops with :date_out_of_device_range" do
      event =
        build_event(start_date: ~U[1899-06-01 10:00:00Z], end_date: ~U[1899-06-01 11:00:00Z])

      assert convert(event) ==
               {:error,
                %{reason: :date_out_of_device_range, headline: "Test Event", date: ~D[1899-06-01]}}
    end

    test "a timed span whose repeat end falls past 2031 stops the write" do
      # The begin (2031-12-31) is inside the range, but branch 3.2 would
      # write a repeat end on 2032-01-02 — outside the device date word.
      event =
        build_event(
          start_date: ~U[2031-12-31 10:00:00Z],
          end_date: ~U[2032-01-02 12:00:00Z]
        )

      assert convert(event) ==
               {:error,
                %{reason: :date_out_of_device_range, headline: "Test Event", date: ~D[2031-12-31]}}
    end

    test "an all-day span whose last shown day falls past 2031 stops the write" do
      # Tokyo-style exclusive end: Dec 30 2031 through Jan 1 2032 shows on
      # four days, the last of which is outside the device range.
      event = all_day_event(~U[2031-12-30 00:00:00Z], ~U[2032-01-02 00:00:00Z])

      assert convert(event) ==
               {:error,
                %{reason: :date_out_of_device_range, headline: "Test Event", date: ~D[2031-12-30]}}
    end
  end

  ## E2 / AC8 — spans compute in the Mac system timezone

  describe "from_calendar_event/3 span timezone (AC8)" do
    test "an all-day event whose Mac-local midnight falls on another UTC date keeps its local date" do
      put_pick(:last)

      # 2026-12-01T15:00:00Z is 2026-12-02 00:00 in Asia/Tokyo (UTC+9): an
      # all-day event on Tokyo's December 2nd. A converter that used the
      # raw UTC dates would build the record on December 1st instead —
      # exactly the shift this test forbids.
      patch(TMTime, :system_tz, fn -> "Asia/Tokyo" end)

      event = all_day_event(~U[2026-12-01 15:00:00Z], ~U[2026-12-02 15:00:00Z])

      assert {:ok, appointment, []} = convert(event)

      assert appointment.begin == %{
               unix_tm(~U[2026-12-01 15:00:00Z], "Asia/Tokyo")
               | tm_hour: 8,
                 tm_min: 0,
                 tm_sec: 0
             }

      assert appointment.begin.tm_mday == 2
      assert appointment.begin.tm_mon == 11
      assert appointment.begin.tm_year == 126
      assert appointment.repeat_type == RepeatType.None.value()
    end

    test "a multi-day all-day span's repeat end also comes from Mac-local dates" do
      put_pick(:last)

      # Tokyo dates: Dec 2 through Dec 4 (end instant Dec 4 15:00Z is
      # Dec 5 00:00 Tokyo). Raw UTC dates would wrongly end the span on
      # December 3rd.
      patch(TMTime, :system_tz, fn -> "Asia/Tokyo" end)

      event = all_day_event(~U[2026-12-01 15:00:00Z], ~U[2026-12-04 15:00:00Z])

      assert {:ok, appointment, []} = convert(event)

      assert appointment.repeat_type == RepeatType.Daily.value()
      assert appointment.repeat_end == tm_date(2026, 12, 4)
    end
  end

  ## Note and location assembly (device-kind split)

  describe "from_calendar_event/3 note and location assembly" do
    test "on a CalendarDB device the location goes to the native field, not the note" do
      put_pick(:last)

      appointment =
        build_event(notes: "Line one", url: "https://example.com", location: "Paris")
        |> build_appointment()

      assert appointment.note == "Line one\nURL: https://example.com"
      assert appointment.location == "Paris"
    end

    test "on a DatebookDB device the location is appended to the note as its last line" do
      put_pick(:last)

      appointment =
        build_event(notes: "Line one", url: "https://example.com", location: "Paris")
        |> build_appointment(0, %{device_kind: :datebook, day_start_hour: 8, day_end_hour: 17})

      # The law's assembly order: the event note, then the URL line, then
      # the location line — and the location must never disappear without
      # a trace, so pre-5.2 devices carry it in the note.
      assert appointment.note == "Line one\nURL: https://example.com\nLocation: Paris"
      assert appointment.location == ""
    end

    test "a DatebookDB event without a location adds no location line" do
      put_pick(:last)

      appointment =
        build_event(notes: "Line one", url: nil, location: nil)
        |> build_appointment(0, %{device_kind: :datebook, day_start_hour: 8, day_end_hour: 17})

      assert appointment.note == "Line one"
    end

    test "the assembled note is cut at 4000 characters" do
      put_pick(:last)

      appointment =
        build_event(notes: String.duplicate("x", 4_100), url: nil, location: nil)
        |> build_appointment()

      assert appointment.note == String.duplicate("x", 4_000)
    end
  end

  ## R5 — lossy ISO-8859-1 substitution

  describe "from_calendar_event/3 ISO-8859-1 encoding" do
    test "convertible strings encode cleanly with no warning" do
      put_pick(:last)

      assert {:ok, appointment, []} = convert(build_event(title: "Café Sync"))

      assert appointment.description == "Caf" <> <<0xE9>> <> " Sync"
    end

    test "unconvertible characters become '?' and the event still syncs with a warning" do
      put_pick(:last)

      assert {:ok, appointment, [warning]} = convert(build_event(title: "Board ✓ Review"))

      assert appointment.description == "Board ? Review"

      assert warning == %{
               flag: :lossy_substitution,
               headline: "Board ✓ Review",
               date: ~D[2026-11-30]
             }
    end

    test "every unconvertible character is replaced, one '?' each" do
      put_pick(:last)

      assert {:ok, appointment, [warning]} = convert(build_event(title: "会議", notes: nil))

      assert appointment.description == "??"
      assert warning.flag == :lossy_substitution
    end

    test "one lossy warning covers the event even when title and note both needed substitution" do
      put_pick(:last)

      assert {:ok, appointment, warnings} =
               convert(build_event(title: "Board ✓", notes: "会議"))

      assert appointment.description == "Board ?"
      assert appointment.note == "??"
      assert warnings == [%{flag: :lossy_substitution, headline: "Board ✓", date: ~D[2026-11-30]}]
    end
  end

  ## R1 — the 255-byte description cap

  describe "from_calendar_event/3 description byte cap" do
    test "a description longer than 255 encoded bytes is cut and the cut is logged" do
      put_pick(:last)

      event = build_event(title: String.duplicate("a", 300))

      log =
        capture_log(fn ->
          assert {:ok, appointment, []} = convert(event)
          assert appointment.description == String.duplicate("a", 255)
          assert byte_size(appointment.description) == 255
        end)

      assert log =~ "exceeds 255 bytes"
    end

    test "the cut lands on encoded single-byte boundaries, never splitting a source character" do
      put_pick(:last)

      # 254 ASCII characters, then a two-byte UTF-8 'é' (one byte once
      # encoded), then 45 more. The encoded string is 300 bytes; the cut
      # keeps exactly 255 of them and the é survives whole at the seam.
      title = String.duplicate("a", 254) <> "é" <> String.duplicate("b", 45)

      assert {:ok, appointment, []} = convert(build_event(title: title))

      assert appointment.description == String.duplicate("a", 254) <> <<0xE9>>
      assert byte_size(appointment.description) == 255
    end

    test "a lossy long description substitutes first, then cuts at 255 bytes" do
      put_pick(:last)

      event = build_event(title: String.duplicate("✓", 300))

      log =
        capture_log(fn ->
          assert {:ok, appointment, [warning]} = convert(event)

          assert appointment.description == String.duplicate("?", 255)
          assert warning.flag == :lossy_substitution
        end)

      assert log =~ "exceeds 255 bytes"
    end
  end

  ## The repeat_end never-'now' latent bug

  describe "from_calendar_event/3 repeat_end regressions" do
    test "a forever rule sets repeat_end from the begin date, not from 'now'" do
      put_pick(:last)

      # Under the old struct-default bug, an untouched repeat_end carried
      # the conversion moment (2026-12-02 on the wall clock) instead of
      # the series anchor. The begin date pins it.
      assert {:ok, appointment, []} = convert(build_event(recurrence_rule: rule()))

      assert appointment.repeat_end == tm_date(2026, 11, 30)
    end

    test "a counted rule sets repeat_end to the computed Nth occurrence" do
      put_pick(:last)

      event = build_event(recurrence_rule: rule(%{"count" => 2}))

      assert {:ok, appointment, []} = convert(event)
      assert appointment.repeat_end == tm_date(2026, 12, 1)
    end

    test "a plain record sets repeat_end to the begin date as well" do
      put_pick(:last)

      assert {:ok, appointment, []} = convert(build_event())
      assert appointment.repeat_end == tm_date(2026, 11, 30)
    end
  end

  ## Alarm mapping and the pre-existing regressions (signature updated)

  describe "from_calendar_event/3 alarm mapping" do
    test "empty alarms_seconds means no alarm under :first pick" do
      put_pick(:first)

      appointment = build_event(alarms_seconds: []) |> build_appointment()

      assert alarm_triple(appointment) == {false, 0, AlarmAdvanceUnit.Minutes.value()}
    end

    test "empty alarms_seconds means no alarm under :last pick" do
      put_pick(:last)

      appointment = build_event(alarms_seconds: []) |> build_appointment()

      assert alarm_triple(appointment) == {false, 0, AlarmAdvanceUnit.Minutes.value()}
    end

    test ":first pick selects the farthest offset and maps it to days" do
      put_pick(:first)

      appointment = build_event(alarms_seconds: [-86_400, -600]) |> build_appointment()

      assert alarm_triple(appointment) == {true, 1, AlarmAdvanceUnit.Days.value()}
    end

    test ":last pick selects the closest offset and maps it to minutes" do
      put_pick(:last)

      appointment = build_event(alarms_seconds: [-86_400, -600]) |> build_appointment()

      assert alarm_triple(appointment) == {true, 10, AlarmAdvanceUnit.Minutes.value()}
    end

    test "a single-element defaulted list maps identically under :first" do
      put_pick(:first)

      appointment = build_event(alarms_seconds: [-600]) |> build_appointment()

      assert alarm_triple(appointment) == {true, 10, AlarmAdvanceUnit.Minutes.value()}
    end

    test "a single-element defaulted list maps identically under :last" do
      put_pick(:last)

      appointment = build_event(alarms_seconds: [-600]) |> build_appointment()

      assert alarm_triple(appointment) == {true, 10, AlarmAdvanceUnit.Minutes.value()}
    end

    test "an offset divisible by hours maps to the Hours unit" do
      put_pick(:last)

      appointment = build_event(alarms_seconds: [-7_200]) |> build_appointment()

      assert alarm_triple(appointment) == {true, 2, AlarmAdvanceUnit.Hours.value()}
    end

    test "an offset divisible by days maps to the Days unit" do
      put_pick(:last)

      appointment = build_event(alarms_seconds: [-172_800]) |> build_appointment()

      assert alarm_triple(appointment) == {true, 2, AlarmAdvanceUnit.Days.value()}
    end

    test "offset 0 is a valid at-start alarm" do
      put_pick(:last)

      appointment = build_event(alarms_seconds: [0]) |> build_appointment()

      assert alarm_triple(appointment) == {true, 0, AlarmAdvanceUnit.Minutes.value()}
    end
  end

  describe "from_calendar_event/3 existing mappings regression" do
    test "fully populated event keeps description, times, note and location on a CalendarDB device" do
      put_pick(:last)

      appointment =
        build_event(
          title: "Café Sync",
          notes: "Line one",
          url: "https://example.com",
          location: "Paris"
        )
        |> build_appointment()

      assert appointment.description == "Caf" <> <<0xE9>> <> " Sync"
      assert appointment.note == "Line one\nURL: https://example.com"
      assert appointment.location == "Paris"
      assert appointment.event == false

      # begin/end replicate C's localtime(): they map the event times
      # through unix_to_tm in the pinned zone, so compare against the same
      # pipeline instead of wall-clock fields.
      assert appointment.begin == unix_tm(@start_date)
      assert appointment.end == unix_tm(@end_date)
      assert %TM{} = appointment.begin
    end

    test "note omits a missing URL and ISO-8859-1 encodes non-ASCII notes" do
      put_pick(:last)

      appointment =
        build_event(title: "Plain", notes: "Résumé", url: nil) |> build_appointment()

      assert appointment.note == "R" <> <<0xE9>> <> "sum" <> <<0xE9>>
    end

    test "rec_id is passed through unchanged, 0 still means new record" do
      put_pick(:last)

      assert build_appointment(build_event(), 987_654).rec_id == 987_654
      assert build_appointment(build_event()).rec_id == 0
    end

    test "repeat fields keep their non-repeating defaults except repeat_end, which is the begin date" do
      put_pick(:last)

      appointment = build_event() |> build_appointment()

      assert appointment.repeat_type == RepeatType.None.value()
      assert appointment.repeat_forever == false
      assert appointment.repeat_frequency == 0
      assert appointment.repeat_day == DayOfMonthType.FirstSun.value()
      assert appointment.repeat_days == [0, 0, 0, 0, 0, 0, 0]
      assert appointment.repeat_weekstart == 0
      assert appointment.exceptions_count == 0
      assert appointment.exceptions_actual == []
      assert appointment.repeat_end == tm_date(2026, 11, 30)
    end

    test "category defaults to 0 (Unfiled) and is settable" do
      put_pick(:last)

      appointment = build_event() |> build_appointment()

      assert appointment.category == 0

      assert %DatebookAppointment{description: "any", category: 7}.category == 7
    end
  end
end

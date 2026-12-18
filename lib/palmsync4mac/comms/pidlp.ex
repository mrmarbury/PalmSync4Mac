defmodule PalmSync4Mac.Comms.Pidlp do
  @moduledoc """
  Implemntation of the PiDlp functions for Palm devices.
  """
  use Unifex.Loader
  use EnumType

  defenum RepeatType, :integer do
    value(None, 0)
    value(Daily, 1)
    value(Weekly, 2)
    value(MonthlyByDay, 3)
    value(MonthlyByDate, 4)
    value(Yearly, 5)
  end

  defenum AlarmAdvanceUnit, :integer do
    value(Minutes, 0)
    value(Hours, 1)
    value(Days, 2)
  end

  # DayOfMonthType numbers its slots exactly as the wire does: the
  # vendored pilot-link reference pi-datebook.h defines enum
  # DayOfMonthType as dom1stSun=0 through domLastSat=34, and the Palm
  # OS Date Book application decodes the byte itself (DateDB.c
  # UnDayOfMonth: weekday = byte % 7 with Sunday=0, week = byte / 7
  # with week 4 meaning the last). The NIF copies this integer into
  # the C enum field untranslated and pilot-link packs the raw value
  # onto the wire, so the Elixir numbering IS the device numbering —
  # there is no translation step anywhere to fix up a mismatch. This
  # enum previously numbered the same slots 1-based (FirstSun=1 ..
  # LastSat=35), which wrote every monthly-by-day record one weekday
  # off on the device and made byte 35 decode as a fifth-week date
  # the device never produces; the engineer ruled on 2026-12-18 (task
  # fix-d, Refs: #54) that the enum match the wire. The exhaustive
  # device-oracle test
  # (test/palmsync4mac/comms/pidlp/day_of_month_type_test.exs) pins
  # every slot against the device's decode arithmetic.
  defenum DayOfMonthType, :integer do
    value(FirstSun, 0)
    value(FirstMon, 1)
    value(FirstTue, 2)
    value(FirstWen, 3)
    value(FirstThu, 4)
    value(FirstFri, 5)
    value(FirstSat, 6)
    value(SecondSun, 7)
    value(SecondMon, 8)
    value(SecondTue, 9)
    value(SecondWen, 10)
    value(SecondThu, 11)
    value(SecondFri, 12)
    value(SecondSat, 13)
    value(ThirdSun, 14)
    value(ThirdMon, 15)
    value(ThirdTue, 16)
    value(ThirdWen, 17)
    value(ThirdThu, 18)
    value(ThirdFri, 19)
    value(ThirdSat, 20)
    value(FourthSun, 21)
    value(FourthMon, 22)
    value(FourthTue, 23)
    value(FourthWen, 24)
    value(FourthThu, 25)
    value(FourthFri, 26)
    value(FourthSat, 27)
    value(LastSun, 28)
    value(LastMon, 29)
    value(LastTue, 30)
    value(LastWen, 31)
    value(LastThu, 32)
    value(LastFri, 33)
    value(LastSat, 34)
  end
end

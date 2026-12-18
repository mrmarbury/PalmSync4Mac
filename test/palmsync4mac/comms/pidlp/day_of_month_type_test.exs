defmodule PalmSync4Mac.Comms.Pidlp.DayOfMonthTypeTest do
  @moduledoc """
  The device-oracle test for the DayOfMonthType enum.

  WHY THIS TEST EXISTS: the enum's integers travel to the Palm device
  verbatim — the NIF copies each Elixir integer into the C enum field
  untranslated (pidlp.c assigns `pilot_appointment.repeatDay =
  appointment.repeat_day` and its CalendarDB twin) and pilot-link packs
  the raw number onto the wire. The device then decodes the byte with
  its OWN arithmetic, and for a time the Elixir enum numbered its slots
  differently (1-based), so every monthly-by-day record landed one
  weekday off on the device. The engineer ruled on 2026-12-18 (task
  fix-d, Refs: #54) that the Elixir enum must match the wire exactly.

  THE ORACLE: the decode semantics below come ONLY from the vendored
  references, never from the Elixir enum being tested. The pilot-link
  header `docs/references/pilot-link/pi-datebook.h` defines
  `enum DayOfMonthType` as dom1stSun=0 through domLastSat=34 and its
  own comment states the device decode: "taking the value mod 7 to get
  the day of the week, and div 7 to get the week value, with week 4
  (of 0) meaning the last". The Palm OS Date Book application source
  `docs/references/palm-sdk/DateDB.c` implements exactly that in
  `UnDayOfMonth`: `dayOfWeek = dayOfMonth % daysInWeek; week =
  dayOfMonth / daysInWeek`. From the header's own slot order
  (dom1stSun is value 0, dom1stMon is value 1, and so on), the
  weekday decode is Sunday=0 through Saturday=6.
  """

  use ExUnit.Case, async: true

  alias PalmSync4Mac.Comms.Pidlp.DayOfMonthType

  # The device weekday order, Sunday first: byte % 7 yields an index
  # into this list (pi-datebook.h dom1stSun=0, dom1stMon=1, ...).
  @device_weekdays ~w(Sun Mon Tue Wen Thu Fri Sat)

  # The device week groups, byte div 7: slots 0-3 are First..Fourth and
  # slot 4 is the Last group (pi-datebook.h: week 4 means the last,
  # be it fourth or fifth).
  @device_week_groups %{"First" => 0, "Second" => 1, "Third" => 2, "Fourth" => 3, "Last" => 4}

  test "every slot decodes under the device's semantics to exactly the weekday and week its name states" do
    for atom <- DayOfMonthType.enums() do
      byte = DayOfMonthType.value(atom)
      {ordinal_word, weekday_word} = name_parts(atom)

      # The weekday the device will decode from this byte.
      assert rem(byte, 7) == weekday_index(weekday_word),
             "#{atom} (byte #{byte}) decodes on the device as weekday #{rem(byte, 7)}, " <>
               "but the atom names weekday #{inspect(weekday_word)}"

      # The week group the device will decode from this byte.
      assert div(byte, 7) == @device_week_groups[ordinal_word],
             "#{atom} (byte #{byte}) decodes on the device as week group #{div(byte, 7)}, " <>
               "but the atom names the #{@device_week_groups[ordinal_word]} group " <>
               "(#{ordinal_word})"
    end
  end

  test "the enum's value set is exactly the device's slot set 0..34, so no Elixir path can write a byte the device never produces" do
    # The device slots are 0..34 (pi-datebook.h dom1stSun=0 ..
    # domLastSat=34). A byte of 35 or higher would decode as a fifth
    # or later week the device's own logic never produces; the enum is
    # the only source of monthly-by-day values, so pinning its value
    # set to the device's slot set proves the write path stays inside
    # the representable range. (The monthly-by-date family stores its
    # day number 1..28 instead, which is a subset.)
    assert Enum.sort(DayOfMonthType.values()) == Enum.to_list(0..34)
  end

  test "every Last slot decodes as the last-week group, and LastSat is the boundary byte 34" do
    for atom <- DayOfMonthType.enums(), atom |> Atom.to_string() |> String.starts_with?("Last") do
      byte = DayOfMonthType.value(atom)

      assert div(byte, 7) == 4,
             "#{atom} (byte #{byte}) must sit in the device's last-week group (bytes 28..34)"
    end

    # The final slot of the device's range: domLastSat is 34 in
    # pi-datebook.h, and it decodes as weekday 6 (Saturday) in week 4.
    assert DayOfMonthType.LastSat.value() == 34
    assert rem(34, 7) == 6
    assert div(34, 7) == 4
  end

  # An atom's name states its own ground truth: FirstSun names the
  # first-group Sunday slot. EnumType's enums/0 returns each option as
  # its fully-qualified module alias, so take the final name segment;
  # split it into ordinal word and weekday word so the oracle can
  # hold the enum's claims against the device's decode.
  defp name_parts(atom) do
    name = atom |> Atom.to_string() |> String.split(".") |> List.last()

    ordinal_word =
      Enum.find(Map.keys(@device_week_groups), &String.starts_with?(name, &1))

    if is_nil(ordinal_word) do
      flunk("enum atom #{name} does not name an ordinal week group")
    end

    weekday_word = String.slice(name, String.length(ordinal_word)..-1//1)
    {ordinal_word, weekday_word}
  end

  defp weekday_index(weekday_word) do
    Enum.find_index(@device_weekdays, &(&1 == weekday_word)) ||
      flunk("enum atom names unknown weekday #{inspect(weekday_word)}")
  end
end

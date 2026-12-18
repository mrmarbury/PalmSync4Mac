defmodule PalmSync4Mac.Utils.TmDate do
  @moduledoc """
  The Mac-local calendar date of a broken-down time.

  One owner for the tm-to-Date conversion because the C struct tm
  conventions it translates are a named footgun of this repo (AGENTS.md:
  tm_mon is 0-11, tm_year counts years since 1900): until the OMA r2
  review consolidated it, five private copies of the same arithmetic
  lived across the converter, the appointment worker, and the
  series-exceptions deriver, and every future fix site was a fresh
  chance at an off-by-one. TMTime stays the owner of the instant
  arithmetic and of the tm struct itself — this module deliberately
  adds nothing there (TMTime's surface is frozen) — and owns only the
  date-word translation every Mac-local date in the sync goes through.
  """

  alias PalmSync4Mac.Comms.Pidlp.TM

  @doc """
  The calendar date of a broken-down time: tm_mon is 0-11 and tm_year
  counts years since 1900 (the C struct tm convention, enforced by the
  TM struct), so the month gains one and the year gains 1900. Every
  caller feeds a TM built by TMTime.unix_to_tm/1 from a UTC instant,
  which is what makes the result Mac-local — the E2 resolution every
  span date in the sync depends on.
  """
  @spec date_of(TM.t()) :: Date.t()
  def date_of(%TM{} = tm), do: Date.new!(tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday)
end

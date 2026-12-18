defmodule PalmSync4Mac.TestSupport do
  @moduledoc """
  Shared test fixtures, compiled only in the test environment
  (elixirc_paths in mix.exs).

  The canonical single-rule object below is the recurrence_rule exactly
  as the Swift port serializes one EKRecurrenceRule: fixed literal string
  keys, absent rule parts as null (nil after the JSON decode). It was a
  private helper copy in the recurrence mapper, converter, and worker
  test files plus module-attribute variants, which the OMA r2 review
  flagged: a future change to the fixture shape would have touched every
  copy. One owner now; every test overrides from this base with
  `rule/1` and keeps its own assertions untouched.

  Storage must not normalize this shape in any way — the RecurrenceMapper
  reads it back and every key must survive.
  """

  @canonical_rule %{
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
  }

  @doc """
  The canonical daily rule, or a copy with the given overrides merged in.
  """
  @spec rule() :: map()
  @spec rule(overrides :: map()) :: map()
  def rule(overrides \\ %{}), do: Map.merge(@canonical_rule, overrides)
end

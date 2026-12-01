defmodule PalmSync4Mac.Entity.EventKit.CalendarEvent do
  @moduledoc """
  Represents a calendar event in the Apple Calendar.
  """
  use Ash.Resource,
    domain: PalmSync4Mac.Entity.EventKit,
    data_layer: AshSqlite.DataLayer

  require Logger

  alias Ash.Error.Changes.InvalidChanges
  alias Ash.Error.Changes.StaleRecord

  alias PalmSync4Mac.Entity.Device.PalmUser
  alias PalmSync4Mac.Entity.SyncStatus.EkCalendarDatebookSyncStatus

  sqlite do
    table("calendar_event")
    repo(PalmSync4Mac.Repo)
  end

  identities do
    identity(
      :unique_event,
      [
        :apple_event_id
      ],
      eager_check?: true
    )
  end

  actions do
    defaults([:read, :destroy])

    create(:create_or_update) do
      upsert?(true)
      upsert_identity(:unique_event)

      # These arguments feed only the upsert_condition below — the incoming
      # EK values we compare the stored row against. They are NOT the same as the
      # accepted attributes of the same name: the attributes are what gets written,
      # the arguments are what the fresh Apple payload says. ash < 3.37 silently
      # tolerated set_argument/3 on undeclared names, ash >= 3.37 rejects them with
      # NoSuchInput and binds NULL in the upsert SQL, so they must be declared here.
      # Types mirror the corresponding attributes so the port's ISO8601 strings and
      # cleaned integer lists cast identically through both paths. allow_nil? keeps
      # the pre-3.37 semantics for callers that don't set them (seed fixtures in
      # other resources' tests): a NULL bind makes the ON CONFLICT WHERE clause
      # false, so conflicting upserts go stale while fresh inserts still succeed.
      # The production path (CalendarEventWorker) always sets all of them.
      #
      # The classification mirrors (new_is_all_day, new_recurrence_rule,
      # new_exception_dates, new_multi_recurrence_rule) exist because Apple does
      # not reliably surface a recurrence edit through last_modified: without a
      # per-field comparison, a changed rule, a flipped all-day marker, a new
      # exception date, or a user adding a second rule would never propagate to
      # the device.
      argument(:new_last_modified, :utc_datetime)
      argument(:new_alarms_seconds, {:array, :integer})
      argument(:new_is_all_day, :boolean)
      argument(:new_recurrence_rule, :map)
      argument(:new_exception_dates, {:array, :date})
      argument(:new_multi_recurrence_rule, :boolean)

      change(set_attribute(:version, 0))
      change(atomic_update(:version, expr(version + 1)))

      # One deliberate deviation from plain `!=` here: recurrence_rule is the
      # only nullable field in this condition, and SQL `column != value` is
      # FALSE whenever the column is NULL — so a rule appearing on a
      # previously plain event, or being removed from a repeating event,
      # would silently go stale. is_distinct_from is Ash's NULL-safe form
      # of `!=` (the same operator Ash itself uses for nullable-map
      # comparisons); the three non-nullable fields keep plain `!=`, whose
      # NULL-bind behavior is pinned by the allow_nil? semantics above.
      upsert_condition(
        expr(
          last_modified < ^arg(:new_last_modified) ||
            alarms_seconds != ^arg(:new_alarms_seconds) ||
            is_all_day != ^arg(:new_is_all_day) ||
            is_distinct_from(recurrence_rule, ^arg(:new_recurrence_rule)) ||
            exception_dates != ^arg(:new_exception_dates) ||
            multi_recurrence_rule != ^arg(:new_multi_recurrence_rule)
        )
      )

      error_handler(fn
        _changeset, %StaleRecord{} ->
          InvalidChanges.exception(
            message: "The event not been modified since it was last written",
            fields: [:last_modified]
          )

        _changeset, other ->
          other
      end)

      accept([
        :source,
        :title,
        :start_date,
        :end_date,
        :notes,
        :url,
        :location,
        :last_modified,
        :invitees,
        :calendar_name,
        :deleted,
        :apple_event_id,
        :alarms_seconds,
        :is_all_day,
        :recurrence_rule,
        :exception_dates,
        :multi_recurrence_rule
      ])
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:source, :string) do
      description("The source of the event. Can be one of :apple, <palm device id>")
      allow_nil?(false)
      public?(true)
    end

    attribute(:title, :string) do
      description("The title of the event")
      allow_nil?(false)
      public?(true)
    end

    attribute(:start_date, :utc_datetime) do
      description("The start date of the event in UTC")
      allow_nil?(false)
      public?(true)
    end

    attribute(:end_date, :utc_datetime) do
      description("The end date of the event in UTC")
      allow_nil?(false)
      public?(true)
    end

    attribute(:notes, :string) do
      description(
        "The description of the event or also notes associated with the event, e.g. what it is about."
      )

      allow_nil?(true)
      public?(true)
    end

    attribute(:url, :string) do
      description("The URL of the event as added in the EK event")
      allow_nil?(true)
      public?(true)
    end

    attribute(:location, :string) do
      description("The location of the event, e.g. address, zoom link, etc")
      allow_nil?(true)
      public?(true)
    end

    attribute(:last_modified, :utc_datetime) do
      description("The last time the event was modified as stored by Apple")
      allow_nil?(false)
      public?(true)
    end

    attribute(:calendar_name, :string) do
      description("The name of the calendar the event belongs to")
      allow_nil?(false)
      public?(true)
    end

    attribute(:invitees, {:array, :string}) do
      constraints(remove_nil_items?: true)

      description(
        "The list of invitees for the event. It's an array of emails in the form of 'mailto:em@il'"
      )

      allow_nil?(true)
      public?(true)
    end

    attribute(:deleted, :boolean) do
      description(
        "Whether the event has been deleted. It's a soft delete, i.e. the record still exists in the database but is not shown and will be synced as a deleted event"
      )

      default(false)
      public?(true)
    end

    attribute :apple_event_id, :string do
      description(
        "The Apple event uuid which is unique across all calendars. If it's set it means that the event is synced with the Apple Calendar"
      )

      allow_nil?(true)
      public?(true)
    end

    attribute :alarms_seconds, {:array, :integer} do
      constraints(remove_nil_items?: true)

      description(
        "List of alarm seconds. Can be positive or negative values. Empty list if no alarms"
      )

      allow_nil?(true)
      default([])
      public?(true)
    end

    attribute :is_all_day, :boolean do
      description(
        "Whether the Apple event is an all-day event (isAllDay). The converter's decision tree uses this to pick the branch that writes the record inside the device's Day Start to Day End frame instead of the plain timed pair — the timeless flag is never set for an Apple all-day event."
      )

      allow_nil?(false)
      default(false)
      public?(true)
    end

    attribute :recurrence_rule, PalmSync4Mac.Entity.EventKit.RecurrenceRuleType do
      description(
        "The canonical single recurrence rule exactly as the Swift port serialized it (fixed literal keys, absent parts as nil). nil means the event carries no rule. Stored verbatim because the RecurrenceMapper reads the stored resource, not the live port payload, and classifies representability from these keys. Included in the upsert condition because Apple does not reliably surface a recurrence edit through last_modified. Typed with the custom RecurrenceRuleType (a :map that serializes to JSON text itself) rather than a plain :map: ecto_sqlite3's json_encode turns a nil :map into the text 'null', which breaks the NULL-safe upsert comparison for every non-recurring event — see the type module's documentation."
      )

      allow_nil?(true)
      public?(true)
    end

    attribute :exception_dates, {:array, :date} do
      constraints(remove_nil_items?: true)

      description(
        "Dates of deleted or moved single occurrences of a recurring event, as YYYY-MM-DD strings cast to dates. Every exception must be written into the device record so the occurrence stays deleted on the Palm after it was deleted in Apple Calendar (single-occurrence delete support)."
      )

      allow_nil?(false)
      default([])
      public?(true)
    end

    attribute :multi_recurrence_rule, :boolean do
      description(
        "The port's report that the macOS EventKit rule array holds more than one recurrence rule. The canonical recurrence_rule object can only carry the first one, so this marker tells the converter to stop the write with :unsupported_recurrence_rule (a second rule has no representation on the device). Persisted for the same reason as the rule itself: the converter reads the stored resource. Included in the upsert condition so a user adding a second rule in Apple Calendar re-syncs the event even when last_modified does not move."
      )

      allow_nil?(false)
      default(false)
      public?(true)
    end

    attribute :version, :integer do
      description("Version of the calendar event. Automatically incremented on each update")

      allow_nil?(false)
      public?(true)
      writable?(false)
    end
  end

  relationships do
    many_to_many :palm_users, PalmUser do
      through(EkCalendarDatebookSyncStatus)
      source_attribute(:id)
      destination_attribute(:id)
      source_attribute_on_join_resource(:calendar_event_id)
      destination_attribute_on_join_resource(:palm_user_id)
    end
  end
end

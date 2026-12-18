module(PalmSync4Mac.Comms.Pidlp)

interface([NIF])

type(
  pilot_user :: %PalmSync4Mac.Comms.Pidlp.PilotUser{
    # size_t -> unsigned long
    password_length: uint64,
    # char
    username: string,
    # char
    password: string,
    # unsigned long
    user_id: uint64,
    # unsigned long
    viewer_id: uint64,
    # unsigned long
    last_sync_pc: uint64,
    # time_t
    successful_sync_date: uint64,
    # time_t
    last_sync_date: uint64
  }
)

type(
  sys_info :: %PalmSync4Mac.Comms.Pidlp.PilotSysInfo{
    # unsigned long
    rom_version: uint64,
    # unsigned long
    locale: uint64,
    # unsigned char → promoted to unsigned int
    prod_id_length: unsigned,
    # array of char → best match is `string`
    prod_id: string,
    # unsigned short → promoted to unsigned int
    dlp_major_version: unsigned,
    dlp_minor_version: unsigned,
    compat_major_version: unsigned,
    compat_minor_version: unsigned,
    # unsigned long
    max_rec_size: uint64
  }
)

# tm is defined in time.h
type(
  timehtm :: %PalmSync4Mac.Comms.Pidlp.TM{
    tm_sec: int,
    tm_min: int,
    tm_hour: int,
    tm_mday: int,
    tm_mon: int,
    tm_year: int,
    tm_wday: int,
    tm_yday: int,
    tm_isdst: int
  }
)

type(
  appointment :: %PalmSync4Mac.Comms.Pidlp.DatebookAppointment{
    # timeless event?
    event: bool,
    # start time
    begin: timehtm,
    # end time
    end: timehtm,
    # should this event have an alarm?
    alarm: bool,
    # how far in advance should the alarm go off?
    alarm_advance: int,
    # what units should the advance be in?
    alarm_advance_units: int,
    repeat_type: int,
    repeat_forever: bool,
    repeat_end: timehtm,
    # how many times to repeat
    repeat_frequency: int,
    repeat_day: int,
    # use "[1, 0, 0, 1, 0, 0, 1]" with 1 to enable a weekday [Sun, Mon, Tue, Wen, Thu, Fri, Sat]
    repeat_days: [int],
    # what day did the user decide starts the day
    repeat_weekstart: int,
    # how many repetitions to ignore
    exceptions_count: int,
    exceptions_actual: [timehtm],
    description: string,
    note: string,
    location: string,
    rec_id: int,
    # Palm category id 0-15 (0 = "Unfiled"); forwarded as the dlp_WriteRecord
    # catid argument so each record lands in the category that matches the
    # name of the Apple calendar of its event
    category: int
  }
)

# One Palm category slot, mirroring the 16-slot CategoryAppInfo block that
# heads every Palm database AppInfo (pilot-link pi-appinfo.h): 15 name bytes
# plus null, a unique category ID per slot, and a renamed flag. Names are raw
# device bytes (ISO-8859-1) — the NIF never re-encodes them; decoding and
# encoding are Elixir's job.
type(
  category_slot :: %PalmSync4Mac.Comms.Pidlp.CategorySlot{
    name: string,
    id: int,
    renamed: bool
  }
)

spec(
  pilot_connect(port :: string, wait_timeout :: int) ::
    {:ok :: label, client_sd :: int, parent_sd :: int}
    | {:error :: label, client_sd :: int, parent_sd :: int, message :: string}
)

spec(
  pilot_disconnect(client_sd :: int, parent_sd :: int) ::
    {:ok :: label, client_sd :: int, parent_sd :: int}
)

spec(
  open_conduit(client_sd :: int) ::
    {:ok :: label, client_sd :: int, result :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(
  open_db(client_sd :: int, card_no :: int, mode :: int, dbname :: string) ::
    {:ok :: label, client_sd :: int, db_handle :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(close_db(client_sd :: int, db_handle :: int) :: {:ok :: label, client_sd :: int})

spec(
  end_of_sync(client_sd :: int, status :: int) ::
    {:ok :: label, client_sd :: int, result :: int}
    | {:error :: label, client_sd :: int, result :: int}
)

spec(
  read_sysinfo(client_sd :: int) ::
    {:ok :: label, client_sd :: int, sys_info :: sys_info}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(
  get_sys_date_time(client_sd :: int) ::
    {:ok :: label, client_sd :: int, palm_date_time :: uint64}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(
  set_sys_date_time(client_sd :: int, palm_date_time :: uint64) ::
    {:ok :: label, client_sd :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(
  read_user_info(client_sd :: int) ::
    {:ok :: label, client_sd :: int, user_info :: pilot_user}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(
  write_user_info(client_sd :: int, user_info :: pilot_user) ::
    {:ok :: label, client_sd :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(
  write_datebook_record(client_sd :: int, db_handle :: int, record_data :: appointment) ::
    {:ok :: label, client_sd :: int, result :: int, rec_id :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

spec(
  write_calendar_record(client_sd :: int, db_handle :: int, record_data :: appointment) ::
    {:ok :: label, client_sd :: int, result :: int, rec_id :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

# Deletes one record by its device-assigned id (all=0: never the whole database).
# The device answering "record not found" (PI_ERR_DLP_PALMOS + dlpErrNotFound)
# is a success-shaped outcome for the sync — the join row must still be
# removed — so it gets its own :not_found label instead of the error tuple.
spec(
  delete_record(client_sd :: int, db_handle :: int, rec_id :: int) ::
    {:ok :: label, client_sd :: int, result :: int}
    | {:not_found :: label, client_sd :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

# Reads the Date Book day frame (Day Start / Day End hours) from the device's
# saved preferences. Both Elixir outcomes — :missing and :error — end as
# :day_frame_unavailable for the caller, but they stay distinguishable here:
# :missing means no usable preference is stored (absent, no-preference wire
# answer, or an unexpected struct version); :error means the read itself
# failed. There is deliberately NO factory-default fallback (engineer
# decision R2: a clean skip beats approximate data).
spec(
  read_datebook_prefs(client_sd :: int) ::
    {:ok :: label, client_sd :: int, day_start_hour :: int, day_end_hour :: int}
    | {:missing :: label, client_sd :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

# Reads the category block that heads a database's AppInfo (identical layout
# for DatebookDB and CalendarDB-PDat). Returns all 16 slots — including the
# empty ones, because the worker needs them to create categories — plus the
# block's lastUniqueID. Names arrive as raw device bytes.
spec(
  read_app_info(client_sd :: int, db_handle :: int) ::
    {:ok :: label, client_sd :: int, categories :: [category_slot], last_unique_id :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

# Writes the category block back after a read-modify-write. The caller must
# supply the full 16-slot list (a short list would wipe the missing device
# categories, so the NIF refuses it) and the lastUniqueID read earlier. The
# app-specific tail of the AppInfo (everything past the 278-byte category
# head) is carried through byte-for-byte; the NIF never interprets it.
spec(
  write_app_info(client_sd :: int, db_handle :: int, categories :: [category_slot], last_unique_id :: int) ::
    {:ok :: label, client_sd :: int, result :: int}
    | {:error :: label, client_sd :: int, result :: int, message :: string}
)

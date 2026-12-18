/*
 * test_pidlp_appinfo.c — Date Book saved-preference (day frame) and
 * AppInfo category block read/write tests.
 *
 * Byte layout ground truth (pilot-link appinfo.c, vendored under
 * docs/references/): the category head is 278 bytes — a big-endian
 * 16-bit renamed bitfield (bit i = slot i), 16 name slots of 16 raw
 * ISO-8859-1 bytes each, 16 one-byte category IDs, the lastUniqueID
 * byte, and 3 zero gapfill bytes. Everything after byte 278 is the
 * app-specific tail (startOfWeek for DatebookDB, model data for
 * CalendarDB-PDat) and must survive a category read-modify-write
 * byte-for-byte, because this NIF never interprets it.
 */

#include "unity.h"
#include "pidlp.h"
#include "unifex_stubs.h"
#include "pisock_mocks.h"
#include <pi-dlp.h>
#include <stdlib.h>
#include <string.h>

/* Category head offsets, kept local to this file's fixtures. */
#define CAT_RENAMED_OFF 0
#define CAT_NAMES_OFF 2
#define CAT_IDS_OFF 258
#define CAT_LAST_UNIQUE_ID_OFF 274
#define CAT_HEAD_LEN 278

void appinfo_setUp(void) {
    mock_state_reset();
    reset_result_recorder();
}

void appinfo_tearDown(void) {}

/*
 * Fills the mock AppInfo block with a realistic DatebookDB-shaped
 * fixture: 280 bytes total, "Unfiled" in slot 0, an ISO-8859-1 name in
 * slot 1 (renamed), a plain name in slot 2, distinct IDs, a nonzero
 * lastUniqueID, and two distinctive tail bytes the round-trip test can
 * demand back unchanged.
 */
static void build_mock_app_block(void) {
    memset(mock_state.mock_app_block, 0, sizeof(mock_state.mock_app_block));
    mock_state.mock_app_block_len = 280;

    /* Slot 1 carries the renamed flag. */
    mock_state.mock_app_block[CAT_RENAMED_OFF] = 0x00;
    mock_state.mock_app_block[CAT_RENAMED_OFF + 1] = 0x02;

    /* Slot 0: "Unfiled" (device convention). */
    memcpy(&mock_state.mock_app_block[CAT_NAMES_OFF], "Unfiled", 7);
    /* Slot 1: a name with a raw 0xE9 byte — device bytes, never re-encoded. */
    memcpy(&mock_state.mock_app_block[CAT_NAMES_OFF + 16], "Caf\xE9", 4);
    /* Slot 2. */
    memcpy(&mock_state.mock_app_block[CAT_NAMES_OFF + 32], "Work", 4);

    mock_state.mock_app_block[CAT_IDS_OFF] = 0;   /* Unfiled is category 0 */
    mock_state.mock_app_block[CAT_IDS_OFF + 1] = 1;
    mock_state.mock_app_block[CAT_IDS_OFF + 2] = 8;

    mock_state.mock_app_block[CAT_LAST_UNIQUE_ID_OFF] = 9;

    /* App-specific tail (startOfWeek + pad on DatebookDB). */
    mock_state.mock_app_block[278] = 0x5A;
    mock_state.mock_app_block[279] = 0xA5;
}

/*
 * Builds a full 16-slot category list mirroring the fixture above — the
 * shape the Elixir worker will hand back after a read-modify-write.
 */
static void build_category_slots(category_slot *slots) {
    memset(slots, 0, sizeof(category_slot) * 16);
    slots[0].name = "Unfiled";
    slots[0].id = 0;
    slots[0].renamed = 0;
    slots[1].name = "Caf\xE9";
    slots[1].id = 1;
    slots[1].renamed = 1;
    slots[2].name = "Work";
    slots[2].id = 8;
    slots[2].renamed = 0;
}

/* ------------------------------------------------------------------ */
/* read_datebook_prefs                                                 */
/* ------------------------------------------------------------------ */

void test_read_datebook_prefs_success(void) {
    UnifexEnv env;
    mock_state.dlp_ReadAppPreference_return = 4;
    mock_state.mock_pref_len = 4;
    /* DatebookPreferenceType v4: dayStartHour and dayEndHour lead, big-endian. */
    mock_state.mock_pref_data[0] = 0x00;
    mock_state.mock_pref_data[1] = 0x08; /* dayStartHour = 8 */
    mock_state.mock_pref_data[2] = 0x00;
    mock_state.mock_pref_data[3] = 0x16; /* dayEndHour = 22 */
    mock_state.mock_pref_version = 4;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(1, mock_state.dlp_ReadAppPreference_call_count);
    /* The day-frame law pins the slot: creator 'date', pref id 0x00,
     * saved (backed-up) preferences. 0x64617465 == 'date'. */
    TEST_ASSERT_EQUAL_UINT(0x64617465UL, mock_state.last_ReadAppPreference_creator);
    TEST_ASSERT_EQUAL(0, mock_state.last_ReadAppPreference_prefID);
    TEST_ASSERT_EQUAL(1, mock_state.last_ReadAppPreference_backup);
    TEST_ASSERT_EQUAL(RESULT_OK, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
    TEST_ASSERT_EQUAL(8, result_recorder.last_result.data.day_start_hour);
    TEST_ASSERT_EQUAL(22, result_recorder.last_result.data.day_end_hour);
}

void test_read_datebook_prefs_missing_no_preference_stored(void) {
    UnifexEnv env;
    /* The device answers the read with the wire form of Palm OS
     * noPreferenceFound (0xFFFF) and no payload. */
    mock_state.dlp_ReadAppPreference_return = 0;
    mock_state.mock_pref_len = 0;
    mock_state.mock_pref_version = 0xFFFF;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_MISSING, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
}

void test_read_datebook_prefs_missing_palmos_not_found(void) {
    UnifexEnv env;
    mock_state.dlp_ReadAppPreference_return = PI_ERR_DLP_PALMOS;
    mock_state.pi_palmos_error_return = dlpErrNotFound;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_MISSING, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
}

void test_read_datebook_prefs_accepts_version_1(void) {
    UnifexEnv env;
    /* Version 1 records occur on pre-3.5 hardware — the population the
     * DateBook v1 write path serves. Every version 1 through 4 leads with
     * the same dayStartHour and dayEndHour words (the structure appends
     * fields per version and never moves a leading field), so the day
     * frame is read from identical bytes. */
    mock_state.dlp_ReadAppPreference_return = 4;
    mock_state.mock_pref_len = 4;
    mock_state.mock_pref_data[0] = 0x00;
    mock_state.mock_pref_data[1] = 0x08; /* dayStartHour = 8 */
    mock_state.mock_pref_data[2] = 0x00;
    mock_state.mock_pref_data[3] = 0x16; /* dayEndHour = 22 */
    mock_state.mock_pref_version = 1;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_OK, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(8, result_recorder.last_result.data.day_start_hour);
    TEST_ASSERT_EQUAL(22, result_recorder.last_result.data.day_end_hour);
}

void test_read_datebook_prefs_accepts_version_3(void) {
    UnifexEnv env;
    /* Same leading layout as v1 and v4; the middle version proves the
     * acceptance is the full 1..4 range the device application reads,
     * not a single pinned version. */
    mock_state.dlp_ReadAppPreference_return = 4;
    mock_state.mock_pref_len = 4;
    mock_state.mock_pref_data[0] = 0x00;
    mock_state.mock_pref_data[1] = 0x07; /* dayStartHour = 7 */
    mock_state.mock_pref_data[2] = 0x00;
    mock_state.mock_pref_data[3] = 0x17; /* dayEndHour = 23 */
    mock_state.mock_pref_version = 3;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_OK, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(7, result_recorder.last_result.data.day_start_hour);
    TEST_ASSERT_EQUAL(23, result_recorder.last_result.data.day_end_hour);
}

void test_read_datebook_prefs_refuses_version_above_4_as_missing(void) {
    UnifexEnv env;
    /* A version above 4 means a struct layout this code cannot assume:
     * the device application itself treats it as not found, and so must
     * the read — the clean skip, never a guess and never factory
     * defaults (engineer decision R2). */
    mock_state.dlp_ReadAppPreference_return = 4;
    mock_state.mock_pref_len = 4;
    mock_state.mock_pref_data[0] = 0x00;
    mock_state.mock_pref_data[1] = 0x08;
    mock_state.mock_pref_data[2] = 0x00;
    mock_state.mock_pref_data[3] = 0x16;
    mock_state.mock_pref_version = 5;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_MISSING, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
}

void test_read_datebook_prefs_short_pref_data_is_error(void) {
    UnifexEnv env;
    /* A pref answer shorter than the leading dayStartHour/dayEndHour
     * words is a corrupt read, not a missing preference: the version
     * gate passes (version 4), but two bytes cannot hold a day frame,
     * and guessing one would violate the no-approximate-data rule. */
    mock_state.dlp_ReadAppPreference_return = 2;
    mock_state.mock_pref_len = 2;
    mock_state.mock_pref_data[0] = 0x00;
    mock_state.mock_pref_data[1] = 0x08;
    mock_state.mock_pref_version = 4;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    /* The short byte count is carried as the result code. */
    TEST_ASSERT_EQUAL(2, result_recorder.last_result.data.result);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
}

void test_read_datebook_prefs_palmos_other_error_is_generic_error(void) {
    UnifexEnv env;
    mock_state.dlp_ReadAppPreference_return = PI_ERR_DLP_PALMOS;
    mock_state.pi_palmos_error_return = dlpErrMemory;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(PI_ERR_DLP_PALMOS, result_recorder.last_result.data.result);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
}

void test_read_datebook_prefs_transport_error_is_generic_error(void) {
    UnifexEnv env;
    mock_state.dlp_ReadAppPreference_return = PI_ERR_SOCK_DISCONNECTED;

    UNIFEX_TERM result = read_datebook_prefs(&env, 42);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(PI_ERR_SOCK_DISCONNECTED, result_recorder.last_result.data.result);
}

/* ------------------------------------------------------------------ */
/* read_app_info                                                       */
/* ------------------------------------------------------------------ */

void test_read_app_info_success_full_category_list(void) {
    UnifexEnv env;
    build_mock_app_block();
    mock_state.dlp_ReadAppBlock_return = 0;

    UNIFEX_TERM result = read_app_info(&env, 42, 7);

    TEST_ASSERT_EQUAL(1, mock_state.dlp_ReadAppBlock_call_count);
    TEST_ASSERT_EQUAL(7, mock_state.last_ReadAppBlock_dbhandle);
    TEST_ASSERT_EQUAL(RESULT_OK, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
    TEST_ASSERT_EQUAL(9, result_recorder.last_result.data.last_unique_id);
    /* All 16 slots cross the boundary, not just the used ones — the
     * worker needs the free slots to create categories. */
    TEST_ASSERT_EQUAL(16, captured_category_slots_count);
    TEST_ASSERT_EQUAL_STRING("Unfiled", captured_category_slots[0].name);
    TEST_ASSERT_EQUAL(0, captured_category_slots[0].id);
    TEST_ASSERT_EQUAL(0, captured_category_slots[0].renamed);
    /* The 0xE9 byte is device data and must arrive untouched. */
    TEST_ASSERT_EQUAL_STRING("Caf\xE9", captured_category_slots[1].name);
    TEST_ASSERT_EQUAL(1, captured_category_slots[1].id);
    TEST_ASSERT_EQUAL(1, captured_category_slots[1].renamed);
    TEST_ASSERT_EQUAL_STRING("Work", captured_category_slots[2].name);
    TEST_ASSERT_EQUAL(8, captured_category_slots[2].id);
    TEST_ASSERT_EQUAL_STRING("", captured_category_slots[15].name);
    TEST_ASSERT_EQUAL(0, captured_category_slots[15].id);
    /* The AppBlock buffer is released on the success path too. */
    TEST_ASSERT_EQUAL(1, mock_state.pi_buffer_free_call_count);
}

void test_read_app_info_error(void) {
    UnifexEnv env;
    mock_state.dlp_ReadAppBlock_return = PI_ERR_DLP_COMMAND;

    UNIFEX_TERM result = read_app_info(&env, 42, 7);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(PI_ERR_DLP_COMMAND, result_recorder.last_result.data.result);
    TEST_ASSERT_EQUAL(42, result_recorder.last_result.data.client_sd);
    TEST_ASSERT_EQUAL(1, mock_state.pi_buffer_free_call_count);
}

void test_read_app_info_block_too_short_is_error(void) {
    UnifexEnv env;
    /* A block smaller than the 278-byte category head cannot be unpacked;
     * the NIF must refuse it instead of reading past the buffer. */
    mock_state.dlp_ReadAppBlock_return = 0;
    mock_state.mock_app_block_len = 100;

    UNIFEX_TERM result = read_app_info(&env, 42, 7);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(1, mock_state.pi_buffer_free_call_count);
}

/* ------------------------------------------------------------------ */
/* write_app_info                                                      */
/* ------------------------------------------------------------------ */

void test_write_app_info_round_trip_preserves_tail(void) {
    UnifexEnv env;
    category_slot slots[16];
    build_mock_app_block();
    build_category_slots(slots);
    mock_state.dlp_ReadAppBlock_return = 0;
    mock_state.dlp_WriteAppBlock_return = 0;

    UNIFEX_TERM result = write_app_info(&env, 42, 7, slots, 16, 9);

    TEST_ASSERT_EQUAL(RESULT_OK, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(1, mock_state.dlp_ReadAppBlock_call_count);
    TEST_ASSERT_EQUAL(1, mock_state.dlp_WriteAppBlock_call_count);
    TEST_ASSERT_EQUAL(7, mock_state.last_WriteAppBlock_dbhandle);
    TEST_ASSERT_EQUAL(280, mock_state.captured_written_app_block_len);
    /* The written block keeps the original length: the tail is carried,
     * not dropped. */
    TEST_ASSERT_EQUAL(mock_state.mock_app_block_len,
                       mock_state.captured_written_app_block_len);
    /* Tail bytes must survive the read-modify-write untouched. */
    TEST_ASSERT_EQUAL_HEX8(0x5A, mock_state.captured_written_app_block[278]);
    TEST_ASSERT_EQUAL_HEX8(0xA5, mock_state.captured_written_app_block[279]);
    /* The category head was rebuilt from the slot list. */
    TEST_ASSERT_EQUAL_HEX8(0x00, mock_state.captured_written_app_block[CAT_RENAMED_OFF]);
    TEST_ASSERT_EQUAL_HEX8(0x02, mock_state.captured_written_app_block[CAT_RENAMED_OFF + 1]);
    TEST_ASSERT_EQUAL_STRING_LEN("Unfiled",
        &mock_state.captured_written_app_block[CAT_NAMES_OFF], 7);
    TEST_ASSERT_EQUAL_STRING_LEN("Caf\xE9",
        &mock_state.captured_written_app_block[CAT_NAMES_OFF + 16], 4);
    TEST_ASSERT_EQUAL_HEX8(0, mock_state.captured_written_app_block[CAT_IDS_OFF]);
    TEST_ASSERT_EQUAL_HEX8(1, mock_state.captured_written_app_block[CAT_IDS_OFF + 1]);
    TEST_ASSERT_EQUAL_HEX8(8, mock_state.captured_written_app_block[CAT_IDS_OFF + 2]);
    TEST_ASSERT_EQUAL_HEX8(9,
        mock_state.captured_written_app_block[CAT_LAST_UNIQUE_ID_OFF]);
    TEST_ASSERT_EQUAL(1, mock_state.pi_buffer_free_call_count);
}

void test_write_app_info_requires_sixteen_slots(void) {
    UnifexEnv env;
    category_slot slots[16];
    build_category_slots(slots);
    /* A short list must be refused before any device I/O: padding it
     * with empty slots would wipe the missing categories on the device. */
    UNIFEX_TERM result = write_app_info(&env, 42, 7, slots, 15, 9);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(0, mock_state.dlp_ReadAppBlock_call_count);
    TEST_ASSERT_EQUAL(0, mock_state.dlp_WriteAppBlock_call_count);
}

void test_write_app_info_refuses_long_names(void) {
    UnifexEnv env;
    category_slot slots[16];
    build_category_slots(slots);
    /* 15 name bytes plus the null is the device slot. Elixir is the only
     * cut site — the worker trims every encoded name to 15 bytes before
     * the call — so a longer name reaching the NIF is a caller defect.
     * It must be refused by name BEFORE any device I/O: a silent clamp
     * would write a name the user never typed (VERIFY ruling 3,
     * 2026-12-18). */
    slots[2].name = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcd"; /* 30 bytes */

    mock_state.dlp_ReadAppBlock_return = 0;
    mock_state.dlp_WriteAppBlock_return = 0;

    UNIFEX_TERM result = write_app_info(&env, 42, 7, slots, 16, 9);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_NOT_NULL(result_recorder.last_result.data.message);
    /* Refused before any device I/O — the device block is never read,
     * so nothing can be written back with a mangled name. */
    TEST_ASSERT_EQUAL(0, mock_state.dlp_ReadAppBlock_call_count);
    TEST_ASSERT_EQUAL(0, mock_state.dlp_WriteAppBlock_call_count);
}

void test_write_app_info_read_error(void) {
    UnifexEnv env;
    category_slot slots[16];
    build_category_slots(slots);
    mock_state.dlp_ReadAppBlock_return = PI_ERR_DLP_COMMAND;

    UNIFEX_TERM result = write_app_info(&env, 42, 7, slots, 16, 9);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(PI_ERR_DLP_COMMAND, result_recorder.last_result.data.result);
    TEST_ASSERT_EQUAL(0, mock_state.dlp_WriteAppBlock_call_count);
    TEST_ASSERT_EQUAL(1, mock_state.pi_buffer_free_call_count);
}

void test_write_app_info_write_error(void) {
    UnifexEnv env;
    category_slot slots[16];
    build_mock_app_block();
    build_category_slots(slots);
    mock_state.dlp_ReadAppBlock_return = 0;
    mock_state.dlp_WriteAppBlock_return = PI_ERR_DLP_PALMOS;

    UNIFEX_TERM result = write_app_info(&env, 42, 7, slots, 16, 9);

    TEST_ASSERT_EQUAL(RESULT_ERROR, result_recorder.last_result.data.kind);
    TEST_ASSERT_EQUAL(PI_ERR_DLP_PALMOS, result_recorder.last_result.data.result);
    TEST_ASSERT_EQUAL(1, mock_state.dlp_WriteAppBlock_call_count);
    TEST_ASSERT_EQUAL(1, mock_state.pi_buffer_free_call_count);
}

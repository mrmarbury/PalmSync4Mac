/*
 * unifex_stubs.c — Stub implementations for Unifex result builder functions.
 * Contract: §5 Unifex Env Stub
 *
 * Each *_result_ok and *_result_error function records which result variant
 * was called and the parameters into the result_recorder.
 */

#include "pidlp.h"

ResultRecorder result_recorder;
struct sys_info_t *captured_sys_info = NULL;
struct pilot_user_t *captured_pilot_user = NULL;
category_slot captured_category_slots[MAX_CAPTURED_CATEGORY_SLOTS];
int captured_category_slots_count = 0;

void free_captured_data(void) {
    if (captured_sys_info) {
        if (captured_sys_info->prod_id) {
            free(captured_sys_info->prod_id);
        }
        free(captured_sys_info);
        captured_sys_info = NULL;
    }
    if (captured_pilot_user) {
        if (captured_pilot_user->username) {
            free(captured_pilot_user->username);
        }
        if (captured_pilot_user->password) {
            free(captured_pilot_user->password);
        }
        free(captured_pilot_user);
        captured_pilot_user = NULL;
    }
    for (int i = 0; i < captured_category_slots_count; i++) {
        if (captured_category_slots[i].name) {
            free(captured_category_slots[i].name);
            captured_category_slots[i].name = NULL;
        }
    }
    captured_category_slots_count = 0;
}

void reset_result_recorder(void) {
    if (result_recorder.last_result.data.message) {
        free(result_recorder.last_result.data.message);
    }
    free_captured_data();
    memset(&result_recorder, 0, sizeof(result_recorder));
}

UNIFEX_TERM make_ok_term(int client_sd, int parent_sd, int result,
                         int db_handle, int rec_id, uint64_t palm_date_time) {
    UNIFEX_TERM term;
    term.data.kind = RESULT_OK;
    term.data.client_sd = client_sd;
    term.data.parent_sd = parent_sd;
    term.data.result = result;
    term.data.db_handle = db_handle;
    term.data.rec_id = rec_id;
    term.data.day_start_hour = 0;
    term.data.day_end_hour = 0;
    term.data.last_unique_id = 0;
    term.data.palm_date_time = palm_date_time;
    term.data.message = NULL;
    result_recorder.last_result = term;
    result_recorder.result_ok_call_count++;
    return term;
}

UNIFEX_TERM make_error_term(int client_sd, int parent_sd, int result,
                            const char *message) {
    UNIFEX_TERM term;
    term.data.kind = RESULT_ERROR;
    term.data.client_sd = client_sd;
    term.data.parent_sd = parent_sd;
    term.data.result = result;
    term.data.db_handle = 0;
    term.data.rec_id = 0;
    term.data.day_start_hour = 0;
    term.data.day_end_hour = 0;
    term.data.last_unique_id = 0;
    term.data.palm_date_time = 0;
    term.data.message = message ? strdup(message) : NULL;
    result_recorder.last_result = term;
    result_recorder.result_error_call_count++;
    return term;
}

/*
 * Stub of the Unifex result builder for the dedicated not_found variant.
 * The "record not found" answer of the device is a SUCCESS-shaped outcome
 * for the sync (the join row must still be removed), so it gets its own
 * result kind that tests can distinguish from RESULT_ERROR.
 */
UNIFEX_TERM make_not_found_term(int client_sd) {
    UNIFEX_TERM term;
    term.data.kind = RESULT_NOT_FOUND;
    term.data.client_sd = client_sd;
    term.data.parent_sd = -1;
    term.data.result = 0;
    term.data.db_handle = 0;
    term.data.rec_id = 0;
    term.data.day_start_hour = 0;
    term.data.day_end_hour = 0;
    term.data.last_unique_id = 0;
    term.data.palm_date_time = 0;
    term.data.message = NULL;
    result_recorder.last_result = term;
    return term;
}

/*
 * Stub of the Unifex result builder for the dedicated missing variant of
 * read_datebook_prefs. A missing Date Book preference is NOT an error the
 * way a corrupt read is — both end as :day_frame_unavailable on the Elixir
 * side, but the test recorder keeps the two outcomes distinguishable.
 */
UNIFEX_TERM make_missing_term(int client_sd) {
    UNIFEX_TERM term;
    term.data.kind = RESULT_MISSING;
    term.data.client_sd = client_sd;
    term.data.parent_sd = -1;
    term.data.result = 0;
    term.data.db_handle = 0;
    term.data.rec_id = 0;
    term.data.day_start_hour = 0;
    term.data.day_end_hour = 0;
    term.data.last_unique_id = 0;
    term.data.palm_date_time = 0;
    term.data.message = NULL;
    result_recorder.last_result = term;
    return term;
}

/* pilot_connect */
UNIFEX_TERM pilot_connect_result_ok(UnifexEnv *env, int client_sd, int parent_sd) {
    (void)env;
    return make_ok_term(client_sd, parent_sd, 0, 0, 0, 0);
}

UNIFEX_TERM pilot_connect_result_error(UnifexEnv *env, int client_sd, int parent_sd, char const *message) {
    (void)env;
    return make_error_term(client_sd, parent_sd, 0, message);
}

/* pilot_disconnect */
UNIFEX_TERM pilot_disconnect_result_ok(UnifexEnv *env, int client_sd, int parent_sd) {
    (void)env;
    return make_ok_term(client_sd, parent_sd, 0, 0, 0, 0);
}

/* open_conduit */
UNIFEX_TERM open_conduit_result_ok(UnifexEnv *env, int client_sd, int result) {
    (void)env;
    return make_ok_term(client_sd, -1, result, 0, 0, 0);
}

UNIFEX_TERM open_conduit_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* open_db */
UNIFEX_TERM open_db_result_ok(UnifexEnv *env, int client_sd, int db_handle) {
    (void)env;
    return make_ok_term(client_sd, -1, 0, db_handle, 0, 0);
}

UNIFEX_TERM open_db_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* close_db */
UNIFEX_TERM close_db_result_ok(UnifexEnv *env, int client_sd) {
    (void)env;
    return make_ok_term(client_sd, -1, 0, 0, 0, 0);
}

/* end_of_sync */
UNIFEX_TERM end_of_sync_result_ok(UnifexEnv *env, int client_sd, int result) {
    (void)env;
    return make_ok_term(client_sd, -1, result, 0, 0, 0);
}

UNIFEX_TERM end_of_sync_result_error(UnifexEnv *env, int client_sd, int result) {
    (void)env;
    return make_error_term(client_sd, -1, result, NULL);
}

/* read_sysinfo */
UNIFEX_TERM read_sysinfo_result_ok(UnifexEnv *env, int client_sd, struct sys_info_t sys_info) {
    (void)env;
    captured_sys_info = (struct sys_info_t *)malloc(sizeof(struct sys_info_t));
    if (captured_sys_info) {
        *captured_sys_info = sys_info;
        if (sys_info.prod_id) {
            captured_sys_info->prod_id = strdup(sys_info.prod_id);
        }
    }
    return make_ok_term(client_sd, -1, 0, 0, 0, 0);
}

UNIFEX_TERM read_sysinfo_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* get_sys_date_time */
UNIFEX_TERM get_sys_date_time_result_ok(UnifexEnv *env, int client_sd, uint64_t palm_date_time) {
    (void)env;
    return make_ok_term(client_sd, -1, 0, 0, 0, palm_date_time);
}

UNIFEX_TERM get_sys_date_time_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* set_sys_date_time */
UNIFEX_TERM set_sys_date_time_result_ok(UnifexEnv *env, int client_sd) {
    (void)env;
    return make_ok_term(client_sd, -1, 0, 0, 0, 0);
}

UNIFEX_TERM set_sys_date_time_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* read_user_info */
UNIFEX_TERM read_user_info_result_ok(UnifexEnv *env, int client_sd, struct pilot_user_t user_info) {
    (void)env;
    captured_pilot_user = (struct pilot_user_t *)malloc(sizeof(struct pilot_user_t));
    if (captured_pilot_user) {
        *captured_pilot_user = user_info;
        if (user_info.username) {
            captured_pilot_user->username = strdup(user_info.username);
        }
        if (user_info.password) {
            captured_pilot_user->password = strdup(user_info.password);
        }
    }
    return make_ok_term(client_sd, -1, 0, 0, 0, 0);
}

UNIFEX_TERM read_user_info_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* write_user_info */
UNIFEX_TERM write_user_info_result_ok(UnifexEnv *env, int client_sd) {
    (void)env;
    return make_ok_term(client_sd, -1, 0, 0, 0, 0);
}

UNIFEX_TERM write_user_info_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* write_datebook_record */
UNIFEX_TERM write_datebook_record_result_ok(UnifexEnv *env, int client_sd, int result, int rec_id) {
    (void)env;
    return make_ok_term(client_sd, -1, result, 0, rec_id, 0);
}

UNIFEX_TERM write_datebook_record_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* write_calendar_record */
UNIFEX_TERM write_calendar_record_result_ok(UnifexEnv *env, int client_sd, int result, int rec_id) {
    (void)env;
    return make_ok_term(client_sd, -1, result, 0, rec_id, 0);
}

UNIFEX_TERM write_calendar_record_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* delete_record */
UNIFEX_TERM delete_record_result_ok(UnifexEnv *env, int client_sd, int result) {
    (void)env;
    return make_ok_term(client_sd, -1, result, 0, 0, 0);
}

UNIFEX_TERM delete_record_result_not_found(UnifexEnv *env, int client_sd) {
    (void)env;
    return make_not_found_term(client_sd);
}

UNIFEX_TERM delete_record_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* read_datebook_prefs */
UNIFEX_TERM read_datebook_prefs_result_ok(UnifexEnv *env, int client_sd, int day_start_hour, int day_end_hour) {
    (void)env;
    UNIFEX_TERM term;
    term = make_ok_term(client_sd, -1, 0, 0, 0, 0);
    term.data.day_start_hour = day_start_hour;
    term.data.day_end_hour = day_end_hour;
    result_recorder.last_result = term;
    return term;
}

UNIFEX_TERM read_datebook_prefs_result_missing(UnifexEnv *env, int client_sd) {
    (void)env;
    return make_missing_term(client_sd);
}

UNIFEX_TERM read_datebook_prefs_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* read_app_info */
UNIFEX_TERM read_app_info_result_ok(UnifexEnv *env, int client_sd, category_slot const *categories, unsigned int categories_length, int last_unique_id) {
    (void)env;
    UNIFEX_TERM term;

    /*
     * Deep-copy the incoming slot array before handing the term back, since
     * the real NIF serializes the list at this moment while our stub only
     * stores pointers. The generated NIF code frees the C array after the
     * builder returns, so keeping raw pointers would leave the test reading
     * freed memory.
     */
    captured_category_slots_count = 0;
    for (unsigned int i = 0; i < categories_length && i < MAX_CAPTURED_CATEGORY_SLOTS; i++) {
        captured_category_slots[i].name = categories[i].name ? strdup(categories[i].name) : NULL;
        captured_category_slots[i].id = categories[i].id;
        captured_category_slots[i].renamed = categories[i].renamed;
        captured_category_slots_count++;
    }

    term = make_ok_term(client_sd, -1, 0, 0, 0, 0);
    term.data.last_unique_id = last_unique_id;
    result_recorder.last_result = term;
    return term;
}

UNIFEX_TERM read_app_info_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

/* write_app_info */
UNIFEX_TERM write_app_info_result_ok(UnifexEnv *env, int client_sd, int result) {
    (void)env;
    return make_ok_term(client_sd, -1, result, 0, 0, 0);
}

UNIFEX_TERM write_app_info_result_error(UnifexEnv *env, int client_sd, int result, char const *message) {
    (void)env;
    return make_error_term(client_sd, -1, result, message);
}

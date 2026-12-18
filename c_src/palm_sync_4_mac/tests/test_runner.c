/* test_runner.c — Unity main() runner for all pidlp C tests. */

#include "unity.h"
#include "unifex_stubs.h"
#include "pisock_mocks.h"
#include <stdlib.h>

extern void helpers_setUp(void);
extern void helpers_tearDown(void);
extern void read_setUp(void);
extern void read_tearDown(void);
extern void write_setUp(void);
extern void write_tearDown(void);
extern void connection_setUp(void);
extern void connection_tearDown(void);
extern void appinfo_setUp(void);
extern void appinfo_tearDown(void);

static int current_group;

void setUp(void) {
    switch (current_group) {
    case 0: helpers_setUp(); break;
    case 1: read_setUp(); break;
    case 2: write_setUp(); break;
    case 3: connection_setUp(); break;
    case 4: appinfo_setUp(); break;
    }
}

void tearDown(void) {
    switch (current_group) {
    case 0: helpers_tearDown(); break;
    case 1: read_tearDown(); break;
    case 2: write_tearDown(); break;
    case 3: connection_tearDown(); break;
    case 4: appinfo_tearDown(); break;
    }
}

extern void test_is_blank_null(void);
extern void test_is_blank_empty(void);
extern void test_is_blank_whitespace_only(void);
extern void test_is_blank_nonwhitespace(void);
extern void test_is_blank_mixed(void);
extern void test_timehtm_to_tm_all_fields(void);
extern void test_timehtm_to_tm_zeroed(void);
extern void test_timehtm_list_null_input(void);
extern void test_timehtm_list_zero_count(void);
extern void test_timehtm_list_allocation(void);
extern void test_timehtm_list_maps_each_element(void);

extern void test_read_sysinfo_success(void);
extern void test_read_sysinfo_error(void);
extern void test_read_sysinfo_field_mapping(void);
extern void test_get_sys_date_time_success(void);
extern void test_get_sys_date_time_error(void);
extern void test_read_user_info_success(void);
extern void test_read_user_info_error(void);
extern void test_read_user_info_field_mapping(void);

extern void test_write_user_info_field_mapping(void);
extern void test_write_user_info_success(void);
extern void test_write_user_info_error(void);
extern void test_write_datebook_record_success(void);
extern void test_write_datebook_record_pack_failure(void);
extern void test_write_datebook_record_note_blank(void);
extern void test_write_datebook_record_buffer_freed(void);
extern void test_write_calendar_record_success(void);
extern void test_write_calendar_record_pack_failure(void);
extern void test_write_calendar_record_location_blank(void);
extern void test_write_calendar_record_resources_freed(void);
extern void test_write_datebook_record_forwards_category(void);
extern void test_write_calendar_record_forwards_category(void);
extern void test_write_datebook_record_category_zero_is_unfiled(void);
extern void test_write_datebook_record_category_clamped_high(void);
extern void test_write_datebook_record_category_clamped_negative(void);
extern void test_write_calendar_record_category_clamped_high(void);
extern void test_delete_record_success(void);
extern void test_delete_record_not_found_maps_to_dedicated_label(void);
extern void test_delete_record_palmos_other_error_is_generic_error(void);
extern void test_delete_record_transport_error_is_generic_error(void);

extern void test_read_datebook_prefs_success(void);
extern void test_read_datebook_prefs_missing_no_preference_stored(void);
extern void test_read_datebook_prefs_missing_palmos_not_found(void);
extern void test_read_datebook_prefs_accepts_version_1(void);
extern void test_read_datebook_prefs_accepts_version_3(void);
extern void test_read_datebook_prefs_refuses_version_above_4_as_missing(void);
extern void test_read_datebook_prefs_short_pref_data_is_error(void);
extern void test_read_datebook_prefs_palmos_other_error_is_generic_error(void);
extern void test_read_datebook_prefs_transport_error_is_generic_error(void);
extern void test_read_app_info_success_full_category_list(void);
extern void test_read_app_info_error(void);
extern void test_read_app_info_block_too_short_is_error(void);
extern void test_write_app_info_round_trip_preserves_tail(void);
extern void test_write_app_info_requires_sixteen_slots(void);
extern void test_write_app_info_refuses_long_names(void);
extern void test_write_app_info_read_error(void);
extern void test_write_app_info_write_error(void);

extern void test_pilot_connect_null_port_uses_default(void);
extern void test_pilot_connect_stat_fails(void);
extern void test_pilot_connect_socket_fails(void);
extern void test_pilot_connect_bind_fails_enoent(void);
extern void test_pilot_connect_bind_fails_eacces(void);
extern void test_pilot_connect_bind_fails_enodev(void);
extern void test_pilot_connect_bind_fails_eisdir(void);
extern void test_pilot_connect_bind_fails_closes_sockets(void);
extern void test_pilot_connect_listen_fails(void);
extern void test_pilot_connect_accept_fails(void);
extern void test_pilot_connect_success(void);
extern void test_pilot_disconnect(void);
extern void test_open_conduit_success(void);
extern void test_open_conduit_error(void);
extern void test_open_db_success(void);
extern void test_open_db_error(void);
extern void test_close_db(void);
extern void test_end_of_sync_success(void);
extern void test_end_of_sync_error(void);

int main(void) {
    UNITY_BEGIN();

    current_group = 0;
    RUN_TEST(test_is_blank_null);
    RUN_TEST(test_is_blank_empty);
    RUN_TEST(test_is_blank_whitespace_only);
    RUN_TEST(test_is_blank_nonwhitespace);
    RUN_TEST(test_is_blank_mixed);
    RUN_TEST(test_timehtm_to_tm_all_fields);
    RUN_TEST(test_timehtm_to_tm_zeroed);
    RUN_TEST(test_timehtm_list_null_input);
    RUN_TEST(test_timehtm_list_zero_count);
    RUN_TEST(test_timehtm_list_allocation);
    RUN_TEST(test_timehtm_list_maps_each_element);

    current_group = 1;
    RUN_TEST(test_read_sysinfo_success);
    RUN_TEST(test_read_sysinfo_error);
    RUN_TEST(test_read_sysinfo_field_mapping);
    RUN_TEST(test_get_sys_date_time_success);
    RUN_TEST(test_get_sys_date_time_error);
    RUN_TEST(test_read_user_info_success);
    RUN_TEST(test_read_user_info_error);
    RUN_TEST(test_read_user_info_field_mapping);

    current_group = 2;
    RUN_TEST(test_write_user_info_field_mapping);
    RUN_TEST(test_write_user_info_success);
    RUN_TEST(test_write_user_info_error);
    RUN_TEST(test_write_datebook_record_success);
    RUN_TEST(test_write_datebook_record_pack_failure);
    RUN_TEST(test_write_datebook_record_note_blank);
    RUN_TEST(test_write_datebook_record_buffer_freed);
    RUN_TEST(test_write_calendar_record_success);
    RUN_TEST(test_write_calendar_record_pack_failure);
    RUN_TEST(test_write_calendar_record_location_blank);
    RUN_TEST(test_write_calendar_record_resources_freed);
    RUN_TEST(test_write_datebook_record_forwards_category);
    RUN_TEST(test_write_calendar_record_forwards_category);
    RUN_TEST(test_write_datebook_record_category_zero_is_unfiled);
    RUN_TEST(test_write_datebook_record_category_clamped_high);
    RUN_TEST(test_write_datebook_record_category_clamped_negative);
    RUN_TEST(test_write_calendar_record_category_clamped_high);
    RUN_TEST(test_delete_record_success);
    RUN_TEST(test_delete_record_not_found_maps_to_dedicated_label);
    RUN_TEST(test_delete_record_palmos_other_error_is_generic_error);
    RUN_TEST(test_delete_record_transport_error_is_generic_error);

    current_group = 3;
    RUN_TEST(test_pilot_connect_null_port_uses_default);    RUN_TEST(test_pilot_connect_stat_fails);
    RUN_TEST(test_pilot_connect_socket_fails);
    RUN_TEST(test_pilot_connect_bind_fails_enoent);
    RUN_TEST(test_pilot_connect_bind_fails_eacces);
    RUN_TEST(test_pilot_connect_bind_fails_enodev);
    RUN_TEST(test_pilot_connect_bind_fails_eisdir);
    RUN_TEST(test_pilot_connect_bind_fails_closes_sockets);
    RUN_TEST(test_pilot_connect_listen_fails);
    RUN_TEST(test_pilot_connect_accept_fails);
    RUN_TEST(test_pilot_connect_success);
    RUN_TEST(test_pilot_disconnect);
    RUN_TEST(test_open_conduit_success);
    RUN_TEST(test_open_conduit_error);
    RUN_TEST(test_open_db_success);
    RUN_TEST(test_open_db_error);
    RUN_TEST(test_close_db);
    RUN_TEST(test_end_of_sync_success);
    RUN_TEST(test_end_of_sync_error);

    current_group = 4;
    RUN_TEST(test_read_datebook_prefs_success);
    RUN_TEST(test_read_datebook_prefs_missing_no_preference_stored);
    RUN_TEST(test_read_datebook_prefs_missing_palmos_not_found);
    RUN_TEST(test_read_datebook_prefs_accepts_version_1);
    RUN_TEST(test_read_datebook_prefs_accepts_version_3);
    RUN_TEST(test_read_datebook_prefs_refuses_version_above_4_as_missing);
    RUN_TEST(test_read_datebook_prefs_short_pref_data_is_error);
    RUN_TEST(test_read_datebook_prefs_palmos_other_error_is_generic_error);
    RUN_TEST(test_read_datebook_prefs_transport_error_is_generic_error);
    RUN_TEST(test_read_app_info_success_full_category_list);
    RUN_TEST(test_read_app_info_error);
    RUN_TEST(test_read_app_info_block_too_short_is_error);
    RUN_TEST(test_write_app_info_round_trip_preserves_tail);
    RUN_TEST(test_write_app_info_requires_sixteen_slots);
    RUN_TEST(test_write_app_info_refuses_long_names);
    RUN_TEST(test_write_app_info_read_error);
    RUN_TEST(test_write_app_info_write_error);

    return UNITY_END();
}

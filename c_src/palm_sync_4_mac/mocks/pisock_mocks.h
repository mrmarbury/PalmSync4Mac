#pragma once

/*
 * pisock_mocks.h — Mock state for pilot-link API stubs.
 * Contract: §5 Mock Implementation
 */

#include <pi-dlp.h>
#include <pi-socket.h>
#include <pi-datebook.h>
#include <pi-calendar.h>
#include <pi-buffer.h>
#include <pi-sockaddr.h>
#include <pi-macros.h>

typedef struct {
    int pi_socket_return;
    int pi_bind_return;
    int pi_listen_return;
    int pi_accept_to_return;
    int pi_close_return;
    int dlp_OpenConduit_return;
    int dlp_OpenDB_return;
    int dlp_CloseDB_return;
    int dlp_EndOfSync_return;
    int dlp_ReadSysInfo_return;
    int dlp_GetSysDateTime_return;
    int dlp_SetSysDateTime_return;
    int dlp_ReadUserInfo_return;
    int dlp_WriteUserInfo_return;
    int dlp_WriteRecord_return;
    int pack_Appointment_return;
    int pack_CalendarEvent_return;
    int dlp_DeleteRecord_return;
    int pi_palmos_error_return;
    int dlp_ReadAppPreference_return;
    int dlp_ReadAppBlock_return;
    int dlp_WriteAppBlock_return;

    struct SysInfo mock_sys_info;
    struct PilotUser mock_pilot_user;
    time_t mock_sys_date_time;
    recordid_t mock_new_rec_id;
    int last_WriteRecord_catid;

    /*
     * Date Book saved-preference block: the raw bytes the device would
     * return for the dlp_ReadAppPreference call, the version word of the
     * response, and the arguments of the last call so tests can pin the
     * creator / pref id / backup-flag constants to their single call site.
     */
    unsigned char mock_pref_data[64];
    size_t mock_pref_len;
    int mock_pref_version;
    unsigned long last_ReadAppPreference_creator;
    int last_ReadAppPreference_prefID;
    int last_ReadAppPreference_backup;
    int last_ReadAppPreference_maxsize;

    /*
     * AppInfo block fixtures: what dlp_ReadAppBlock hands back, what
     * dlp_WriteAppBlock received (a full copy, so the round-trip test can
     * diff the bytes), and the db handles of the last calls.
     */
    unsigned char mock_app_block[1024];
    size_t mock_app_block_len;
    int last_ReadAppBlock_dbhandle;
    unsigned char captured_written_app_block[1024];
    size_t captured_written_app_block_len;
    int last_WriteAppBlock_dbhandle;

    int pi_socket_call_count;
    int pi_bind_call_count;
    int pi_listen_call_count;
    int pi_accept_to_call_count;
    int pi_close_call_count;
    int dlp_OpenConduit_call_count;
    int dlp_OpenDB_call_count;
    int dlp_CloseDB_call_count;
    int dlp_EndOfSync_call_count;
    int dlp_ReadSysInfo_call_count;
    int dlp_GetSysDateTime_call_count;
    int dlp_SetSysDateTime_call_count;
    int dlp_ReadUserInfo_call_count;
    int dlp_WriteUserInfo_call_count;
    int dlp_WriteRecord_call_count;
    int pack_Appointment_call_count;
    int pack_CalendarEvent_call_count;
    int new_CalendarEvent_call_count;
    int free_CalendarEvent_call_count;
    int pi_buffer_new_call_count;
    int pi_buffer_free_call_count;
    int dlp_DeleteRecord_call_count;
    int pi_palmos_error_call_count;
    int dlp_ReadAppPreference_call_count;
    int dlp_ReadAppBlock_call_count;
    int dlp_WriteAppBlock_call_count;
    recordid_t last_DeleteRecord_recuid;
    int last_DeleteRecord_all;
} PilotLinkMockState;

extern PilotLinkMockState mock_state;
void mock_state_reset(void);

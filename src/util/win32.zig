//! The Win32 declarations zr calls that `std.os.windows` does not provide. Values and layouts
//! are the ones of the Windows SDK headers. Only for use in code that targets Windows.

const std = @import("std");
const windows = std.os.windows;
const DWORD = windows.DWORD;
const HANDLE = windows.HANDLE;

/// The C type of BOOL. std has an enum here, but these calls return any non-zero value for true.
pub const BOOL = c_int;

pub const FILE_LIST_DIRECTORY: DWORD = 0x0001;
pub const FILE_SHARE_READ: DWORD = 0x0001;
pub const FILE_SHARE_WRITE: DWORD = 0x0002;
pub const FILE_SHARE_DELETE: DWORD = 0x0004;
pub const OPEN_EXISTING: DWORD = 3;
pub const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x0200_0000;

pub const FILE_NOTIFY_CHANGE_FILE_NAME: DWORD = 0x0001;
pub const FILE_NOTIFY_CHANGE_DIR_NAME: DWORD = 0x0002;
pub const FILE_NOTIFY_CHANGE_SIZE: DWORD = 0x0008;
pub const FILE_NOTIFY_CHANGE_LAST_WRITE: DWORD = 0x0010;

pub const FILE_ACTION_ADDED: DWORD = 1;
pub const FILE_ACTION_REMOVED: DWORD = 2;
pub const FILE_ACTION_MODIFIED: DWORD = 3;
pub const FILE_ACTION_RENAMED_OLD_NAME: DWORD = 4;
pub const FILE_ACTION_RENAMED_NEW_NAME: DWORD = 5;

pub extern "kernel32" fn CreateFileW(
    file_name: [*:0]const u16,
    desired_access: DWORD,
    share_mode: DWORD,
    security_attributes: ?*anyopaque,
    creation_disposition: DWORD,
    flags_and_attributes: DWORD,
    template_file: ?HANDLE,
) callconv(.winapi) HANDLE;

pub extern "kernel32" fn ReadDirectoryChangesW(
    directory: HANDLE,
    buffer: [*]align(@alignOf(FILE_NOTIFY_INFORMATION)) u8,
    buffer_length: DWORD,
    watch_subtree: BOOL,
    notify_filter: DWORD,
    bytes_returned: ?*DWORD,
    overlapped: ?*anyopaque,
    completion_routine: ?*const anyopaque,
) callconv(.winapi) BOOL;

/// Followed in memory by `FileNameLength` bytes of UTF-16LE.
pub const FILE_NOTIFY_INFORMATION = extern struct {
    NextEntryOffset: DWORD,
    Action: DWORD,
    FileNameLength: DWORD,
};

pub extern "kernel32" fn TerminateProcess(
    process: HANDLE,
    exit_code: c_uint,
) callconv(.winapi) BOOL;

pub extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleOutputCP(code_page: c_uint) callconv(.winapi) BOOL;

/// Null if the process does not exist or may not be queried.
pub fn working_set_bytes(process: HANDLE) ?u64 {
    var counters: windows.PROCESS.VM_COUNTERS = undefined;
    const status = windows.ntdll.NtQueryInformationProcess(
        process,
        .VmCounters,
        &counters,
        @sizeOf(windows.PROCESS.VM_COUNTERS),
        null,
    );
    if (status != .SUCCESS) return null;
    return counters.WorkingSetSize;
}

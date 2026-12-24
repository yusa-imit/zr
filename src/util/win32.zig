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

pub const KEY_EVENT: u16 = 0x0001;

pub const KEY_EVENT_RECORD = extern struct {
    bKeyDown: BOOL,
    wRepeatCount: u16,
    wVirtualKeyCode: u16,
    wVirtualScanCode: u16,
    uChar: extern union { UnicodeChar: u16, AsciiChar: u8 },
    dwControlKeyState: DWORD,
};

pub const INPUT_RECORD = extern struct {
    EventType: u16,
    /// The other members of the union are not larger than the key event.
    Event: extern union { KeyEvent: KEY_EVENT_RECORD },
};

pub extern "kernel32" fn TerminateProcess(
    process: HANDLE,
    exit_code: c_uint,
) callconv(.winapi) BOOL;

pub extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleOutputCP(code_page: c_uint) callconv(.winapi) BOOL;

pub extern "kernel32" fn WaitForSingleObject(
    handle: HANDLE,
    milliseconds: DWORD,
) callconv(.winapi) DWORD;

pub extern "kernel32" fn PeekConsoleInputW(
    console: HANDLE,
    buffer: [*]INPUT_RECORD,
    length: DWORD,
    events_read: *DWORD,
) callconv(.winapi) BOOL;

pub extern "kernel32" fn ReadConsoleInputW(
    console: HANDLE,
    buffer: [*]INPUT_RECORD,
    length: DWORD,
    events_read: *DWORD,
) callconv(.winapi) BOOL;

extern "kernel32" fn LoadLibraryExW(
    file_name: [*:0]const u16,
    reserved: ?HANDLE,
    flags: DWORD,
) callconv(.winapi) ?windows.HMODULE;
extern "kernel32" fn FreeLibrary(module: windows.HMODULE) callconv(.winapi) BOOL;
extern "kernel32" fn GetProcAddress(
    module: windows.HMODULE,
    name: [*:0]const u8,
) callconv(.winapi) ?*anyopaque;

/// Takes the place of `std.DynLib`, which has no Windows implementation since Zig 0.16.
pub const DynLib = struct {
    module: windows.HMODULE,

    /// Trusts the file: its code can do anything this process can.
    pub fn open(path: []const u8) error{ FileNotFound, InvalidPath }!DynLib {
        var path_w: [windows.PATH_MAX_WIDE:0]u16 = undefined;
        if (path.len >= path_w.len) return error.InvalidPath;
        const len = std.unicode.wtf8ToWtf16Le(&path_w, path) catch return error.InvalidPath;
        path_w[len] = 0;
        const module = LoadLibraryExW(path_w[0..len :0], null, 0) orelse return error.FileNotFound;
        return .{ .module = module };
    }

    pub fn close(lib: *DynLib) void {
        _ = FreeLibrary(lib.module);
        lib.* = undefined;
    }

    pub fn lookup(lib: *DynLib, comptime T: type, name: [:0]const u8) ?T {
        const address = GetProcAddress(lib.module, name) orelse return null;
        return @ptrCast(@alignCast(address));
    }
};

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

//! The Win32 declarations zr calls that `std.os.windows` does not provide. Values and layouts
//! are the ones of the Windows SDK headers. Only for use in code that targets Windows.

const std = @import("std");
const windows = std.os.windows;
const DWORD = windows.DWORD;
const HANDLE = windows.HANDLE;

/// The C type of BOOL. std has an enum here, but these calls return any non-zero value for true.
pub const BOOL = c_int;

pub extern "kernel32" fn TerminateProcess(
    process: HANDLE,
    exit_code: c_uint,
) callconv(.winapi) BOOL;

pub extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleOutputCP(code_page: c_uint) callconv(.winapi) BOOL;

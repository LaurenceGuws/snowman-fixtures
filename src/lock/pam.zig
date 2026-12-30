//! Test-only Linux-PAM module. Never installed; only the private fixture policy loads it.
const std = @import("std");
// zig-audit: acknowledge opaque_type
// reason: PAM owns the incomplete public pam_handle_t type.
const Handle = opaque {};

// Linux-PAM public headers: _pam_types.h, pam_modules.h, pam_ext.h.
// These are only the independent synthetic module's actual ABI.
const success: c_int = 0;
const service_error: c_int = 3;
const permission_denied: c_int = 6;
const auth_error: c_int = 7;
const disallow_null_authtok: c_int = 1;
const service_item: c_int = 1;
const user_item: c_int = 2;
const authtok_item: c_int = 6;
const prompt_echo_off: c_int = 1;

// zig-audit: acknowledge anyopaque
// reason: PAM's public item and module-data ABI explicitly uses opaque C pointers.
extern "pam" fn pam_get_item(handle: *const Handle, item: c_int, value: *?*const anyopaque) c_int;
// zig-audit: acknowledge anyopaque
// reason: PAM's public item and module-data ABI explicitly uses opaque C pointers.
extern "pam" fn pam_set_item(handle: *Handle, item: c_int, value: ?*const anyopaque) c_int;
extern "pam" fn pam_get_authtok(handle: *Handle, item: c_int, value: *?[*:0]const u8, prompt: ?[*:0]const u8) c_int;
// zig-audit: acknowledge anyopaque
// reason: PAM passes back its opaque module data to an optional cleanup callback.
const Cleanup = *const fn (*Handle, ?*anyopaque, c_int) callconv(.c) void;
// zig-audit: acknowledge anyopaque
// reason: PAM owns the opaque module-data slot; the synthetic fixture only stores its borrowed handle.
extern "pam" fn pam_set_data(handle: *Handle, name: [*:0]const u8, value: ?*anyopaque, cleanup: ?Cleanup) c_int;
// zig-audit: acknowledge anyopaque
// reason: The value is read only to witness whether the PAM-owned slot exists.
extern "pam" fn pam_get_data(handle: *const Handle, name: [*:0]const u8, value: *?*const anyopaque) c_int;
extern "pam" fn pam_prompt(handle: *Handle, style: c_int, response: *?[*:0]u8, format: [*:0]const u8, ...) c_int;
// zig-audit: acknowledge anyopaque
// reason: PAM supplies a libc-allocated response; release with its matching allocator.
extern "c" fn free(response: ?*anyopaque) void;
extern "c" fn sleep(seconds: c_uint) c_uint;

export fn pam_sm_authenticate(handle: *Handle, flags: c_int, _: c_int, _: [*c]const [*c]const u8) c_int {
    // zig-audit: acknowledge anyopaque
    // reason: PAM_SERVICE is returned through the actual foreign item ABI.
    var service: ?*const anyopaque = null;
    if (pam_get_item(handle, service_item, &service) != success or service == null) return service_error;
    // zig-audit: acknowledge ptr_cast
    // reason: PAM_SERVICE is a NUL-terminated C string, as defined by the PAM item contract.
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(service.?)));
    if (!std.mem.eql(u8, name, "snowman-lock")) return service_error;
    var input: ?[*:0]const u8 = null;
    if ((flags & disallow_null_authtok) == 0 or pam_get_authtok(handle, authtok_item, &input, null) != success or input == null) return auth_error;
    const token = std.mem.span(input.?);
    if (std.mem.eql(u8, token, "d")) {
        if (pam_set_data(handle, "deny", handle, null) != success) return auth_error;
        return success;
    }
    if (std.mem.eql(u8, token, "r")) return pam_set_item(handle, user_item, "different-user");
    if (std.mem.eql(u8, token, "m")) {
        // Even a module that ignores conversation failure cannot grant access.
        var extra: ?[*:0]u8 = null;
        // zig-audit: acknowledge discard
        // reason: Deliberately ignore the second prompt's result, exactly as the independent C fixture.
        _ = pam_prompt(handle, prompt_echo_off, &extra, "Second secret");
        free(extra);
        return success;
    }
    if (std.mem.eql(u8, token, "s")) {
        // zig-audit: acknowledge discard
        // reason: Preserve the original slow synthetic response, even if interrupted.
        _ = sleep(1);
        return success;
    }
    return if (std.mem.eql(u8, token, "ab")) success else auth_error;
}

export fn pam_sm_acct_mgmt(handle: *Handle, flags: c_int, _: c_int, _: [*c]const [*c]const u8) c_int {
    // zig-audit: acknowledge anyopaque
    // reason: Only existence of the PAM-owned synthetic denial marker matters.
    var denied: ?*const anyopaque = null;
    if ((flags & disallow_null_authtok) == 0 or pam_get_data(handle, "deny", &denied) == success) return permission_denied;
    return success;
}

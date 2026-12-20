// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  ISHHost.h  -  boots the vendored iSH Linux kernel inside this app.
// -----------------------------------------------------------------------------
//  iSH (https://github.com/ish-app/ish) is licensed under GPL-3.0. Its core
//  files are in the ish/ folder of this repository (see ish/LICENSE.md).
//
//  This host runs the iSH kernel on a background thread, writes one Linux
//  command (the inlined da_bridge.py launcher) to the console, and streams the
//  console output back to Swift. There is no separate iSH app and no ptrace,
//  fork or exec of a host binary: the guest shell is emulated inside the app.
// =============================================================================
#ifndef ISHHost_h
#define ISHHost_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Boots the iSH kernel and runs `/bin/sh -c <shell_command>` in the guest.
///   rootfs_data_path : host path to <rootfs>/data (its sibling is meta.db)
///   workspace_path   : host path mounted at /workspace in the guest
/// Returns 0 when the kernel started and the shell was launched. A non-zero
/// value is an error; da_ish_last_error() gives the message.
int da_ish_start(const char *rootfs_data_path, const char *workspace_path, const char *shell_command);

/// Last boot error from da_ish_start(). Empty when there is none.
const char *da_ish_last_error(void);

/// Called on the main queue with console output (stdout/stderr of the guest).
void da_ish_set_log_handler(void (^handler)(NSString *text));

/// Called on the main queue when the guest init process exits.
void da_ish_set_exit_handler(void (^handler)(int code));

/// True after the kernel booted and until the init process exits.
BOOL da_ish_is_running(void);

/// Call when the app goes to the background. iSH saves its listening sockets
/// (such as the da_bridge.py server) before iOS closes them.
void da_ish_on_suspend(void);

/// Call when the app comes back to the foreground. iSH reopens the listening
/// sockets and wakes the threads that were waiting on them.
void da_ish_on_resume(void);

#ifdef __cplusplus
}
#endif

#endif

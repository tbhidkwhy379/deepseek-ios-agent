// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  ISHHost.m  -  minimal iOS host glue for the vendored iSH core.
// -----------------------------------------------------------------------------
//  Boot sequence follows iSH's app/AppDelegate.m, but replaces the terminal UI
//  with a console that forwards bytes to Swift, mounts the app's shared
//  workspace folder at /workspace, and never asks iOS to sign or start
//  another app.
//
//  iSH is Copyright (c) the iSH contributors and is licensed under GPL-3.0
//  (see ish/LICENSE.md and ish/LICENSE.IOS).
// =============================================================================
#import "ISHHost.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <Block.h>
#include <resolv.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// iSH kernel headers (vendored in ish/).
#include "kernel/init.h"
#include "kernel/calls.h"
#include "kernel/fs.h"
#include "kernel/task.h"
#include "kernel/errno.h"
#include "fs/path.h"
#include "fs/fd.h"
#include "fs/real.h"
#include "fs/devices.h"
#include "fs/tty.h"

// Symbols provided by the iSH kernel (libish.a).
extern const char *sock_tmp_prefix;
extern void (*exit_hook)(struct task *task, int code);
extern void (*die_handler)(const char *msg);
extern const char *proc_ish_version;
extern const char *uname_hostname_override;

static char zs_error[1024];
static void (^zs_log_handler)(NSString *) = nil;
static void (^zs_exit_handler)(int) = nil;
static volatile BOOL zs_running = NO;

static NSMutableString *zs_console_buffer = nil;
static NSLock *zs_console_lock = nil;
static const NSUInteger ZS_CONSOLE_LIMIT = 64 * 1024;

static void zs_set_error(NSString *message) {
    const char *text = message.UTF8String;
    snprintf(zs_error, sizeof(zs_error), "%s", text ? text : "unknown error");
}

const char *zs_ish_last_error(void) {
    return zs_error;
}

BOOL zs_ish_is_running(void) {
    return zs_running;
}

/// Copies a block to the heap (the header is plain C, so use Block_copy).
static void zs_store_log_handler(void (^handler)(NSString *)) {
    if (zs_log_handler != nil) {
        Block_release(zs_log_handler);
        zs_log_handler = nil;
    }
    if (handler != nil) {
        zs_log_handler = Block_copy(handler);
        NSString *old = nil;
        if (zs_console_lock != nil) {
            [zs_console_lock lock];
            old = [zs_console_buffer copy];
            [zs_console_lock unlock];
        }
        if (old.length > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                handler(old);
            });
        }
    }
}

void zs_ish_set_log_handler(void (^handler)(NSString *text)) {
    zs_store_log_handler(handler);
}

void zs_ish_set_exit_handler(void (^handler)(int code)) {
    if (zs_exit_handler != nil) {
        Block_release(zs_exit_handler);
        zs_exit_handler = nil;
    }
    if (handler != nil) {
        zs_exit_handler = Block_copy(handler);
    }
}

/// Sends console text to the Swift log (always on the main queue).
static void zs_emit(NSString *text) {
    if (text.length == 0) {
        return;
    }
    if (zs_console_lock == nil) {
        zs_console_lock = [NSLock new];
        zs_console_buffer = [NSMutableString new];
    }
    [zs_console_lock lock];
    if (zs_console_buffer == nil) {
        zs_console_buffer = [NSMutableString new];
    }
    [zs_console_buffer appendString:text];
    if (zs_console_buffer.length > ZS_CONSOLE_LIMIT) {
        NSUInteger drop = zs_console_buffer.length - ZS_CONSOLE_LIMIT;
        [zs_console_buffer deleteCharactersInRange:NSMakeRange(0, drop)];
    }
    [zs_console_lock unlock];

    void (^handler)(NSString *) = nil;
    if (zs_log_handler != nil) {
        handler = Block_copy(zs_log_handler);
    }
    if (handler != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            handler(text);
            Block_release(handler);
        });
    }
}

// ---------------------------------------------------------------------------
//  Console TTY: iSH's TTY layer writes kernel and shell output here.
// ---------------------------------------------------------------------------
@interface ZSIshConsole : NSObject
@end
@implementation ZSIshConsole
@end

static int zs_tty_init(struct tty *tty) {
    ZSIshConsole *console = [ZSIshConsole new];
    tty->data = (void *)CFBridgingRetain(console);
    return 0;
}

static int zs_tty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
    if (len == 0 || buf == NULL) {
        return 0;
    }
    NSString *text = [[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding];
    if (text == nil) {
        text = [[NSString alloc] initWithBytes:buf length:len encoding:NSISOLatin1StringEncoding];
    }
    if (text.length > 0) {
        zs_emit(text);
    }
    return (int)len;
}

static void zs_tty_cleanup(struct tty *tty) {
    if (tty->data != NULL) {
        CFBridgingRelease(tty->data);
        tty->data = NULL;
    }
}

static struct tty_driver_ops zs_tty_ops = {
    .init = zs_tty_init,
    .write = zs_tty_write,
    .cleanup = zs_tty_cleanup,
};
DEFINE_TTY_DRIVER(ios_console_driver, &zs_tty_ops, TTY_CONSOLE_MAJOR, 64);

// ---------------------------------------------------------------------------
//  Kernel callbacks
// ---------------------------------------------------------------------------
static void zs_exit_callback(struct task *task, int code) {
    // We care about init and its direct children (same rule as iSH's app).
    if (task->parent != NULL && task->parent->parent != NULL) {
        return;
    }
    zs_running = NO;
    zs_emit([NSString stringWithFormat:@"\n[linux] init process ended (code %d)\n", code]);
    void (^handler)(int) = nil;
    if (zs_exit_handler != nil) {
        handler = Block_copy(zs_exit_handler);
    }
    if (handler != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            handler(code);
            Block_release(handler);
        });
    }
}

static void zs_die_callback(const char *msg) {
    NSString *text = [NSString stringWithFormat:@"[linux] kernel error: %s", msg ? msg : "unknown"];
    zs_set_error(text);
    zs_emit([text stringByAppendingString:@"\n"]);
    // die() calls abort() right after this callback. Exit only this thread so
    // a guest crash does not kill the whole DeepSeek Agent app.
    pthread_exit(NULL);
}

/// Copies the device's DNS servers into the guest's /etc/resolv.conf.
/// Uses the same resolver APIs as iSH's AppDelegate.
static void zs_configure_dns(void) {
    struct __res_state res;
    if (res_ninit(&res) != EXIT_SUCCESS) {
        return;
    }
    NSMutableString *resolvConf = [NSMutableString new];
    if (res.dnsrch[0] != NULL) {
        [resolvConf appendString:@"search"];
        for (int i = 0; res.dnsrch[i] != NULL; i++) {
            [resolvConf appendFormat:@" %s", res.dnsrch[i]];
        }
        [resolvConf appendString:@"\n"];
    }
    union res_sockaddr_union servers[NI_MAXSERV];
    int serversFound = res_getservers(&res, servers, NI_MAXSERV);
    char address[NI_MAXHOST];
    for (int i = 0; i < serversFound; i++) {
        union res_sockaddr_union s = servers[i];
        if (s.sin.sin_len == 0) {
            continue;
        }
        getnameinfo((struct sockaddr *)&s.sin, s.sin.sin_len,
                    address, sizeof(address), NULL, 0, NI_NUMERICHOST);
        [resolvConf appendFormat:@"nameserver %s\n", address];
    }
    res_nclose(&res);

    struct fd *fd = generic_open("/etc/resolv.conf", O_WRONLY_ | O_CREAT_ | O_TRUNC_, 0666);
    if (!IS_ERR(fd)) {
        const char *bytes = resolvConf.UTF8String;
        if (bytes != NULL) {
            fd->ops->write(fd, bytes, strlen(bytes));
        }
        fd_close(fd);
    }
}

/// Packs C strings into the contiguous memory layout used by do_execve().
/// The result ends with two NUL bytes (one for the last string, one extra).
static char *zs_pack_strings(NSArray<NSString *> *strings, size_t *outSize) {
    NSUInteger count = strings.count;
    size_t size = 1;
    for (NSString *string in strings) {
        size += strlen(string.UTF8String) + 1;
    }
    char *buffer = calloc(size + 1, 1);
    if (buffer == NULL) {
        return NULL;
    }
    char *p = buffer;
    for (NSString *string in strings) {
        const char *c = string.UTF8String;
        size_t len = strlen(c);
        memcpy(p, c, len);
        p += len;
        *p++ = '\0';
    }
    *p = '\0';
    if (outSize != NULL) {
        *outSize = size + 1;
    }
    return buffer;
}

// ---------------------------------------------------------------------------
//  Public boot entry point
// ---------------------------------------------------------------------------
int zs_ish_start(const char *rootfs_data_path, const char *workspace_path, const char *shell_command) {
    @autoreleasepool {
        zs_error[0] = 0;
        if (zs_running) {
            return 0;
        }
        if (rootfs_data_path == NULL || workspace_path == NULL || shell_command == NULL) {
            zs_set_error(@"missing runtime arguments");
            return 1;
        }

        NSString *rootfsData = [NSString stringWithUTF8String:rootfs_data_path];
        NSString *workspace = [NSString stringWithUTF8String:workspace_path];
        NSString *command = [NSString stringWithUTF8String:shell_command];
        if (rootfsData == nil || workspace == nil || command == nil) {
            zs_set_error(@"runtime arguments are not valid UTF-8");
            return 2;
        }

        NSString *rootfsParent = [rootfsData stringByDeletingLastPathComponent];
        NSString *metaPath = [rootfsParent stringByAppendingPathComponent:@"meta.db"];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:metaPath]) {
            zs_set_error([NSString stringWithFormat:@"rootfs is missing: %@", metaPath]);
            return 3;
        }
        NSError *dirError = nil;
        if (![fm createDirectoryAtPath:workspace withIntermediateDirectories:YES attributes:nil error:&dirError]) {
            zs_set_error([NSString stringWithFormat:@"cannot create workspace: %@", dirError.localizedDescription ?: @"unknown error"]);
            return 4;
        }

        // Guest identity and host socket temporary directory.
        proc_ish_version = strdup("iSH (embedded in DeepSeek Agent)");
        uname_hostname_override = strdup("deepseek-agent");
        NSString *sockTmp = [NSTemporaryDirectory() stringByAppendingString:@"ishsock"];
        sock_tmp_prefix = strdup(sockTmp.UTF8String);

        // Mount the Alpine root filesystem (fakefs meta.db + data folder).
        int err = mount_root(&fakefs, rootfsData.fileSystemRepresentation);
        if (err < 0) {
            zs_set_error([NSString stringWithFormat:@"cannot mount rootfs (%d)", err]);
            return 10;
        }

        err = become_first_process();
        if (err < 0) {
            zs_set_error([NSString stringWithFormat:@"cannot create init process (%d)", err]);
            return 11;
        }

        // Fix permissions on /, create /dev nodes, and mount proc + devpts.
        generic_setattrat(AT_PWD, "/", (struct attr){.type = attr_mode, .mode = 0755}, false);
        create_some_device_nodes();
        err = do_mount(&procfs, "proc", "/proc", "", 0);
        if (err < 0) {
            zs_set_error([NSString stringWithFormat:@"cannot mount /proc (%d)", err]);
            return 12;
        }
        err = do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);
        if (err < 0) {
            zs_set_error([NSString stringWithFormat:@"cannot mount /dev/pts (%d)", err]);
            return 13;
        }

        // Share the app's Documents/workspace folder with the guest at /workspace.
        generic_mkdirat(AT_PWD, "/workspace", 0777);
        err = do_mount(&realfs, workspace.fileSystemRepresentation, "/workspace", "", 0);
        if (err < 0) {
            zs_set_error([NSString stringWithFormat:@"cannot mount workspace (%d)", err]);
            return 14;
        }
        struct fd *pwd = generic_open("/workspace", O_RDONLY_, 0);
        if (!IS_ERR(pwd)) {
            fs_chdir(current->fs, pwd);
        }

        zs_configure_dns();

        // Console for kernel / init / bridge logs.
        tty_drivers[TTY_CONSOLE_MAJOR] = &ios_console_driver;
        set_console_device(TTY_CONSOLE_MAJOR, 1);
        err = create_stdio("/dev/console", TTY_CONSOLE_MAJOR, 1);
        if (err < 0) {
            zs_set_error([NSString stringWithFormat:@"cannot open console (%d)", err]);
            return 15;
        }
        exit_hook = zs_exit_callback;
        die_handler = zs_die_callback;

        // Build argv and envp in the packed layout expected by do_execve().
        size_t argvSize = 0, envpSize = 0;
        char *argvBuf = zs_pack_strings(@[@"/bin/sh", @"-c", command], &argvSize);
        NSArray<NSString *> *envStrings = @[
            @"TERM=xterm-256color",
            @"HOME=/root",
            @"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            @"LANG=C.UTF-8",
            @"ZS_WORKSPACE=/workspace",
            @"ZS_PORT=8765",
            @"ZS_HOST=127.0.0.1",
            @"ZS_GITHUB_TOKEN_FILE=/root/.github_token",
            @"ZS_EMBEDDED_ISH=1",
            @"SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt",
        ];
        char *envpBuf = zs_pack_strings(envStrings, &envpSize);
        if (argvBuf == NULL || envpBuf == NULL) {
            free(argvBuf);
            free(envpBuf);
            zs_set_error(@"not enough memory for the Linux launcher");
            return 16;
        }

        err = do_execve("/bin/sh", 3, argvBuf, envpBuf);
        free(argvBuf);
        free(envpBuf);
        if (err < 0) {
            zs_set_error([NSString stringWithFormat:@"cannot start /bin/sh (%d)", err]);
            return 17;
        }

        zs_running = YES;
        task_start(current);
        return 0;
    }
}

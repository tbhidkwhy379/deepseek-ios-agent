// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  PythonBridge.m  -  starts Python 3 and runs bridge.py inside the app.
// -----------------------------------------------------------------------------
//  The setup follows the official "Using Python on iOS" guide and the BeeWare
//  iOS app template: an isolated Python config, UTF-8 mode, no bytecode, and
//  the module search path made by hand (stdlib, lib-dynload, app bundle).
//
//  After Python starts, a small bootstrap sets the environment for in-app mode
//  and calls bridge.main(). bridge.py then serves http://127.0.0.1:8766 and
//  runs "/py" code inside this Python (no subprocess: iOS does not allow it).
// =============================================================================
#import "PythonBridge.h"
#import <Foundation/Foundation.h>
#include <Python/Python.h>

static char zs_last_error[1024] = "";

static void zs_set_error(NSString *message) {
    const char *text = message.UTF8String;
    snprintf(zs_last_error, sizeof(zs_last_error), "%s", text ? text : "unknown error");
}

const char *zs_python_last_error(void) {
    return zs_last_error;
}

/// Adds one folder to the Python module search path.
static BOOL zs_add_path(PyConfig *config, NSString *path) {
    wchar_t *wide = Py_DecodeLocale(path.UTF8String, NULL);
    if (wide == NULL) {
        return NO;
    }
    PyStatus status = PyWideStringList_Append(&config->module_search_paths, wide);
    PyMem_RawFree(wide);
    return !PyStatus_Exception(status);
}

/// Makes a Python string literal for a path (single quotes, escaped).
static NSString *zs_py_quote(NSString *text) {
    NSString *escaped = [text stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    return [NSString stringWithFormat:@"'%@'", escaped];
}

int zs_python_start(const char *resource_path, const char *workspace_path, int port) {
    @autoreleasepool {
        zs_last_error[0] = 0;

        NSString *resources = [NSString stringWithUTF8String:resource_path];
        NSString *workspace = [NSString stringWithUTF8String:workspace_path];
        NSString *pythonHome = [resources stringByAppendingPathComponent:@"python"];
        NSString *pythonTag = @"3.15";

        setenv("LANG", "en_US.UTF-8", 1);

        PyPreConfig preconfig;
        PyConfig config;
        PyPreConfig_InitIsolatedConfig(&preconfig);
        PyConfig_InitIsolatedConfig(&config);

        preconfig.utf8_mode = 1;
        preconfig.configure_locale = 1;
        config.buffered_stdio = 0;           // show output at once
        config.write_bytecode = 0;           // the app bundle cannot be changed
        config.install_signal_handlers = 0;   // Python runs on a background thread
        config.use_system_logger = 1;
        config.module_search_paths_set = 1;

        PyStatus status = Py_PreInitialize(&preconfig);
        if (PyStatus_Exception(status)) {
            zs_set_error([NSString stringWithFormat:@"pre-init: %s", status.err_msg ? status.err_msg : "failed"]);
            PyConfig_Clear(&config);
            return 1;
        }

        // PYTHONHOME = <app>/python
        wchar_t *wide = Py_DecodeLocale(pythonHome.UTF8String, NULL);
        status = PyConfig_SetString(&config, &config.home, wide);
        PyMem_RawFree(wide);
        if (PyStatus_Exception(status)) {
            zs_set_error([NSString stringWithFormat:@"home: %s", status.err_msg ? status.err_msg : "failed"]);
            PyConfig_Clear(&config);
            return 2;
        }

        status = PyConfig_Read(&config);
        if (PyStatus_Exception(status)) {
            zs_set_error([NSString stringWithFormat:@"read config: %s", status.err_msg ? status.err_msg : "failed"]);
            PyConfig_Clear(&config);
            return 3;
        }

        // Module search path: stdlib, binary modules, app bundle (bridge.py).
        NSString *stdlib = [pythonHome stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"lib/python%@", pythonTag]];
        NSString *dynload = [stdlib stringByAppendingPathComponent:@"lib-dynload"];
        if (!zs_add_path(&config, stdlib) || !zs_add_path(&config, dynload) || !zs_add_path(&config, resources)) {
            zs_set_error(@"could not set the Python module path");
            PyConfig_Clear(&config);
            return 4;
        }

        char *argv[] = {"DeepSeekAgent", NULL};
        status = PyConfig_SetBytesArgv(&config, 1, argv);
        if (PyStatus_Exception(status)) {
            zs_set_error([NSString stringWithFormat:@"argv: %s", status.err_msg ? status.err_msg : "failed"]);
            PyConfig_Clear(&config);
            return 5;
        }

        status = Py_InitializeFromConfig(&config);
        PyConfig_Clear(&config);
        if (PyStatus_Exception(status)) {
            zs_set_error([NSString stringWithFormat:@"init: %s", status.err_msg ? status.err_msg : "failed"]);
            return 6;
        }

        // Start bridge.py in in-app mode. bridge.main() runs until it fails.
        NSString *bootstrap = [NSString stringWithFormat:
            @"import os, sys\n"
             "os.environ['ZS_EMBEDDED'] = '1'\n"
             "os.environ['ZS_HOST'] = '127.0.0.1'\n"
             "os.environ['ZS_PORT'] = '%d'\n"
             "os.environ['ZS_WORKSPACE'] = %@\n"
             "os.chdir(os.environ['ZS_WORKSPACE'])\n"
             "import bridge\n"
             "bridge.main()\n",
            port, zs_py_quote(workspace)];

        int rc = PyRun_SimpleString(bootstrap.UTF8String);
        if (rc != 0) {
            PyObject *type = NULL, *value = NULL, *traceback = NULL;
            PyErr_Fetch(&type, &value, &traceback);
            PyErr_NormalizeException(&type, &value, &traceback);
            NSString *detail = @"Python bridge stopped with an error";
            if (value != NULL) {
                PyObject *text = PyObject_Str(value);
                if (text != NULL) {
                    const char *utf8 = PyUnicode_AsUTF8(text);
                    if (utf8 != NULL) {
                        detail = [NSString stringWithUTF8String:utf8] ?: detail;
                    }
                    Py_DECREF(text);
                }
            }
            Py_XDECREF(type);
            Py_XDECREF(value);
            Py_XDECREF(traceback);
            zs_set_error(detail);
            return 7;
        }
        return 0;
    }
}

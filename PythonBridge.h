// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  PythonBridge.h  -  starts the Python bridge (bridge.py) inside the app.
// -----------------------------------------------------------------------------
//  The app has its own Python 3 (BeeWare Python-Apple-support). This starts
//  that Python and runs bridge.py in "in-app" mode. It blocks while the bridge
//  runs, so call it on a background thread.
//
//  Return value: 0 = the bridge stopped without an error; other value = error.
//  zs_python_last_error() gives a short message for an error.
// =============================================================================
#ifndef PythonBridge_h
#define PythonBridge_h

#ifdef __cplusplus
extern "C" {
#endif

/// Runs the in-app Python bridge. Blocks while the bridge runs.
int zs_python_start(const char *resource_path, const char *workspace_path, int port);

/// The last error message from zs_python_start(). Empty when there is none.
const char *zs_python_last_error(void);

#ifdef __cplusplus
}
#endif

#endif

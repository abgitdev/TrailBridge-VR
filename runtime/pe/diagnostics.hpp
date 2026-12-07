#pragma once

#include <windows.h>

namespace basalt {

inline bool diagnosticSwitchEnabled(const char* name) {
    char value[2]{};
    return GetEnvironmentVariableA(name, value, sizeof(value)) == 1 && value[0] == '1';
}

inline bool callLogEnabled() {
    static const bool enabled = diagnosticSwitchEnabled("BASALT_OPENXR_CALL_LOG");
    return enabled;
}

}

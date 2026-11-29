#ifndef RUNNER_TASKBAR_BADGE_H_
#define RUNNER_TASKBAR_BADGE_H_

#include <windows.h>

#include <cstdint>

HRESULT ApplyTaskbarBadge(HWND window, int64_t count);

#endif  // RUNNER_TASKBAR_BADGE_H_

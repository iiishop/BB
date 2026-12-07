#ifndef RUNNER_NOTIFICATION_PROBE_H_
#define RUNNER_NOTIFICATION_PROBE_H_

#include <windows.h>

#include <string>
#include <vector>

HRESULT EnsureToastProbeRegistration();
HRESULT VerifyToastProbeRegistration();
HRESULT ShowToastProbe();
bool IsToastProbeActivation(const std::vector<std::string>& arguments);

#endif  // RUNNER_NOTIFICATION_PROBE_H_

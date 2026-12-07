#ifndef RUNNER_NOTIFICATION_PROBE_H_
#define RUNNER_NOTIFICATION_PROBE_H_

#include <windows.h>

#include <string>
#include <vector>

HRESULT EnsureToastProbeRegistration();
HRESULT VerifyToastProbeRegistration();
HRESULT ShowToastProbe();
bool IsToastProbeActivation(const std::vector<std::string>& arguments);

inline constexpr ULONG_PTR kBbNotificationCopyData = 0x42424e54;
HRESULT EnsureBbToastRegistration();
HRESULT VerifyBbToastRegistration();
bool IsBbNotificationId(const std::string& id);
std::string BbToastActivation(const std::vector<std::string>& arguments);
HRESULT ShowBbToast(const std::string& id, const std::string& body, bool urgent, bool silent);
HRESULT CancelBbToast(const std::string& id);

#endif  // RUNNER_NOTIFICATION_PROBE_H_

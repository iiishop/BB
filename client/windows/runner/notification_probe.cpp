#include "notification_probe.h"

#include <propkey.h>
#include <propvarutil.h>
#include <roapi.h>
#include <shlobj.h>
#include <windows.data.xml.dom.h>
#include <windows.ui.notifications.h>
#include <wrl/client.h>
#include <wrl/wrappers/corewrappers.h>

#include <string_view>

namespace {

using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Wrappers::HStringReference;

constexpr wchar_t kAumid[] = L"ai.bb.bbClient.NotificationProbe";
constexpr wchar_t kName[] = L"BB Notification Probe";
constexpr wchar_t kProtocolKey[] = L"Software\\Classes\\bb-dea670-toast";
constexpr wchar_t kCommandKey[] =
    L"Software\\Classes\\bb-dea670-toast\\shell\\open\\command";
constexpr PROPERTYKEY kActivatorKey = {
    {0x9f4c2855, 0x9f79, 0x4b39, {0xa8, 0xd0, 0xe1, 0xd4, 0x2d, 0xe1, 0xd5, 0xf3}},
    26};
// Protocol activation uses a stub CLSID in the shortcut so the toast can
// remain in Action Center. The URI handler is registered under HKCU.
constexpr CLSID kProbeActivator = {
    0x6b4b91b1, 0xed33, 0x4d21, {0x9b, 0x67, 0x7c, 0xe9, 0x0e, 0x35, 0x8b, 0x3a}};

struct Registration {
  std::wstring executable;
  std::wstring directory;
  std::wstring shortcut;

  HRESULT Resolve() {
    wchar_t path[32768];
    const DWORD length = GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
    if (length == 0 || length >= ARRAYSIZE(path)) {
      return HRESULT_FROM_WIN32(GetLastError());
    }
    executable.assign(path, length);
    directory = executable.substr(0, executable.find_last_of(L'\\'));

    PWSTR programs = nullptr;
    const HRESULT result =
        SHGetKnownFolderPath(FOLDERID_Programs, KF_FLAG_CREATE, nullptr, &programs);
    if (SUCCEEDED(result)) {
      shortcut = std::wstring(programs) + L"\\" + kName + L".lnk";
    }
    CoTaskMemFree(programs);
    return result;
  }

  std::wstring Command() const {
    return L"\"" + executable + L"\" --bb-toast-probe-activated \"%1\"";
  }
};

bool ShortcutMatches(const Registration& registration) {
  ComPtr<IShellLinkW> link;
  ComPtr<IPersistFile> file;
  ComPtr<IPropertyStore> store;
  if (FAILED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(link.GetAddressOf()))) ||
      FAILED(link.As(&file)) || FAILED(file->Load(registration.shortcut.c_str(), STGM_READ)) ||
      FAILED(link.As(&store))) {
    return false;
  }
  wchar_t target[32768];
  if (link->GetPath(target, ARRAYSIZE(target), nullptr, SLGP_RAWPATH) != S_OK ||
      registration.executable != target) {
    return false;
  }

  PROPVARIANT value{};
  bool matches = SUCCEEDED(store->GetValue(PKEY_AppUserModel_ID, &value)) &&
                 value.vt == VT_LPWSTR && value.pwszVal &&
                 std::wstring_view(value.pwszVal) == kAumid;
  PropVariantClear(&value);
  if (!matches) return false;
  matches = SUCCEEDED(store->GetValue(kActivatorKey, &value)) &&
            value.vt == VT_CLSID && value.puuid && IsEqualGUID(*value.puuid, kProbeActivator);
  PropVariantClear(&value);
  return matches;
}

HRESULT WriteShortcut(const Registration& registration) {
  ComPtr<IShellLinkW> link;
  HRESULT result = CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                    IID_PPV_ARGS(link.GetAddressOf()));
  if (FAILED(result)) return result;
  if (FAILED(result = link->SetPath(registration.executable.c_str())) ||
      FAILED(result = link->SetWorkingDirectory(registration.directory.c_str()))) return result;

  ComPtr<IPropertyStore> store;
  if (FAILED(result = link.As(&store))) return result;
  PROPVARIANT value{};
  result = InitPropVariantFromString(kAumid, &value);
  if (SUCCEEDED(result)) result = store->SetValue(PKEY_AppUserModel_ID, value);
  PropVariantClear(&value);
  if (FAILED(result)) return result;
  result = InitPropVariantFromCLSID(kProbeActivator, &value);
  if (SUCCEEDED(result)) result = store->SetValue(kActivatorKey, value);
  PropVariantClear(&value);
  if (FAILED(result)) return result;
  if (FAILED(result = store->Commit())) return result;

  ComPtr<IPersistFile> file;
  if (FAILED(result = link.As(&file))) return result;
  const std::wstring temporary = registration.shortcut + L"." +
                                 std::to_wstring(GetCurrentProcessId()) + L".lnk";
  result = file->Save(temporary.c_str(), FALSE);
  if (SUCCEEDED(result) &&
      !MoveFileExW(temporary.c_str(), registration.shortcut.c_str(), MOVEFILE_REPLACE_EXISTING)) {
    result = HRESULT_FROM_WIN32(GetLastError());
  }
  if (FAILED(result)) DeleteFileW(temporary.c_str());
  return result;
}

bool RegistryStringMatches(PCWSTR key, PCWSTR name, const std::wstring& expected) {
  std::wstring actual(expected.size() + 1, L'\0');
  DWORD size = static_cast<DWORD>(actual.size() * sizeof(wchar_t));
  return RegGetValueW(HKEY_CURRENT_USER, key, name, RRF_RT_REG_SZ, nullptr,
                      actual.data(), &size) == ERROR_SUCCESS &&
         std::wstring_view(actual.c_str()) == expected;
}

HRESULT WriteRegistryString(PCWSTR key, PCWSTR name, const std::wstring& value) {
  if (RegistryStringMatches(key, name, value)) return S_OK;
  const LSTATUS result = RegSetKeyValueW(
      HKEY_CURRENT_USER, key, name, REG_SZ, value.c_str(),
      static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t)));
  return HRESULT_FROM_WIN32(result);
}

}  // namespace

HRESULT EnsureToastProbeRegistration() {
  Registration registration;
  HRESULT result = registration.Resolve();
  if (FAILED(result)) return result;
  if (!ShortcutMatches(registration) &&
      FAILED(result = WriteShortcut(registration))) return result;
  if (FAILED(result = WriteRegistryString(kProtocolKey, nullptr, L"URL:BB Notification Probe")) ||
      FAILED(result = WriteRegistryString(kProtocolKey, L"URL Protocol", L""))) return result;
  if (FAILED(result = WriteRegistryString(kCommandKey, nullptr, registration.Command()))) {
    return result;
  }
  return SetCurrentProcessExplicitAppUserModelID(kAumid);
}

HRESULT VerifyToastProbeRegistration() {
  Registration registration;
  const HRESULT result = registration.Resolve();
  if (FAILED(result)) return result;
  return ShortcutMatches(registration) &&
                 RegistryStringMatches(kProtocolKey, L"URL Protocol", L"") &&
                 RegistryStringMatches(kCommandKey, nullptr, registration.Command())
             ? S_OK
             : E_FAIL;
}

bool IsToastProbeActivation(const std::vector<std::string>& arguments) {
  return arguments.size() == 2 && arguments[0] == "--bb-toast-probe-activated" &&
         arguments[1] == "bb-dea670-toast:open";
}

HRESULT ShowToastProbe() {
  using namespace ABI::Windows::Data::Xml::Dom;
  using namespace ABI::Windows::UI::Notifications;
  Microsoft::WRL::Wrappers::RoInitializeWrapper winrt(RO_INIT_SINGLETHREADED);
  HRESULT result = winrt;
  if (FAILED(result)) return result;

  ComPtr<IInspectable> instance;
  ComPtr<IXmlDocument> document;
  ComPtr<IXmlDocumentIO> parser;
  result = RoActivateInstance(
      HStringReference(RuntimeClass_Windows_Data_Xml_Dom_XmlDocument).Get(),
      instance.GetAddressOf());
  if (FAILED(result)) return result;
  if (FAILED(result = instance.As(&document))) return result;
  if (FAILED(result = document.As(&parser))) return result;
  const wchar_t xml[] =
      LR"(<toast activationType="protocol" launch="bb-dea670-toast:open"><visual><binding template="ToastGeneric"><text>BB</text><text>Notification activation probe</text></binding></visual></toast>)";
  if (FAILED(result = parser->LoadXml(HStringReference(xml).Get()))) return result;

  ComPtr<IToastNotificationFactory> factory;
  ComPtr<IToastNotificationManagerStatics> manager;
  ComPtr<IToastNotification> toast;
  ComPtr<IToastNotifier> notifier;
  if (FAILED(result = RoGetActivationFactory(
          HStringReference(RuntimeClass_Windows_UI_Notifications_ToastNotification).Get(),
          IID_PPV_ARGS(factory.GetAddressOf()))) ||
      FAILED(result = factory->CreateToastNotification(document.Get(), toast.GetAddressOf())) ||
      FAILED(result = RoGetActivationFactory(
          HStringReference(RuntimeClass_Windows_UI_Notifications_ToastNotificationManager).Get(),
          IID_PPV_ARGS(manager.GetAddressOf()))) ||
      FAILED(result = manager->CreateToastNotifierWithId(
          HStringReference(kAumid).Get(), notifier.GetAddressOf()))) return result;
  return notifier->Show(toast.Get());
}

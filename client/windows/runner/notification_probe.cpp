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
#include <algorithm>
#include <cwchar>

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

constexpr wchar_t kProductAumid[] = L"ai.bb.bbClient";
constexpr wchar_t kProductProtocol[] = L"Software\\Classes\\bb-notification";
constexpr wchar_t kProductCommand[] =
    L"Software\\Classes\\bb-notification\\shell\\open\\command";
constexpr wchar_t kGroup[] = L"BB";

struct Registration {
  bool product = false;
  PCWSTR Aumid() const { return product ? kProductAumid : kAumid; }
  PCWSTR Protocol() const { return product ? kProductProtocol : kProtocolKey; }
  PCWSTR CommandKey() const { return product ? kProductCommand : kCommandKey; }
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
      shortcut = std::wstring(programs) + L"\\" + (product ? L"BB" : kName) + L".lnk";
    }
    CoTaskMemFree(programs);
    return result;
  }

  std::wstring Command() const {
    return L"\"" + executable +
        (product ? L"\" --bb-notification \"%1\"" :
                   L"\" --bb-toast-probe-activated \"%1\"");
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
                 std::wstring_view(value.pwszVal) == registration.Aumid();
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
  result = InitPropVariantFromString(registration.Aumid(), &value);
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

HRESULT EnsureRegistration(bool product) {
  Registration registration;
  registration.product = product;
  HRESULT result = registration.Resolve();
  if (FAILED(result)) return result;
  if (!ShortcutMatches(registration) &&
      FAILED(result = WriteShortcut(registration))) return result;
  if (FAILED(result = WriteRegistryString(registration.Protocol(), nullptr, L"URL:BB Notification")) ||
      FAILED(result = WriteRegistryString(registration.Protocol(), L"URL Protocol", L""))) return result;
  if (FAILED(result = WriteRegistryString(registration.CommandKey(), nullptr, registration.Command()))) {
    return result;
  }
  return SetCurrentProcessExplicitAppUserModelID(registration.Aumid());
}

using namespace ABI::Windows::Data::Xml::Dom;
using namespace ABI::Windows::UI::Notifications;
HStringReference Reference(const std::wstring& value) {
  return HStringReference(value.c_str(), static_cast<UINT32>(value.size()));
}

std::wstring ToastTag(std::string_view id) {
  // 16 character system tag, with a per-login random prefix and stable counter.
  auto suffix = id.substr(id.find_last_of('-') + 1);
  const auto length = (std::min)(suffix.size(), size_t{5});
  auto prefix = id.substr(2, 16 - length);
  return std::wstring(prefix.begin(), prefix.end()) +
      std::wstring(suffix.end() - length, suffix.end());
}

std::wstring EscapeText(const std::string& utf8) {
  const auto length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
      utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  std::wstring value(length, L'\0');
  if (length) MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
      static_cast<int>(utf8.size()), value.data(), length);
  std::wstring xml;
  for (wchar_t c : value) {
    switch (c) {
      case L'&': xml += L"&amp;"; break;
      case L'<': xml += L"&lt;"; break;
      case L'>': xml += L"&gt;"; break;
      default:
        if (c >= 32 || c == L'\n' || c == L'\r' || c == L'\t') xml += c;
    }
  }
  return xml;
}

HRESULT ShowToast(const std::wstring& xml, PCWSTR aumid,
                  const std::wstring& tag = L"", bool silent = false) {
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
  if (FAILED(result = parser->LoadXml(Reference(xml).Get()))) return result;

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
          HStringReference(aumid, static_cast<UINT32>(wcslen(aumid))).Get(),
          notifier.GetAddressOf()))) return result;
  if (!tag.empty()) {
    ComPtr<IToastNotification2> identified;
    if (FAILED(result = toast.As(&identified)) ||
        FAILED(result = identified->put_Tag(Reference(tag).Get())) ||
        FAILED(result = identified->put_Group(HStringReference(kGroup).Get())) ||
        (silent && FAILED(result = identified->put_SuppressPopup(true)))) return result;
  }
  return notifier->Show(toast.Get());
}

}  // namespace

HRESULT EnsureToastProbeRegistration() { return EnsureRegistration(false); }
HRESULT EnsureBbToastRegistration() { return EnsureRegistration(true); }

bool IsBbNotificationId(const std::string& id) {
  return id.size() > 20 && id.size() < 96 && id.find_last_of('-') != std::string::npos &&
      std::all_of(id.begin(), id.end(), [](unsigned char c) {
        return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '-' || c == '_';
      });
}

std::string BbToastActivation(const std::vector<std::string>& arguments) {
  const std::string protocol = "bb-notification:";
  if (arguments.size() != 2 || arguments[0] != "--bb-notification" ||
      arguments[1].compare(0, protocol.size(), protocol) != 0) return {};
  const auto id = arguments[1].substr(protocol.size());
  return IsBbNotificationId(id) ? id : std::string();
}

HRESULT ShowBbToast(const std::string& id, const std::string& body, bool urgent, bool silent) {
  if (!IsBbNotificationId(id)) return E_INVALIDARG;
  const std::wstring uri(id.begin(), id.end());
  return ShowToast(
      L"<toast activationType=\"protocol\" launch=\"bb-notification:" + uri +
      L"\"><visual><binding template=\"ToastGeneric\"><text>BB</text><text>" +
      EscapeText(body) + L"</text></binding></visual>" +
      (urgent || silent ? L"<audio silent=\"true\"/>" : L"") + L"</toast>",
      kProductAumid, ToastTag(id), silent);
}

HRESULT CancelBbToast(const std::string& id) {
  if (!IsBbNotificationId(id)) return E_INVALIDARG;
  Microsoft::WRL::Wrappers::RoInitializeWrapper winrt(RO_INIT_SINGLETHREADED);
  HRESULT result = winrt;
  if (FAILED(result)) return result;
  ComPtr<IToastNotificationManagerStatics2> manager;
  ComPtr<IToastNotificationHistory> history;
  if (FAILED(result = RoGetActivationFactory(
          HStringReference(RuntimeClass_Windows_UI_Notifications_ToastNotificationManager).Get(),
          IID_PPV_ARGS(manager.GetAddressOf()))) ||
      FAILED(result = manager->get_History(history.GetAddressOf()))) return result;
  return history->RemoveGroupedTagWithId(Reference(ToastTag(id)).Get(),
      HStringReference(kGroup).Get(), HStringReference(kProductAumid).Get());
}

HRESULT VerifyToastRegistration(bool product) {
  Registration registration;
  registration.product = product;
  const HRESULT result = registration.Resolve();
  if (FAILED(result)) return result;
  return ShortcutMatches(registration) &&
                 RegistryStringMatches(registration.Protocol(), L"URL Protocol", L"") &&
                 RegistryStringMatches(registration.CommandKey(), nullptr, registration.Command())
             ? S_OK
             : E_FAIL;
}

HRESULT VerifyToastProbeRegistration() { return VerifyToastRegistration(false); }
HRESULT VerifyBbToastRegistration() { return VerifyToastRegistration(true); }

bool IsToastProbeActivation(const std::vector<std::string>& arguments) {
  return arguments.size() == 2 && arguments[0] == "--bb-toast-probe-activated" &&
         arguments[1] == "bb-dea670-toast:open";
}

HRESULT ShowToastProbe() {
  return ShowToast(
      LR"(<toast activationType="protocol" launch="bb-dea670-toast:open"><visual><binding template="ToastGeneric"><text>BB</text><text>Notification activation probe</text></binding></visual></toast>)",
      kAumid);
}

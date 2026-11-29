#include "taskbar_badge.h"

#include <shobjidl.h>

#include <array>
#include <string>

namespace {

constexpr int kSize = 16;
constexpr uint32_t kBackground = 0xFF0A4F4A;
constexpr uint32_t kForeground = 0xFFFFFFFF;

// Three pixels per row keep the digits legible in a 16px taskbar overlay.
constexpr int kGlyphs[][5] = {
    {7, 5, 5, 5, 7}, {2, 6, 2, 2, 7}, {7, 1, 7, 4, 7}, {7, 1, 7, 1, 7},
    {5, 5, 7, 1, 1}, {7, 4, 7, 1, 7}, {7, 4, 7, 5, 7}, {7, 1, 1, 1, 1},
    {7, 5, 7, 5, 7}, {7, 5, 7, 1, 7}, {0, 2, 7, 2, 0},
};

HICON CreateBadgeIcon(const std::wstring& label) {
  BITMAPINFO info{};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = kSize;
  info.bmiHeader.biHeight = -kSize;
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  void* bits = nullptr;
  HBITMAP color =
      CreateDIBSection(nullptr, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
  if (!color) {
    return nullptr;
  }

  auto* pixels = static_cast<uint32_t*>(bits);
  std::array<BYTE, kSize * kSize / 8> mask_bits{};
  constexpr int kInsets[kSize] = {8, 8, 3, 2, 1, 0, 0, 0,
                                  0, 0, 0, 1, 2, 3, 8, 8};
  for (int y = 0; y < kSize; ++y) {
    for (int x = 0; x < kSize; ++x) {
      const bool transparent = x < kInsets[y] || x >= kSize - kInsets[y];
      pixels[y * kSize + x] = transparent ? 0 : kBackground;
      if (transparent) {
        mask_bits[y * (kSize / 8) + x / 8] |=
            static_cast<BYTE>(0x80 >> (x % 8));
      }
    }
  }

  const int glyph_scale = label.size() == 1 ? 2 : 1;
  const int width = (static_cast<int>(label.size()) * 4 - 1) * glyph_scale;
  int left = (kSize - width) / 2;
  for (wchar_t character : label) {
    const auto& glyph = kGlyphs[character == L'+' ? 10 : character - L'0'];
    for (int y = 0; y < 10; ++y) {
      for (int x = 0; x < 3 * glyph_scale; ++x) {
        if (glyph[y / 2] & (4 >> (x / glyph_scale))) {
          pixels[(y + 3) * kSize + left + x] = kForeground;
        }
      }
    }
    left += 4 * glyph_scale;
  }

  HICON icon = nullptr;
  HBITMAP mask = CreateBitmap(kSize, kSize, 1, 1, mask_bits.data());
  if (mask) {
    ICONINFO icon_info{};
    icon_info.fIcon = TRUE;
    icon_info.hbmMask = mask;
    icon_info.hbmColor = color;
    icon = CreateIconIndirect(&icon_info);
    DeleteObject(mask);
  }
  DeleteObject(color);
  return icon;
}

}  // namespace

HRESULT ApplyTaskbarBadge(HWND window, int64_t count) {
  ITaskbarList3* taskbar = nullptr;
  HRESULT status = CoCreateInstance(
      CLSID_TaskbarList, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&taskbar));
  if (FAILED(status)) {
    return status;
  }

  status = taskbar->HrInit();
  if (SUCCEEDED(status)) {
    if (count == 0) {
      status = taskbar->SetOverlayIcon(window, nullptr, nullptr);
    } else {
      const std::wstring total = std::to_wstring(count);
      HICON icon = CreateBadgeIcon(count > 99 ? L"99+" : total);
      if (icon) {
        const std::wstring description =
            L"\u5F85\u5904\u7406\u901A\u77E5\uFF1A" + total;
        status = taskbar->SetOverlayIcon(window, icon, description.c_str());
        // Explorer copies the icon during SetOverlayIcon.
        DestroyIcon(icon);
      } else {
        status = E_FAIL;
      }
    }
  }
  taskbar->Release();
  return status;
}

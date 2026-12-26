// Translation-unit helpers for WebView2 channel values, windows and input.
#pragma once

#include "windows_browser_host.h"

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <mutex>
#include <utility>
#include <vector>

namespace mgread_plugin_runtime {
namespace {

constexpr wchar_t kWindowClass[] = L"MgReadBrowserSessionWindow";
constexpr int kToolbarHeight = 62;
constexpr UINT_PTR kHiddenInputTimer = 1;

int64_t UnixMillis() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch()).count();
}
constexpr COLORREF kHeaderColor = RGB(255, 255, 255);
constexpr COLORREF kAddressColor = RGB(244, 247, 251);
constexpr COLORREF kBorderColor = RGB(226, 232, 240);
constexpr COLORREF kBodyColor = RGB(71, 85, 105);

std::wstring Utf8ToWide(const std::string& value) {
  if (value.empty()) return {};
  const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                        value.data(), static_cast<int>(value.size()),
                                        nullptr, 0);
  if (count <= 0) return {};
  std::wstring output(count, L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                      static_cast<int>(value.size()), output.data(), count);
  return output;
}

std::string WideToUtf8(const wchar_t* value) {
  if (value == nullptr || *value == L'\0') return {};
  const int length = static_cast<int>(wcslen(value));
  const int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value,
                                        length, nullptr, 0, nullptr, nullptr);
  if (count <= 0) return {};
  std::string output(count, '\0');
  WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value, length,
                      output.data(), count, nullptr, nullptr);
  return output;
}

const flutter::EncodableValue* Find(const flutter::EncodableMap& map,
                                    const char* key) {
  const auto found = map.find(flutter::EncodableValue(key));
  return found == map.end() ? nullptr : &found->second;
}

const std::string* FindString(const flutter::EncodableMap& map,
                              const char* key) {
  const auto* value = Find(map, key);
  return value == nullptr ? nullptr : std::get_if<std::string>(value);
}

const flutter::EncodableMap* FindMap(const flutter::EncodableMap& map,
                                    const char* key) {
  const auto* value = Find(map, key);
  return value == nullptr ? nullptr : std::get_if<flutter::EncodableMap>(value);
}

const flutter::EncodableList* FindList(const flutter::EncodableMap& map,
                                      const char* key) {
  const auto* value = Find(map, key);
  return value == nullptr ? nullptr : std::get_if<flutter::EncodableList>(value);
}

bool FindBool(const flutter::EncodableMap& map, const char* key,
              bool fallback = false) {
  const auto* value = Find(map, key);
  const auto* result = value == nullptr ? nullptr : std::get_if<bool>(value);
  return result == nullptr ? fallback : *result;
}

int64_t FindInt64(const flutter::EncodableMap& map, const char* key,
                  int64_t fallback = -1) {
  const auto* value = Find(map, key);
  if (value == nullptr) return fallback;
  if (const auto* number = std::get_if<int64_t>(value)) return *number;
  if (const auto* number = std::get_if<int32_t>(value)) return *number;
  return fallback;
}

double FindDouble(const flutter::EncodableMap& map, const char* key,
                  double fallback = -1.0) {
  const auto* value = Find(map, key);
  if (value == nullptr) return fallback;
  if (const auto* number = std::get_if<double>(value)) return *number;
  if (const auto* number = std::get_if<int64_t>(value)) {
    return static_cast<double>(*number);
  }
  if (const auto* number = std::get_if<int32_t>(value)) {
    return static_cast<double>(*number);
  }
  return fallback;
}

std::string NewSessionId() {
  GUID guid{};
  if (FAILED(CoCreateGuid(&guid))) return {};
  wchar_t value[40]{};
  if (StringFromGUID2(guid, value, 40) <= 0) return {};
  return WideToUtf8(value);
}

void SafeError(const std::shared_ptr<MethodResult>& result,
               const std::string& code) {
  result->Error(code, "The Windows browser session could not complete the operation.");
}

// Observe DOM identity only. Text and key data never enter this script.
// A single weak reference follows reflow but cannot match a replacement node.
std::string HiddenTargetScript(const flutter::EncodableMap& args) {
  const auto id = FindInt64(args, "targetId");
  const auto* action = FindString(args, "action");
  if (!action || id < 1) return {};
  const std::string prefix = "(()=>{const nonce='" + std::to_string(id) + "';";
  if (*action == "clear") {
    return prefix + "const k=Symbol.for('mgread.webview.tap');"
                    "if(globalThis[k]?.nonce===nonce)delete globalThis[k];return true})()";
  }
  if (*action == "capture") {
    const auto x = FindDouble(args, "x");
    const auto y = FindDouble(args, "y");
    if (!std::isfinite(x) || !std::isfinite(y) || x < 0 || y < 0) return {};
    return prefix + "const x=" + std::to_string(x) + ",y=" + std::to_string(y) +
        R"JS(;
        const key=Symbol.for('mgread.webview.tap');
        delete globalThis[key];
        let hit=document.elementFromPoint(x,y);
        while(hit && hit.shadowRoot) {
          const child=hit.shadowRoot.elementFromPoint(x,y);
          if(child===hit) return false;
          hit=child;
        }
        if(!hit) return false;
        let target=hit.closest('label')?.control || hit;
        while(target.isContentEditable && target.parentElement?.isContentEditable) target=target.parentElement;
        const editor=target.isContentEditable || target.tagName==='INPUT' || target.tagName==='TEXTAREA';
        if(!editor) target=target.closest('button,a[href],[tabindex]') || target;
        globalThis[key]={nonce:nonce,
          nodes:new WeakSet([target]),allowBody:!editor};
        return true;
        })())JS";
  }
  if (*action != "text" && *action != "key") return {};
  return prefix + "const text=" + (*action == "text" ? "true;" : "false;") +
      R"JS(
        const saved=globalThis[Symbol.for('mgread.webview.tap')];
        if(!saved || saved.nonce!==nonce) return false;
        let active=document.activeElement;
        while(active?.shadowRoot?.activeElement) active=active.shadowRoot.activeElement;
        if(!active || active.tagName==='IFRAME' || active.tagName==='FRAME') return false;
        if(!text && active===document.body && !active.isContentEditable) return saved.allowBody;
        if(!saved.nodes.has(active)) return false;
        const editor=active.isContentEditable || active.tagName==='INPUT' || active.tagName==='TEXTAREA';
        return !text || (editor && !active.disabled && !active.readOnly);
      })())JS";
}

// WebView input may belong to a different GUI thread. A hung target must
// not permanently block the STA's message pump or host shutdown.
bool SendInputMessage(HWND window, UINT message, WPARAM key, LPARAM data) {
  return SendMessageTimeoutW(window, message, key, data,
                             SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT, 250,
                             nullptr) != 0;
}

template <typename T>
Microsoft::WRL::ComPtr<T> Query(Microsoft::WRL::ComPtr<ICoreWebView2> webview) {
  Microsoft::WRL::ComPtr<T> result;
  if (webview != nullptr) webview.As(&result);
  return result;
}

HWND FocusedWebViewTarget(HWND input) {
  // The child that owns keyboard focus may be on a WebView2 GUI thread.
  // Never redirect focus to the browser from the address bar or another app.
  GUITHREADINFO info{};
  info.cbSize = sizeof(info);
  if (!GetGUIThreadInfo(0, &info) || info.hwndFocus == nullptr ||
      !IsWindowVisible(info.hwndFocus)) {
    return nullptr;
  }
  return info.hwndFocus == input || IsChild(input, info.hwndFocus)
             ? info.hwndFocus
             : nullptr;
}

HWND FindWebViewWindow(HWND parent) {
  for (HWND child = GetWindow(parent, GW_CHILD); child != nullptr;
       child = GetWindow(child, GW_HWNDNEXT)) {
    wchar_t class_name[128]{};
    GetClassName(child, class_name, ARRAYSIZE(class_name));
    if (wcsstr(class_name, L"Chrome_WidgetWin") != nullptr) return child;
    if (const HWND nested = FindWebViewWindow(child); nested != nullptr) {
      return nested;
    }
  }
  return nullptr;
}

}  // namespace
}  // namespace mgread_plugin_runtime

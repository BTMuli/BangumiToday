#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <charconv>
#include <cstdlib>
#include <cwchar>

#include "../playback/native_log.h"
#include "app_links/app_links_plugin_c_api.h"
#include "crash_handler.h"
#include "flutter_window.h"
#include "utils.h"

static constexpr wchar_t kMainWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

// A toast click relaunches this exe while the running instance is already
// raising the window it chose, such as a fullscreen player. Raising the main
// window here would then cover it, so only act for an instance in background.
static void ActivateInstanceWindow(HWND hwnd) {
  DWORD instance = 0;
  DWORD foreground = 0;
  GetWindowThreadProcessId(hwnd, &instance);
  // The instance may raise its own window after this process exits.
  if (instance != 0) AllowSetForegroundWindow(instance);
  if (HWND active = GetForegroundWindow()) {
    GetWindowThreadProcessId(active, &foreground);
  }
  if (instance != 0 && instance == foreground) return;

  WINDOWPLACEMENT place = {sizeof(WINDOWPLACEMENT)};
  GetWindowPlacement(hwnd, &place);
  switch (place.showCmd) {
    case SW_SHOWMAXIMIZED:
      ShowWindow(hwnd, SW_SHOWMAXIMIZED);
      break;
    case SW_SHOWMINIMIZED:
      ShowWindow(hwnd, SW_RESTORE);
      break;
    default:
      ShowWindow(hwnd, SW_NORMAL);
      break;
  }
  SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0,
               SWP_SHOWWINDOW | SWP_NOSIZE | SWP_NOMOVE);
  SetForegroundWindow(hwnd);
}

static HWND FindInstanceWindow() {
  struct Search {
    HWND found;
    wchar_t exe[MAX_PATH];
  } search = {};
  if (!GetModuleFileNameW(nullptr, search.exe, MAX_PATH)) return nullptr;
  EnumWindows(
      [](HWND hwnd, LPARAM param) -> BOOL {
        auto *search = reinterpret_cast<Search *>(param);
        wchar_t window_class[64] = {};
        GetClassNameW(hwnd, window_class, 64);
        if (_wcsicmp(window_class, kMainWindowClass) != 0) return TRUE;
        DWORD pid = 0;
        GetWindowThreadProcessId(hwnd, &pid);
        HANDLE process =
            OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        if (!process) return TRUE;
        wchar_t exe[MAX_PATH] = {};
        DWORD length = MAX_PATH;
        BOOL queried = QueryFullProcessImageNameW(process, 0, exe, &length);
        CloseHandle(process);
        if (!queried || _wcsicmp(exe, search->exe) != 0) return TRUE;
        search->found = hwnd;
        return FALSE;
      },
      reinterpret_cast<LPARAM>(&search));
  return search.found;
}

static bool ForwardAppLinkToInstance() {
  HWND hwnd = FindInstanceWindow();
  if (hwnd == nullptr || !SendAppLink(hwnd)) return false;
  ActivateInstanceWindow(hwnd);
  return true;
}

static bool ForwardAppLinkToWindow(const wchar_t *title) {
  HWND hwnd = ::FindWindow(kMainWindowClass, title);
  if (hwnd == nullptr) {
    return false;
  }
  SendAppLink(hwnd);
  ActivateInstanceWindow(hwnd);
  return true;
}

// Invoked by the old process after its graceful Dart cleanup. Wait for its
// actual exit before starting a clean instance; do not acquire app resources
// or forward a protocol URI while waiting.
static bool RunRestartHelper(int* exit_code) {
  const auto arguments = GetCommandLineArguments();
  if (arguments.empty() || arguments[0] != "--bangumi-restart-wait")
    return false;
  *exit_code = EXIT_FAILURE;
  if (arguments.size() != 2) return true;
  const auto& argument = arguments[1];
  DWORD previous_pid = 0;
  const auto parsed = std::from_chars(argument.data(),
                                      argument.data() + argument.size(),
                                      previous_pid);
  if (parsed.ec != std::errc{} ||
      parsed.ptr != argument.data() + argument.size() || !previous_pid ||
      previous_pid == GetCurrentProcessId()) {
    return true;
  }
  HANDLE previous = OpenProcess(SYNCHRONIZE, FALSE, previous_pid);
  if (previous) {
    const auto status = WaitForSingleObject(previous, 60000);
    CloseHandle(previous);
    if (status != WAIT_OBJECT_0) {
      BangumiNativeLog("Restart cancelled: previous process did not exit.", true);
      return true;
    }
  } else if (GetLastError() != ERROR_INVALID_PARAMETER) {
    // Unknown process state is not authorization to run a concurrent app.
    BangumiNativeLog("Restart cancelled: previous process unavailable.", true);
    return true;
  }

  std::wstring executable(32768, L'\0');
  const DWORD length = GetModuleFileNameW(
      nullptr, executable.data(), static_cast<DWORD>(executable.size()));
  if (!length || length >= executable.size()) {
    BangumiNativeLog("Restart failed: could not locate executable.", true);
    return true;
  }
  executable.resize(length);
  std::wstring command = L"\"" + executable + L"\"";
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  if (!CreateProcessW(executable.c_str(), command.data(), nullptr, nullptr,
                      FALSE, 0, nullptr, nullptr, &startup, &process)) {
    char message[128]{};
    _snprintf_s(message, sizeof(message), _TRUNCATE,
                "Application restart failed: CreateProcessW error=%lu",
                GetLastError());
    BangumiNativeLog(message, true);
    MessageBoxW(nullptr, L"\u65e0\u6cd5\u81ea\u52a8\u91cd\u542f\uff0c\u8bf7\u624b\u52a8\u6253\u5f00 BangumiToday\u3002",
                L"BangumiToday", MB_OK | MB_ICONWARNING);
    return true;
  }
  CloseHandle(process.hThread);
  CloseHandle(process.hProcess);
  BangumiNativeLog("Application restart launched after previous process exit.");
  *exit_code = EXIT_SUCCESS;
  return true;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  int dump_exit_code = 0;
  if (RunCrashDumpHelper(&dump_exit_code)) return dump_exit_code;
  int restart_exit_code = 0;
  if (RunRestartHelper(&restart_exit_code)) return restart_exit_code;
  // Forward the protocol URL to the running instance. Prefer exe-path matching
  // so Debug titles like BangumiToday[Dev] still receive the callback; fall
  // back to both window titles if the path comparison misses.
  if (ForwardAppLinkToInstance() ||
      ForwardAppLinkToWindow(L"BangumiToday[Dev]") ||
      ForwardAppLinkToWindow(L"BangumiToday")) {
    return EXIT_SUCCESS;
  }

  NativeDiagnosticsSession diagnostics;

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");
  // Keep the Dart UI isolate responsive while native modal dialogs are open.
  project.set_ui_thread_policy(
      flutter::UIThreadPolicy::RunOnSeparateThread);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"BangumiToday", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}

#include "updater.h"

#include <windows.h>

#include <filesystem>
#include <system_error>
#include <utility>
#include <vector>

namespace fs = std::filesystem;

namespace {

constexpr wchar_t kExecutable[] = L"xplay.exe";
constexpr wchar_t kBackup[] = L".xplay-old";

fs::path OwnFolder() {
  std::wstring buffer(32768, L'\0');
  const DWORD length = ::GetModuleFileNameW(
      nullptr, buffer.data(), static_cast<DWORD>(buffer.size()));
  buffer.resize(length);
  return fs::path(buffer).parent_path();
}

// Files stay locked for a moment after a process exits, longer when a virus
// scanner is looking at them.
bool MoveWithPatience(const fs::path& from, const fs::path& to) {
  for (int attempt = 0; attempt < 40; ++attempt) {
    std::error_code error;
    fs::rename(from, to, error);
    if (!error) return true;
    ::Sleep(250);
  }
  return false;
}

void Start(const fs::path& folder) {
  const fs::path exe = folder / kExecutable;
  std::wstring command = L"\"" + exe.wstring() + L"\"";
  STARTUPINFOW startup = {};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process = {};
  if (::CreateProcessW(exe.c_str(), command.data(), nullptr, nullptr, FALSE, 0,
                       nullptr, folder.c_str(), &startup, &process)) {
    ::CloseHandle(process.hThread);
    ::CloseHandle(process.hProcess);
  }
}

// Swaps every top-level entry of |source| into |target|. Anything in |target|
// that the new version does not have is left where it is.
bool Replace(const fs::path& source, const fs::path& target,
             const fs::path& backup) {
  std::vector<fs::path> names;
  std::error_code error;
  for (fs::directory_iterator it(source, error), end; !error && it != end;
       it.increment(error)) {
    names.push_back(it->path().filename());
  }
  if (error || names.empty()) return false;

  std::vector<fs::path> moved;
  bool ok = true;
  for (const fs::path& name : names) {
    if (fs::exists(target / name, error)) {
      if (!MoveWithPatience(target / name, backup / name)) {
        ok = false;
        break;
      }
      moved.push_back(name);
    }
    fs::copy(source / name, target / name, fs::copy_options::recursive, error);
    if (error) {
      // Half a copy with nothing to put back would otherwise stay.
      std::error_code ignored;
      fs::remove_all(target / name, ignored);
      ok = false;
      break;
    }
  }
  if (ok) return true;

  for (const fs::path& name : moved) {
    fs::remove_all(target / name, error);
    MoveWithPatience(backup / name, target / name);
  }
  return false;
}

}  // namespace

int ApplyUpdate(const std::wstring& target_folder, unsigned long pid) {
  const fs::path target(target_folder);
  const fs::path source = OwnFolder();
  std::error_code error;
  // Only ever over an existing XPlay, and never over itself.
  if (!fs::exists(target / kExecutable, error) ||
      fs::equivalent(source, target, error)) {
    return EXIT_FAILURE;
  }

  HANDLE old = ::OpenProcess(SYNCHRONIZE, FALSE, pid);
  if (old != nullptr) {
    const DWORD waited = ::WaitForSingleObject(old, 30000);
    ::CloseHandle(old);
    // Still running: leave it alone.
    if (waited != WAIT_OBJECT_0) return EXIT_FAILURE;
  }

  const fs::path backup = target / kBackup;
  fs::remove_all(backup, error);
  fs::create_directory(backup, error);
  if (error) {
    Start(target);
    return EXIT_FAILURE;
  }
  const bool ok = Replace(source, target, backup);
  // Kept if the old files could not all be put back: it is where they are.
  if (ok || fs::is_empty(backup, error)) fs::remove_all(backup, error);
  Start(target);
  return ok ? EXIT_SUCCESS : EXIT_FAILURE;
}

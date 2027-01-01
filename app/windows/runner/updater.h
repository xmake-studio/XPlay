#ifndef RUNNER_UPDATER_H_
#define RUNNER_UPDATER_H_

#include <string>

// Puts this copy of XPlay in the place of the one in |target|, once the process
// |pid| has exited, and starts it from there.
//
// Run by the new version out of the folder it was unpacked into; see
// lib/update/app_updater.dart. Every old file is moved aside first and moved
// back if anything goes wrong, so the user is left with a program that starts
// either way. Returns the exit code.
int ApplyUpdate(const std::wstring& target, unsigned long pid);

#endif  // RUNNER_UPDATER_H_

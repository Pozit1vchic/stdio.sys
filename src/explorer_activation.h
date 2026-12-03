#pragma once
#include <windows.h>

/* The caller owns a local state directory and restores Shell before releasing the marker. */
DWORD explorer_activation_begin(PCWSTR directory, HANDLE *marker);
DWORD explorer_activation_end(HANDLE *marker);

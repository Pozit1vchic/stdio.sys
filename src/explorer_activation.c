#include "explorer_activation.h"
#include <wchar.h>

static BOOL state_path(PWSTR path, PCWSTR directory, PCWSTR name)
{
    if (wcslen(directory) + wcslen(name) + 2 > MAX_PATH)
        return FALSE;
    return swprintf_s(path, MAX_PATH, L"%ls\\%ls", directory, name) > 0;
}

static DWORD check_markers(PCWSTR directory)
{
    WCHAR path[MAX_PATH];
    WIN32_FIND_DATAW entry;
    HANDLE scan;
    DWORD error;

    if (!state_path(path, directory, L"active-*.guard"))
        return ERROR_FILENAME_EXCED_RANGE;
    scan = FindFirstFileW(path, &entry);
    if (scan == INVALID_HANDLE_VALUE) {
        error = GetLastError();
        return error == ERROR_FILE_NOT_FOUND ? ERROR_SUCCESS : error;
    }

    do {
        HANDLE existing;
        if (entry.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) {
            error = ERROR_INVALID_DATA;
            break;
        }
        if (!state_path(path, directory, entry.cFileName)) {
            error = ERROR_FILENAME_EXCED_RANGE;
            break;
        }
        existing = CreateFileW(path, GENERIC_READ, 0, NULL, OPEN_EXISTING,
                               FILE_FLAG_OPEN_REPARSE_POINT, NULL);
        if (existing != INVALID_HANDLE_VALUE) {
            CloseHandle(existing);
            error = ERROR_OPERATION_ABORTED;
            break;
        }
        error = GetLastError();
        if (error != ERROR_SHARING_VIOLATION && error != ERROR_FILE_NOT_FOUND)
            break;
        error = ERROR_SUCCESS;
    } while (FindNextFileW(scan, &entry));
    if (!error) {
        error = GetLastError();
        if (error == ERROR_NO_MORE_FILES)
            error = ERROR_SUCCESS;
    }
    FindClose(scan);
    return error;
}

DWORD explorer_activation_begin(PCWSTR directory, HANDLE *marker)
{
    WCHAR path[MAX_PATH], name[32];
    DWORD attributes = GetFileAttributesW(directory), error;
    HANDLE gate;

    if (*marker)
        return ERROR_ALREADY_EXISTS;
    if (attributes == INVALID_FILE_ATTRIBUTES)
        return GetLastError();
    if (!(attributes & FILE_ATTRIBUTE_DIRECTORY) || (attributes & FILE_ATTRIBUTE_REPARSE_POINT))
        return ERROR_INVALID_NAME;
    if (!state_path(path, directory, L"activation.lock"))
        return ERROR_FILENAME_EXCED_RANGE;
    gate = CreateFileW(path, GENERIC_WRITE | DELETE, 0, NULL, CREATE_NEW,
                       FILE_FLAG_DELETE_ON_CLOSE | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (gate == INVALID_HANDLE_VALUE)
        return GetLastError();

    error = check_markers(directory);
    if (!error) {
        swprintf_s(name, ARRAYSIZE(name), L"active-%lu.guard", GetCurrentProcessId());
        if (!state_path(path, directory, name)) {
            error = ERROR_FILENAME_EXCED_RANGE;
        } else {
            HANDLE active = CreateFileW(path, GENERIC_READ | GENERIC_WRITE | DELETE, 0, NULL, CREATE_NEW,
                                        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_WRITE_THROUGH, NULL);
            if (active == INVALID_HANDLE_VALUE) {
                error = GetLastError();
            } else if (!FlushFileBuffers(active)) {
                error = GetLastError();
                CloseHandle(active);
            } else {
                *marker = active;
            }
        }
    }
    CloseHandle(gate);
    return error;
}

DWORD explorer_activation_end(HANDLE *marker)
{
    FILE_DISPOSITION_INFO disposition = { TRUE };
    if (!*marker)
        return ERROR_SUCCESS;
    if (!SetFileInformationByHandle(*marker, FileDispositionInfo, &disposition, sizeof(disposition)))
        return GetLastError();
    CloseHandle(*marker);
    *marker = NULL;
    return ERROR_SUCCESS;
}

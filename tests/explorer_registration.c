#include <windows.h>
#include <objbase.h>
#include <stdio.h>
#include <wchar.h>

typedef HRESULT (WINAPI *REGISTRATION_ENTRY)(void);

static const wchar_t size_server[] =
    L"Software\\Classes\\CLSID\\{F64C0D11-F4C2-4358-8085-931059E284F6}\\InprocServer32";
static const wchar_t delete_server[] =
    L"Software\\Classes\\CLSID\\{05305729-BFAD-4019-A851-DB75544E6BC0}\\InprocServer32";
static const wchar_t size_verb[] = L"Software\\Classes\\Directory\\shell\\stdio.sys.size";
static const wchar_t delete_verb[] = L"Software\\Classes\\Directory\\shell\\stdio.sys.delete";

static BOOL string_is(PCWSTR path, PCWSTR name, PCWSTR expected)
{
    wchar_t value[MAX_PATH];
    DWORD bytes = sizeof(value);
    return RegGetValueW(HKEY_CURRENT_USER, path, name, RRF_RT_REG_SZ, NULL, value, &bytes) == ERROR_SUCCESS &&
           CompareStringOrdinal(value, -1, expected, -1, TRUE) == CSTR_EQUAL;
}

static BOOL set_string(PCWSTR path, PCWSTR name, PCWSTR value)
{
    return RegSetKeyValueW(HKEY_CURRENT_USER, path, name, REG_SZ, value,
                           (DWORD)((wcslen(value) + 1) * sizeof(*value))) == ERROR_SUCCESS;
}

static BOOL is_missing(PCWSTR path, PCWSTR name)
{
    DWORD bytes = 0;
    LSTATUS result = RegGetValueW(HKEY_CURRENT_USER, path, name, RRF_RT_REG_SZ, NULL, NULL, &bytes);
    return result == ERROR_FILE_NOT_FOUND || result == ERROR_PATH_NOT_FOUND;
}

int wmain(int argc, wchar_t **argv)
{
    GUID id;
    wchar_t suffix[40], hive[100], first[MAX_PATH], second[MAX_PATH];
    HMODULE a = NULL, b = NULL;
    HKEY fixture = NULL;
    DWORD disposition = 0;
    BOOL redirected = FALSE, copied = FALSE, ok = FALSE;
    if (argc != 2 || FAILED(CoCreateGuid(&id)) ||
        !StringFromGUID2(&id, suffix, ARRAYSIZE(suffix)) ||
        swprintf_s(hive, ARRAYSIZE(hive), L"Software\\stdio-reg-test-%ls", suffix) < 0 ||
        swprintf_s(second, ARRAYSIZE(second), L".\\stdio-reg-test-%ls.dll", suffix) < 0)
        return 2;
    DWORD length = GetFullPathNameW(argv[1], ARRAYSIZE(first), first, NULL);
    if (!length || length >= ARRAYSIZE(first))
        return 2;
    if (!CopyFileW(first, second, TRUE))
        goto done;
    copied = TRUE;
    a = LoadLibraryW(first);
    b = LoadLibraryW(second);
    if (!a || !b || a == b)
        goto done;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, hive, 0, NULL, 0, KEY_ALL_ACCESS, NULL, &fixture, &disposition) ||
        disposition != REG_CREATED_NEW_KEY)
        goto done;
    if (RegOverridePredefKey(HKEY_CURRENT_USER, fixture))
        goto done;
    redirected = TRUE;
    REGISTRATION_ENTRY register_a = (REGISTRATION_ENTRY)GetProcAddress(a, "DllRegisterServer");
    REGISTRATION_ENTRY register_b = (REGISTRATION_ENTRY)GetProcAddress(b, "DllRegisterServer");
    REGISTRATION_ENTRY unregister_a = (REGISTRATION_ENTRY)GetProcAddress(a, "DllUnregisterServer");
    REGISTRATION_ENTRY unregister_b = (REGISTRATION_ENTRY)GetProcAddress(b, "DllUnregisterServer");
    HRESULT conflict = HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS);
    if (!register_a || !register_b || !unregister_a || !unregister_b)
        goto done;
    if (!set_string(delete_verb, L"ExplorerCommandHandler", L"foreign") ||
        register_a() != conflict || !is_missing(size_server, NULL) ||
        !string_is(delete_verb, L"ExplorerCommandHandler", L"foreign") ||
        RegDeleteKeyW(HKEY_CURRENT_USER, delete_verb))
        goto done;
    if (register_a() != S_OK || register_a() != S_OK ||
        register_b() != conflict || unregister_b() != conflict ||
        !string_is(size_server, NULL, first) || !string_is(delete_server, NULL, first) ||
        !string_is(size_verb, L"ExplorerCommandHandler", L"{F64C0D11-F4C2-4358-8085-931059E284F6}") ||
        !string_is(delete_verb, L"ExplorerCommandHandler", L"{05305729-BFAD-4019-A851-DB75544E6BC0}"))
        goto done;
    if (!set_string(size_server, L"TestUserValue", L"keep server") ||
        !set_string(delete_verb, L"TestUserValue", L"keep verb") ||
        unregister_a() != S_OK || unregister_a() != S_OK ||
        !is_missing(size_server, NULL) || !is_missing(delete_server, NULL) ||
        !is_missing(size_verb, L"ExplorerCommandHandler") || !is_missing(delete_verb, L"ExplorerCommandHandler") ||
        !string_is(size_server, L"TestUserValue", L"keep server") ||
        !string_is(delete_verb, L"TestUserValue", L"keep verb"))
        goto done;
    ok = TRUE;
done:
    if (redirected && RegOverridePredefKey(HKEY_CURRENT_USER, NULL))
        ok = FALSE;
    else if (fixture && disposition == REG_CREATED_NEW_KEY)
        RegDeleteTreeW(HKEY_CURRENT_USER, hive);
    if (fixture)
        RegCloseKey(fixture);
    if (b)
        FreeLibrary(b);
    if (a)
        FreeLibrary(a);
    if (copied)
        DeleteFileW(second);
    if (!ok)
        fputws(L"Explorer registration ownership test failed.\n", stderr);
    return ok ? 0 : 1;
}

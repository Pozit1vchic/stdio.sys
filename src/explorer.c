#define COBJMACROS
#include <windows.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <stdlib.h>
#include <wchar.h>

static const CLSID size_clsid = {0xf64c0d11, 0xf4c2, 0x4358, {0x80,0x85,0x93,0x10,0x59,0xe2,0x84,0xf6}};
static const CLSID delete_clsid = {0x05305729, 0xbfad, 0x4019, {0xa8,0x51,0xdb,0x75,0x54,0x4e,0x6b,0xc0}};
static HINSTANCE module;
static volatile LONG objects;

typedef struct {
    IExplorerCommand iface;
    LONG references;
    BOOL remove;
} COMMAND;

typedef struct {
    IClassFactory iface;
    LONG references;
    BOOL remove;
} FACTORY;

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    UNREFERENCED_PARAMETER(reserved);
    if (reason == DLL_PROCESS_ATTACH)
        module = instance;
    return TRUE;
}

static const wchar_t *title(BOOL remove)
{
    return remove ? L"Delete permanently (stdio.sys)" : L"Folder size (stdio.sys)";
}

static HRESULT WINAPI command_query(IExplorerCommand *self, REFIID iid, void **out)
{
    *out = NULL;
    if (!IsEqualIID(iid, &IID_IUnknown) && !IsEqualIID(iid, &IID_IExplorerCommand))
        return E_NOINTERFACE;
    *out = self;
    IExplorerCommand_AddRef(self);
    return S_OK;
}

static ULONG WINAPI command_add(IExplorerCommand *self)
{
    return (ULONG)InterlockedIncrement(&((COMMAND *)self)->references);
}

static ULONG WINAPI command_release(IExplorerCommand *self)
{
    LONG count = InterlockedDecrement(&((COMMAND *)self)->references);
    if (!count) {
        free(self);
        InterlockedDecrement(&objects);
    }
    return (ULONG)count;
}

static HRESULT WINAPI command_title(IExplorerCommand *self, IShellItemArray *items, LPWSTR *out)
{
    UNREFERENCED_PARAMETER(items);
    return SHStrDupW(title(((COMMAND *)self)->remove), out);
}

static HRESULT WINAPI command_no_string(IExplorerCommand *self, IShellItemArray *items, LPWSTR *out)
{
    UNREFERENCED_PARAMETER(self);
    UNREFERENCED_PARAMETER(items);
    *out = NULL;
    return E_NOTIMPL;
}

static HRESULT WINAPI command_name(IExplorerCommand *self, GUID *out)
{
    *out = ((COMMAND *)self)->remove ? delete_clsid : size_clsid;
    return S_OK;
}

static HRESULT WINAPI command_state(IExplorerCommand *self, IShellItemArray *items,
                                   BOOL slow, EXPCMDSTATE *out)
{
    DWORD count = 0;
    UNREFERENCED_PARAMETER(self);
    UNREFERENCED_PARAMETER(slow);
    *out = items && SUCCEEDED(IShellItemArray_GetCount(items, &count)) && count == 1 ?
           ECS_ENABLED : ECS_HIDDEN;
    return S_OK;
}

static HRESULT WINAPI command_invoke(IExplorerCommand *self, IShellItemArray *items, IBindCtx *binding)
{
    IShellItem *item;
    wchar_t *path = NULL, *executable, *line, *base;
    DWORD length, count;
    HRESULT hr;
    STARTUPINFOW startup = { sizeof(startup) };
    PROCESS_INFORMATION child;
    UNREFERENCED_PARAMETER(binding);

    if (!items || FAILED(IShellItemArray_GetCount(items, &count)) || count != 1)
        return E_INVALIDARG;
    hr = IShellItemArray_GetItemAt(items, 0, &item);
    if (FAILED(hr))
        return hr;
    hr = IShellItem_GetDisplayName(item, SIGDN_FILESYSPATH, &path);
    IShellItem_Release(item);
    if (FAILED(hr))
        return hr;
    executable = malloc(32768 * sizeof(*executable));
    line = malloc(32768 * sizeof(*line));
    if (!executable || !line) {
        hr = E_OUTOFMEMORY;
    } else {
        length = GetModuleFileNameW(module, executable, 32768);
        base = length && length < 32768 ? wcsrchr(executable, L'\\') : NULL;
        if (!base || (base - executable) > 32756 || wcschr(path, L'"') ||
            wcslen(path) < 4 || path[wcslen(path) - 1] == L'\\') {
            hr = E_INVALIDARG;
        } else {
            wcscpy_s(base + 1, 32768 - (size_t)(base + 1 - executable), L"stdio.exe");
            if (_snwprintf_s(line, 32768, _TRUNCATE, L"\"%ls\" %ls \"%ls\"", executable,
                             ((COMMAND *)self)->remove ? L"delete" : L"size", path) < 0) {
                hr = HRESULT_FROM_WIN32(ERROR_FILENAME_EXCED_RANGE);
            } else if (!CreateProcessW(executable, line, NULL, NULL, FALSE, 0, NULL, NULL,
                                       &startup, &child)) {
                hr = HRESULT_FROM_WIN32(GetLastError());
            } else {
                CloseHandle(child.hThread);
                CloseHandle(child.hProcess);
            }
        }
    }
    free(executable);
    free(line);
    CoTaskMemFree(path);
    return hr;
}

static HRESULT WINAPI command_flags(IExplorerCommand *self, EXPCMDFLAGS *out)
{
    UNREFERENCED_PARAMETER(self);
    *out = ECF_DEFAULT;
    return S_OK;
}

static HRESULT WINAPI command_enum(IExplorerCommand *self, IEnumExplorerCommand **out)
{
    UNREFERENCED_PARAMETER(self);
    *out = NULL;
    return E_NOTIMPL;
}

static IExplorerCommandVtbl command_vtable = {
    command_query, command_add, command_release, command_title, command_no_string,
    command_no_string, command_name, command_state, command_invoke, command_flags, command_enum
};

static HRESULT WINAPI factory_query(IClassFactory *self, REFIID iid, void **out)
{
    *out = NULL;
    if (!IsEqualIID(iid, &IID_IUnknown) && !IsEqualIID(iid, &IID_IClassFactory))
        return E_NOINTERFACE;
    *out = self;
    IClassFactory_AddRef(self);
    return S_OK;
}

static ULONG WINAPI factory_add(IClassFactory *self)
{
    return (ULONG)InterlockedIncrement(&((FACTORY *)self)->references);
}

static ULONG WINAPI factory_release(IClassFactory *self)
{
    LONG count = InterlockedDecrement(&((FACTORY *)self)->references);
    if (!count) {
        free(self);
        InterlockedDecrement(&objects);
    }
    return (ULONG)count;
}

static HRESULT WINAPI factory_create(IClassFactory *self, IUnknown *outer, REFIID iid, void **out)
{
    COMMAND *command;
    HRESULT hr;
    *out = NULL;
    if (outer)
        return CLASS_E_NOAGGREGATION;
    command = malloc(sizeof(*command));
    if (!command)
        return E_OUTOFMEMORY;
    *command = (COMMAND){ { &command_vtable }, 1, ((FACTORY *)self)->remove };
    InterlockedIncrement(&objects);
    hr = command_query(&command->iface, iid, out);
    command_release(&command->iface);
    return hr;
}

static HRESULT WINAPI factory_lock(IClassFactory *self, BOOL lock)
{
    UNREFERENCED_PARAMETER(self);
    if (lock)
        InterlockedIncrement(&objects);
    else
        InterlockedDecrement(&objects);
    return S_OK;
}

static IClassFactoryVtbl factory_vtable = {
    factory_query, factory_add, factory_release, factory_create, factory_lock
};

HRESULT WINAPI DllGetClassObject(REFCLSID clsid, REFIID iid, void **out)
{
    FACTORY *factory;
    HRESULT hr;
    BOOL remove = IsEqualCLSID(clsid, &delete_clsid);
    *out = NULL;
    if (!remove && !IsEqualCLSID(clsid, &size_clsid))
        return CLASS_E_CLASSNOTAVAILABLE;
    factory = malloc(sizeof(*factory));
    if (!factory)
        return E_OUTOFMEMORY;
    *factory = (FACTORY){ { &factory_vtable }, 1, remove };
    InterlockedIncrement(&objects);
    hr = factory_query(&factory->iface, iid, out);
    factory_release(&factory->iface);
    return hr;
}

HRESULT WINAPI DllCanUnloadNow(void)
{
    return InterlockedCompareExchange(&objects, 0, 0) ? S_FALSE : S_OK;
}

typedef struct {
    wchar_t id[40], clsid[128], server[160], verb[128];
    PCWSTR label;
    BOOL has_server, has_verb, added_class, added_verb;
} COMMAND_REGISTRATION;

static void command_keys(COMMAND_REGISTRATION *command, BOOL remove)
{
    StringFromGUID2(remove ? &delete_clsid : &size_clsid, command->id, ARRAYSIZE(command->id));
    swprintf_s(command->clsid, ARRAYSIZE(command->clsid), L"Software\\Classes\\CLSID\\%ls", command->id);
    swprintf_s(command->server, ARRAYSIZE(command->server), L"%ls\\InprocServer32", command->clsid);
    swprintf_s(command->verb, ARRAYSIZE(command->verb), L"Software\\Classes\\Directory\\shell\\stdio.sys.%ls",
               remove ? L"delete" : L"size");
    command->label = title(remove);
}

static BOOL missing_key(LSTATUS status)
{
    return status == ERROR_FILE_NOT_FOUND || status == ERROR_PATH_NOT_FOUND;
}

static BOOL matches_string(HKEY key, PCWSTR subkey, PCWSTR name, PCWSTR expected)
{
    wchar_t value[32768];
    DWORD bytes = (DWORD)((wcslen(expected) + 1) * sizeof(*value));
    return RegGetValueW(key, subkey, name, RRF_RT_REG_SZ, NULL, value, &bytes) == ERROR_SUCCESS &&
           CompareStringOrdinal(value, -1, expected, -1, TRUE) == CSTR_EQUAL;
}

static LSTATUS inspect_command(COMMAND_REGISTRATION *command, PCWSTR path, BOOL install)
{
    HKEY key;
    DWORD bytes = 0;
    LSTATUS status = RegOpenKeyExW(HKEY_CURRENT_USER, command->clsid, 0, KEY_QUERY_VALUE, &key);
    if (!status) {
        RegCloseKey(key);
        status = RegGetValueW(HKEY_CURRENT_USER, command->server, NULL, RRF_RT_ANY, NULL, NULL, &bytes);
        if (status && !missing_key(status))
            return status;
        if (!status && matches_string(HKEY_CURRENT_USER, command->server, NULL, path))
            command->has_server = TRUE;
        else if (!missing_key(status) || install)
            return ERROR_ALREADY_EXISTS;
    } else if (!missing_key(status)) {
        return status;
    }
    status = RegOpenKeyExW(HKEY_CURRENT_USER, command->verb, 0, KEY_QUERY_VALUE, &key);
    if (!status) {
        status = RegGetValueW(key, NULL, L"ExplorerCommandHandler", RRF_RT_ANY, NULL, NULL, &bytes);
        BOOL owned = command->has_server && matches_string(key, NULL, L"ExplorerCommandHandler", command->id);
        RegCloseKey(key);
        if (status && !missing_key(status))
            return status;
        if (owned)
            command->has_verb = TRUE;
        else if (!missing_key(status) || install)
            return ERROR_ALREADY_EXISTS;
    } else if (!missing_key(status)) {
        return status;
    }
    return ERROR_SUCCESS;
}

static LSTATUS create_key(PCWSTR path, BOOL *added)
{
    HKEY key;
    DWORD disposition;
    LSTATUS status = RegCreateKeyExW(HKEY_CURRENT_USER, path, 0, NULL, 0, KEY_SET_VALUE, NULL,
                                   &key, &disposition);
    if (status)
        return status;
    RegCloseKey(key);
    *added = disposition == REG_CREATED_NEW_KEY;
    return *added ? ERROR_SUCCESS : ERROR_ALREADY_EXISTS;
}

static LSTATUS set_string(PCWSTR key, PCWSTR name, PCWSTR data)
{
    return RegSetKeyValueW(HKEY_CURRENT_USER, key, name, REG_SZ, data,
                           (DWORD)((wcslen(data) + 1) * sizeof(*data)));
}

static LSTATUS register_command(COMMAND_REGISTRATION *command, PCWSTR path)
{
    LSTATUS status = ERROR_SUCCESS;
    if (!command->has_server) {
        status = create_key(command->clsid, &command->added_class);
        if (!status)
            status = set_string(command->server, NULL, path);
        if (!status)
            status = set_string(command->server, L"ThreadingModel", L"Apartment");
    }
    if (!status && !command->has_verb) {
        status = create_key(command->verb, &command->added_verb);
        if (!status)
            status = set_string(command->verb, L"MUIVerb", command->label);
        if (!status)
            status = set_string(command->verb, L"ExplorerCommandHandler", command->id);
    }
    return status;
}

static LSTATUS remove_values(PCWSTR path, PCWSTR first_name, PCWSTR first_value,
                            PCWSTR second_name, PCWSTR second_value)
{
    HKEY key;
    DWORD subkeys, values;
    LSTATUS status = RegOpenKeyExW(HKEY_CURRENT_USER, path, 0, KEY_QUERY_VALUE | KEY_SET_VALUE, &key);
    BOOL empty = FALSE;
    if (status)
        return missing_key(status) ? ERROR_SUCCESS : status;
    if (first_value && matches_string(key, NULL, first_name, first_value))
        status = RegDeleteValueW(key, first_name);
    if (!status && second_value && matches_string(key, NULL, second_name, second_value))
        status = RegDeleteValueW(key, second_name);
    if (!status) {
        status = RegQueryInfoKeyW(key, NULL, NULL, NULL, &subkeys, NULL, NULL, &values, NULL, NULL, NULL, NULL);
        empty = !status && !subkeys && !values;
    }
    RegCloseKey(key);
    if (empty)
        status = RegDeleteKeyW(HKEY_CURRENT_USER, path);
    return missing_key(status) ? ERROR_SUCCESS : status;
}

static LSTATUS unregister_command(const COMMAND_REGISTRATION *command, PCWSTR path, BOOL rollback)
{
    LSTATUS status = ERROR_SUCCESS;
    if (rollback ? command->added_verb : command->has_verb)
        status = remove_values(command->verb, L"ExplorerCommandHandler", command->id, L"MUIVerb", command->label);
    if (!status && (rollback ? command->added_class : command->has_server)) {
        status = remove_values(command->server, L"ThreadingModel", L"Apartment", NULL, path);
        if (!status)
            status = remove_values(command->clsid, NULL, NULL, NULL, NULL);
    }
    return status;
}

static HRESULT configure_registration_locked(BOOL install)
{
    wchar_t path[32768];
    DWORD length = GetModuleFileNameW(module, path, ARRAYSIZE(path));
    COMMAND_REGISTRATION commands[2] = {0};
    LSTATUS status = ERROR_SUCCESS;
    if (!length || length >= ARRAYSIZE(path))
        return HRESULT_FROM_WIN32(length ? ERROR_FILENAME_EXCED_RANGE : GetLastError());
    for (size_t i = 0; i < ARRAYSIZE(commands); ++i) {
        command_keys(&commands[i], i != 0);
        status = inspect_command(&commands[i], path, install);
        if (status)
            return HRESULT_FROM_WIN32(status);
    }
    for (size_t i = 0; i < ARRAYSIZE(commands) && !status; ++i)
        status = install ? register_command(&commands[i], path) : unregister_command(&commands[i], path, FALSE);
    if (install && status) {
        for (size_t i = 0; i < ARRAYSIZE(commands); ++i)
            unregister_command(&commands[i], path, TRUE);
    }
    SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, NULL, NULL);
    return HRESULT_FROM_WIN32(status);
}

static HRESULT configure_registration(BOOL install)
{
    HANDLE mutex = CreateMutexExW(NULL, L"Global\\Pozit1vchic.stdio.registration", 0,
                                 SYNCHRONIZE | MUTEX_MODIFY_STATE);
    if (!mutex)
        return HRESULT_FROM_WIN32(GetLastError());
    DWORD wait = WaitForSingleObject(mutex, 5000);
    HRESULT hr;
    if (wait == WAIT_OBJECT_0 || wait == WAIT_ABANDONED) {
        hr = configure_registration_locked(install);
        ReleaseMutex(mutex);
    } else {
        hr = HRESULT_FROM_WIN32(wait == WAIT_TIMEOUT ? ERROR_BUSY : GetLastError());
    }
    CloseHandle(mutex);
    return hr;
}

HRESULT WINAPI DllRegisterServer(void)
{
    return configure_registration(TRUE);
}

HRESULT WINAPI DllUnregisterServer(void)
{
    return configure_registration(FALSE);
}

#define COBJMACROS
#include "folder_streams.h"
#include "folder_walk_lab.h"
#include "exact_name_query.h"
#include "engine.h"
#include "io_budget.h"
#include "directory_search.h"
#include "explorer_activation.h"
#include <shlobj.h>
#include <bcrypt.h>
#include <commctrl.h>
#include <dbt.h>
#include <stdint.h>
#include <string.h>
#include <wchar.h>

/* shell32.dll 10.0.28000.1643, x64. Private ABI verified for this image only. */
enum { CALL_RVA = 0x35BF7, STREAM_RVA = 0x1E0BCC, WALK_CALL_RVA = 0x34D816, WALK_RVA = 0x44AE38 };
typedef struct {
    ULONGLONG *total;
    DWORD *minimum;
    HRESULT *status;
} SHELL_STREAM_VISITOR;
typedef HRESULT (*SHELL_STREAMS)(PCWSTR, SHELL_STREAM_VISITOR *);

static SHELL_STREAMS original;
static HRESULT (*original_walk)(void *, PCWSTR);
static volatile LONG hits;
static volatile LONG walk_fallbacks;
static volatile LONG walk_cancelled;
enum { WALK_BUDGET_OFF, WALK_BUDGET_STRICT, WALK_BUDGET_ADAPTIVE };
static volatile LONG walk_yields, budgeted_walk, walk_device_limit;
static DWORD budget_control_thread;
static volatile LONG64 walk_started;
static volatile LONG64 walk_finished;
static volatile LONG requests;
static volatile LONG pause_claimed;
static volatile LONG passthrough;
static HANDLE resume_first;
static HANDLE size_worker;
static BOOL explorer_host;
static BOOL pause_after_progress;

static void pause_walk_entry(void)
{
    if (InterlockedExchange(&pause_claimed, 1) == 0) {
        InterlockedIncrement(&requests);
        WaitForSingleObject(resume_first, 10000);
    }
}

typedef struct {
    BYTE *state;
    FOLDER_WALK_TOTALS baseline;
    ULONGLONG next_update;
} WALK_PROGRESS;

static DWORD publish_walk(WALK_PROGRESS *progress, const FOLDER_WALK_TOTALS *totals)
{
    BYTE *state = progress->state;
    const FOLDER_WALK_TOTALS *base = &progress->baseline;
    if (!ReadAcquire((volatile LONG *)(state + 0x08)))
        return ERROR_CANCELLED;
    if (totals->files > MAXDWORD - base->files || totals->folders > MAXDWORD - base->folders ||
        totals->bytes > MAXULONGLONG - base->bytes || totals->allocated > MAXULONGLONG - base->allocated)
        return ERROR_ARITHMETIC_OVERFLOW;
    *(ULONGLONG *)(state + 0x10) = base->bytes + totals->bytes;
    *(ULONGLONG *)(state + 0x18) = base->allocated + totals->allocated;
    *(DWORD *)(state + 0x20) = (DWORD)(base->files + totals->files);
    *(DWORD *)(state + 0x24) = (DWORD)(base->folders + totals->folders);
    return ERROR_SUCCESS;
}

static DWORD report_walk(void *context, const FOLDER_WALK_TOTALS *totals)
{
    WALK_PROGRESS *progress = context;
    ULONGLONG now = GetTickCount64();
    DWORD error;
    if (now < progress->next_update &&
        !(pause_after_progress && totals->files && !ReadAcquire(&pause_claimed)))
        return ERROR_SUCCESS;
    progress->next_update = now + 100;
    error = publish_walk(progress, totals);
    if (!error && pause_after_progress && totals->files)
        pause_walk_entry();
    return error;
}

static HRESULT finish_walk(HRESULT result)
{
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    InterlockedExchange64(&walk_finished, now.QuadPart);
    return result;
}

static HRESULT walk_folder(void *shell_context, PCWSTR path)
{
    LARGE_INTEGER now;
    BYTE *state = shell_context;
    volatile LONG *running = (volatile LONG *)(state + 0x08);
    FOLDER_WALK_TOTALS totals, zero = {0};
    FOLDER_WALK_BUDGET budget = {0};
    WALK_PROGRESS progress = {
        .state = state,
        .baseline = { *(DWORD *)(state + 0x20), *(DWORD *)(state + 0x24),
                      *(ULONGLONG *)(state + 0x10), *(ULONGLONG *)(state + 0x18) }
    };
    DWORD error;
    LONG budget_mode;
    if (!wcsstr(path, L"\\stdio-properties-"))
        return original_walk(shell_context, path);
    QueryPerformanceCounter(&now);
    InterlockedExchange64(&walk_finished, 0);
    InterlockedExchange64(&walk_started, now.QuadPart);
    if (ReadAcquire(&passthrough))
        return finish_walk(original_walk(shell_context, path));
    budget_mode = ReadAcquire(&budgeted_walk);
    if (budget_mode != WALK_BUDGET_OFF && GetCurrentThreadId() != budget_control_thread) {
        budget.device = io_device_for_path(path, storage_workers(path));
        budget.prefer_native = budget_mode == WALK_BUDGET_STRICT || budget.device.limit == 1;
    }
    InterlockedExchange(&walk_device_limit, budget.device.known ? (LONG)budget.device.limit : 0);
    error = folder_walk_properties(path, running, resume_first && !pause_after_progress ? pause_walk_entry : NULL,
                                   report_walk, &progress, budget.device.known ? &budget : NULL, &totals);
    InterlockedExchange(&walk_yields, (LONG)budget.yielded);
    if (!error)
        error = publish_walk(&progress, &totals);
    if (error == ERROR_CANCELLED || !ReadAcquire(running)) {
        InterlockedIncrement(&walk_cancelled);
        return finish_walk(E_ABORT);
    }
    if (error) {
        if (publish_walk(&progress, &zero) == ERROR_CANCELLED) {
            InterlockedIncrement(&walk_cancelled);
            return finish_walk(E_ABORT);
        }
        InterlockedIncrement(&walk_fallbacks);
        return finish_walk(original_walk(shell_context, path));
    }
    InterlockedIncrement(&hits);
    return finish_walk(S_OK);
}

static HRESULT read_streams(PCWSTR path, SHELL_STREAM_VISITOR *visitor)
{
    ULONGLONG bytes;
    DWORD error;
    HANDLE file;
    if (resume_first && InterlockedExchange(&pause_claimed, 1) == 0) {
        DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(),
                        &size_worker, SYNCHRONIZE, FALSE, 0);
        InterlockedIncrement(&requests);
        WaitForSingleObject(resume_first, 10000);
    } else {
        InterlockedIncrement(&requests);
    }
    if (InterlockedCompareExchange(&passthrough, 0, 0) ||
        (explorer_host && !wcsstr(path, L"\\stdio-properties-")))
        return original(path, visitor);
    file = CreateFileW(path, FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS | FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE)
        return original(path, visitor);
    error = folder_stream_allocation(file, *visitor->minimum, &bytes);
    CloseHandle(file);
    if (error)
        return original(path, visitor);
    if (SUCCEEDED(*visitor->status)) {
        if (bytes > MAXULONGLONG - *visitor->total) {
            *visitor->total = MAXULONGLONG;
            *visitor->status = HRESULT_FROM_WIN32(ERROR_ARITHMETIC_OVERFLOW);
        } else {
            *visitor->total += bytes;
        }
    }
    InterlockedIncrement(&hits);
    return S_OK;
}

static BOOL image_matches(HMODULE shell, const BYTE digest[32])
{
    wchar_t path[MAX_PATH];
    BYTE sum[32], buffer[8192];
    BCRYPT_ALG_HANDLE algorithm = NULL;
    BCRYPT_HASH_HANDLE hash = NULL;
    HANDLE file;
    DWORD count, length = GetModuleFileNameW(shell, path, ARRAYSIZE(path));
    BOOL valid = FALSE;
    if (!length || length >= ARRAYSIZE(path))
        return FALSE;
    file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL,
                       OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, NULL);
    if (file == INVALID_HANDLE_VALUE)
        return FALSE;
    if (BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, NULL, 0) >= 0 &&
        BCryptCreateHash(algorithm, &hash, NULL, 0, NULL, 0, 0) >= 0) {
        while (ReadFile(file, buffer, sizeof(buffer), &count, NULL)) {
            if (!count) {
                valid = BCryptFinishHash(hash, sum, sizeof(sum), 0) >= 0 &&
                        !memcmp(sum, digest, sizeof(sum));
                break;
            }
            if (BCryptHashData(hash, buffer, count, 0) < 0)
                break;
        }
    }
    if (hash)
        BCryptDestroyHash(hash);
    if (algorithm)
        BCryptCloseAlgorithmProvider(algorithm, 0);
    CloseHandle(file);
    return valid;
}

static BOOL expected_image(HMODULE shell)
{
    static const BYTE digest[32] = {
        0xC8,0x3C,0xC7,0xEE,0x08,0xE1,0xB3,0x38,0x0E,0x53,0xF8,0xA7,0xB0,0x0A,0x0E,0xA8,
        0x4A,0xCD,0x2B,0xBD,0xDE,0x24,0x02,0x23,0xF8,0x4B,0xD3,0x2A,0xE8,0x68,0xA0,0x9F
    };
    return image_matches(shell, digest);
}

typedef HRESULT (*SEARCH_NOTIFY)(void *, PCWSTR, PCWSTR, DWORD);
typedef UINT_PTR (WINAPI *SEARCH_TIMER)(HWND, UINT_PTR, UINT, TIMERPROC);
enum { SEARCH_NOTIFY_CALL = 0x2ABA7C, SEARCH_NOTIFY_TARGET = 0x502C10,
       SEARCH_TIMER_CALL = 0x180EB4, SEARCH_TIMER_SLOT = 0x600A78,
       SEARCH_TIMER_POINTER = 32, SEARCH_STOCK_NOTIFY = 64 };
static const BYTE search_notify_code[] = {0xE8, 0x8F, 0x71, 0x25, 0x00};
static const BYTE search_timer_code[] = {0x48, 0xFF, 0x15, 0xBD, 0xFB, 0x47, 0x00};
static SEARCH_NOTIFY stock_search_notify;
static SEARCH_TIMER stock_search_timer;
static HWND search_window;
static BYTE *search_shell;
static HANDLE search_activation;
static BOOL search_close_observer;
static int32_t search_notify_operand, search_timer_operand;
static DWORD search_thread;
static volatile LONG search_timer_delay, search_timer_hits;
static _Thread_local UINT search_notify_delay;
static ULONGLONG search_previous_edit;
static BOOL search_previous_complete;
static BOOL search_fast_closure;
static WCHAR search_incomplete_text[EXACT_NAME_LIMIT + 32];
static size_t search_incomplete_length;
static volatile LONG search_adaptive;
static volatile LONG search_timer_last;
static volatile LONG grep_generation;
static volatile LONG64 grep_first_next;
static volatile LONG search_measure_startup;
static volatile LONG64 search_notify_tick, search_timer_tick, search_enum_enter_tick, search_enum_exit_tick;
/* These are only accessed on the isolated search window's thread. */
static HHOOK search_timer_observer;
static HWND search_timer_window;
static UINT_PTR search_timer_id;
static LONGLONG search_timer_retrieved_tick;

typedef struct {
    LONG generation;
    const volatile LONG *volume;
    LONG version;
} GREP_EPOCH;

static BOOL grep_epoch_current(const GREP_EPOCH *epoch)
{
    return epoch->generation == ReadAcquire(&grep_generation) &&
           (!epoch->volume || epoch->version == ReadAcquire(epoch->volume));
}

typedef struct {
    IEnumIDList iface;
    LONG refs;
    GREP_EPOCH epoch;
    UINT count, position;
    PITEMID_CHILD *ids;
} INDEXED_ENUM;

static HRESULT WINAPI indexed_query_interface(IEnumIDList *enumerator, REFIID iid, void **out)
{
    *out = NULL;
    if (!IsEqualIID(iid, &IID_IUnknown) && !IsEqualIID(iid, &IID_IEnumIDList))
        return E_NOINTERFACE;
    *out = enumerator;
    IEnumIDList_AddRef(enumerator);
    return S_OK;
}

static ULONG WINAPI indexed_add_ref(IEnumIDList *enumerator)
{
    return InterlockedIncrement(&((INDEXED_ENUM *)enumerator)->refs);
}

static ULONG WINAPI indexed_release(IEnumIDList *enumerator)
{
    INDEXED_ENUM *list = (INDEXED_ENUM *)enumerator;
    LONG refs = InterlockedDecrement(&list->refs);
    if (!refs) {
        for (UINT i = 0; i < list->count; ++i)
            CoTaskMemFree(list->ids[i]);
        CoTaskMemFree(list);
    }
    return refs;
}

static HRESULT WINAPI indexed_next(IEnumIDList *enumerator, ULONG count, PITEMID_CHILD *out, ULONG *fetched)
{
    INDEXED_ENUM *list = (INDEXED_ENUM *)enumerator;
    ULONG available = min(count, list->count - list->position);
    if (!out || (!fetched && count != 1))
        return E_POINTER;
    if (fetched)
        *fetched = 0;
    if (!grep_epoch_current(&list->epoch))
        return S_FALSE;
    for (ULONG i = 0; i < available; ++i) {
        out[i] = ILClone(list->ids[list->position + i]);
        if (!out[i]) {
            while (i)
                CoTaskMemFree(out[--i]);
            return E_OUTOFMEMORY;
        }
    }
    if (!grep_epoch_current(&list->epoch)) {
        for (ULONG i = 0; i < available; ++i)
            CoTaskMemFree(out[i]);
        return S_FALSE;
    }
    list->position += available;
    if (fetched)
        *fetched = available;
    if (available && !ReadAcquire64(&grep_first_next)) {
        LARGE_INTEGER now;
        if (QueryPerformanceCounter(&now) && grep_epoch_current(&list->epoch))
            InterlockedCompareExchange64(&grep_first_next, now.QuadPart, 0);
    }
    return available == count ? S_OK : S_FALSE;
}

static HRESULT WINAPI indexed_skip(IEnumIDList *enumerator, ULONG count)
{
    INDEXED_ENUM *list = (INDEXED_ENUM *)enumerator;
    ULONG available = min(count, list->count - list->position);
    list->position += available;
    return available == count ? S_OK : S_FALSE;
}

static HRESULT WINAPI indexed_reset(IEnumIDList *enumerator)
{
    ((INDEXED_ENUM *)enumerator)->position = 0;
    return S_OK;
}

static HRESULT WINAPI indexed_clone(IEnumIDList *enumerator, IEnumIDList **out);

static IEnumIDListVtbl indexed_vtable = {
    indexed_query_interface, indexed_add_ref, indexed_release, indexed_next, indexed_skip,
    indexed_reset, indexed_clone
};

static INDEXED_ENUM *allocate_indexed_enum(UINT count)
{
    INDEXED_ENUM *list = CoTaskMemAlloc(sizeof(*list) + count * sizeof(*list->ids));
    if (list) {
        memset(list, 0, sizeof(*list) + count * sizeof(*list->ids));
        list->iface.lpVtbl = &indexed_vtable;
        list->refs = 1;
        list->count = count;
        list->ids = (PITEMID_CHILD *)(list + 1);
    }
    return list;
}

static HRESULT WINAPI indexed_clone(IEnumIDList *enumerator, IEnumIDList **out)
{
    INDEXED_ENUM *list = (INDEXED_ENUM *)enumerator;
    INDEXED_ENUM *copy = allocate_indexed_enum(list->count);
    *out = NULL;
    if (!copy)
        return E_OUTOFMEMORY;
    for (UINT i = 0; i < list->count; ++i) {
        copy->ids[i] = ILClone(list->ids[i]);
        if (!copy->ids[i]) {
            indexed_release(&copy->iface);
            return E_OUTOFMEMORY;
        }
    }
    copy->position = list->position;
    copy->epoch = list->epoch;
    *out = &copy->iface;
    return S_OK;
}

static BOOL path_is_descendant(PCWSTR parent, PCWSTR path)
{
    size_t length = wcslen(parent);
    return length && wcslen(path) > length && !wmemcmp(parent, path, length) &&
           (parent[length - 1] == L'\\' || path[length] == L'\\');
}

static BOOL candidate_supported(PCWSTR path)
{
    DWORD attributes = GetFileAttributesW(path);
    return attributes != INVALID_FILE_ATTRIBUTES &&
           !(attributes & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM |
                           FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_OFFLINE));
}

typedef struct {
    PIDLIST_ABSOLUTE folder;
    PCWSTR path;
    UINT seen, count;
    PITEMID_CHILD ids[256];
} INDEX_CANDIDATES;

static HRESULT add_index_candidate(void *context, PCIDLIST_ABSOLUTE id, PCWSTR path, DWORD attributes)
{
    INDEX_CANDIDATES *list = context;
    PIDLIST_ABSOLUTE first = NULL;
    PITEMID_CHILD child = NULL;
    PWSTR first_path = NULL;
    HRESULT hr = HRESULT_FROM_WIN32(ERROR_NOT_SUPPORTED);
    if (++list->seen > ARRAYSIZE(list->ids))
        return hr;
    if (!path_is_descendant(list->path, path))
        return S_OK;
    if (attributes & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM |
                      FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_OFFLINE))
        return hr;
    PCUIDLIST_RELATIVE relative = ILFindChild(list->folder, id);
    if (!relative || !relative->mkid.cb || !(child = ILCloneFirst(relative)))
        goto done;
    for (UINT i = 0; i < list->count; ++i) {
        if (ILIsEqual(list->ids[i], child)) {
            hr = S_OK;
            goto done;
        }
    }
    if (!ILIsParent(list->folder, id, TRUE)) {
        first = ILCombine(list->folder, child);
        if (!first || FAILED(SHGetNameFromIDList(first, SIGDN_FILESYSPATH, &first_path)) ||
            !candidate_supported(first_path))
            goto done;
    }
    list->ids[list->count++] = child;
    child = NULL;
    hr = S_OK;
done:
    CoTaskMemFree(first_path);
    CoTaskMemFree(first);
    CoTaskMemFree(child);
    return hr;
}

typedef HRESULT (*GREP_ENUM_FOLDER)(void *, IShellFolder *);
enum { GREP_ENUM_CALL = 0x19e8f, GREP_ENUM_TARGET = 0x186a0,
       GREP_CONDITION_OFFSET = 0x38, GREP_ENUMERATOR_OFFSET = 0xa8, GREP_STOCK_STUB = 32 };
static const BYTE grep_enum_code[] = {0xe8, 0x0c, 0xe8, 0xff, 0xff};
static GREP_ENUM_FOLDER stock_grep_enum;
static BYTE *grep_enum_call;
static int32_t grep_enum_operand;
static SRWLOCK grep_lock = SRWLOCK_INIT;
static SRWLOCK grep_query_lock = SRWLOCK_INIT;
typedef struct {
    WCHAR path[MAX_PATH];
    WCHAR volume_name[64];
    DIRECTORY_SEARCH *index;
    HRESULT unavailable;
    LONG unavailable_generation, volume_version, branch_generation;
    size_t new_branches;
    BOOL use_branches, use_deep_branches, simulate_unmounted;
    volatile LONG hits, attempts, skipped, branch_hits;
} GREP_SCOPE;

static GREP_SCOPE grep_scopes[8];
static size_t grep_scope_count;
static GREP_SCOPE grep_branches[8];
static size_t grep_branch_count;
static WCHAR grep_query[EXACT_NAME_LIMIT + 32];
static volatile LONG grep_enabled, grep_hits, grep_status;
static volatile LONG grep_pause_request, grep_pause_started, grep_cancelled_searches;
static volatile LONG grep_observe_roots, grep_observed_roots;
static volatile LONG64 grep_root_start, grep_root_ticks[26];
static SRWLOCK grep_roots_lock = SRWLOCK_INIT;
static struct {
    const void *query;
    DWORD thread;
    LONG folders_before;
} grep_root_route[26];
static LONG grep_folder_calls;
static volatile LONG64 grep_lookup_us;
static volatile LONG64 grep_candidates_ready;
static LARGE_INTEGER grep_frequency;
static LONG grep_query_generation;
static LONG grep_volume_generation;
static LONG grep_checked_topology;
static volatile LONG grep_volume_letters, grep_topology, grep_volume_versions[26];

typedef struct {
    GREP_EPOCH epoch;
    unsigned probes;
} GREP_SEARCH_STATE;

static BOOL grep_cancelled(void *context)
{
    GREP_SEARCH_STATE *state = context;
    if (++state->probes == 3 && InterlockedExchange(&grep_pause_request, FALSE)) {
        ULONGLONG deadline = GetTickCount64() + 1500;
        InterlockedExchange(&grep_pause_started, TRUE);
        while (grep_epoch_current(&state->epoch) && ReadAcquire(&grep_enabled) &&
               GetTickCount64() < deadline)
            Sleep(1);
    }
    return !grep_epoch_current(&state->epoch) || !ReadAcquire(&grep_enabled);
}

static GREP_SCOPE *find_grep_scope(GREP_SCOPE *scopes, size_t count, PCWSTR path)
{
    for (size_t i = 0; i < count; ++i) {
        GREP_SCOPE *scope = &scopes[i];
        if (scope->path[0] && (!wcscmp(path, scope->path) || path_is_descendant(scope->path, path)))
            return scope;
    }
    return NULL;
}

static GREP_SCOPE *find_or_add_grep_branch(GREP_SCOPE *volume, PCWSTR path, LONG generation)
{
    GREP_SCOPE *scope = NULL, *available = NULL;
    size_t nearest = 0, length = wcslen(path);
    if (!path_is_descendant(volume->path, path) || length >= MAX_PATH)
        return NULL;
    for (size_t i = 0; i < grep_branch_count; ++i) {
        GREP_SCOPE *branch = &grep_branches[i];
        if (!branch->path[0]) {
            available = branch;
            continue;
        }
        if (!wcscmp(branch->path, path))
            return branch;
        if (path_is_descendant(branch->path, path)) {
            size_t depth = wcslen(branch->path);
            if (depth > nearest) {
                nearest = depth;
                scope = branch;
            }
        }
    }
    if (scope && (!volume->use_deep_branches || SUCCEEDED(scope->unavailable) || scope->index))
        return scope;
    if (!volume->use_deep_branches && wcschr(path + 3, L'\\'))
        return NULL;
    if (volume->branch_generation != generation) {
        volume->branch_generation = generation;
        volume->new_branches = 0;
    }
    if (volume->new_branches >= ARRAYSIZE(grep_branches))
        return NULL;
    if (!available && grep_branch_count < ARRAYSIZE(grep_branches))
        available = &grep_branches[grep_branch_count++];
    if (!available && volume->use_deep_branches) {
        for (size_t i = 0; i < grep_branch_count; ++i) {
            GREP_SCOPE *branch = &grep_branches[i];
            if (!branch->index && !path_is_descendant(branch->path, path)) {
                available = branch;
                break;
            }
        }
    }
    if (!available)
        return NULL;
    ++volume->new_branches;
    scope = available;
    *scope = (GREP_SCOPE){0};
    memcpy(scope->path, path, (length + 1) * sizeof(*path));
    return scope;
}

static void release_covered_grep_branches(const GREP_SCOPE *scope)
{
    for (size_t i = 0; i < grep_branch_count; ++i) {
        GREP_SCOPE *branch = &grep_branches[i];
        if (path_is_descendant(scope->path, branch->path)) {
            directory_search_close(branch->index);
            *branch = (GREP_SCOPE){0};
        }
    }
}

static int drive_letter_index(WCHAR letter)
{
    if (letter >= L'a' && letter <= L'z')
        letter -= L'a' - L'A';
    return letter >= L'A' && letter <= L'Z' ? letter - L'A' : -1;
}

static void observe_grep_volume(WPARAM event, const DEV_BROADCAST_HDR *header)
{
    if ((event != DBT_DEVICEARRIVAL && event != DBT_DEVICEREMOVECOMPLETE) ||
        !header || header->dbch_size < sizeof(DEV_BROADCAST_VOLUME) ||
        header->dbch_devicetype != DBT_DEVTYP_VOLUME)
        return;
    const DEV_BROADCAST_VOLUME *volume = (const DEV_BROADCAST_VOLUME *)header;
    LONG letters = (LONG)volume->dbcv_unitmask & ReadAcquire(&grep_volume_letters);
    if (letters && !(volume->dbcv_flags & DBTF_NET)) {
        for (size_t i = 0; i < ARRAYSIZE(grep_volume_versions); ++i) {
            if (letters & (1L << i))
                InterlockedIncrement(&grep_volume_versions[i]);
        }
        InterlockedIncrement(&grep_topology);
    }
}

static LRESULT CALLBACK observe_grep_window(HWND window, UINT message, WPARAM wparam, LPARAM lparam,
                                            UINT_PTR id, DWORD_PTR context)
{
    UNREFERENCED_PARAMETER(context);
    if (message == WM_DEVICECHANGE)
        observe_grep_volume(wparam, (const DEV_BROADCAST_HDR *)lparam);
    else if (message == WM_NCDESTROY)
        RemoveWindowSubclass(window, observe_grep_window, id);
    return DefSubclassProc(window, message, wparam, lparam);
}

static void refresh_grep_volumes(LONG generation)
{
    LONG topology = ReadAcquire(&grep_topology);
    if (grep_volume_generation == generation && grep_checked_topology == topology)
        return;
    grep_volume_generation = generation;
    grep_checked_topology = topology;
    for (size_t slot = 0; slot < grep_scope_count; ++slot) {
        GREP_SCOPE *scope = &grep_scopes[slot];
        WCHAR name[ARRAYSIZE(scope->volume_name)] = {0};
        if (!scope->use_branches)
            continue;
        LONG version = ReadAcquire(&grep_volume_versions[drive_letter_index(scope->path[0])]);
        if (scope->simulate_unmounted ||
            !GetVolumeNameForVolumeMountPointW((WCHAR[]){scope->path[0], L':', L'\\', 0}, name, ARRAYSIZE(name)))
            name[0] = 0;
        if (scope->volume_version != version || wcscmp(scope->volume_name, name)) {
            size_t retained = 0;
            for (size_t i = 0; i < grep_branch_count; ++i) {
                if (path_is_descendant(scope->path, grep_branches[i].path))
                    directory_search_close(grep_branches[i].index);
                else {
                    if (retained != i)
                        grep_branches[retained] = grep_branches[i];
                    ++retained;
                }
            }
            grep_branch_count = retained;
            directory_search_close(scope->index);
            scope->index = NULL;
            scope->unavailable = S_OK;
            scope->volume_version = version;
            wcscpy_s(scope->volume_name, ARRAYSIZE(scope->volume_name), name);
        }
    }
}

static UINT_PTR read_grep_branch_stat(ATOM atom, WORD command)
{
    WCHAR path[MAX_PATH];
    UINT_PTR result = MAXDWORD - 1;
    if (!GlobalGetAtomNameW(atom, path, ARRAYSIZE(path)) || !TryAcquireSRWLockShared(&grep_lock))
        return result;
    result = MAXDWORD - 2;
    for (size_t i = 0; i < grep_branch_count; ++i) {
        GREP_SCOPE *scope = &grep_branches[i];
        if (!scope->index || wcscmp(scope->path, path))
            continue;
        DIRECTORY_SEARCH_STATS stats;
        directory_search_get_stats(scope->index, &stats);
        result = command == 97 ? (UINT_PTR)scope->hits :
                 (UINT_PTR)(command == 85 ? stats.full_refreshes : stats.refreshed_directories);
        break;
    }
    ReleaseSRWLockShared(&grep_lock);
    return result;
}

static BOOL get_grep_folder_path(IShellFolder *folder, PIDLIST_ABSOLUTE *id, PWSTR *path)
{
    IPersistFolder2 *persist;
    if (FAILED(IShellFolder_QueryInterface(folder, &IID_IPersistFolder2, (void **)&persist)))
        return FALSE;
    HRESULT hr = IPersistFolder2_GetCurFolder(persist, id);
    IPersistFolder2_Release(persist);
    return SUCCEEDED(hr) && *id && SUCCEEDED(SHGetNameFromIDList(*id, SIGDN_FILESYSPATH, path));
}

static void observe_grep_root(const void *query, PCWSTR path, LONG folders_before)
{
    if (wcslen(path) != 3 || path[1] != L':' || path[2] != L'\\')
        return;
    int letter = drive_letter_index(path[0]);
    if (letter < 0 || ReadAcquire64(&grep_root_ticks[letter]))
        return;
    AcquireSRWLockExclusive(&grep_roots_lock);
    LARGE_INTEGER now;
    if (ReadAcquire(&grep_observe_roots) && !ReadAcquire64(&grep_root_ticks[letter]) &&
        QueryPerformanceCounter(&now)) {
        grep_root_route[letter].query = query;
        grep_root_route[letter].thread = GetCurrentThreadId();
        grep_root_route[letter].folders_before = folders_before;
        InterlockedExchange64(&grep_root_ticks[letter], now.QuadPart);
        InterlockedOr(&grep_observed_roots, 1L << letter);
    }
    ReleaseSRWLockExclusive(&grep_roots_lock);
}

static HRESULT grep_enum_folder(void *query, IShellFolder *folder)
{
    BOOL measure = ReadAcquire(&search_measure_startup);
    LARGE_INTEGER enum_enter = {0}, enum_exit = {0};
    if (measure)
        QueryPerformanceCounter(&enum_enter);
    HRESULT hr = stock_grep_enum(query, folder);
    if (measure)
        QueryPerformanceCounter(&enum_exit);
    IEnumIDList **stock = (IEnumIDList **)((BYTE *)query + GREP_ENUMERATOR_OFFSET);
    ICondition *condition = *(ICondition **)((BYTE *)query + GREP_CONDITION_OFFSET);
    PIDLIST_ABSOLUTE root = NULL;
    PWSTR path = NULL;
    GREP_SCOPE *scope;
    WCHAR text[ARRAYSIZE(grep_query)];
    LONG generation;
    BOOL resolved = FALSE;
    BOOL observed = SUCCEEDED(hr) && ReadAcquire(&grep_observe_roots);
    if (observed) {
        LONG before = InterlockedIncrement(&grep_folder_calls) - 1;
        resolved = get_grep_folder_path(folder, &root, &path);
        if (resolved)
            observe_grep_root(query, path, before);
    }
    if (FAILED(hr) || !*stock || !condition || !ReadAcquire(&grep_enabled) ||
        !TryAcquireSRWLockExclusive(&grep_lock))
        goto free_folder;
    AcquireSRWLockShared(&grep_query_lock);
    generation = grep_query_generation;
    memcpy(text, grep_query, sizeof(text));
    ReleaseSRWLockShared(&grep_query_lock);
    if (generation != ReadAcquire(&grep_generation) || !text[0])
        goto release_folder;
    /* A disconnected volume may never reach this enumerator during the query. */
    refresh_grep_volumes(generation);
    if (generation == ReadAcquire(&grep_generation) &&
        (observed ? resolved : get_grep_folder_path(folder, &root, &path)) &&
        (scope = find_grep_scope(grep_scopes, grep_scope_count, path))) {
        LARGE_INTEGER start, end;
        GREP_SEARCH_STATE state = { .epoch.generation = generation };
        INDEX_CANDIDATES matches = { .folder = root, .path = path };
        GREP_SCOPE *registered = scope;
        if (scope->use_branches) {
            if (!scope->volume_name[0])
                goto release_folder;
            state.epoch.volume = &grep_volume_versions[drive_letter_index(scope->path[0])];
            state.epoch.version = scope->volume_version;
        }
        /* A rejected volume root stays with Shell until the mount changes.
           Registered folders can become eligible again on a later query. */
        if (FAILED(scope->unavailable) && (scope->unavailable_generation == generation ||
            (scope->use_branches && !scope->path[3]))) {
            InterlockedIncrement(&scope->skipped);
            if (!scope->use_branches || !(scope = find_or_add_grep_branch(scope, path, generation)))
                goto release_folder;
            if (FAILED(scope->unavailable) && scope->unavailable_generation == generation)
                goto release_folder;
        }
        InterlockedIncrement(&scope->attempts);
        QueryPerformanceCounter(&start);
        HRESULT result = scope->index ? S_OK : directory_search_open(scope->path, &scope->index);
        if (SUCCEEDED(result))
            result = directory_search_visit(scope->index, text, condition, grep_cancelled, &state,
                                            add_index_candidate, &matches);
        /* A pending eject still needs its PnP registration to observe cancellation. */
        if (FAILED(result) && result != HRESULT_FROM_WIN32(ERROR_NOT_READY) &&
            !directory_search_has_snapshot(scope->index)) {
            directory_search_close(scope->index);
            scope->index = NULL;
            if (result == E_ACCESSDENIED || result == HRESULT_FROM_WIN32(ERROR_NOT_SUPPORTED)) {
                scope->unavailable = result;
                scope->unavailable_generation = generation;
            }
        }
        if (result == HRESULT_FROM_WIN32(ERROR_CANCELLED))
            InterlockedIncrement(&grep_cancelled_searches);
        if (SUCCEEDED(result)) {
            scope->unavailable = S_OK;
            if (!grep_epoch_current(&state.epoch) || !ReadAcquire(&grep_enabled)) {
                result = HRESULT_FROM_WIN32(ERROR_CANCELLED);
            } else {
                INDEXED_ENUM *candidates = allocate_indexed_enum(matches.count);
                if (candidates) {
                    candidates->epoch = state.epoch;
                    memcpy(candidates->ids, matches.ids, matches.count * sizeof(*matches.ids));
                    matches.count = 0;
                    IEnumIDList_Release(*stock);
                    *stock = &candidates->iface;
                    QueryPerformanceCounter(&end);
                    if (measure) {
                        InterlockedExchange64(&search_enum_enter_tick, enum_enter.QuadPart);
                        InterlockedExchange64(&search_enum_exit_tick, enum_exit.QuadPart);
                    }
                    InterlockedExchange64(&grep_candidates_ready, end.QuadPart);
                    InterlockedIncrement(&scope->hits);
                    if (scope != registered)
                        InterlockedIncrement(&registered->branch_hits);
                    InterlockedIncrement(&grep_hits);
                    if (registered->use_deep_branches)
                        release_covered_grep_branches(scope);
                } else {
                    result = E_OUTOFMEMORY;
                }
            }
        }
        while (matches.count)
            CoTaskMemFree(matches.ids[--matches.count]);
        QueryPerformanceCounter(&end);
        InterlockedExchange64(&grep_lookup_us, (end.QuadPart - start.QuadPart) * 1000000 /
                                                grep_frequency.QuadPart);
        InterlockedExchange(&grep_status, result);
    }
release_folder:
    ReleaseSRWLockExclusive(&grep_lock);
free_folder:
    CoTaskMemFree(path);
    CoTaskMemFree(root);
    return hr;
}

static HRESULT search_notify(void *view, PCWSTR text, PCWSTR stripped, DWORD flags)
{
    UINT previous_delay = search_notify_delay;
    BOOL user_edit = GetCurrentThreadId() == search_thread && flags == 1;
    BOOL complete = user_edit && exact_name_query(text, NULL, NULL) && stripped && !wcscmp(text, stripped);
    HRESULT result;
    if (complete && ReadAcquire(&search_measure_startup)) {
        LARGE_INTEGER now;
        if (QueryPerformanceCounter(&now))
            InterlockedCompareExchange64(&search_notify_tick, now.QuadPart, 0);
    }
    search_notify_delay = complete ? (UINT)ReadAcquire(&search_timer_delay) : 0;
    if (user_edit && ReadAcquire(&search_adaptive)) {
        ULONGLONG now = GetTickCount64();
        ULONGLONG gap = search_previous_edit ? now - search_previous_edit : MAXULONGLONG;
        if (complete) {
            if (gap < 150) {
                size_t length = wcslen(text);
                BOOL closed_quote = search_fast_closure && search_incomplete_length && length == search_incomplete_length + 1 &&
                    text[length - 1] == L'"' && !wmemcmp(text, search_incomplete_text, search_incomplete_length);
                search_notify_delay = closed_quote ? 50 : 100;
            } else if (search_previous_edit && !search_previous_complete && gap <= 400)
                search_notify_delay = 10;
            else
                search_notify_delay = 50;
        }
        search_incomplete_length = 0;
        if (search_fast_closure && !complete && text) {
            size_t length = wcsnlen_s(text, ARRAYSIZE(search_incomplete_text));
            if (length < ARRAYSIZE(search_incomplete_text)) {
                wmemcpy(search_incomplete_text, text, length);
                search_incomplete_length = length;
            }
        }
        search_previous_edit = now;
        search_previous_complete = complete;
    }
    if (ReadAcquire(&grep_enabled) && user_edit) {
        PCWSTR input = complete ? text : L"";
        AcquireSRWLockExclusive(&grep_query_lock);
        if (grep_query_generation != ReadAcquire(&grep_generation) || wcscmp(grep_query, input)) {
            wcscpy_s(grep_query, ARRAYSIZE(grep_query), input);
            grep_query_generation = InterlockedIncrement(&grep_generation);
        }
        ReleaseSRWLockExclusive(&grep_query_lock);
    }
    result = stock_search_notify(view, text, stripped, flags);
    search_notify_delay = previous_delay;
    return result;
}

static LRESULT CALLBACK observe_search_timer(int code, WPARAM action, LPARAM parameter)
{
    if (code == HC_ACTION && action == PM_REMOVE && search_timer_window) {
        const MSG *message = (const MSG *)parameter;
        if (message->message == WM_TIMER && message->hwnd == search_timer_window &&
            message->wParam == search_timer_id && !message->lParam) {
            LARGE_INTEGER now;
            if (QueryPerformanceCounter(&now)) {
                search_timer_retrieved_tick = now.QuadPart;
                search_timer_window = NULL;
            }
        }
    }
    return CallNextHookEx(NULL, code, action, parameter);
}

static UINT_PTR WINAPI search_timer(HWND window, UINT_PTR id, UINT delay, TIMERPROC callback)
{
    UINT accelerated = 0;
    if (search_notify_delay && id == 5 && delay == 500 && !callback && GetAncestor(window, GA_ROOT) == search_window)
        accelerated = search_notify_delay;
    UINT_PTR timer = stock_search_timer(window, id, accelerated ? accelerated : delay, callback);
    if (accelerated && timer) {
        if (ReadAcquire(&search_measure_startup)) {
            LARGE_INTEGER now;
            if (QueryPerformanceCounter(&now) &&
                !InterlockedCompareExchange64(&search_timer_tick, now.QuadPart, 0) && search_timer_observer) {
                search_timer_window = window;
                search_timer_id = id;
            }
        }
        InterlockedExchange(&search_timer_last, (LONG)accelerated);
        InterlockedIncrement(&search_timer_hits);
    }
    if (!accelerated && timer && ReadAcquire(&search_measure_startup) && GetCurrentThreadId() == search_thread &&
        window == search_timer_window && id == search_timer_id)
        search_timer_window = NULL;
    return timer;
}

static DWORD write_search_operands(BYTE *notify, BYTE *timer, int32_t notify_operand, int32_t timer_operand)
{
    DWORD notify_protection, timer_protection, ignore;
    BOOL notify_flushed, timer_flushed, notify_restored, timer_restored;
    if (!VirtualProtect(notify, sizeof(search_notify_code), PAGE_EXECUTE_READWRITE, &notify_protection))
        return GetLastError();
    if (!VirtualProtect(timer, sizeof(search_timer_code), PAGE_EXECUTE_READWRITE, &timer_protection)) {
        DWORD error = GetLastError();
        VirtualProtect(notify, sizeof(search_notify_code), notify_protection, &ignore);
        return error;
    }
    /* Both replaced x64 displacement operands are contained in one cache line. */
    _InterlockedExchange((volatile LONG *)(notify + 1), notify_operand);
    _InterlockedExchange((volatile LONG *)(timer + 3), timer_operand);
    notify_flushed = FlushInstructionCache(GetCurrentProcess(), notify, sizeof(search_notify_code));
    timer_flushed = FlushInstructionCache(GetCurrentProcess(), timer, sizeof(search_timer_code));
    notify_restored = VirtualProtect(notify, sizeof(search_notify_code), notify_protection, &ignore);
    timer_restored = VirtualProtect(timer, sizeof(search_timer_code), timer_protection, &ignore);
    return notify_flushed && timer_flushed && notify_restored && timer_restored ?
           ERROR_SUCCESS : ERROR_INVALID_STATE;
}

static DWORD remove_search_timer(void);
static LRESULT CALLBACK observe_search_window_close(HWND window, UINT message, WPARAM wparam,
                                                    LPARAM lparam, UINT_PTR id, DWORD_PTR context);

static DWORD stop_search_timer(HWND window)
{
    DWORD error = remove_search_timer();
    if (search_close_observer) {
        if (RemoveWindowSubclass(window, observe_search_window_close, 0))
            search_close_observer = FALSE;
        else if (!error)
            error = ERROR_INVALID_STATE;
    }
    return error ? error : explorer_activation_end(&search_activation);
}

static LRESULT CALLBACK observe_search_window_close(HWND window, UINT message, WPARAM wparam,
                                                    LPARAM lparam, UINT_PTR id, DWORD_PTR context)
{
    (void)id;
    (void)context;
    if (message == WM_NCDESTROY)
        stop_search_timer(window);
    return DefSubclassProc(window, message, wparam, lparam);
}

/* The compatibility regression builds an isolated DLL with a different value. */
#ifndef STDIO_SEARCH_TIMER_BUILD
#define STDIO_SEARCH_TIMER_BUILD 28000
#endif

static DWORD check_search_timer_host(HMODULE shell)
{
    typedef LONG (WINAPI *QUERY_VERSION)(OSVERSIONINFOW *);
    wchar_t path[MAX_PATH], expected[MAX_PATH];
    OSVERSIONINFOW version = { .dwOSVersionInfoSize = sizeof(version) };
    PROCESS_MITIGATION_DYNAMIC_CODE_POLICY policy;
    USHORT process_machine, native_machine;
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    QUERY_VERSION query_version = ntdll ? (QUERY_VERSION)GetProcAddress(ntdll, "RtlGetVersion") : NULL;
    UINT length = GetSystemWindowsDirectoryW(expected, ARRAYSIZE(expected));
    DWORD image_length = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));

    if (!length || length >= ARRAYSIZE(expected) ||
        wcscat_s(expected, ARRAYSIZE(expected), L"\\explorer.exe") ||
        !image_length || image_length >= ARRAYSIZE(path) || _wcsicmp(path, expected))
        return ERROR_NOT_SUPPORTED;
    if (!IsWow64Process2(GetCurrentProcess(), &process_machine, &native_machine) ||
        process_machine != IMAGE_FILE_MACHINE_UNKNOWN || native_machine != IMAGE_FILE_MACHINE_AMD64)
        return ERROR_NOT_SUPPORTED;
    if (!query_version || query_version(&version) < 0 ||
        version.dwMajorVersion != 10 || version.dwMinorVersion != 0 ||
        version.dwBuildNumber != STDIO_SEARCH_TIMER_BUILD)
        return ERROR_REVISION_MISMATCH;
    if (!GetProcessMitigationPolicy(GetCurrentProcess(), ProcessDynamicCodePolicy, &policy, sizeof(policy)) ||
        policy.ProhibitDynamicCode)
        return ERROR_NOT_SUPPORTED;
    if (!shell)
        return ERROR_REVISION_MISMATCH;
    length = GetSystemDirectoryW(expected, ARRAYSIZE(expected));
    image_length = GetModuleFileNameW(shell, path, ARRAYSIZE(path));
    if (!length || length >= ARRAYSIZE(expected) ||
        wcscat_s(expected, ARRAYSIZE(expected), L"\\shell32.dll") ||
        !image_length || image_length >= ARRAYSIZE(path) || _wcsicmp(path, expected) ||
        !expected_image(shell))
        return ERROR_REVISION_MISMATCH;
    return ERROR_SUCCESS;
}

static DWORD install_search_timer(HWND window, PCWSTR guard_directory)
{
    static const BYTE indirect_jump[] = {0xFF, 0x25, 0, 0, 0, 0};
    BYTE *shell = (BYTE *)GetModuleHandleW(L"shell32.dll"), *notify, *timer, *stub;
    DWORD ignore, error;
    HMODULE pinned;
    SEARCH_TIMER original_timer;
    uintptr_t low, high, notify_target = (uintptr_t)search_notify, timer_target = (uintptr_t)search_timer;
    MEM_ADDRESS_REQUIREMENTS range = {0};
    MEM_EXTENDED_PARAMETER parameter = {0};
    int32_t relative;
    if (search_window && (search_window != window || search_thread != GetCurrentThreadId()))
        return ERROR_ALREADY_EXISTS;
    error = check_search_timer_host((HMODULE)shell);
    if (error)
        return error;
    notify = shell + SEARCH_NOTIFY_CALL;
    timer = shell + SEARCH_TIMER_CALL;
    original_timer = *(SEARCH_TIMER *)(shell + SEARCH_TIMER_SLOT);
    if (memcmp(notify, search_notify_code, sizeof(search_notify_code)) ||
        memcmp(timer, search_timer_code, sizeof(search_timer_code)) ||
        original_timer != (SEARCH_TIMER)GetProcAddress(GetModuleHandleW(L"user32.dll"), "SetTimer"))
        return ERROR_REVISION_MISMATCH;
    if (search_window && (shell != search_shell || original_timer != stock_search_timer))
        return ERROR_REVISION_MISMATCH;
    if (guard_directory) {
        error = explorer_activation_begin(guard_directory, &search_activation);
        if (error)
            return error;
    }
    if (search_window) {
        /* Restoration leaves the original trampolines valid for calls already in flight. */
        goto activate;
    }

    low = (uintptr_t)(shell + SEARCH_NOTIFY_TARGET) - INT32_MAX + 0xFFFF;
    high = (uintptr_t)timer + INT32_MAX;
    range.LowestStartingAddress = (void *)(low & ~(uintptr_t)0xFFFF);
    range.HighestEndingAddress = (void *)((high & ~(uintptr_t)0xFFFF) - 1);
    parameter.Type = MemExtendedParameterAddressRequirements;
    parameter.Pointer = &range;
    stub = VirtualAlloc2(GetCurrentProcess(), NULL, 4096, MEM_COMMIT | MEM_RESERVE,
                         PAGE_READWRITE, &parameter, 1);
    if (!stub) {
        error = GetLastError();
        explorer_activation_end(&search_activation);
        return error;
    }
    memcpy(stub, indirect_jump, sizeof(indirect_jump));
    memcpy(stub + sizeof(indirect_jump), &notify_target, sizeof(notify_target));
    memcpy(stub + SEARCH_TIMER_POINTER, &timer_target, sizeof(timer_target));
    stub[SEARCH_STOCK_NOTIFY] = 0xE9;
    relative = (int32_t)((intptr_t)(shell + SEARCH_NOTIFY_TARGET) - (intptr_t)(stub + SEARCH_STOCK_NOTIFY + 5));
    memcpy(stub + SEARCH_STOCK_NOTIFY + 1, &relative, sizeof(relative));
    if (!VirtualProtect(stub, 4096, PAGE_EXECUTE_READ, &ignore) ||
        !FlushInstructionCache(GetCurrentProcess(), stub, 4096) ||
        !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                           (PCWSTR)search_notify, &pinned)) {
        error = GetLastError();
        VirtualFree(stub, 0, MEM_RELEASE);
        explorer_activation_end(&search_activation);
        return error;
    }
    stock_search_notify = (SEARCH_NOTIFY)(stub + SEARCH_STOCK_NOTIFY);
    stock_search_timer = original_timer;
    search_window = window;
    search_thread = GetCurrentThreadId();
    search_shell = shell;
    search_notify_operand = (int32_t)((intptr_t)stub - (intptr_t)(notify + sizeof(search_notify_code)));
    search_timer_operand = (int32_t)((intptr_t)(stub + SEARCH_TIMER_POINTER) -
                                     (intptr_t)(timer + sizeof(search_timer_code)));
activate:
    error = write_search_operands(notify, timer, search_notify_operand, search_timer_operand);
    if (!error && guard_directory) {
        search_close_observer = SetWindowSubclass(window, observe_search_window_close, 0, 0);
        if (!search_close_observer)
            error = ERROR_INVALID_STATE;
    }
    if (error)
        stop_search_timer(window);
    return error;
}

static DWORD remove_search_timer(void)
{
    BYTE *notify = search_shell + SEARCH_NOTIFY_CALL, *timer = search_shell + SEARCH_TIMER_CALL;
    int32_t current_notify, current_timer, original_notify, original_timer;
    DWORD observer_error = ERROR_SUCCESS, restore_error;
    InterlockedExchange(&search_timer_delay, 0);
    InterlockedExchange(&search_measure_startup, FALSE);
    InterlockedExchange(&search_adaptive, FALSE);
    search_timer_window = NULL;
    if (search_timer_observer) {
        if (UnhookWindowsHookEx(search_timer_observer))
            search_timer_observer = NULL;
        else
            observer_error = GetLastError();
    }
    if (!memcmp(notify, search_notify_code, sizeof(search_notify_code)) &&
        !memcmp(timer, search_timer_code, sizeof(search_timer_code)))
        return observer_error;
    memcpy(&current_notify, notify + 1, sizeof(current_notify));
    memcpy(&current_timer, timer + 3, sizeof(current_timer));
    if (notify[0] != search_notify_code[0] || memcmp(timer, search_timer_code, 3) ||
        current_notify != search_notify_operand || current_timer != search_timer_operand)
        return ERROR_REVISION_MISMATCH;
    memcpy(&original_notify, search_notify_code + 1, sizeof(original_notify));
    memcpy(&original_timer, search_timer_code + 3, sizeof(original_timer));
    /* Keep the pinned stub valid for any call already in progress. */
    restore_error = write_search_operands(notify, timer, original_notify, original_timer);
    return restore_error ? restore_error : observer_error;
}

static DWORD write_grep_operand(int32_t value)
{
    DWORD old, ignore;
    BOOL flushed, restored;
    if (!VirtualProtect(grep_enum_call, sizeof(grep_enum_code), PAGE_EXECUTE_READWRITE, &old))
        return GetLastError();
    InterlockedExchange((volatile LONG *)(grep_enum_call + 1), value);
    flushed = FlushInstructionCache(GetCurrentProcess(), grep_enum_call, sizeof(grep_enum_code));
    restored = VirtualProtect(grep_enum_call, sizeof(grep_enum_code), old, &ignore);
    return flushed && restored ? ERROR_SUCCESS : ERROR_INVALID_STATE;
}

static DWORD remove_search_index(void)
{
    int32_t current, original_operand;
    DWORD result = ERROR_SUCCESS;
    InterlockedExchange(&grep_enabled, FALSE);
    InterlockedExchange(&grep_observe_roots, FALSE);
    InterlockedIncrement(&grep_generation);
    if (memcmp(grep_enum_call, grep_enum_code, sizeof(grep_enum_code))) {
        memcpy(&current, grep_enum_call + 1, sizeof(current));
        if (grep_enum_call[0] != grep_enum_code[0] || current != grep_enum_operand)
            return ERROR_REVISION_MISMATCH;
        memcpy(&original_operand, grep_enum_code + 1, sizeof(original_operand));
        result = write_grep_operand(original_operand);
    }
    if (!TryAcquireSRWLockExclusive(&grep_lock))
        return result ? result : ERROR_BUSY;
    if (ReadAcquire(&grep_volume_letters) && !RemoveWindowSubclass(search_window, observe_grep_window, 0))
        result = result ? result : ERROR_INVALID_STATE;
    InterlockedExchange(&grep_volume_letters, 0);
    for (size_t i = 0; i < grep_scope_count; ++i) {
        directory_search_close(grep_scopes[i].index);
        grep_scopes[i].index = NULL;
    }
    grep_scope_count = 0;
    for (size_t i = 0; i < grep_branch_count; ++i) {
        directory_search_close(grep_branches[i].index);
        grep_branches[i].index = NULL;
    }
    grep_branch_count = 0;
    ReleaseSRWLockExclusive(&grep_lock);
    return result;
}

static DWORD add_search_scope(ATOM atom)
{
    WCHAR path[MAX_PATH];
    UINT length = GlobalGetAtomNameW(atom, path, ARRAYSIZE(path));
    DWORD error = ERROR_SUCCESS;
    if (length < 3 || path[1] != L':' || path[2] != L'\\' ||
        (length > 3 && path[length - 1] == L'\\'))
        return ERROR_INVALID_PARAMETER;
    if (!TryAcquireSRWLockExclusive(&grep_lock))
        return ERROR_BUSY;
    if (ReadAcquire(&grep_enabled))
        error = ERROR_BUSY;
    else if (grep_scope_count == ARRAYSIZE(grep_scopes))
        error = ERROR_NOT_SUPPORTED;
    else if (find_grep_scope(grep_scopes, grep_scope_count, path))
        error = ERROR_ALREADY_EXISTS;
    else {
        for (size_t i = 0; i < grep_scope_count; ++i) {
            if (path_is_descendant(path, grep_scopes[i].path)) {
                error = ERROR_ALREADY_EXISTS;
                break;
            }
        }
        if (!error) {
            memcpy(grep_scopes[grep_scope_count++].path, path, (length + 1) * sizeof(*path));
        }
    }
    ReleaseSRWLockExclusive(&grep_lock);
    return error;
}

static DWORD enable_search_branches(size_t slot, BOOL deep)
{
    DWORD result = ERROR_NOT_SUPPORTED;
    if (!TryAcquireSRWLockExclusive(&grep_lock))
        return ERROR_BUSY;
    GREP_SCOPE *scope = &grep_scopes[slot];
    int letter = drive_letter_index(scope->path[0]);
    if (letter >= 0 && (deep || wcslen(scope->path) == 3) && !ReadAcquire(&grep_enabled)) {
        if (ReadAcquire(&grep_volume_letters) || SetWindowSubclass(search_window, observe_grep_window, 0, 0)) {
            InterlockedOr(&grep_volume_letters, 1L << letter);
            scope->use_branches = TRUE;
            scope->use_deep_branches = deep;
            result = ERROR_SUCCESS;
        }
    }
    ReleaseSRWLockExclusive(&grep_lock);
    return result;
}

static DWORD simulate_search_volume(size_t slot, BOOL unmounted)
{
    DWORD result = ERROR_NOT_SUPPORTED;
    if (!TryAcquireSRWLockExclusive(&grep_lock))
        return ERROR_BUSY;
    GREP_SCOPE *scope = &grep_scopes[slot];
    if (scope->use_branches) {
        scope->simulate_unmounted = unmounted;
        result = ERROR_SUCCESS;
    }
    ReleaseSRWLockExclusive(&grep_lock);
    return result;
}

static DWORD simulate_grep_volume_events(size_t slot, BOOL network)
{
    DWORD_PTR context;
    int letter = drive_letter_index(grep_scopes[slot].path[0]);
    if (letter < 0 || !GetWindowSubclass(search_window, observe_grep_window, 0, &context))
        return ERROR_INVALID_STATE;
    DEV_BROADCAST_VOLUME volume = {
        .dbcv_size = sizeof(volume),
        .dbcv_devicetype = DBT_DEVTYP_VOLUME,
        .dbcv_unitmask = 1UL << letter,
        .dbcv_flags = network ? DBTF_NET : 0
    };
    observe_grep_volume(DBT_DEVICEREMOVECOMPLETE, (const DEV_BROADCAST_HDR *)&volume);
    observe_grep_volume(DBT_DEVICEARRIVAL, (const DEV_BROADCAST_HDR *)&volume);
    return ERROR_SUCCESS;
}

static DWORD install_search_index(ATOM path)
{
    static const BYTE digest[32] = {
        0x91,0x25,0x1f,0xaf,0x8e,0x50,0x02,0x09,0x6d,0x2d,0xdb,0xef,0xad,0xa0,0x3a,0xae,
        0x22,0x2d,0x1e,0x7d,0xa3,0x98,0xbb,0xb3,0xc0,0x87,0x11,0x6b,0x5d,0x59,0x90,0xfe
    };
    static const BYTE jump[] = {0xff, 0x25, 0, 0, 0, 0};
    HMODULE module, pinned;
    BYTE *call, *stub;
    int32_t relative;
    DWORD old, error;
    const uintptr_t target = (uintptr_t)grep_enum_folder;
    uintptr_t next;
    MEM_ADDRESS_REQUIREMENTS range = {0};
    MEM_EXTENDED_PARAMETER parameter = {0};
    if (grep_enum_call)
        return ERROR_ALREADY_EXISTS;
    if (!GlobalGetAtomNameW(path, grep_scopes[0].path, ARRAYSIZE(grep_scopes[0].path)))
        return ERROR_INVALID_PARAMETER;
    if (!QueryPerformanceFrequency(&grep_frequency))
        return ERROR_NOT_SUPPORTED;
    module = GetModuleHandleW(L"Windows.Storage.Search.dll");
    if (!module || !image_matches(module, digest))
        return ERROR_REVISION_MISMATCH;
    call = (BYTE *)module + GREP_ENUM_CALL;
    if (memcmp(call, grep_enum_code, sizeof(grep_enum_code)))
        return ERROR_REVISION_MISMATCH;
    next = (uintptr_t)(call + sizeof(grep_enum_code));
    range.LowestStartingAddress = (void *)(((uintptr_t)module + GREP_ENUM_TARGET -
                                           INT32_MAX + 0xffff) & ~(uintptr_t)0xffff);
    range.HighestEndingAddress = (void *)(((next + INT32_MAX) & ~(uintptr_t)0xffff) - 1);
    parameter.Type = MemExtendedParameterAddressRequirements;
    parameter.Pointer = &range;
    stub = VirtualAlloc2(GetCurrentProcess(), NULL, 4096, MEM_COMMIT | MEM_RESERVE,
                         PAGE_READWRITE, &parameter, 1);
    if (!stub)
        return GetLastError();
    memcpy(stub, jump, sizeof(jump));
    memcpy(stub + sizeof(jump), &target, sizeof(target));
    stub[GREP_STOCK_STUB] = 0xe9;
    relative = (int32_t)(((intptr_t)module + GREP_ENUM_TARGET) -
                         (intptr_t)(stub + GREP_STOCK_STUB + 5));
    memcpy(stub + GREP_STOCK_STUB + 1, &relative, sizeof(relative));
    if (!VirtualProtect(stub, 4096, PAGE_EXECUTE_READ, &old) ||
        !FlushInstructionCache(GetCurrentProcess(), stub, 4096) ||
        !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                           (PCWSTR)grep_enum_folder, &pinned)) {
        error = GetLastError();
        VirtualFree(stub, 0, MEM_RELEASE);
        return error;
    }
    stock_grep_enum = (GREP_ENUM_FOLDER)(stub + GREP_STOCK_STUB);
    grep_enum_call = call;
    grep_scope_count = 1;
    grep_enum_operand = (int32_t)((intptr_t)stub - (intptr_t)next);
    error = write_grep_operand(grep_enum_operand);
    if (error)
        remove_search_index();
    return error;
}

typedef HRESULT (WINAPI *NATIVE_COPY)(PCWSTR, PCWSTR, COPYFILE2_EXTENDED_PARAMETERS *);
enum { COPY_CALL = 0x34AE60, COPY_SLOT = 0x6E50D8, COPY_PROGRESS_RVA = 0x203670 };
static const BYTE copy_code[] = {0x48, 0xFF, 0x15, 0x71, 0xA2, 0x39, 0x00};
static NATIVE_COPY native_copy;
static BYTE *copy_call;
static int32_t copy_operand;
static HWND copy_window;
static DWORD copy_ui_thread;
static volatile LONG copy_enabled, copy_accounted, copy_active;
static volatile LONG64 copy_finished;
static volatile LONG copy_profile, copy_profile_peak;
static volatile LONG copy_observe_progress, copy_progress_calls, copy_progress_other_thread, copy_progress_chunk_starts;
static volatile LONG copy_progress_unexpected;
static volatile LONG copy_slow_progress, copy_progress_cancel_actions, copy_progress_pause_actions;
static volatile LONG64 copy_profile_first, copy_profile_ticks;
static volatile LONG64 copy_queue_ticks, copy_queue_finished, copy_item_ticks;
static volatile LONG copy_queue_count, copy_item_count;
static _Thread_local DWORD profiled_payloads;
static _Thread_local struct {
    wchar_t root[MAX_PATH];
    IO_DEVICE device;
} copy_scope;

typedef struct {
    PCOPYFILE2_PROGRESS_ROUTINE callback;
    void *context;
    DWORD thread;
} COPY_PROGRESS_PROBE;

static COPYFILE2_MESSAGE_ACTION CALLBACK probe_copy_progress(const COPYFILE2_MESSAGE *message, void *context)
{
    const COPY_PROGRESS_PROBE *probe = context;
    DWORD last = GetLastError();
    BOOL start = message->Type == COPYFILE2_CALLBACK_CHUNK_STARTED;
    InterlockedIncrement(&copy_progress_calls);
    if (GetCurrentThreadId() != probe->thread)
        InterlockedIncrement(&copy_progress_other_thread);
    if (start)
        InterlockedIncrement(&copy_progress_chunk_starts);
    if (start && ReadAcquire(&copy_slow_progress))
        Sleep(30);
    SetLastError(last);
    COPYFILE2_MESSAGE_ACTION action = probe->callback(message, probe->context);
    if ((start && action != COPYFILE2_PROGRESS_CONTINUE) || action == COPYFILE2_PROGRESS_CANCEL ||
        action == COPYFILE2_PROGRESS_PAUSE) {
        last = GetLastError();
        if (start && action != COPYFILE2_PROGRESS_CONTINUE)
            InterlockedIncrement(&copy_progress_unexpected);
        if (action == COPYFILE2_PROGRESS_CANCEL)
            InterlockedIncrement(&copy_progress_cancel_actions);
        if (action == COPYFILE2_PROGRESS_PAUSE)
            InterlockedIncrement(&copy_progress_pause_actions);
        SetLastError(last);
    }
    return action;
}

static BOOL copy_fixture_device(PCWSTR source, PCWSTR destination, IO_DEVICE *device)
{
    const wchar_t *marker = wcsstr(source, L"\\stdio-transfer-");
    const wchar_t *end = marker ? wcschr(marker + 1, L'\\') : NULL;
    size_t length;
    if (!end)
        return FALSE;
    length = (size_t)(end - source);
    if (length >= ARRAYSIZE(copy_scope.root) || source[1] != L':' || source[2] != L'\\' ||
        wcsncmp(source, destination, length) || destination[length] != L'\\')
        return FALSE;
    if (wcsncmp(copy_scope.root, source, length) || copy_scope.root[length]) {
        wmemcpy(copy_scope.root, source, length);
        copy_scope.root[length] = 0;
        copy_scope.device = io_device_for_path(copy_scope.root, storage_workers(copy_scope.root));
    }
    *device = copy_scope.device;
    return device->known;
}

static HRESULT WINAPI account_copy(PCWSTR source, PCWSTR destination, COPYFILE2_EXTENDED_PARAMETERS *parameters)
{
    IO_DEVICE device;
    IO_PERMIT permit;
    HRESULT result;
    LARGE_INTEGER start = {0}, now;
    BOOL profile;
    LONG active;
    COPYFILE2_EXTENDED_PARAMETERS traced;
    COPY_PROGRESS_PROBE probe;
    DWORD last = GetLastError();
    if (!ReadAcquire(&copy_enabled) || GetCurrentThreadId() == copy_ui_thread || !source || !destination ||
        !copy_fixture_device(source, destination, &device)) {
        SetLastError(last);
        return native_copy(source, destination, parameters);
    }
    io_budget_account_native(&permit, device, device);
    active = InterlockedIncrement(&copy_active);
    if (ReadAcquire(&copy_observe_progress) && parameters && parameters->dwSize == sizeof(traced) &&
        (BYTE *)(uintptr_t)parameters->pProgressRoutine == copy_call - COPY_CALL + COPY_PROGRESS_RVA) {
        probe = (COPY_PROGRESS_PROBE){parameters->pProgressRoutine, parameters->pvCallbackContext,
                                     GetCurrentThreadId()};
        traced = *parameters;
        traced.pProgressRoutine = probe_copy_progress;
        traced.pvCallbackContext = &probe;
        parameters = &traced;
    }
    profile = ReadAcquire(&copy_profile);
    if (profile) {
        LONG peak = ReadAcquire(&copy_profile_peak);
        while (peak < active &&
               InterlockedCompareExchange(&copy_profile_peak, active, peak) != peak)
            peak = ReadAcquire(&copy_profile_peak);
        QueryPerformanceCounter(&start);
        InterlockedCompareExchange64(&copy_profile_first, start.QuadPart, 0);
    }
    SetLastError(last);
    result = native_copy(source, destination, parameters);
    last = GetLastError();
    QueryPerformanceCounter(&now);
    if (profile) {
        ++profiled_payloads;
        InterlockedAdd64(&copy_profile_ticks, now.QuadPart - start.QuadPart);
    }
    InterlockedExchange64(&copy_finished, now.QuadPart);
    io_budget_release(&permit);
    InterlockedDecrement(&copy_active);
    InterlockedIncrement(&copy_accounted);
    SetLastError(last);
    return result;
}

typedef HRESULT (*COPY_QUEUE_INIT)(void *, HWND, void *, const void *, BOOLEAN, DWORD);
typedef HRESULT (*COPY_ITEM_RETRY)(void *, void *, void *, IShellItem **, void **);
static COPY_QUEUE_INIT stock_queue_init;
static COPY_ITEM_RETRY stock_item_retry;

static HRESULT profile_queue_init(void *tree, HWND owner, void *properties, const void *pending,
                                  BOOLEAN flag, DWORD attributes)
{
    LARGE_INTEGER start, end;
    if (!ReadAcquire(&copy_profile) || GetCurrentThreadId() == copy_ui_thread)
        return stock_queue_init(tree, owner, properties, pending, flag, attributes);
    DWORD last_error = GetLastError();
    QueryPerformanceCounter(&start);
    SetLastError(last_error);
    HRESULT hr = stock_queue_init(tree, owner, properties, pending, flag, attributes);
    last_error = GetLastError();
    QueryPerformanceCounter(&end);
    InterlockedAdd64(&copy_queue_ticks, end.QuadPart - start.QuadPart);
    InterlockedExchange64(&copy_queue_finished, end.QuadPart);
    InterlockedIncrement(&copy_queue_count);
    SetLastError(last_error);
    return hr;
}

static HRESULT profile_item_retry(void *operation, void *destination, void *context,
                                  IShellItem **item, void **resources)
{
    LARGE_INTEGER start, end;
    DWORD payloads = profiled_payloads;
    if (!ReadAcquire(&copy_profile) || GetCurrentThreadId() == copy_ui_thread)
        return stock_item_retry(operation, destination, context, item, resources);
    DWORD last_error = GetLastError();
    QueryPerformanceCounter(&start);
    SetLastError(last_error);
    HRESULT hr = stock_item_retry(operation, destination, context, item, resources);
    last_error = GetLastError();
    if (payloads != profiled_payloads) {
        QueryPerformanceCounter(&end);
        InterlockedAdd64(&copy_item_ticks, end.QuadPart - start.QuadPart);
        InterlockedIncrement(&copy_item_count);
    }
    SetLastError(last_error);
    return hr;
}

typedef struct {
    DWORD call_rva, target_rva;
    BYTE *call;
    int32_t operand;
} COPY_PROFILE_SITE;

static COPY_PROFILE_SITE copy_profile_sites[] = {
    { .call_rva = 0x1c985f, .target_rva = 0x1caa9c },
    { .call_rva = 0x098e4f, .target_rva = 0x3492ec }
};

static DWORD write_copy_profile_site(BYTE *call, int32_t operand)
{
    DWORD old, ignore;
    if (!VirtualProtect(call, 5, PAGE_EXECUTE_READWRITE, &old))
        return GetLastError();
    InterlockedExchange((volatile LONG *)(call + 1), operand);
    BOOL flushed = FlushInstructionCache(GetCurrentProcess(), call, 5);
    BOOL restored = VirtualProtect(call, 5, old, &ignore);
    return flushed && restored ? ERROR_SUCCESS : ERROR_INVALID_STATE;
}

static DWORD remove_copy_profile_sites(void)
{
    DWORD result = ERROR_SUCCESS;
    for (unsigned i = 0; i < ARRAYSIZE(copy_profile_sites); ++i) {
        COPY_PROFILE_SITE *site = &copy_profile_sites[i];
        int32_t current, original_operand = (int32_t)site->target_rva - (int32_t)(site->call_rva + 5);
        if (!site->call)
            continue;
        memcpy(&current, site->call + 1, sizeof(current));
        DWORD error = ERROR_REVISION_MISMATCH;
        if (site->call[0] == 0xe8 && current == original_operand)
            error = ERROR_SUCCESS;
        else if (site->call[0] == 0xe8 && current == site->operand)
            error = write_copy_profile_site(site->call, original_operand);
        if (!error)
            site->call = NULL;
        else if (!result)
            result = error;
    }
    return result;
}

static DWORD install_copy_profile_sites(void)
{
    static const BYTE jump[] = {0xff, 0x25, 0, 0, 0, 0};
    BYTE *image = copy_call - COPY_CALL;
    const uintptr_t hooks[] = {(uintptr_t)profile_queue_init, (uintptr_t)profile_item_retry};
    MEM_ADDRESS_REQUIREMENTS range = {0};
    MEM_EXTENDED_PARAMETER parameter = {0};
    DWORD old;
    for (unsigned i = 0; i < ARRAYSIZE(copy_profile_sites); ++i) {
        COPY_PROFILE_SITE *site = &copy_profile_sites[i];
        BYTE *call = image + site->call_rva;
        int32_t current;
        memcpy(&current, call + 1, sizeof(current));
        if (call[0] != 0xe8 || current != (int32_t)site->target_rva - (int32_t)(site->call_rva + 5))
            return ERROR_REVISION_MISMATCH;
    }
    range.LowestStartingAddress = (void *)(((uintptr_t)image + 0x3492ec - INT32_MAX + 0xffff) & ~(uintptr_t)0xffff);
    range.HighestEndingAddress = (void *)((((uintptr_t)image + 0x098e54 + INT32_MAX) & ~(uintptr_t)0xffff) - 1);
    parameter.Type = MemExtendedParameterAddressRequirements;
    parameter.Pointer = &range;
    BYTE *page = VirtualAlloc2(GetCurrentProcess(), NULL, 4096, MEM_COMMIT | MEM_RESERVE,
                               PAGE_READWRITE, &parameter, 1);
    if (!page)
        return GetLastError();
    for (unsigned i = 0; i < ARRAYSIZE(copy_profile_sites); ++i) {
        BYTE *entry = page + 64 * i, *stock = entry + 32;
        int32_t relative = (int32_t)((intptr_t)(image + copy_profile_sites[i].target_rva) -
                                     (intptr_t)(stock + 5));
        memcpy(entry, jump, sizeof(jump));
        memcpy(entry + sizeof(jump), &hooks[i], sizeof(hooks[i]));
        stock[0] = 0xe9;
        memcpy(stock + 1, &relative, sizeof(relative));
    }
    if (!VirtualProtect(page, 4096, PAGE_EXECUTE_READ, &old) ||
        !FlushInstructionCache(GetCurrentProcess(), page, 4096)) {
        DWORD error = GetLastError();
        VirtualFree(page, 0, MEM_RELEASE);
        return error;
    }
    stock_queue_init = (COPY_QUEUE_INIT)(page + 32);
    stock_item_retry = (COPY_ITEM_RETRY)(page + 96);
    for (unsigned i = 0; i < ARRAYSIZE(copy_profile_sites); ++i) {
        COPY_PROFILE_SITE *site = &copy_profile_sites[i];
        site->call = image + site->call_rva;
        site->operand = (int32_t)((intptr_t)(page + 64 * i) - (intptr_t)(site->call + 5));
        DWORD error = write_copy_profile_site(site->call, site->operand);
        if (error) {
            remove_copy_profile_sites();
            return error;
        }
    }
    return ERROR_SUCCESS;
}

static DWORD write_copy_operand(int32_t value)
{
    DWORD old, ignore;
    BOOL flushed, restored;
    if (!VirtualProtect(copy_call, sizeof(copy_code), PAGE_EXECUTE_READWRITE, &old))
        return GetLastError();
    _InterlockedExchange((volatile LONG *)(copy_call + 3), value);
    flushed = FlushInstructionCache(GetCurrentProcess(), copy_call, sizeof(copy_code));
    restored = VirtualProtect(copy_call, sizeof(copy_code), old, &ignore);
    return flushed && restored ? ERROR_SUCCESS : ERROR_INVALID_STATE;
}

static DWORD remove_copy_accounting(void)
{
    int32_t current, stock_operand;
    InterlockedExchange(&copy_enabled, FALSE);
    InterlockedExchange(&copy_profile, FALSE);
    InterlockedExchange(&copy_observe_progress, FALSE);
    InterlockedExchange(&copy_slow_progress, FALSE);
    DWORD profile_error = remove_copy_profile_sites();
    if (!memcmp(copy_call, copy_code, sizeof(copy_code)))
        return profile_error;
    memcpy(&current, copy_call + 3, sizeof(current));
    if (memcmp(copy_call, copy_code, 3) || current != copy_operand)
        return ERROR_REVISION_MISMATCH;
    memcpy(&stock_operand, copy_code + 3, sizeof(stock_operand));
    DWORD error = write_copy_operand(stock_operand);
    return error ? error : profile_error;
}

static DWORD install_copy_accounting(HWND window)
{
    static const BYTE digest[32] = {
        0x81,0x39,0x1D,0x8A,0x95,0x41,0xDA,0x55,0x85,0x7F,0x81,0x1C,0x0C,0xAA,0xA4,0x8D,
        0x28,0x9F,0xC9,0x16,0x1A,0xED,0x8E,0x05,0x36,0xD4,0xAD,0x58,0x56,0x02,0xCF,0x27
    };
    wchar_t process[MAX_PATH];
    const wchar_t *name;
    BYTE *module = (BYTE *)GetModuleHandleW(L"windows.storage.dll"), *call;
    DWORD length = GetModuleFileNameW(NULL, process, ARRAYSIZE(process)), old, error;
    MEM_ADDRESS_REQUIREMENTS range = {0};
    MEM_EXTENDED_PARAMETER parameter = {0};
    HMODULE pinned;
    NATIVE_COPY *slot;
    uintptr_t next;
    if (copy_window)
        return ERROR_ALREADY_EXISTS;
    if (!length || length >= ARRAYSIZE(process) ||
        !(name = wcsrchr(process, L'\\')) || _wcsicmp(name + 1, L"explorer.exe"))
        return ERROR_NOT_SUPPORTED;
    if (!module || !image_matches((HMODULE)module, digest))
        return ERROR_REVISION_MISMATCH;
    call = module + COPY_CALL;
    native_copy = *(NATIVE_COPY *)(module + COPY_SLOT);
    if (memcmp(call, copy_code, sizeof(copy_code)) ||
        native_copy != (NATIVE_COPY)GetProcAddress(GetModuleHandleW(L"kernelbase.dll"), "CopyFile2"))
        return ERROR_REVISION_MISMATCH;
    next = (uintptr_t)(call + sizeof(copy_code));
    range.LowestStartingAddress = (void *)((next - INT32_MAX + 0xFFFF) & ~(uintptr_t)0xFFFF);
    range.HighestEndingAddress = (void *)(((next + INT32_MAX) & ~(uintptr_t)0xFFFF) - 1);
    parameter.Type = MemExtendedParameterAddressRequirements;
    parameter.Pointer = &range;
    slot = VirtualAlloc2(GetCurrentProcess(), NULL, 4096, MEM_COMMIT | MEM_RESERVE,
                         PAGE_READWRITE, &parameter, 1);
    if (!slot)
        return GetLastError();
    *slot = account_copy;
    if (!VirtualProtect(slot, 4096, PAGE_READONLY, &old) ||
        !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                           (PCWSTR)account_copy, &pinned)) {
        error = GetLastError();
        VirtualFree(slot, 0, MEM_RELEASE);
        return error;
    }
    copy_call = call;
    copy_operand = (int32_t)((intptr_t)slot - (intptr_t)next);
    copy_window = window;
    copy_ui_thread = GetCurrentThreadId();
    error = write_copy_operand(copy_operand);
    if (error)
        remove_copy_accounting();
    else
        InterlockedExchange(&copy_enabled, TRUE);
    return error;
}

__declspec(dllexport) LONG WINAPI ShellStreamLabHits(void)
{
    return InterlockedCompareExchange(&hits, 0, 0);
}

__declspec(dllexport) LONG WINAPI ShellStreamLabRequests(void)
{
    return InterlockedCompareExchange(&requests, 0, 0);
}

__declspec(dllexport) void WINAPI ShellStreamLabResume(void)
{
    if (resume_first)
        SetEvent(resume_first);
}

__declspec(dllexport) DWORD WINAPI ShellStreamLabWaitForWorker(void)
{
    DWORD result;
    /* Called after releasing the first request's event. */
    if (!size_worker)
        return ERROR_INVALID_HANDLE;
    result = WaitForSingleObject(size_worker, 5000);
    if (result == WAIT_OBJECT_0) {
        CloseHandle(size_worker);
        size_worker = NULL;
    }
    return result;
}

static DWORD install(BOOL stock_only, BOOL pause_first, BOOL for_explorer, BOOL full_walk)
{
    const BYTE stream_expected[] = {0xE8, 0xD0, 0xAF, 0x1A, 0x00};
    const BYTE walk_expected[] = {0xE8, 0x1D, 0xD6, 0x0F, 0x00};
    const BYTE *expected = full_walk ? walk_expected : stream_expected;
    const SIZE_T call_size = sizeof(stream_expected);
    const unsigned original_rva = full_walk ? WALK_RVA : STREAM_RVA;
    const BYTE jump[] = {0xFF, 0x25, 0, 0, 0, 0};
    const unsigned fallback_offset = 32;
    const uintptr_t target = full_walk ? (uintptr_t)walk_folder : (uintptr_t)read_streams;
    wchar_t process[MAX_PATH];
    HMODULE pinned;
    BYTE *shell, *call, *stub;
    uintptr_t from;
    intptr_t delta;
    int32_t relative;
    DWORD old, ignore;
    MEM_ADDRESS_REQUIREMENTS range = {0};
    MEM_EXTENDED_PARAMETER parameter = {0};
    DWORD length = GetModuleFileNameW(NULL, process, ARRAYSIZE(process));
    const wchar_t *name;
    if (!length || length >= ARRAYSIZE(process))
        return ERROR_NOT_SUPPORTED;
    name = wcsrchr(process, L'\\');
    if (!name || _wcsicmp(name + 1, for_explorer ? L"explorer.exe" : L"powershell.exe"))
        return ERROR_NOT_SUPPORTED;
    shell = (BYTE *)GetModuleHandleW(L"shell32.dll");
    if (!shell || !expected_image((HMODULE)shell))
        return ERROR_REVISION_MISMATCH;
    call = shell + (full_walk ? WALK_CALL_RVA : CALL_RVA);
    if (memcmp(call, expected, call_size))
        return ERROR_REVISION_MISMATCH;
    from = (uintptr_t)(call + call_size);
    range.LowestStartingAddress = (void *)(((uintptr_t)(shell + original_rva) -
                                             INT32_MAX + 0xFFFF) & ~(uintptr_t)0xFFFF);
    range.HighestEndingAddress = (void *)(((from + INT32_MAX) & ~(uintptr_t)0xFFFF) - 1);
    parameter.Type = MemExtendedParameterAddressRequirements;
    parameter.Pointer = &range;
    stub = VirtualAlloc2(GetCurrentProcess(), NULL, 4096, MEM_RESERVE | MEM_COMMIT,
                         PAGE_READWRITE, &parameter, 1);
    if (!stub)
        return GetLastError();
    delta = (intptr_t)((uintptr_t)stub - from);
    if (delta < INT32_MIN || delta > INT32_MAX) {
        VirtualFree(stub, 0, MEM_RELEASE);
        return ERROR_ARITHMETIC_OVERFLOW;
    }
    memcpy(stub, jump, sizeof(jump));
    memcpy(stub + sizeof(jump), &target, sizeof(target));
    /* The original helper is a direct-call target in Shell, so use a direct
       branch to it from the aligned fallback entry. */
    delta = (intptr_t)((uintptr_t)(shell + original_rva) -
                      (uintptr_t)(stub + fallback_offset + 5));
    if (delta < INT32_MIN || delta > INT32_MAX) {
        VirtualFree(stub, 0, MEM_RELEASE);
        return ERROR_ARITHMETIC_OVERFLOW;
    }
    stub[fallback_offset] = 0xE9;
    relative = (int32_t)delta;
    memcpy(stub + fallback_offset + 1, &relative, sizeof(relative));
    if (pause_first) {
        resume_first = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!resume_first) {
            DWORD error = GetLastError();
            VirtualFree(stub, 0, MEM_RELEASE);
            return error;
        }
    }
    if (!VirtualProtect(stub, 4096, PAGE_EXECUTE_READ, &old) ||
        !FlushInstructionCache(GetCurrentProcess(), stub, fallback_offset + 5) ||
        !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                           (PCWSTR)read_streams, &pinned) ||
        !VirtualProtect(call, call_size, PAGE_EXECUTE_READWRITE, &old)) {
        DWORD error = GetLastError();
        if (resume_first) {
            CloseHandle(resume_first);
            resume_first = NULL;
        }
        VirtualFree(stub, 0, MEM_RELEASE);
        return error;
    }
    if (full_walk)
        original_walk = (HRESULT (*)(void *, PCWSTR))(stub + fallback_offset);
    else
        original = (SHELL_STREAMS)(stub + fallback_offset);
    passthrough = stock_only;
    explorer_host = for_explorer;
    relative = (int32_t)((uintptr_t)stub - from);
    /* This x64-only test changes an operand contained in one cache line. */
    _InterlockedExchange((volatile LONG *)(call + 1), relative);
    {
        BOOL flushed = FlushInstructionCache(GetCurrentProcess(), call, call_size);
        BOOL restored = VirtualProtect(call, call_size, old, &ignore);
        if (!flushed || !restored)
            return ERROR_INVALID_STATE;
    }
    return ERROR_SUCCESS;
}

/* Call before starting any property worker in the disposable test process. */
__declspec(dllexport) DWORD WINAPI ShellStreamLabInstall(BOOL stock_only, BOOL pause_first)
{
    return install(stock_only, pause_first, FALSE, FALSE);
}

__declspec(dllexport) LRESULT CALLBACK ShellStreamLabWindowHook(int code, WPARAM wparam, LPARAM lparam)
{
    if (code == HC_ACTION) {
        const CWPSTRUCT *message = (const CWPSTRUCT *)lparam;
        if (message->message == RegisterWindowMessageW(L"stdio.shell.stream.lab.2026") &&
            message->wParam == GetCurrentProcessId() && message->hwnd != GetShellWindow()) {
            if (message->lParam == 1 || message->lParam == 2 ||
                message->lParam == 5 || message->lParam == 6 ||
                message->lParam == 8 || message->lParam == 12) {
                pause_after_progress = message->lParam == 12;
                DWORD result = install(message->lParam == 2 || message->lParam == 6,
                                       message->lParam == 8 || message->lParam == 12, TRUE,
                                       message->lParam >= 5);
                SetPropW(message->hwnd, L"stdio.lab.install", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->lParam == 3) {
                SetPropW(message->hwnd, L"stdio.lab.hits",
                         (HANDLE)((UINT_PTR)ShellStreamLabHits() + 1));
            } else if (message->lParam == 4) {
                InterlockedExchange(&passthrough, TRUE);
                SetPropW(message->hwnd, L"stdio.lab.disabled", (HANDLE)(UINT_PTR)1);
            } else if (message->lParam == 7) {
                SetPropW(message->hwnd, L"stdio.lab.walk-fallbacks",
                         (HANDLE)((UINT_PTR)ReadAcquire(&walk_fallbacks) + 1));
            } else if (message->lParam == 9) {
                SetPropW(message->hwnd, L"stdio.lab.paused", (HANDLE)((UINT_PTR)ReadAcquire(&requests) + 1));
            } else if (message->lParam == 10) {
                ShellStreamLabResume();
                SetPropW(message->hwnd, L"stdio.lab.resumed", (HANDLE)(UINT_PTR)1);
            } else if (message->lParam == 11) {
                SetPropW(message->hwnd, L"stdio.lab.cancelled", (HANDLE)((UINT_PTR)ReadAcquire(&walk_cancelled) + 1));
            } else if (message->lParam == 13) {
                SetPropW(message->hwnd, L"stdio.lab.walk-started", (HANDLE)((UINT_PTR)ReadAcquire64(&walk_started) + 1));
            } else if (message->lParam == 14) {
                SetPropW(message->hwnd, L"stdio.lab.walk-finished", (HANDLE)((UINT_PTR)ReadAcquire64(&walk_finished) + 1));
            } else if (message->lParam == 15) {
                DWORD result = install_search_timer(message->hwnd, NULL);
                SetPropW(message->hwnd, L"stdio.lab.search-install", (HANDLE)((UINT_PTR)result + 1));
            } else if (LOWORD(message->lParam) == 100) {
                WCHAR directory[MAX_PATH];
                DWORD result = ERROR_INVALID_NAME;
                UINT length = GlobalGetAtomNameW(HIWORD(message->lParam), directory, ARRAYSIZE(directory));
                if (length && length < ARRAYSIZE(directory) - 1)
                    result = install_search_timer(message->hwnd, directory);
                SetPropW(message->hwnd, L"stdio.lab.search-install", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window &&
                       (message->lParam == 16 || message->lParam == 17 || message->lParam == 29 ||
                        message->lParam == 49 || message->lParam == 69)) {
                InterlockedExchange(&search_timer_delay, message->lParam == 16 ? 100 :
                                                         message->lParam == 29 ? 10 : 0);
                search_previous_edit = 0;
                search_previous_complete = FALSE;
                search_incomplete_length = 0;
                search_fast_closure = message->lParam == 49;
                InterlockedExchange(&search_timer_last, 0);
                InterlockedExchange(&search_adaptive, message->lParam == 49 || message->lParam == 69);
                SetPropW(message->hwnd, L"stdio.lab.search-mode", (HANDLE)(UINT_PTR)1);
            } else if (message->hwnd == search_window && message->lParam == 18) {
                SetPropW(message->hwnd, L"stdio.lab.search-hits",
                         (HANDLE)((UINT_PTR)ReadAcquire(&search_timer_hits) + 1));
            } else if (message->hwnd == search_window && message->lParam == 50) {
                SetPropW(message->hwnd, L"stdio.lab.search-delay",
                         (HANDLE)((UINT_PTR)ReadAcquire(&search_timer_last) + 1));
            } else if (message->hwnd == search_window && message->lParam == 19) {
                DWORD result = stop_search_timer(message->hwnd);
                SetPropW(message->hwnd, L"stdio.lab.search-remove", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->lParam == 20) {
                DWORD result = install_copy_accounting(message->hwnd);
                SetPropW(message->hwnd, L"stdio.lab.copy-install", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == copy_window && message->lParam == 21) {
                SetPropW(message->hwnd, L"stdio.lab.copy-accounted",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_accounted) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 22) {
                DWORD result = remove_copy_accounting();
                SetPropW(message->hwnd, L"stdio.lab.copy-remove", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == copy_window && (message->lParam == 23 || message->lParam == 27)) {
                budget_control_thread = GetCurrentThreadId();
                InterlockedExchange(&budgeted_walk, message->lParam == 23 ? WALK_BUDGET_STRICT : WALK_BUDGET_ADAPTIVE);
                SetPropW(message->hwnd, L"stdio.lab.walk-budget", (HANDLE)(UINT_PTR)1);
            } else if (message->hwnd == copy_window && message->lParam == 24) {
                SetPropW(message->hwnd, L"stdio.lab.walk-yields",
                         (HANDLE)((UINT_PTR)ReadAcquire(&walk_yields) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 25) {
                SetPropW(message->hwnd, L"stdio.lab.copy-active",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_active) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 26) {
                SetPropW(message->hwnd, L"stdio.lab.copy-finished",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&copy_finished) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 28) {
                SetPropW(message->hwnd, L"stdio.lab.walk-device-limit",
                         (HANDLE)((UINT_PTR)ReadAcquire(&walk_device_limit) + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) == 30) {
                DWORD result = install_search_index(HIWORD(message->lParam));
                SetPropW(message->hwnd, L"stdio.lab.index-install", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window && grep_enum_call &&
                       (message->lParam == 31 || message->lParam == 32)) {
                InterlockedIncrement(&grep_generation);
                InterlockedExchange(&grep_enabled, message->lParam == 31);
                InterlockedExchange(&grep_status, E_PENDING);
                InterlockedExchange64(&grep_lookup_us, 0);
                InterlockedExchange64(&grep_candidates_ready, 0);
                InterlockedExchange64(&grep_first_next, 0);
                SetPropW(message->hwnd, L"stdio.lab.index-mode", (HANDLE)(UINT_PTR)1);
            } else if (message->hwnd == search_window && message->lParam == 33) {
                SetPropW(message->hwnd, L"stdio.lab.index-hits",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_hits) + 1));
            } else if (message->hwnd == search_window && message->lParam == 34) {
                DWORD result = remove_search_index();
                SetPropW(message->hwnd, L"stdio.lab.index-remove", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window && message->lParam == 35) {
                DWORD result = (DWORD)ReadAcquire(&grep_status);
                SetPropW(message->hwnd, L"stdio.lab.index-status", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window && message->lParam == 36) {
                SetPropW(message->hwnd, L"stdio.lab.index-lookup-us",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&grep_lookup_us) + 1));
            } else if (message->hwnd == search_window && message->lParam == 51) {
                InterlockedExchange(&grep_pause_started, FALSE);
                InterlockedExchange(&grep_pause_request, TRUE);
                SetPropW(message->hwnd, L"stdio.lab.index-pause", (HANDLE)(UINT_PTR)1);
            } else if (message->hwnd == search_window && message->lParam == 52) {
                SetPropW(message->hwnd, L"stdio.lab.index-paused",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_pause_started) + 1));
            } else if (message->hwnd == search_window && message->lParam == 53) {
                SetPropW(message->hwnd, L"stdio.lab.index-cancellations",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_cancelled_searches) + 1));
            } else if (message->hwnd == search_window && message->lParam == 54) {
                SetPropW(message->hwnd, L"stdio.lab.index-ready-tick",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&grep_candidates_ready) + 1));
            } else if (message->hwnd == search_window && message->lParam == 55) {
                SetPropW(message->hwnd, L"stdio.lab.index-first-next-tick",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&grep_first_next) + 1));
            } else if (message->hwnd == search_window && grep_enum_call && message->lParam == 77) {
                LARGE_INTEGER now = {0};
                AcquireSRWLockExclusive(&grep_roots_lock);
                InterlockedExchange(&grep_observe_roots, FALSE);
                for (size_t i = 0; i < ARRAYSIZE(grep_root_ticks); ++i)
                    InterlockedExchange64(&grep_root_ticks[i], 0);
                ZeroMemory(grep_root_route, sizeof(grep_root_route));
                InterlockedExchange(&grep_folder_calls, 0);
                QueryPerformanceCounter(&now);
                InterlockedExchange64(&grep_root_start, now.QuadPart);
                InterlockedExchange(&grep_observed_roots, 0);
                InterlockedExchange(&grep_observe_roots, TRUE);
                ReleaseSRWLockExclusive(&grep_roots_lock);
                SetPropW(message->hwnd, L"stdio.lab.index-observe-roots", (HANDLE)(UINT_PTR)1);
            } else if (message->hwnd == search_window && message->lParam == 78) {
                SetPropW(message->hwnd, L"stdio.lab.index-roots",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_observed_roots) + 1));
            } else if (message->hwnd == search_window && grep_enum_call && LOWORD(message->lParam) == 79) {
                DWORD result = grep_scope_count ? add_search_scope(HIWORD(message->lParam)) : ERROR_INVALID_STATE;
                SetPropW(message->hwnd, L"stdio.lab.index-add-scope", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) == 80 &&
                       HIWORD(message->lParam) < grep_scope_count) {
                SetPropW(message->hwnd, L"stdio.lab.index-scope-hits",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_scopes[HIWORD(message->lParam)].hits) + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) == 81 &&
                       HIWORD(message->lParam) < grep_scope_count) {
                SetPropW(message->hwnd, L"stdio.lab.index-scope-attempts",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_scopes[HIWORD(message->lParam)].attempts) + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) == 82 &&
                       HIWORD(message->lParam) < grep_scope_count) {
                SetPropW(message->hwnd, L"stdio.lab.index-scope-skipped",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_scopes[HIWORD(message->lParam)].skipped) + 1));
            } else if (message->hwnd == search_window &&
                       (LOWORD(message->lParam) == 83 || LOWORD(message->lParam) == 96) &&
                       HIWORD(message->lParam) < grep_scope_count) {
                DWORD result = enable_search_branches(HIWORD(message->lParam), LOWORD(message->lParam) == 96);
                SetPropW(message->hwnd, L"stdio.lab.index-enable-branches", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) == 84 &&
                       HIWORD(message->lParam) < grep_scope_count) {
                SetPropW(message->hwnd, L"stdio.lab.index-branch-hits",
                         (HANDLE)((UINT_PTR)ReadAcquire(&grep_scopes[HIWORD(message->lParam)].branch_hits) + 1));
            } else if (message->hwnd == search_window &&
                       (LOWORD(message->lParam) == 85 || LOWORD(message->lParam) == 86 ||
                        LOWORD(message->lParam) == 97)) {
                UINT_PTR result = read_grep_branch_stat(HIWORD(message->lParam), LOWORD(message->lParam));
                SetPropW(message->hwnd, L"stdio.lab.index-branch-stat", (HANDLE)(result + 1));
            } else if (message->hwnd == search_window &&
                       (LOWORD(message->lParam) == 87 || LOWORD(message->lParam) == 88) &&
                       HIWORD(message->lParam) < grep_scope_count) {
                DWORD result = simulate_search_volume(HIWORD(message->lParam), LOWORD(message->lParam) == 87);
                SetPropW(message->hwnd, L"stdio.lab.index-simulate-volume", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window &&
                       (LOWORD(message->lParam) == 89 || LOWORD(message->lParam) == 90) &&
                       HIWORD(message->lParam) < grep_scope_count) {
                DWORD result = simulate_grep_volume_events(HIWORD(message->lParam), LOWORD(message->lParam) == 90);
                SetPropW(message->hwnd, L"stdio.lab.index-volume-events", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) == 91 &&
                       HIWORD(message->lParam) < grep_scope_count) {
                UINT_PTR result = MAXDWORD - 1;
                if (TryAcquireSRWLockShared(&grep_lock)) {
                    result = grep_scopes[HIWORD(message->lParam)].index != NULL;
                    ReleaseSRWLockShared(&grep_lock);
                }
                SetPropW(message->hwnd, L"stdio.lab.index-scope-retained", (HANDLE)(result + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) == 92 &&
                       HIWORD(message->lParam) < ARRAYSIZE(grep_root_ticks)) {
                LONG64 start = ReadAcquire64(&grep_root_start);
                LONG64 tick = ReadAcquire64(&grep_root_ticks[HIWORD(message->lParam)]);
                UINT_PTR result = start && tick >= start ?
                    (UINT_PTR)((tick - start) * 1000000 / grep_frequency.QuadPart) + 1 : 0;
                SetPropW(message->hwnd, L"stdio.lab.index-root-first-us", (HANDLE)(result + 1));
            } else if (message->hwnd == search_window && LOWORD(message->lParam) >= 93 &&
                       LOWORD(message->lParam) <= 95 && HIWORD(message->lParam) < ARRAYSIZE(grep_root_route)) {
                size_t letter = HIWORD(message->lParam);
                UINT_PTR result = 0;
                AcquireSRWLockShared(&grep_roots_lock);
                if (LOWORD(message->lParam) == 93)
                    result = grep_root_route[letter].thread;
                else if (LOWORD(message->lParam) == 94)
                    result = (UINT_PTR)grep_root_route[letter].folders_before;
                else if (grep_root_route[letter].query) {
                    size_t first = 0;
                    while (grep_root_route[first].query != grep_root_route[letter].query)
                        ++first;
                    result = first + 1;
                }
                ReleaseSRWLockShared(&grep_roots_lock);
                SetPropW(message->hwnd, L"stdio.lab.index-root-route", (HANDLE)(result + 1));
            } else if (message->hwnd == search_window && (message->lParam == 70 || message->lParam == 76)) {
                DWORD result = ERROR_SUCCESS;
                if (message->lParam == 76 && !search_timer_observer) {
                    search_timer_observer = SetWindowsHookExW(WH_GETMESSAGE, observe_search_timer, NULL, search_thread);
                    if (!search_timer_observer)
                        result = GetLastError();
                }
                search_timer_window = NULL;
                search_timer_retrieved_tick = 0;
                InterlockedExchange64(&search_notify_tick, 0);
                InterlockedExchange64(&search_timer_tick, 0);
                InterlockedExchange64(&search_enum_enter_tick, 0);
                InterlockedExchange64(&search_enum_exit_tick, 0);
                InterlockedExchange(&search_measure_startup, TRUE);
                SetPropW(message->hwnd, L"stdio.lab.search-startup-reset", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == search_window && message->lParam >= 71 && message->lParam <= 74) {
                static volatile LONG64 *const ticks[] = {
                    &search_notify_tick, &search_timer_tick, &search_enum_enter_tick, &search_enum_exit_tick
                };
                SetPropW(message->hwnd, L"stdio.lab.search-startup-tick",
                         (HANDLE)((UINT_PTR)ReadAcquire64(ticks[message->lParam - 71]) + 1));
            } else if (message->hwnd == search_window && message->lParam == 75) {
                SetPropW(message->hwnd, L"stdio.lab.search-startup-tick",
                         (HANDLE)((UINT_PTR)search_timer_retrieved_tick + 1));
            } else if (message->hwnd == copy_window && message->lParam == 37) {
                DWORD result = ERROR_BUSY;
                if (!ReadAcquire(&copy_active)) {
                    InterlockedExchange(&copy_profile_peak, 0);
                    InterlockedExchange64(&copy_profile_first, 0);
                    InterlockedExchange64(&copy_profile_ticks, 0);
                    InterlockedExchange64(&copy_queue_ticks, 0);
                    InterlockedExchange64(&copy_queue_finished, 0);
                    InterlockedExchange64(&copy_item_ticks, 0);
                    InterlockedExchange(&copy_queue_count, 0);
                    InterlockedExchange(&copy_item_count, 0);
                    InterlockedExchange(&copy_profile, TRUE);
                    result = ERROR_SUCCESS;
                }
                SetPropW(message->hwnd, L"stdio.lab.copy-profile-reset", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == copy_window && message->lParam == 38) {
                SetPropW(message->hwnd, L"stdio.lab.copy-profile-first",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&copy_profile_first) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 39) {
                SetPropW(message->hwnd, L"stdio.lab.copy-profile-ticks",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&copy_profile_ticks) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 40) {
                SetPropW(message->hwnd, L"stdio.lab.copy-profile-peak",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_profile_peak) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 41) {
                DWORD result = install_copy_profile_sites();
                SetPropW(message->hwnd, L"stdio.lab.copy-phase-install", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == copy_window && message->lParam == 42) {
                SetPropW(message->hwnd, L"stdio.lab.copy-queue-ticks",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&copy_queue_ticks) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 43) {
                SetPropW(message->hwnd, L"stdio.lab.copy-item-ticks",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&copy_item_ticks) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 44) {
                SetPropW(message->hwnd, L"stdio.lab.copy-queue-count",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_queue_count) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 45) {
                SetPropW(message->hwnd, L"stdio.lab.copy-item-count",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_item_count) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 56) {
                SetPropW(message->hwnd, L"stdio.lab.copy-queue-finished",
                         (HANDLE)((UINT_PTR)ReadAcquire64(&copy_queue_finished) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 57) {
                DWORD result = ERROR_BUSY;
                if (!ReadAcquire(&copy_active)) {
                    InterlockedExchange(&copy_progress_calls, 0);
                    InterlockedExchange(&copy_progress_other_thread, 0);
                    InterlockedExchange(&copy_progress_chunk_starts, 0);
                    InterlockedExchange(&copy_progress_unexpected, 0);
                    InterlockedExchange(&copy_progress_cancel_actions, 0);
                    InterlockedExchange(&copy_progress_pause_actions, 0);
                    InterlockedExchange(&copy_observe_progress, TRUE);
                    result = ERROR_SUCCESS;
                }
                SetPropW(message->hwnd, L"stdio.lab.copy-progress-mode", (HANDLE)((UINT_PTR)result + 1));
            } else if (message->hwnd == copy_window && message->lParam == 59) {
                SetPropW(message->hwnd, L"stdio.lab.copy-progress-calls",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_progress_calls) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 60) {
                SetPropW(message->hwnd, L"stdio.lab.copy-progress-other-thread",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_progress_other_thread) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 61) {
                SetPropW(message->hwnd, L"stdio.lab.copy-progress-start",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_progress_chunk_starts) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 62) {
                SetPropW(message->hwnd, L"stdio.lab.copy-progress-unexpected",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_progress_unexpected) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 66) {
                InterlockedExchange(&copy_slow_progress, TRUE);
                SetPropW(message->hwnd, L"stdio.lab.copy-slow-progress", (HANDLE)(UINT_PTR)1);
            } else if (message->hwnd == copy_window && message->lParam == 67) {
                SetPropW(message->hwnd, L"stdio.lab.copy-progress-cancel-actions",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_progress_cancel_actions) + 1));
            } else if (message->hwnd == copy_window && message->lParam == 68) {
                SetPropW(message->hwnd, L"stdio.lab.copy-progress-pause-actions",
                         (HANDLE)((UINT_PTR)ReadAcquire(&copy_progress_pause_actions) + 1));
            }
        }
    }
    return CallNextHookEx(NULL, code, wparam, lparam);
}

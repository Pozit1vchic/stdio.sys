#define COBJMACROS
#include <shlobj.h>
#include <structuredquery.h>
#include <winioctl.h>
#include <wchar.h>
#include "../src/engine.h"
#include "../src/copy_budget.h"
#include "../src/directory_search.h"
#include "../src/native_stat.h"

static BOOL make_file(const wchar_t *path, const char *data, DWORD length)
{
    HANDLE file = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, 0, NULL);
    DWORD written;
    BOOL ok;
    if (file == INVALID_HANDLE_VALUE)
        return FALSE;
    ok = WriteFile(file, data, length, &written, NULL) && written == length;
    return CloseHandle(file) && ok;
}

static BOOL shell_results_are(IShellItemArray *items, PCWSTR first, PCWSTR second)
{
    DWORD count, i;
    if (!items || FAILED(IShellItemArray_GetCount(items, &count)) || count != (second ? 2u : 1u))
        return FALSE;
    for (i = 0; i < count; ++i) {
        IShellItem *item;
        PWSTR path = NULL;
        if (FAILED(IShellItemArray_GetItemAt(items, i, &item)))
            return FALSE;
        if (SUCCEEDED(IShellItem_GetDisplayName(item, SIGDN_FILESYSPATH, &path))) {
            if (first && !wcscmp(path, first))
                first = NULL;
            else if (second && !wcscmp(path, second))
                second = NULL;
        }
        CoTaskMemFree(path);
        IShellItem_Release(item);
    }
    return !first && !second;
}

static HRESULT query_shell_index_as(IQueryParser *parser, DIRECTORY_SEARCH *search, PCWSTR query,
                                    PCWSTR parsed_query, DIRECTORY_SEARCH_CANCEL cancelled, void *context,
                                    IShellItemArray **items)
{
    IQuerySolution *solution;
    ICondition *condition = NULL;
    HRESULT hr = IQueryParser_Parse(parser, parsed_query, NULL, &solution);
    if (SUCCEEDED(hr)) {
        hr = IQuerySolution_GetQuery(solution, &condition, NULL);
        if (SUCCEEDED(hr))
            hr = directory_search_condition(search, query, condition, FALSE, cancelled, context, items);
        if (condition)
            ICondition_Release(condition);
        IQuerySolution_Release(solution);
    }
    return hr;
}

static HRESULT query_shell_index(IQueryParser *parser, DIRECTORY_SEARCH *search, PCWSTR query,
                                 IShellItemArray **items)
{
    return query_shell_index_as(parser, search, query, query, NULL, NULL, items);
}

static BOOL cancel_search_on_probe(void *context)
{
    unsigned *remaining = context;
    if (*remaining)
        --*remaining;
    return !*remaining;
}

static BOOL combine_search_test(IQueryParser *parser, PCWSTR second_parent, PCWSTR child, PCWSTR same_name)
{
    WCHAR other[MAX_PATH], alias[MAX_PATH], moved[MAX_PATH], moved_alias[MAX_PATH];
    WCHAR replacement[MAX_PATH], after_removal[MAX_PATH];
    DIRECTORY_SEARCH *scopes[4] = {0};
    IQuerySolution *solution = NULL;
    ICondition *condition = NULL;
    IShellItemArray *items = NULL, *before;
    PCWSTR exact = L"System.FileName:=\"ТЕСТ.txt\"";
    DIRECTORY_SEARCH_STATS stats;
    unsigned cancel = 1;
    BOOL renamed = FALSE, replaced = FALSE, ok = FALSE;
    if (swprintf_s(other, ARRAYSIZE(other), L"%ls\\search-other", second_parent) < 0 ||
        swprintf_s(alias, ARRAYSIZE(alias), L"%ls\\тест.txt", other) < 0 ||
        swprintf_s(moved, ARRAYSIZE(moved), L"%ls\\search-other-renamed", second_parent) < 0 ||
        swprintf_s(moved_alias, ARRAYSIZE(moved_alias), L"%ls\\тест.txt", moved) < 0 ||
        swprintf_s(replacement, ARRAYSIZE(replacement), L"%ls\\replacement.txt", other) < 0 ||
        swprintf_s(after_removal, ARRAYSIZE(after_removal), L"%ls\\after-removal.txt", other) < 0 ||
        !CreateDirectoryW(other, NULL))
        return FALSE;
    if (!make_file(alias, "second scope", 12) ||
        FAILED(directory_search_open(child, &scopes[0])) ||
        FAILED(directory_search_open(other, &scopes[1])) ||
        FAILED(directory_search_open(child, &scopes[2])) ||
        FAILED(IQueryParser_Parse(parser, exact, NULL, &solution)) ||
        FAILED(IQuerySolution_GetQuery(solution, &condition, NULL)))
        goto done;
    scopes[3] = scopes[0];
    if (directory_search_combine(scopes, ARRAYSIZE(scopes), exact, condition, NULL, NULL, &items) != S_OK ||
        !shell_results_are(items, same_name, alias))
        goto done;
    before = items;
    if (directory_search_combine(scopes, 2, exact, condition, cancel_search_on_probe, &cancel, &items) !=
            HRESULT_FROM_WIN32(ERROR_CANCELLED) || items != before)
        goto done;
    renamed = MoveFileW(other, moved);
    if (!renamed || !FAILED(directory_search_combine(scopes, 2, exact, condition, NULL, NULL, &items)) ||
        items != before)
        goto done;
    replaced = CreateDirectoryW(other, NULL);
    if (!replaced || !make_file(replacement, "new directory", 13))
        goto done;
    IShellItemArray_Release(items);
    items = NULL;
    if (directory_search_combine(scopes, 2, exact, condition, NULL, NULL, &items) != S_OK ||
        !shell_results_are(items, same_name, NULL))
        goto done;
    IShellItemArray_Release(items);
    items = NULL;
    if (query_shell_index(parser, scopes[1], L"System.FileName:=\"REPLACEMENT.txt\"", &items) != S_OK ||
        !shell_results_are(items, replacement, NULL))
        goto done;
    directory_search_get_stats(scopes[1], &stats);
    if (stats.full_refreshes != 2 || stats.refreshed_directories != 0)
        goto done;
    before = items;
    directory_search_device_removal(scopes[1], TRUE);
    if (query_shell_index(parser, scopes[1], L"System.FileName:=\"replacement.txt\"", &items) !=
            HRESULT_FROM_WIN32(ERROR_NOT_READY) || items != before || !MoveFileW(replacement, after_removal))
        goto done;
    directory_search_device_removal(scopes[1], FALSE);
    IShellItemArray_Release(items);
    items = NULL;
    if (query_shell_index(parser, scopes[1], L"System.FileName:=\"replacement.txt\"", &items) != S_FALSE || items ||
        query_shell_index(parser, scopes[1], L"System.FileName:=\"after-removal.txt\"", &items) != S_OK ||
        !shell_results_are(items, after_removal, NULL))
        goto done;
    directory_search_get_stats(scopes[1], &stats);
    ok = stats.full_refreshes == 3 && stats.refreshed_directories == 0;
done:
    if (items)
        IShellItemArray_Release(items);
    if (condition)
        ICondition_Release(condition);
    if (solution)
        IQuerySolution_Release(solution);
    directory_search_close(scopes[2]);
    directory_search_close(scopes[1]);
    directory_search_close(scopes[0]);
    DeleteFileW(renamed ? moved_alias : alias);
    if (renamed)
        RemoveDirectoryW(moved);
    if (replaced) {
        DeleteFileW(replacement);
        DeleteFileW(after_removal);
    }
    if (!renamed || replaced)
        RemoveDirectoryW(other);
    return ok;
}

static BOOL directory_search_test(PCWSTR root, PCWSTR original, PCWSTR second_parent)
{
    wchar_t renamed[MAX_PATH], child[MAX_PATH], same_name[MAX_PATH];
    DIRECTORY_SEARCH *search = NULL;
    IShellItemArray *items = NULL;
    IQueryParserManager *manager = NULL;
    IQueryParser *parser = NULL;
    PCWSTR exact = L"System.FileName:=\"ТЕСТ.txt\"";
    unsigned cancel_at_snapshot = 3;
    BOOL moved = FALSE, ok = FALSE;
    if (FAILED(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED)))
        return FALSE;
    swprintf_s(renamed, ARRAYSIZE(renamed), L"%ls\\новое.txt", root);
    swprintf_s(child, ARRAYSIZE(child), L"%ls\\search-check", root);
    swprintf_s(same_name, ARRAYSIZE(same_name), L"%ls\\тест.txt", child);
    if (!CreateDirectoryW(child, NULL) || !CreateDirectoryW(same_name, NULL) ||
        FAILED(CoCreateInstance(&CLSID_QueryParserManager, NULL, CLSCTX_INPROC_SERVER,
                                &IID_IQueryParserManager, (void **)&manager)) ||
        FAILED(IQueryParserManager_CreateLoadedParser(manager, L"SystemIndex", GetUserDefaultUILanguage(),
                                                       &IID_IQueryParser, (void **)&parser)) ||
        !combine_search_test(parser, second_parent, child, same_name) ||
        FAILED(directory_search_open(root, &search)) ||
        query_shell_index_as(parser, search, exact, exact, cancel_search_on_probe, &cancel_at_snapshot,
                             &items) != HRESULT_FROM_WIN32(ERROR_CANCELLED) || items ||
        directory_search_has_snapshot(search) ||
        query_shell_index(parser, search, exact, &items) != S_OK ||
        !directory_search_has_snapshot(search) ||
        !shell_results_are(items, original, same_name) ||
        query_shell_index(parser, search, L"System.FileName:~\"тест\"", &items) != E_NOTIMPL ||
        query_shell_index(parser, search, L"System.FileName:=\"тест.txt\" AND System.Size:>1",
                          &items) != E_NOTIMPL ||
        query_shell_index_as(parser, search, exact, L"System.FileName:=\"different.txt\"",
                             NULL, NULL, &items) != E_NOTIMPL ||
        !shell_results_are(items, original, same_name))
        goto done;
    IShellItemArray_Release(items);
    items = NULL;
    moved = MoveFileW(original, renamed);
    if (!moved || query_shell_index(parser, search, exact, &items) != S_OK ||
        !shell_results_are(items, same_name, NULL))
        goto done;
    IShellItemArray_Release(items);
    items = NULL;
    if (query_shell_index(parser, search, L"System.FileName:=\"not-present.txt\"", &items) != S_FALSE ||
        items || query_shell_index(parser, search, L"System.FileName:=\"НОВОЕ.TXT\"", &items) != S_OK)
        goto done;
    directory_search_close(search);
    search = NULL;
    ok = shell_results_are(items, renamed, NULL);
done:
    if (items)
        IShellItemArray_Release(items);
    if (parser)
        IQueryParser_Release(parser);
    if (manager)
        IQueryParserManager_Release(manager);
    directory_search_close(search);
    if (moved && !MoveFileW(renamed, original))
        ok = FALSE;
    RemoveDirectoryW(same_name);
    RemoveDirectoryW(child);
    CoUninitialize();
    return ok;
}

typedef struct {
    ULONGLONG parent;
    unsigned first, alias, extra, unexpected;
} LINK_TEST;

static DWORD check_link(void *context, ULONGLONG parent, const wchar_t *name, DWORD units)
{
    LINK_TEST *links = context;
    if (parent == links->parent && units == 9 && !wmemcmp(name, L"first.bin", units))
        ++links->first;
    else if (parent == links->parent && units == 9 && !wmemcmp(name, L"alias.bin", units))
        ++links->alias;
    else if (parent == links->parent && units == 12 && !wmemcmp(name, L"extra-", 6))
        ++links->extra;
    else
        ++links->unexpected;
    return ERROR_SUCCESS;
}

static BOOL hardlink_id_test(const wchar_t *root)
{
    wchar_t first[MAX_PATH], alias[MAX_PATH], extra[MAX_PATH];
    HANDLE directory, file;
    BY_HANDLE_FILE_INFORMATION parent_info, file_info;
    ULONGLONG id;
    LINK_TEST links = {0};
    BOOL ok = FALSE;
    unsigned created = 0;
    swprintf_s(first, ARRAYSIZE(first), L"%ls\\first.bin", root);
    swprintf_s(alias, ARRAYSIZE(alias), L"%ls\\alias.bin", root);
    directory = CreateFileW(root, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE |
                            FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (directory == INVALID_HANDLE_VALUE)
        return FALSE;
    if (!GetFileInformationByHandle(directory, &parent_info) ||
        !make_file(first, "links", 5) || !CreateHardLinkW(alias, first, NULL))
        goto done;
    file = CreateFileW(first, FILE_READ_ATTRIBUTES, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (file == INVALID_HANDLE_VALUE)
        goto done;
    ok = GetFileInformationByHandle(file, &file_info);
    CloseHandle(file);
    if (!ok)
        goto done;
    id = ((ULONGLONG)file_info.nFileIndexHigh << 32) | file_info.nFileIndexLow;
    links.parent = ((ULONGLONG)parent_info.nFileIndexHigh << 32) | parent_info.nFileIndexLow;
    ok = !ntfs_visit_links(directory, id, check_link, &links) &&
         links.first == 1 && links.alias == 1 && !links.unexpected &&
         DeleteFileW(first);
    if (ok) {
        links.first = links.alias = 0;
        ok = !ntfs_visit_links(directory, id, check_link, &links) &&
             !links.first && links.alias == 1 && !links.unexpected;
    }
    if (ok) {
        for (; created < 40; ++created) {
            swprintf_s(extra, ARRAYSIZE(extra), L"%ls\\extra-%02u.bin", root, created);
            if (!CreateHardLinkW(extra, alias, NULL))
                break;
        }
        links.alias = 0;
        ok = created == 40 && !ntfs_visit_links(directory, id, check_link, &links) &&
             !links.first && links.alias == 1 && links.extra == 40 && !links.unexpected;
    }
done:
    while (created) {
        swprintf_s(extra, ARRAYSIZE(extra), L"%ls\\extra-%02u.bin", root, --created);
        DeleteFileW(extra);
    }
    DeleteFileW(first);
    DeleteFileW(alias);
    CloseHandle(directory);
    return ok;
}

typedef struct {
    unsigned complete_files;
    unsigned failed_files;
    unsigned skipped_files;
    unsigned cancelled_files;
    unsigned incomplete_directories;
    unsigned other;
    HANDLE cancel_after_copy;
} COPY_TEST_REPORT;

static void count_copy_items(void *context, const TREE_COPY_ITEM *item)
{
    COPY_TEST_REPORT *report = context;
    if (!item->source || !item->destination || !item->source_id) {
        ++report->other;
    } else if (!item->directory && item->state == TREE_COPY_COMPLETE &&
               item->effect == TREE_COPY_FILE_COPIED && !item->error) {
        ++report->complete_files;
        if (report->cancel_after_copy)
            SetEvent(report->cancel_after_copy);
    } else if (!item->directory && item->state == TREE_COPY_FAILED &&
               item->effect == TREE_COPY_UNCHANGED && item->error == ERROR_SHARING_VIOLATION) {
        ++report->failed_files;
    } else if (!item->directory && item->state == TREE_COPY_SKIPPED &&
               item->effect == TREE_COPY_UNCHANGED && item->error == ERROR_SHARING_VIOLATION) {
        ++report->skipped_files;
    } else if (!item->directory && item->state == TREE_COPY_CANCELLED &&
               item->effect == TREE_COPY_UNCHANGED && item->error == ERROR_CANCELLED) {
        ++report->cancelled_files;
    } else if (item->directory && item->state == TREE_COPY_INCOMPLETE &&
               item->effect == TREE_COPY_DIRECTORY_CREATED &&
               (item->error == ERROR_SHARING_VIOLATION || item->error == ERROR_CANCELLED)) {
        ++report->incomplete_directories;
    } else {
        ++report->other;
    }
}

static BOOL partial_copy_test(const wchar_t *fixture)
{
    wchar_t source[MAX_PATH], target[MAX_PATH], cancelled[MAX_PATH], path[MAX_PATH];
    TREE_COPY_RESULT summary;
    TREE_RESULT cleanup;
    COPY_TEST_REPORT report = {0};
    TREE_COPY_OPTIONS options = { .report = count_copy_items, .context = &report };
    HANDLE lock = INVALID_HANDLE_VALUE;
    BOOL ok = FALSE;
    swprintf_s(source, ARRAYSIZE(source), L"%ls\\partial", fixture);
    swprintf_s(target, ARRAYSIZE(target), L"%ls\\result", fixture);
    swprintf_s(cancelled, ARRAYSIZE(cancelled), L"%ls\\cancelled", fixture);
    if (!CreateDirectoryW(source, NULL))
        goto done;
    swprintf_s(path, ARRAYSIZE(path), L"%ls\\01.bin", source);
    if (!make_file(path, "completed", 9))
        goto done;
    swprintf_s(path, ARRAYSIZE(path), L"%ls\\02.bin", source);
    if (!make_file(path, "locked", 6))
        goto done;
    lock = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (lock == INVALID_HANDLE_VALUE)
        goto done;
    swprintf_s(path, ARRAYSIZE(path), L"%ls\\03.bin", source);
    if (!make_file(path, "untouched", 9))
        goto done;
    if (copy_new_tree_report(source, target, 1, FALSE, &options, &summary) != ERROR_SHARING_VIOLATION ||
        summary.totals.files != 1 || summary.totals.bytes != 9 || summary.totals.errors != 1 ||
        summary.totals.directories != 0 || summary.directories_created != 1 ||
        summary.files_outcome_unknown || summary.skipped != 1 || summary.cancelled ||
        report.complete_files != 1 || report.failed_files != 1 || report.skipped_files != 1 ||
        report.incomplete_directories != 1 || report.other)
        goto done;
    if (!tree_run(target, FALSE, 1, &cleanup) && cleanup.files == 1 && cleanup.bytes == 9) {
        CloseHandle(lock);
        lock = INVALID_HANDLE_VALUE;
    } else {
        goto done;
    }
    if (copy_new_tree_report(source, target, 1, FALSE, NULL, &summary) != ERROR_ALREADY_EXISTS ||
        summary.directories_created || summary.totals.files)
        goto done;
    ZeroMemory(&report, sizeof(report));
    options.cancel_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!options.cancel_event)
        goto done;
    report.cancel_after_copy = options.cancel_event;
    if (copy_new_tree_report(source, cancelled, 1, FALSE, &options, &summary) != ERROR_CANCELLED ||
        summary.totals.files != 1 || summary.totals.errors || summary.directories_created != 1 ||
        summary.cancelled != 2 || report.complete_files != 1 || report.cancelled_files != 2 ||
        report.incomplete_directories != 1 || report.other)
        goto done;
    if (!tree_run(cancelled, TRUE, 1, &cleanup) &&
        copy_new_tree_report(source, cancelled, 1, FALSE, &options, &summary) == ERROR_CANCELLED &&
        summary.cancelled == 1 && !summary.directories_created &&
        GetFileAttributesW(cancelled) == INVALID_FILE_ATTRIBUTES &&
        copy_new_tree_report(source, cancelled, 1, FALSE, NULL, &summary) == ERROR_SUCCESS &&
        summary.totals.files == 3 && summary.totals.directories == 1 &&
        summary.directories_created == 1)
        ok = TRUE;
done:
    if (options.cancel_event)
        CloseHandle(options.cancel_event);
    if (lock != INVALID_HANDLE_VALUE)
        CloseHandle(lock);
    tree_run(source, TRUE, 1, &cleanup);
    tree_run(target, TRUE, 1, &cleanup);
    tree_run(cancelled, TRUE, 1, &cleanup);
    return ok;
}

static BOOL copy_admission_test(const wchar_t *source, const wchar_t *target)
{
    TREE_COPY_RESULT summary;
    TREE_RESULT cleanup;
    TREE_COPY_OPTIONS options = {0};
    unsigned reservations = 0;
    BOOL ok;
    while (reservations < 4 && copy_budget_try_acquire())
        ++reservations;
    options.cancel_event = CreateEventW(NULL, TRUE, TRUE, NULL);
    ok = reservations && options.cancel_event &&
         copy_new_tree_report(source, target, 1, FALSE, &options, &summary) == ERROR_CANCELLED &&
         !summary.directories_created &&
         copy_new_tree_report(source, target, 1, FALSE, NULL, &summary) == ERROR_BUSY &&
         !summary.directories_created &&
         GetFileAttributesW(target) == INVALID_FILE_ATTRIBUTES;
    if (options.cancel_event)
        CloseHandle(options.cancel_event);
    while (reservations) {
        copy_budget_release();
        --reservations;
    }
    if (ok) {
        TREE_RESULT expected;
        if (tree_run(source, FALSE, 1, &expected))
            return FALSE;
        ok = !copy_new_tree_report(source, target, 1, FALSE, NULL, &summary) &&
             summary.totals.files == expected.files && summary.totals.bytes == expected.bytes;
        if (summary.directories_created && tree_run(target, TRUE, 1, &cleanup))
            ok = FALSE;
    }
    return ok;
}

static BOOL directory_stream_test(const wchar_t *fixture)
{
    wchar_t source[MAX_PATH], child[MAX_PATH], target[MAX_PATH], stream[MAX_PATH];
    TREE_COPY_RESULT summary;
    TREE_RESULT cleanup;
    BOOL ok = FALSE;
    swprintf_s(source, ARRAYSIZE(source), L"%ls\\stream-source", fixture);
    swprintf_s(child, ARRAYSIZE(child), L"%ls\\child", source);
    swprintf_s(target, ARRAYSIZE(target), L"%ls\\stream-target", fixture);
    swprintf_s(stream, ARRAYSIZE(stream), L"%ls:directory-data", source);
    if (!CreateDirectoryW(source, NULL) || !CreateDirectoryW(child, NULL) ||
        !make_file(stream, "dir", 3))
        goto done;
    if (copy_new_tree_report(source, target, 1, FALSE, NULL, &summary) != ERROR_NOT_SUPPORTED ||
        summary.directories_created || GetFileAttributesW(target) != INVALID_FILE_ATTRIBUTES ||
        !DeleteFileW(stream))
        goto done;
    swprintf_s(stream, ARRAYSIZE(stream), L"%ls:directory-data", child);
    if (make_file(stream, "child", 5) &&
        copy_new_tree_report(source, target, 4, FALSE, NULL, &summary) == ERROR_NOT_SUPPORTED &&
        summary.directories_created == 1 && !summary.totals.directories && summary.totals.errors == 1 &&
        !tree_run(target, FALSE, 1, &cleanup) && cleanup.directories == 1)
        ok = TRUE;
done:
    tree_run(source, TRUE, 1, &cleanup);
    tree_run(target, TRUE, 1, &cleanup);
    return ok;
}

static BOOL sparse_copy_test(const wchar_t *root, const wchar_t *tree_copy)
{
    wchar_t source[MAX_PATH], direct[MAX_PATH], nested[MAX_PATH];
    LARGE_INTEGER tail = { .QuadPart = 4 * 1024 * 1024 };
    WIN32_FILE_ATTRIBUTE_DATA info;
    HANDLE file;
    DWORD bytes;
    TREE_RESULT result;
    BOOL prepared;
    swprintf_s(source, ARRAYSIZE(source), L"%ls\\sparse.bin", root);
    swprintf_s(direct, ARRAYSIZE(direct), L"%ls\\sparse-copy.bin", root);
    swprintf_s(nested, ARRAYSIZE(nested), L"%ls\\sparse.bin", tree_copy);
    file = CreateFileW(source, GENERIC_WRITE, 0, NULL, CREATE_NEW, 0, NULL);
    if (file == INVALID_HANDLE_VALUE)
        return FALSE;
    prepared = DeviceIoControl(file, FSCTL_SET_SPARSE, NULL, 0, NULL, 0, &bytes, NULL) &&
               SetFilePointerEx(file, tail, NULL, FILE_BEGIN) &&
               WriteFile(file, "end", 3, &bytes, NULL) && bytes == 3;
    CloseHandle(file);
    return prepared && !plain_copy(source, direct) &&
           GetFileAttributesExW(direct, GetFileExInfoStandard, &info) &&
           (info.dwFileAttributes & FILE_ATTRIBUTE_SPARSE_FILE) && info.nFileSizeLow == tail.LowPart + 3 &&
           !copy_new_tree(root, tree_copy, 4, FALSE, &result) &&
           GetFileAttributesExW(nested, GetFileExInfoStandard, &info) &&
           (info.dwFileAttributes & FILE_ATTRIBUTE_SPARSE_FILE) && info.nFileSizeLow == tail.LowPart + 3;
}

static HRESULT test_command(const wchar_t *dll, const wchar_t *path)
{
    static const CLSID id = {0xf64c0d11, 0xf4c2, 0x4358, {0x80,0x85,0x93,0x10,0x59,0xe2,0x84,0xf6}};
    typedef HRESULT (WINAPI *GET_CLASS_OBJECT)(REFCLSID, REFIID, void **);
    GET_CLASS_OBJECT get_class;
    FARPROC proc;
    HMODULE module;
    IClassFactory *factory = NULL;
    IExplorerCommand *command = NULL;
    IShellItem *item = NULL;
    IShellItemArray *array = NULL;
    LPWSTR title = NULL;
    EXPCMDSTATE state = ECS_HIDDEN;
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(hr))
        return hr;
    module = LoadLibraryExW(dll, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!module) {
        hr = HRESULT_FROM_WIN32(GetLastError());
        CoUninitialize();
        return hr;
    }
    proc = GetProcAddress(module, "DllGetClassObject");
    memcpy(&get_class, &proc, sizeof(proc));
    hr = get_class ? get_class(&id, &IID_IClassFactory, (void **)&factory) : E_NOINTERFACE;
    if (SUCCEEDED(hr))
        hr = IClassFactory_CreateInstance(factory, NULL, &IID_IExplorerCommand, (void **)&command);
    if (SUCCEEDED(hr))
        hr = SHCreateItemFromParsingName(path, NULL, &IID_IShellItem, (void **)&item);
    if (SUCCEEDED(hr))
        hr = SHCreateShellItemArrayFromShellItem(item, &IID_IShellItemArray, (void **)&array);
    if (SUCCEEDED(hr))
        hr = IExplorerCommand_GetState(command, array, FALSE, &state);
    if (SUCCEEDED(hr) && state != ECS_ENABLED)
        hr = E_FAIL;
    if (SUCCEEDED(hr))
        hr = IExplorerCommand_GetTitle(command, array, &title);
    if (SUCCEEDED(hr) && (!title || !wcsstr(title, L"stdio.sys")))
        hr = E_FAIL;
    CoTaskMemFree(title);
    if (array)
        IShellItemArray_Release(array);
    if (item)
        IShellItem_Release(item);
    if (command)
        IExplorerCommand_Release(command);
    if (factory)
        IClassFactory_Release(factory);
    FreeLibrary(module);
    CoUninitialize();
    return hr;
}

int wmain(int argc, wchar_t **argv)
{
    wchar_t cwd[MAX_PATH], root[MAX_PATH], id[40], source[MAX_PATH], copy[MAX_PATH], stream[MAX_PATH];
    wchar_t relative[MAX_PATH], hardlink[MAX_PATH], tree_copy[MAX_PATH], nested[MAX_PATH];
    wchar_t left[MAX_PATH], right[MAX_PATH], payload[MAX_PATH];
    TREE_RESULT result;
    GUID guid;
    HANDLE lock = INVALID_HANDLE_VALUE;
    DWORD chars, collision;
    int status = 1;
    if ((argc != 2 && argc != 3) || FAILED(CoCreateGuid(&guid)))
        return 1;
    chars = GetCurrentDirectoryW(ARRAYSIZE(cwd), cwd);
    if (!chars || chars >= ARRAYSIZE(cwd))
        return 1;
    StringFromGUID2(&guid, id, ARRAYSIZE(id));
    if (swprintf_s(root, ARRAYSIZE(root), L"%ls\\stdio-test-%ls", cwd, id) < 0 ||
        wcslen(root) > MAX_PATH - 40 || !CreateDirectoryW(root, NULL))
        return 1;
    swprintf_s(source, ARRAYSIZE(source), L"%ls\\тест.txt", root);
    swprintf_s(copy, ARRAYSIZE(copy), L"%ls\\copy.txt", root);
    swprintf_s(hardlink, ARRAYSIZE(hardlink), L"%ls\\hardlink.txt", root);
    swprintf_s(tree_copy, ARRAYSIZE(tree_copy), L"%ls-copy", root);
    swprintf_s(nested, ARRAYSIZE(nested), L"%ls\\inside", root);
    swprintf_s(stream, ARRAYSIZE(stream), L"%ls:meta", source);
    if (!make_file(source, "contents", 8) || !make_file(stream, "ads", 3) ||
        !CreateHardLinkW(hardlink, source, NULL) ||
        tree_run(root, FALSE, 0, &result) || result.files != 2 || result.bytes != 16 ||
        FAILED(test_command(argv[1], root))) {
        fputws(L"Enumeration, hard link or Explorer command failed.\n", stderr);
        goto cleanup;
    }
    if (!directory_search_test(root, source, argc == 3 ? argv[2] : root)) {
        fputws(L"Exact Shell result or refresh after rename failed.\n", stderr);
        goto cleanup;
    }
    if (plain_copy(source, copy)) {
        fputws(L"Copy failed.\n", stderr);
        goto cleanup;
    }
    collision = plain_copy(source, copy);
    if (collision != ERROR_FILE_EXISTS && collision != ERROR_ALREADY_EXISTS) {
        fputws(L"Copy or collision handling failed.\n", stderr);
        goto cleanup;
    }
    swprintf_s(stream, ARRAYSIZE(stream), L"%ls:meta", copy);
    lock = CreateFileW(stream, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    char ads[4];
    DWORD read;
    if (lock == INVALID_HANDLE_VALUE || !ReadFile(lock, ads, sizeof(ads), &read, NULL) ||
        read != 3 || memcmp(ads, "ads", 3)) {
        fputws(L"Copy lost the alternate data stream.\n", stderr);
        goto cleanup;
    }
    CloseHandle(lock);
    lock = INVALID_HANDLE_VALUE;
    swprintf_s(left, ARRAYSIZE(left), L"%ls\\left", root);
    swprintf_s(right, ARRAYSIZE(right), L"%ls\\right", root);
    if (!CreateDirectoryW(left, NULL) || !CreateDirectoryW(right, NULL))
        goto cleanup;
    swprintf_s(payload, ARRAYSIZE(payload), L"%ls\\payload.txt", left);
    swprintf_s(stream, ARRAYSIZE(stream), L"%ls:meta", payload);
    if (!make_file(payload, "left", 4) || !make_file(stream, "ads", 3))
        goto cleanup;
    swprintf_s(payload, ARRAYSIZE(payload), L"%ls\\payload.txt", right);
    if (!make_file(payload, "right", 5))
        goto cleanup;
    if (copy_new_tree(root, nested, 4, FALSE, &result) != ERROR_INVALID_PARAMETER ||
        GetFileAttributesW(nested) != INVALID_FILE_ATTRIBUTES ||
        copy_new_tree(root, tree_copy, 4, FALSE, &result) ||
        tree_run(tree_copy, FALSE, 0, &result) ||
        result.files != 5 || result.directories != 3 || result.bytes != 33) {
        fputws(L"Tree copy failed or accepted a destination inside its source.\n", stderr);
        goto cleanup;
    }
    if (!copy_new_tree(root, tree_copy, 1, FALSE, &result)) {
        fputws(L"Tree copy accepted an existing destination.\n", stderr);
        goto cleanup;
    }
    swprintf_s(stream, ARRAYSIZE(stream), L"%ls\\left\\payload.txt:meta", tree_copy);
    lock = CreateFileW(stream, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (lock == INVALID_HANDLE_VALUE || !ReadFile(lock, ads, sizeof(ads), &read, NULL) ||
        read != 3 || memcmp(ads, "ads", 3)) {
        fputws(L"Tree copy lost the alternate data stream.\n", stderr);
        goto cleanup;
    }
    CloseHandle(lock);
    lock = INVALID_HANDLE_VALUE;
    if (tree_run(tree_copy, TRUE, 4, &result)) {
        fputws(L"Tree copy cleanup failed.\n", stderr);
        goto cleanup;
    }
    if (!sparse_copy_test(root, tree_copy) || tree_run(tree_copy, TRUE, 4, &result)) {
        fputws(L"Sparse file copy failed.\n", stderr);
        goto cleanup;
    }
    if (!hardlink_id_test(root)) {
        fputws(L"Could not enumerate hardlink names by file ID.\n", stderr);
        goto cleanup;
    }
    if (!copy_admission_test(root, tree_copy)) {
        fputws(L"Copy admission or retry failed.\n", stderr);
        goto cleanup;
    }
    if (!partial_copy_test(root) || !directory_stream_test(root)) {
        fputws(L"Partial copy, cancellation or directory stream handling failed.\n", stderr);
        goto cleanup;
    }
    lock = CreateFileW(copy, GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (lock == INVALID_HANDLE_VALUE || !tree_run(root, TRUE, 4, &result) ||
        GetFileAttributesW(copy) == INVALID_FILE_ATTRIBUTES) {
        fputws(L"Sharing violation was not preserved.\n", stderr);
        goto cleanup;
    }
    CloseHandle(lock);
    lock = INVALID_HANDLE_VALUE;
    if (!SetFileAttributesW(copy, FILE_ATTRIBUTE_READONLY) || !tree_run(root, TRUE, 1, &result) ||
        GetFileAttributesW(copy) == INVALID_FILE_ATTRIBUTES) {
        fputws(L"Read-only file was not preserved.\n", stderr);
        goto cleanup;
    }
    swprintf_s(relative, ARRAYSIZE(relative), L".\\stdio-test-%ls", id);
    if (!SetFileAttributesW(copy, FILE_ATTRIBUTE_NORMAL) ||
        tree_run(relative, TRUE, 4, &result) || GetFileAttributesW(root) != INVALID_FILE_ATTRIBUTES) {
        fputws(L"Retry did not remove the fixture.\n", stderr);
        goto cleanup;
    }
    status = 0;
cleanup:
    if (lock != INVALID_HANDLE_VALUE)
        CloseHandle(lock);
    if (status) {
        SetFileAttributesW(copy, FILE_ATTRIBUTE_NORMAL);
        tree_run(root, TRUE, 1, &result);
        tree_run(tree_copy, TRUE, 1, &result);
    }
    return status;
}

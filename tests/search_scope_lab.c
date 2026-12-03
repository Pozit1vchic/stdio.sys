#define COBJMACROS
#include <windows.h>
#include <ole2.h>
#include <exdisp.h>
#include <propvarutil.h>
#include <shlobj.h>
#include <structuredquery.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

static HRESULT create_search_pidl(PCWSTR order, PCWSTR name, PIDLIST_ABSOLUTE *pidl)
{
    PIDLIST_ABSOLUTE roots[26] = {0};
    IShellItemArray *scope = NULL;
    ISearchFolderItemFactory *factory = NULL;
    IQueryParserManager *manager = NULL;
    IQueryParser *parser = NULL;
    IQuerySolution *solution = NULL;
    ICondition *condition = NULL;
    wchar_t query[256];
    UINT count = (UINT)wcslen(order);
    HRESULT hr = E_INVALIDARG;
    if (!count || count > ARRAYSIZE(roots) ||
        swprintf_s(query, ARRAYSIZE(query), L"System.FileName:=\"%ls\"", name) < 0)
        return hr;
    for (UINT i = 0; i < count; ++i) {
        wchar_t root[] = {order[i], L':', L'\\', 0};
        if (order[i] < L'A' || order[i] > L'Z') {
            hr = E_INVALIDARG;
            goto done;
        }
        hr = SHParseDisplayName(root, NULL, &roots[i], 0, NULL);
        if (FAILED(hr))
            goto done;
    }
    hr = SHCreateShellItemArrayFromIDLists(count, (PCIDLIST_ABSOLUTE *)roots, &scope);
    if (SUCCEEDED(hr))
        hr = CoCreateInstance(&CLSID_QueryParserManager, NULL, CLSCTX_INPROC_SERVER,
                              &IID_IQueryParserManager, (void **)&manager);
    if (SUCCEEDED(hr))
        hr = IQueryParserManager_CreateLoadedParser(manager, L"SystemIndex", GetUserDefaultUILanguage(),
                                                   &IID_IQueryParser, (void **)&parser);
    if (SUCCEEDED(hr))
        hr = IQueryParser_Parse(parser, query, NULL, &solution);
    if (SUCCEEDED(hr))
        hr = IQuerySolution_GetQuery(solution, &condition, NULL);
    if (SUCCEEDED(hr))
        hr = CoCreateInstance(&CLSID_SearchFolderItemFactory, NULL, CLSCTX_INPROC_SERVER,
                              &IID_ISearchFolderItemFactory, (void **)&factory);
    if (SUCCEEDED(hr))
        hr = ISearchFolderItemFactory_SetScope(factory, scope);
    if (SUCCEEDED(hr))
        hr = ISearchFolderItemFactory_SetCondition(factory, condition);
    if (SUCCEEDED(hr))
        hr = ISearchFolderItemFactory_SetDisplayName(factory, name);
    if (SUCCEEDED(hr))
        hr = ISearchFolderItemFactory_GetIDList(factory, pidl);
done:
    if (factory)
        ISearchFolderItemFactory_Release(factory);
    if (condition)
        ICondition_Release(condition);
    if (solution)
        IQuerySolution_Release(solution);
    if (parser)
        IQueryParser_Release(parser);
    if (manager)
        IQueryParserManager_Release(manager);
    if (scope)
        IShellItemArray_Release(scope);
    for (UINT i = 0; i < count; ++i)
        CoTaskMemFree(roots[i]);
    return hr;
}

static HRESULT navigate_search(HWND window, PCIDLIST_ABSOLUTE pidl)
{
    IShellWindows *windows;
    VARIANT location;
    HRESULT hr = InitVariantFromBuffer(pidl, ILGetSize(pidl), &location);
    if (FAILED(hr))
        return hr;
    hr = CoCreateInstance(&CLSID_ShellWindows, NULL, CLSCTX_LOCAL_SERVER, &IID_IShellWindows,
                          (void **)&windows);
    if (SUCCEEDED(hr)) {
        LONG count = 0;
        hr = IShellWindows_get_Count(windows, &count);
        if (SUCCEEDED(hr)) {
            hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
            for (LONG i = 0; i < count; ++i) {
                VARIANT index = { .vt = VT_I4, .lVal = i };
                IDispatch *dispatch;
                IWebBrowser2 *view;
                if (FAILED(IShellWindows_Item(windows, index, &dispatch)) || !dispatch)
                    continue;
                HRESULT view_result = IDispatch_QueryInterface(dispatch, &IID_IWebBrowser2, (void **)&view);
                IDispatch_Release(dispatch);
                if (FAILED(view_result))
                    continue;
                SHANDLE_PTR handle;
                BOOL same = SUCCEEDED(IWebBrowser2_get_HWND(view, &handle)) && (HWND)handle == window;
                if (same) {
                    VARIANT optional = { .vt = VT_ERROR, .scode = DISP_E_PARAMNOTFOUND };
                    hr = IWebBrowser2_Navigate2(view, &location, &optional, &optional, &optional, &optional);
                }
                IWebBrowser2_Release(view);
                if (same)
                    break;
            }
        }
        IShellWindows_Release(windows);
    }
    VariantClear(&location);
    return hr;
}

int wmain(int argc, wchar_t **argv)
{
    if (argc != 5)
        return 2;
    HWND window = (HWND)(UINT_PTR)_wcstoui64(argv[1], NULL, 16);
    DWORD pid;
    if (!window || window == GetShellWindow() || !GetWindowThreadProcessId(window, &pid) ||
        pid != wcstoul(argv[2], NULL, 10))
        return 2;
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (SUCCEEDED(hr)) {
        PIDLIST_ABSOLUTE pidl = NULL;
        hr = create_search_pidl(argv[3], argv[4], &pidl);
        if (SUCCEEDED(hr))
            hr = navigate_search(window, pidl);
        CoTaskMemFree(pidl);
        CoUninitialize();
    }
    if (FAILED(hr))
        fwprintf(stderr, L"Native search folder failed: 0x%08lX\n", (DWORD)hr);
    return FAILED(hr) ? 1 : 0;
}

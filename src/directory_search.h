#pragma once
#include <shobjidl.h>
#include <structuredquerycondition.h>

typedef struct DIRECTORY_SEARCH DIRECTORY_SEARCH;
typedef BOOL (*DIRECTORY_SEARCH_CANCEL)(void *context);
typedef HRESULT (*DIRECTORY_SEARCH_MATCH)(void *context, PCIDLIST_ABSOLUTE id, PCWSTR path,
                                          DWORD attributes);

/* One local NTFS scope. Serialize calls on a COM-initialized background thread
   using the process token. Release the scope when its search view closes. */
HRESULT directory_search_open(PCWSTR path, DIRECTORY_SEARCH **search);
void directory_search_close(DIRECTORY_SEARCH *search);

/* Suspend directory notifications during device removal. The search owner
   keeps the scope alive while this runs. A cancelled removal allows reopening. */
void directory_search_device_removal(DIRECTORY_SEARCH *search, BOOL pending);

/* Reports whether the last refresh completed. This is not a freshness check. */
BOOL directory_search_has_snapshot(const DIRECTORY_SEARCH *search);

typedef struct {
    ULONGLONG full_refreshes;
    ULONGLONG refreshed_directories;
} DIRECTORY_SEARCH_STATS;

/* Read while holding the same caller synchronization as for a query. */
void directory_search_get_stats(const DIRECTORY_SEARCH *search, DIRECTORY_SEARCH_STATS *stats);

/* Accepts System.FileName:="name" for a recursive scope. The condition must
   retain the input term from the Shell parser for that same query. S_FALSE is an empty result.
   Candidate callers may pass a conjunction containing the exact leaf. They
   must apply the full condition to each candidate before publishing results.
   A failure leaves the output untouched for fallback. The caller owns the array.
   The optional cancellation callback runs synchronously on the calling thread. */
HRESULT directory_search_condition(DIRECTORY_SEARCH *search, PCWSTR query, ICondition *condition,
                                   BOOL candidates_only, DIRECTORY_SEARCH_CANCEL cancelled,
                                   void *context, IShellItemArray **items);

/* The visitor borrows each verified match. Discard collected candidates on failure. */
HRESULT directory_search_visit(DIRECTORY_SEARCH *search, PCWSTR query, ICondition *condition,
                               DIRECTORY_SEARCH_CANCEL cancelled, void *cancel_context,
                               DIRECTORY_SEARCH_MATCH match, void *match_context);

/* Combines up to eight already opened local NTFS scopes. An exact leaf is required.
   The caller serializes access to all scopes and owns the returned array.
   A failure or an empty result leaves the output untouched. More than 256 unique
   results, a changed scope or a cancelled query are reported for stock fallback. */
HRESULT directory_search_combine(DIRECTORY_SEARCH *const *scopes, size_t count, PCWSTR query,
                                 ICondition *condition, DIRECTORY_SEARCH_CANCEL cancelled,
                                 void *context, IShellItemArray **items);

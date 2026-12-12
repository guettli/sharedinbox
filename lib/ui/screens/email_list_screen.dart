import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:sharedinbox/core/models/account.dart';
import 'package:sharedinbox/core/models/email.dart';
import 'package:sharedinbox/core/models/mailbox.dart' show isLocalStarredView;
import 'package:sharedinbox/core/models/user_preferences.dart';
import 'package:sharedinbox/core/repositories/app_log_repository.dart';
import 'package:sharedinbox/core/repositories/email_repository.dart';
import 'package:sharedinbox/core/sync/account_sync_manager.dart'
    show syncErrorKey;
import 'package:sharedinbox/core/utils/format_utils.dart';
import 'package:sharedinbox/di.dart';
import 'package:sharedinbox/ui/screens/email_detail_nav.dart';
import 'package:sharedinbox/ui/theme/spacing.dart';
import 'package:sharedinbox/ui/utils/global_email_search.dart';
import 'package:sharedinbox/ui/widgets/app_drawer.dart';
import 'package:sharedinbox/ui/widgets/app_snackbar.dart';
import 'package:sharedinbox/ui/widgets/duplicate_sent_banner.dart';
import 'package:sharedinbox/ui/widgets/email_thread_list.dart';
import 'package:sharedinbox/ui/widgets/new_compose.dart';

class EmailListScreen extends ConsumerStatefulWidget {
  const EmailListScreen({
    super.key,
    required this.accountId,
    required this.mailboxPath,
  });

  final String accountId;
  final String mailboxPath;

  @override
  ConsumerState<EmailListScreen> createState() => _EmailListScreenState();
}

class _EmailListScreenState extends ConsumerState<EmailListScreen> {
  final _searchController = SearchController();
  List<Email>? _searchResults;
  bool _searchLoading = false;
  bool get _searching => _searchController.text.isNotEmpty;

  // Whether the search is restricted to the current folder. Defaults to true
  // (the historical, folder-only behaviour); when the user deselects the folder
  // chip the query broadens to the account-wide global search. Reset to true
  // whenever the search is cleared so a later query starts folder-scoped again.
  bool _folderScoped = true;

  // Error banner — the kind of error the user dismissed (see [syncErrorKey]).
  // Keyed by kind, not raw text: a partial cycle's message names the failing
  // folders, so comparing text re-popped the banner whenever that set shifted.
  // Reset when sync next succeeds, so a later recurrence is shown again rather
  // than suppressed forever.
  String? _dismissedErrorKey;

  // Once the mailbox has been observed at least once, we treat a later
  // transition to "not found locally" as a server-side deletion and bounce
  // the user back to the account's folder list. The flag prevents an early
  // null (before mailboxes have streamed in) from triggering the redirect.
  bool _mailboxSeen = false;
  bool _gonePending = false;

  late final EmailThreadListController _selection;

  // Pagination: number of threads currently requested from the DB.
  static const _pageSize = 50;
  int _limit = _pageSize;

  // Search pagination: how many results the active search requests. Reset to
  // one page per new query or scope; "Load more" grows it by a page and
  // re-runs the query, so a common term no longer silently stops at 50.
  int _searchLimit = searchPageSize;
  bool _searchLoadingMore = false;
  // Whether the last fetch filled its page (more matches may exist). Kept
  // from the fetch result, not the live list length, so rows a batch action
  // removes locally do not hide "Load more".
  bool _searchLastPageFull = false;

  // Incremented on every search start; stale completions are ignored when the
  // generation has advanced (prevents out-of-order IMAP responses from
  // overwriting fresh results with results for an older query).
  int _searchGeneration = 0;
  // The query whose results are currently settled in _searchResults.
  // Used to skip redundant re-runs when the user presses Enter on an
  // already-settled search (issue #473).
  String? _lastSettledQuery;

  @override
  void initState() {
    super.initState();
    _selection = EmailThreadListController()..addListener(_onSelectionChange);
    _searchController.addListener(() {
      if (_searchController.text.isEmpty) {
        setState(() {
          _searchResults = null;
          _searchLoading = false;
          _lastSettledQuery = null;
          _folderScoped = true;
        });
      }
    });
  }

  @override
  void dispose() {
    _selection
      ..removeListener(_onSelectionChange)
      ..dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onSelectionChange() {
    if (mounted) setState(() {});
  }

  Future<void> _runSearch(String query) async {
    final q = query.trim();
    if (q.isEmpty) {
      setState(() {
        _searchResults = null;
        _lastSettledQuery = null;
      });
      return;
    }
    // Skip if results are already settled for this exact query — prevents the
    // Enter key from re-triggering a search that already completed.
    if (_searchResults != null && !_searchLoading && q == _lastSettledQuery) {
      return;
    }
    final generation = ++_searchGeneration;
    setState(() {
      _searchLoading = true;
      _searchLoadingMore = false;
      _searchLimit = searchPageSize;
    });
    try {
      final results = await _runScopedSearch(q);
      if (mounted && generation == _searchGeneration) {
        setState(() {
          _searchResults = results;
          _searchLastPageFull = results.length >= _searchLimit;
          _lastSettledQuery = q;
        });
      }
    } finally {
      if (mounted && generation == _searchGeneration) {
        setState(() => _searchLoading = false);
      }
    }
  }

  /// Runs the query honouring the current [_folderScoped] setting: the
  /// folder-only local search, or the shared account-wide global search reused
  /// from the global search screen. Requests [_searchLimit] results.
  Future<List<Email>> _runScopedSearch(String query) {
    final repo = ref.read(emailRepositoryProvider);
    // The Starred view holds no mail of its own: search the account.
    if (_folderScoped && !_isStarredView) {
      return repo.searchEmails(
        widget.accountId,
        widget.mailboxPath,
        query,
        limit: _searchLimit,
      );
    }
    return searchEmailsGlobalMerged(
      repo,
      widget.accountId,
      query,
      limit: _searchLimit,
    );
  }

  /// A full page means more matches may exist (same rule as the folder list).
  bool get _searchHasMore => _searchLastPageFull && !_searchLoadingMore;

  /// "Load more" on search results: grows [_searchLimit] by a page and re-runs
  /// the active query. The current results stay on screen (no spinner) so the
  /// list keeps its scroll position; a newer search supersedes this one.
  Future<void> _loadMoreSearchResults() async {
    final query = _searchController.text.trim();
    if (query.isEmpty || _searchLoading || _searchLoadingMore) return;
    final generation = ++_searchGeneration;
    setState(() {
      _searchLoadingMore = true;
      _searchLimit += searchPageSize;
    });
    try {
      final results = await _runScopedSearch(query);
      if (mounted && generation == _searchGeneration) {
        setState(() {
          _searchResults = results;
          _searchLastPageFull = results.length >= _searchLimit;
        });
      }
    } catch (e, stack) {
      unawaited(
        ref.read(appLoggerProvider).warn(
              'search.failed',
              'Loading more search results failed',
              screen: 'EmailListScreen',
              accountId: widget.accountId,
              error: e,
              stack: stack,
            ),
      );
      // Keep the results already shown; the button comes back for a retry.
      if (mounted && generation == _searchGeneration) {
        setState(() => _searchLimit -= searchPageSize);
        context.showAppSnackBar('Could not load more results.');
      }
    } finally {
      if (mounted && generation == _searchGeneration) {
        setState(() => _searchLoadingMore = false);
      }
    }
  }

  void _onSearchChanged(String value) {
    if (value.trim().isNotEmpty) unawaited(_runSearch(value.trim()));
  }

  /// Toggle between folder-only and account-wide search, re-running the active
  /// query so results reflect the new scope immediately.
  void _onScopeChanged(bool folderScoped) {
    if (folderScoped == _folderScoped) return;
    setState(() => _folderScoped = folderScoped);
    final query = _searchController.text.trim();
    if (query.isEmpty) return;
    // The query text is unchanged, so clear the settled marker to force a
    // re-run under the new scope instead of the short-circuit in _runSearch.
    _lastSettledQuery = null;
    unawaited(_runSearch(query));
  }

  /// Watches the cached mailbox for the current folder and, if it disappears
  /// after having been observed at least once (i.e. it was deleted on the
  /// server and pruned from the local DB), bounces the user back to the
  /// account's mailbox list with a one-shot snackbar.
  void _watchForMailboxDeletion() {
    final mailboxAsync = ref.watch(
      mailboxByPathProvider((widget.accountId, widget.mailboxPath)),
    );
    final mailbox = mailboxAsync.value;
    if (mailbox != null) {
      _mailboxSeen = true;
      return;
    }
    if (!_mailboxSeen || _gonePending || !mailboxAsync.hasValue) return;
    _gonePending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.showAppSnackBar(
        'Folder "${widget.mailboxPath}" was deleted on the server.',
      );
      context.go('/accounts/${widget.accountId}/mailboxes');
    });
  }

  @override
  Widget build(BuildContext context) {
    // When sync next succeeds, forget any dismissal so a later error surfaces
    // again. Done via listen rather than in the banner builder so there is no
    // setState scheduled from within build.
    ref.listen(syncLastErrorProvider(widget.accountId), (_, next) {
      if (next.value == null && _dismissedErrorKey != null) {
        setState(() => _dismissedErrorKey = null);
      }
    });
    final repo = ref.watch(emailRepositoryProvider);
    final accountAsync = ref.watch(accountByIdProvider(widget.accountId));
    final prefs =
        ref.watch(userPreferencesProvider).value ?? const UserPreferences();
    final menuAtBottom = prefs.menuPosition == MenuPosition.bottom;
    final selecting = _selection.isSelecting;

    _watchForMailboxDeletion();

    return Scaffold(
      appBar: _buildAppBar(repo, accountAsync, menuAtBottom: menuAtBottom),
      drawer: selecting
          ? null
          : AppDrawer(
              current: AppDrawerSelection.mailbox(
                widget.accountId,
                widget.mailboxPath,
              ),
            ),
      bottomNavigationBar: selecting
          ? buildSelectionBottomBar(
              context,
              ref,
              _selection,
              currentFolderRole: ref
                  .watch(
                    mailboxByPathProvider(
                      (widget.accountId, widget.mailboxPath),
                    ),
                  )
                  .value
                  ?.role,
              onAfterAction: _onAfterBatchAction,
            )
          : (menuAtBottom ? _folderNavBottomBar() : null),
      body: Column(
        children: [
          _buildSyncErrorBanner(),
          DuplicateSentBanner(
            accountId: widget.accountId,
            onMerged: () =>
                ref.read(syncManagerProvider).syncNow(widget.accountId),
          ),
          Expanded(
            child: (_searchResults != null || _searchLoading)
                ? _buildSearchBody()
                : _buildStreamBody(repo),
          ),
        ],
      ),
    );
  }

  PreferredSizeWidget _buildAppBar(
    EmailRepository emailRepo,
    AsyncValue<Account?> accountAsync, {
    required bool menuAtBottom,
  }) {
    if (_selection.isSelecting) {
      return buildDebugSelectionAppBar(context, _selection);
    }

    // For JMAP accounts the mailboxPath stores the opaque server id (e.g. "a"),
    // so resolve to the human-readable name when the mailbox is cached locally.
    final mailbox = ref
        .watch(mailboxByPathProvider((widget.accountId, widget.mailboxPath)))
        .value;
    final title = mailbox?.name ?? widget.mailboxPath;
    return AppBar(
      automaticallyImplyLeading: !menuAtBottom,
      title: Text(title),
      actions: [
        accountAsync.when(
          loading: () => const SizedBox.shrink(),
          error: (_, __) => const SizedBox.shrink(),
          data: (account) => Padding(
            padding: const EdgeInsets.only(right: AppSpacing.xs),
            child: Center(
              child: Text(
                account?.displayName ?? '',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
        ),
        _buildSyncButton(emailRepo),
        IconButton(
          icon: const Icon(Icons.edit),
          tooltip: 'Compose',
          onPressed: () =>
              openNewCompose(context, ref, accountId: widget.accountId),
        ),
        // Not in the Starred view: its mail lives in other folders.
        if (!isLocalStarredView(mailbox))
          PopupMenuButton<String>(
            onSelected: (value) async {
              if (value == 'mark_all_read') {
                await emailRepo.markAllAsRead(
                  widget.accountId,
                  widget.mailboxPath,
                );
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'mark_all_read',
                child: Text('Mark all as read'),
              ),
            ],
          ),
      ],
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(60),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.sm,
            0,
            AppSpacing.sm,
            AppSpacing.sm,
          ),
          child: SearchBar(
            controller: _searchController,
            hintText: 'Search…',
            leading: const Icon(Icons.search),
            trailing: [
              if (_searchController.text.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.clear),
                  tooltip: 'Clear search',
                  onPressed: () => _searchController.clear(),
                ),
              IconButton(
                icon: const Icon(Icons.tune),
                tooltip: 'Advanced search',
                // Hand any text typed here to advanced search as a starting
                // point (seeded as a subject condition the user can refine).
                onPressed: () {
                  final query = _searchController.text.trim();
                  unawaited(
                    context.push(
                      Uri(
                        path: '/accounts/${widget.accountId}/search',
                        queryParameters: query.isEmpty ? null : {'q': query},
                      ).toString(),
                    ),
                  );
                },
              ),
            ],
            onChanged: _onSearchChanged,
            onSubmitted: (value) {
              // Only run the search if results haven't settled yet via
              // onChanged — prevents a second IMAP round-trip from reordering
              // the already-visible results when the user presses Enter.
              if (_searchResults == null && !_searchLoading) {
                unawaited(_runSearch(value));
              }
            },
            textInputAction: TextInputAction.search,
          ),
        ),
      ),
    );
  }

  Widget _buildSyncButton(EmailRepository emailRepo) {
    final isSyncing =
        ref.watch(isSyncingProvider(widget.accountId)).value ?? false;
    final hasError =
        ref.watch(syncLastErrorProvider(widget.accountId)).value != null;
    return IconButton(
      tooltip: isSyncing
          ? 'Syncing…'
          : hasError
              ? 'Sync error'
              : 'Sync',
      icon: isSyncing
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : hasError
              ? const Icon(Icons.sync_problem, color: Colors.red)
              : const Icon(Icons.sync),
      onPressed: isSyncing
          ? null
          : () async {
              try {
                // Trigger the full per-account sync cycle (flushPendingChanges,
                // flushOutbox, syncMailboxes, …) so a manual tap also drains
                // queued offline sends — not just refreshes the current folder.
                ref.read(syncManagerProvider).syncNow(widget.accountId);
                if (_isStarredView) return;
                await emailRepo.syncEmails(
                  widget.accountId,
                  widget.mailboxPath,
                );
              } catch (e) {
                if (!mounted) return;
                context.showAppSnackBar(
                  'Sync failed: ${userErrorMessage(e)}',
                  level: AppLogLevel.error,
                  error: e,
                  duration: const Duration(seconds: 5),
                );
              }
            },
    );
  }

  Widget _folderNavBottomBar() {
    return BottomAppBar(
      child: Row(
        children: [
          Builder(
            builder: (context) => IconButton(
              icon: const Icon(Icons.menu),
              tooltip: 'Open folders',
              onPressed: () => Scaffold.of(context).openDrawer(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBody() {
    return Column(
      children: [
        _buildSearchScopeChip(),
        Expanded(child: _buildSearchResults()),
      ],
    );
  }

  /// A chip that makes the search scope visible and toggleable, so it is clear
  /// that few/no results may just mean the search is limited to this folder.
  /// Selected = folder-only; deselecting broadens to an account-wide search.
  Widget _buildSearchScopeChip() {
    // Resolve the human-readable folder name the same way the app bar does.
    final mailbox = ref
        .watch(mailboxByPathProvider((widget.accountId, widget.mailboxPath)))
        .value;
    final folderName = mailbox?.name ?? widget.mailboxPath;
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.xs,
          AppSpacing.md,
          0,
        ),
        child: FilterChip(
          avatar: Icon(
            _folderScoped ? Icons.folder : Icons.all_inbox,
            size: 18,
          ),
          label: Text(_folderScoped ? folderName : 'All folders'),
          selected: _folderScoped,
          onSelected: _searchLoading ? null : _onScopeChanged,
          tooltip: _folderScoped
              ? 'Searching only "$folderName" — tap to search all folders'
              : 'Searching all folders — tap to search only "$folderName"',
        ),
      ),
    );
  }

  Widget _buildSearchResults() {
    if (_searchLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_searchResults == null) {
      return const Center(child: Text('Type a query and press Enter'));
    }
    if (_searchResults!.isEmpty) {
      return const Center(child: Text('No results'));
    }
    final results = _searchResults!;
    final threads = results.map(EmailThread.fromEmail).toList();
    final account = ref.watch(accountByIdProvider(widget.accountId)).value;
    return EmailThreadList(
      controller: _selection,
      items: threads,
      enableSwipe: false,
      hasMore: _searchHasMore,
      onLoadMore: () => unawaited(_loadMoreSearchResults()),
      // When broadened beyond this folder, label each hit with its folder so
      // account-wide results stay identifiable.
      showLocationLabel: !_folderScoped,
      accountNames: {
        if (account != null)
          widget.accountId: accountDisplayLabel(account, widget.accountId),
      },
      onTap: (t) => unawaited(
        _openSearchResultAndRefresh(
          t.latestEmailId,
          EmailDetailNav.fromEmails(results),
        ),
      ),
    );
  }

  Widget _buildSyncErrorBanner() {
    final errorAsync = ref.watch(syncLastErrorProvider(widget.accountId));
    final error = errorAsync.value;
    if (error == null || syncErrorKey(error) == _dismissedErrorKey) {
      return const SizedBox.shrink();
    }
    return MaterialBanner(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.sm,
        AppSpacing.sm,
        AppSpacing.sm,
      ),
      content: Text(error, maxLines: 2, overflow: TextOverflow.ellipsis),
      leading: Icon(
        Icons.sync_problem,
        color: Theme.of(context).colorScheme.error,
      ),
      backgroundColor: Theme.of(context).colorScheme.errorContainer,
      actions: [
        TextButton(
          onPressed: () {
            ref.read(syncManagerProvider).syncNow(widget.accountId);
          },
          child: const Text('Retry'),
        ),
        TextButton(
          onPressed: () =>
              context.push('/accounts/${widget.accountId}/sync-log'),
          child: const Text('View log'),
        ),
        TextButton(
          onPressed: () =>
              setState(() => _dismissedErrorKey = syncErrorKey(error)),
          child: const Text('Dismiss'),
        ),
      ],
    );
  }

  /// Whether this folder is the server's Starred folder, which is not
  /// synced: its list is the account's starred mail from the local database.
  bool get _isStarredView => isLocalStarredView(
        ref
            .read(
              mailboxByPathProvider((widget.accountId, widget.mailboxPath)),
            )
            .value,
      );

  Widget _buildStreamBody(EmailRepository emailRepo) {
    final starred = isLocalStarredView(
      ref
          .watch(mailboxByPathProvider((widget.accountId, widget.mailboxPath)))
          .value,
    );
    return RefreshIndicator(
      onRefresh: () async {
        // Trigger a background sync cycle immediately.
        ref.read(syncManagerProvider).syncNow(widget.accountId);
        // Also wait for this specific mailbox to sync for immediate feedback
        // (not Starred: its mail comes from the other folders).
        if (_isStarredView) return;
        await emailRepo.syncEmails(widget.accountId, widget.mailboxPath);
      },
      child: EmailThreadList(
        controller: _selection,
        stream: starred
            ? emailRepo.observeStarredThreads(widget.accountId, limit: _limit)
            : emailRepo.observeThreads(
                widget.accountId,
                widget.mailboxPath,
                limit: _limit,
              ),
        showFolderLabel: starred,
        enablePagination: true,
        onLoadMore: () => setState(() => _limit += _pageSize),
      ),
    );
  }

  Future<void> _openSearchResultAndRefresh(
    String emailId,
    EmailDetailNav nav,
  ) async {
    await context.push(
      '/accounts/${widget.accountId}/mailboxes'
      '/${Uri.encodeComponent(widget.mailboxPath)}'
      '/emails/${Uri.encodeComponent(emailId)}',
      extra: nav,
    );
    await _refreshSearchAndPopIfEmpty();
  }

  Future<void> _refreshSearchAndPopIfEmpty() async {
    if (!mounted || !_searching) return;
    final query = _searchController.text.trim();
    final remaining = await _runScopedSearch(query);
    if (!mounted) return;
    if (remaining.isEmpty) {
      if (context.canPop()) {
        context.pop();
        return;
      }
      _searchController.clear();
      return;
    }
    setState(() {
      _searchResults = remaining;
      _searchLastPageFull = remaining.length >= _searchLimit;
    });
  }

  void _onAfterBatchAction(List<String> actedThreadIds) {
    if (!_searching || !mounted) return;

    // Filter acted-on emails out of the local results immediately. Calling
    // searchEmails would still return them because the delete is only
    // enqueued — not yet applied to the local DB.
    final actedSet = actedThreadIds.toSet();
    final remaining = (_searchResults ?? [])
        .where((e) => !actedSet.contains(e.threadId ?? e.id))
        .toList();
    if (remaining.isEmpty) {
      if (context.canPop()) {
        context.pop();
        return;
      }
      _searchController.clear();
      return;
    }
    setState(() => _searchResults = remaining);
  }
}

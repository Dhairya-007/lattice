/// The grid's single source of truth.
library;

import 'dart:async';

import 'aggregate.dart';
import 'column.dart';
import 'data_source.dart';
import 'decoration.dart';
import 'editing.dart';
import 'export.dart';
import 'fetch.dart';
import 'filter.dart';
import 'group.dart';
import 'history.dart';
import 'layout.dart';
import 'paste.dart';
import 'notifier.dart';
import 'query.dart';
import 'rows.dart';
import 'selection.dart';
import 'sort.dart';
import 'stacked_header.dart';
import 'tree.dart';
import 'view_state.dart';

/// Owns every piece of grid state and the pipeline that turns it into rows.
///
/// A UI adapter is meant to be a thin shell over this: listen for changes,
/// read [visibleRows] and [layoutFor], and call these methods from gestures.
/// All of the behaviour a data grid is judged on lives here, in plain Dart
/// that can be unit tested without pumping a single frame.
class GridController<T> with GridChangeNotifier {
  GridController({
    required List<GridColumn<T>> columns,
    required LatticeDataSource<T> dataSource,
    List<SortSpec> sorts = const [],
    List<GroupSpec> groups = const [],
    List<Aggregation> aggregations = const [],
    Filter? filter,
    SelectionMode selectionMode = SelectionMode.multiRow,
    List<HeaderRow> stackedHeaders = const [],
    int frozenRowCount = 0,
    int frozenRowCountBottom = 0,
    int? pageSize,
    bool groupsExpandedByDefault = true,
    this.columnFit = ColumnFit.none,
    this.rowKey,
    this.fetchDebounce,
    this.keepRowsOnError = false,
    this.lazyGrouping = false,
    this.tree,
    bool treeExpandedByDefault = true,
    this.loadMoreSize,
    this.detailHeight,
    this.detailLoader,
  })  : _columns = List<GridColumn<T>>.of(columns),
        _dataSource = dataSource,
        _sorts = List<SortSpec>.of(sorts),
        _groups = List<GroupSpec>.of(groups),
        _aggregations = List<Aggregation>.of(aggregations),
        _filter = filter,
        _stackedHeaders = List<HeaderRow>.of(stackedHeaders),
        _frozenRowCount = frozenRowCount,
        _frozenRowCountBottom = frozenRowCountBottom,
        _pageSize = pageSize,
        selection = SelectionState(mode: selectionMode),
        expansion =
            GroupExpansionState(expandedByDefault: groupsExpandedByDefault),
        treeExpansion =
            GroupExpansionState(expandedByDefault: treeExpandedByDefault) {
    assert(
      tree == null || rowKey != null,
      'A tree needs a rowKey: a branch is remembered by the identity of the '
      'rows above it.',
    );
    assert(_noDuplicateFields(_columns));
    assert(() {
      // The setter validates; the constructor used not to, so a grid built
      // with a broken band only reported it if someone assigned the bands
      // again later.
      final problems = describeHeaderProblems<T>(_stackedHeaders, _columns);
      if (problems.isNotEmpty) {
        throw StateError('Stacked headers:\n  ${problems.join('\n  ')}');
      }
      return true;
    }());
    _dataSource.columns = columnsByField;
    _dataSource.addListener(_onSourceChanged);
    refresh();
  }

  /// Whether every column names a different field.
  ///
  /// Two columns with one field is not a layout choice: `columnsByField`
  /// keeps one of them, so the other silently loses its filters, its sort and
  /// its editing. Accepting it quietly was the bug.
  static bool _noDuplicateFields<T>(List<GridColumn<T>> columns) {
    final seen = <String>{};
    final duplicates = <String>{};
    for (final column in columns) {
      if (!seen.add(column.field)) duplicates.add(column.field);
    }
    if (duplicates.isEmpty) return true;
    throw ArgumentError(
      'Two columns cannot share a field: ${duplicates.join(', ')}. '
      'A field is a column\'s identity - its filters, its sort and its '
      'saved width are all keyed on it.',
    );
  }

  List<GridColumn<T>> _columns;
  LatticeDataSource<T> _dataSource;

  List<SortSpec> _sorts;
  List<GroupSpec> _groups;
  final List<Aggregation> _aggregations;
  Filter? _filter;
  final Map<String, FilterCondition> _columnFilters = {};
  String _search = '';
  int? _pageSize;
  int _pageIndex = 0;

  final Map<String, double> _columnWidths = {};
  List<HeaderRow> _stackedHeaders;
  int _frozenRowCount;
  int _frozenRowCountBottom;

  GridResult<T>? _result;
  List<GridRow<T>> _visibleRows = const [];
  bool _loading = false;
  Object? _error;
  int _fetchToken = 0;

  EditSession<T>? _edit;

  /// Row and cell selection.
  final SelectionState selection;

  /// Which group headers are open.
  final GroupExpansionState expansion;

  /// Which tree branches are open, keyed by [DataGridRow.treePath].
  ///
  /// Separate from [expansion] because a grid can be grouped or a tree but
  /// the two states mean different things, and closing a group should not
  /// close a branch that happens to share a key.
  final GroupExpansionState treeExpansion;

  /// The parent/child hierarchy among the rows, if there is one.
  ///
  /// Null for a flat grid. Ignored while the grid is grouped: a tree inside a
  /// group is two hierarchies drawn in one column of indentation, which
  /// cannot be read.
  final TreeSpec<T>? tree;

  /// Whether rows are being shown as a tree, i.e. [tree] is set and the grid
  /// is not grouped.
  bool get isTree => tree != null && !isGrouped;

  /// How spare horizontal space is used.
  ColumnFit columnFit;

  /// How long to wait before sending a coalescing refresh, or null for none.
  ///
  /// Applies to the interactions a user drives a character at a time - the
  /// search box and the filter row - and only to a source that is not local.
  /// A few hundred milliseconds turns a typed word into one request.
  Duration? fetchDebounce;

  /// Height of the panel [toggleDetail] opens under a row, or null when the
  /// grid has no detail panels.
  ///
  /// A fixed height rather than a measured one, because row offsets are a
  /// prefix-sum table and a table cannot wait for a layout pass. An
  /// application that needs per-row heights can vary them through the
  /// adapter's own row-height builder, keyed off [DetailGridRow].
  final double? detailHeight;

  /// Fetches what a detail panel shows, when that is not already in the row.
  ///
  /// Called when the panel opens, not when the row is built: opening is the
  /// user asking for it, and a grid of 50 rows would otherwise fire 50
  /// requests for panels nobody looked at.
  final Future<Object?> Function(T row)? detailLoader;

  /// Which rows have their detail panel open, keyed by [rowKey].
  final Set<Object> _openDetails = <Object>{};

  /// Whether detail panels are available at all: a height was given and rows
  /// can be recognised.
  bool get hasDetailPanels => detailHeight != null && rowKey != null;

  /// Whether the panel under the row with this identity is open.
  bool isDetailOpen(Object key) => _openDetails.contains(key);

  /// Identities of the rows whose panels are open, for a saved view.
  Set<Object> get openDetails => Set.unmodifiable(_openDetails);

  /// Opens or closes the panel under [key], which is a [rowKey] value.
  ///
  /// Keyed by identity rather than by index for the reason the selection is:
  /// a panel the user opened belongs to a row, and a sort must not move it
  /// onto a different one.
  void toggleDetail(Object key) {
    if (!_openDetails.remove(key)) {
      _openDetails.add(key);
      _requestDetail(key);
    }
    _reapply();
  }

  void setDetailOpen(Object key, bool open) {
    final changed = open ? _openDetails.add(key) : _openDetails.remove(key);
    if (!changed) return;
    if (open) _requestDetail(key);
    _reapply();
  }

  // -- Detail payloads ------------------------------------------------------

  final Map<Object, Object?> _detailPayloads = <Object, Object?>{};
  final Set<Object> _detailLoading = <Object>{};
  final Map<Object, Object> _detailErrors = <Object, Object>{};
  final Map<Object, int> _detailTokens = <Object, int>{};
  int _detailToken = 0;

  /// Whether panels get their contents from [detailLoader].
  bool get hasLazyDetails => detailLoader != null && rowKey != null;

  /// What the loader returned for this row, or null when it has not returned.
  ///
  /// Cached once loaded, so closing and reopening a panel is instant. A caller
  /// that wants it fetched again says so with [invalidateDetail]; nothing here
  /// treats closing a panel as a reason to throw the contents away.
  Object? detailPayload(Object key) => _detailPayloads[key];

  /// Whether this row's panel has its contents.
  bool hasDetailPayload(Object key) => _detailPayloads.containsKey(key);

  /// Whether the grid is waiting for this row's panel contents.
  bool isDetailLoading(Object key) => _detailLoading.contains(key);

  /// Error from the last attempt to load this row's panel, if it failed.
  ///
  /// Per row, not on [error]: one panel that would not load is not a failure
  /// of the grid, and showing it as one would blank a table that is perfectly
  /// readable.
  Object? detailError(Object key) => _detailErrors[key];

  /// Forgets a row's panel contents, so they are fetched again next time it
  /// opens — or immediately, if it is open now.
  void invalidateDetail(Object key) {
    _detailPayloads.remove(key);
    _detailErrors.remove(key);
    // Dropping the token abandons any request still in flight: its result is
    // discarded on arrival. The loading flag has to go with it, or the key
    // stays "loading" forever and can never be asked for again — the request
    // that would clear it is the one that was just abandoned.
    _detailTokens.remove(key);
    _detailLoading.remove(key);
    if (_openDetails.contains(key)) _requestDetail(key);
    notifyListeners(changes: const {GridChange.rows});
  }

  /// Forgets every panel's contents, refetching the ones that are open.
  void invalidateAllDetails() {
    _detailPayloads.clear();
    _detailErrors.clear();
    _detailTokens.clear();
    _detailLoading.clear();
    for (final key in _openDetails) {
      _requestDetail(key);
    }
    notifyListeners(changes: const {GridChange.rows});
  }

  void _requestDetail(Object key) {
    final loader = detailLoader;
    final identity = rowKey;
    if (loader == null || identity == null) return;
    if (_detailPayloads.containsKey(key)) return;
    if (_detailLoading.contains(key)) return;
    // A panel that failed is not retried on every open: the user asked once
    // and got an error, and a row that reliably fails would otherwise send a
    // request per tap. invalidateDetail is how you ask again.
    if (_detailErrors.containsKey(key)) return;
    final row = _rowForKey(key);
    if (row == null) return;

    final token = ++_detailToken;
    _detailTokens[key] = token;
    _detailLoading.add(key);
    unawaited(_loadDetail(row, key, token, loader));
  }

  Future<void> _loadDetail(
    T row,
    Object key,
    int token,
    Future<Object?> Function(T row) loader,
  ) async {
    try {
      final payload = await loader(row);
      // A panel closed and reopened while the first request was in flight has
      // a newer token; applying this one would show the older answer.
      if (isDisposed || _detailTokens[key] != token) return;
      _detailPayloads[key] = payload;
    } on FetchCancelled {
      return;
    } catch (error) {
      if (isDisposed || _detailTokens[key] != token) return;
      _detailErrors[key] = error;
    } finally {
      // Only the request that still owns the key clears its loading flag. A
      // superseded request clearing it would say "not loading" while the
      // request that replaced it is still out.
      if (_detailTokens[key] == token) {
        _detailLoading.remove(key);
        if (!isDisposed) notifyListeners(changes: const {GridChange.rows});
      }
    }
  }

  T? _rowForKey(Object key) {
    final identity = rowKey;
    if (identity == null) return null;
    final candidates = _dataSource.localRows ?? _result?.rows ?? const [];
    for (final row in candidates) {
      if (identity(row) == key) return row;
    }
    return null;
  }

  void closeAllDetails() {
    if (_openDetails.isEmpty) return;
    _openDetails.clear();
    _reapply();
  }

  /// How many rows a [loadMore] asks for, or null to page instead.
  ///
  /// Setting it turns the grid into an infinite list: the first fetch asks
  /// for this many rows and each [loadMore] appends another slice, rather
  /// than one page replacing the last. Paging and loading more are the same
  /// request with different book-keeping, so a grid does one or the other -
  /// [pageSize] is ignored while this is set.
  final int? loadMoreSize;

  /// Whether the grid is accumulating slices rather than paging.
  bool get isInfinite => loadMoreSize != null && loadMoreSize! > 0;

  /// Whether grouping may be resolved one group at a time by the source.
  ///
  /// Grouping otherwise needs every matching row, because the grid counts the
  /// groups itself - so grouping a million-row backend downloads a million
  /// rows. With this on, and a source whose
  /// [LatticeDataSource.supportsLazyGroups] is true, the query asks for
  /// headers and counts only and each group's contents are fetched when it is
  /// opened. Pair it with `groupsExpandedByDefault: false`, or the first
  /// render asks for every group at once and the saving is lost.
  final bool lazyGrouping;

  /// Whether a failed fetch keeps the rows it was replacing.
  ///
  /// Off by default, because stale rows presented as current are a worse lie
  /// than an empty grid. Turn it on for a dashboard that polls, where one
  /// dropped response should not blank the screen; show [error] alongside
  /// them so the user knows what they are looking at is not fresh.
  bool keepRowsOnError;

  /// Recognises a row across rebuilds: a primary key, not a position.
  ///
  /// Everything the user has aimed at a particular row - the selection, the
  /// active cell, an open edit session - is stored as a row index, because an
  /// index is what an adapter renders. An index is a position, so without a
  /// way to recognise the row it pointed at, re-sorting or a background
  /// refresh silently moves the user's selection onto a different row.
  ///
  /// Supply this and those indices are rewritten to wherever the rows went.
  /// Leave it null and the old positional behaviour applies, which is correct
  /// only for a grid whose order never changes under the user.
  ///
  /// The key must be stable for the life of a row and must implement `==` and
  /// `hashCode` - a `String` id, an `int`, or a record of both for a composite
  /// key. Frozen rows stay positional on purpose: see [frozenRowCount].
  final Object Function(T row)? rowKey;

  /// Whether rows can be recognised across rebuilds, i.e. [rowKey] was given.
  bool get hasRowIdentity => rowKey != null;

  /// The identity of [row], or null when no [rowKey] was supplied.
  Object? keyFor(T row) => rowKey?.call(row);

  // -- Read-only view of the state ------------------------------------------

  List<GridColumn<T>> get columns => List.unmodifiable(_columns);

  /// Columns taking part in layout, in the order they appear on screen.
  ///
  /// Pinning moves a column on screen without moving it in the column list,
  /// so this is [orderColumnsForDisplay] over the declared columns rather
  /// than the list itself. Keyboard navigation, range selection and export
  /// all read this, which is what keeps them agreeing with the screen.
  List<GridColumn<T>> get visibleColumns => orderColumnsForDisplay<T>(_columns);

  Map<String, GridColumn<T>>? _byField;

  /// The columns by field.
  ///
  /// Cached, because this is read on paths that run per cell: conditional
  /// formatting over a 40x200 viewport asked for a column 8,000 times a
  /// frame, and both this and [column] walked or rebuilt the whole list every
  /// time - 13.5ms of a 16.7ms frame. The cache is dropped whenever the
  /// columns change.
  Map<String, GridColumn<T>> get columnsByField =>
      _byField ??= {for (final c in _columns) c.field: c};

  GridColumn<T>? column(String field) => columnsByField[field];

  /// Drops the by-field cache. Called by everything that changes [_columns].
  void _columnsChanged() => _byField = null;

  LatticeDataSource<T> get dataSource => _dataSource;

  /// What the current source can do, as it declares it.
  ///
  /// An adapter reads this to stop offering what cannot be honoured, rather
  /// than inferring it from the source's type.
  SourceCapabilities get sourceCapabilities => _dataSource.capabilities;

  List<SortSpec> get sorts => List.unmodifiable(_sorts);
  List<GroupSpec> get groups => List.unmodifiable(_groups);
  List<Aggregation> get aggregations => List.unmodifiable(_aggregations);
  Filter? get filter => _filter;
  Map<String, FilterCondition> get columnFilters =>
      Map.unmodifiable(_columnFilters);

  /// Fields that something in the current state refers to and the grid has no
  /// column for.
  ///
  /// Those filters, sorts and groupings are kept but left out of the query,
  /// so an adapter can offer to clear them - the header they belonged to is
  /// gone, so the user cannot.
  Set<String> get inactiveFields {
    final known = columnsByField;
    return {
      for (final field in {
        ...?_filter?.fields,
        ..._columnFilters.keys,
        for (final s in _sorts) s.field,
        for (final g in _groups) g.field,
      })
        if (!known.containsKey(field)) field,
    };
  }

  String get search => _search;

  /// The rows to render, group headers included.
  List<GridRow<T>> get visibleRows => _visibleRows;

  int get rowCount => _visibleRows.length;

  /// Rows that matched the current filters, before paging.
  int get matchedCount => _result?.matchedCount ?? 0;

  /// Rows in the source, before any filtering.
  int get totalCount => _result?.totalCount ?? 0;

  /// Grid-wide aggregates for a summary footer.
  AggregateResult get aggregates =>
      _result?.aggregates ?? const AggregateResult.empty();

  bool get isLoading => _loading;

  /// Error thrown by the last fetch, if it failed.
  Object? get error => _error;

  /// Whether the rows on screen are left over from before a failed fetch.
  ///
  /// Only ever true with [keepRowsOnError] set, which is the mode that asks
  /// for exactly that. Without it a failed fetch clears the result, so the
  /// counts and aggregates cannot go on describing rows that are gone.
  bool get isStale => _error != null && _result != null;

  bool get isGrouped => _groups.isNotEmpty;

  bool get isEmpty => !_loading && _visibleRows.isEmpty;

  /// The in-flight cell edit, if the grid is editing.
  EditSession<T>? get editSession => _edit;

  // -- Paging ---------------------------------------------------------------

  int? get pageSize => _pageSize;
  int get pageIndex => _pageIndex;

  /// How many pages the current result has.
  ///
  /// Always 1 while grouped: grouping needs every matching row, because a
  /// header counts its group, so [query] asks for all of them and paging has
  /// nothing to turn. Advertising three pages that `nextPage` could not turn
  /// was worse than saying there is one.
  int get pageCount {
    final size = _pageSize;
    if (size == null || size <= 0 || isGrouped) return 1;
    final count = (matchedCount / size).ceil();
    return count < 1 ? 1 : count;
  }

  bool get hasNextPage => _pageIndex < pageCount - 1;
  bool get hasPreviousPage => _pageIndex > 0;

  /// Sets the page size, keeping the first row of the current page in view
  /// rather than jumping back to the top.
  void setPageSize(int? size) {
    if (_pageSize == size) return;
    final firstRow = _pageSize == null ? 0 : _pageIndex * _pageSize!;
    _pageSize = size;
    _pageIndex = size == null || size <= 0 ? 0 : firstRow ~/ size;
    refresh();
  }

  void goToPage(int index) {
    final clamped = index.clamp(0, pageCount - 1);
    if (clamped == _pageIndex) return;
    _pageIndex = clamped;
    refresh();
  }

  void nextPage() => goToPage(_pageIndex + 1);
  void previousPage() => goToPage(_pageIndex - 1);

  // -- Query building -------------------------------------------------------

  /// The query the current state describes.
  GridQuery get query {
    final known = columnsByField;
    bool isKnown(String field) => known.containsKey(field);
    final conditions = <Filter>[
      // A filter on a column that is no longer here would test a field no
      // row answers to, which hides every row - and with the header gone
      // there is nothing left to clear it from. The condition is kept in
      // state and left out of the query, so putting the column back brings
      // its filter back too.
      if (pruneFilter(_filter, isKnown) case final pruned?) pruned,
      for (final condition in _columnFilters.values)
        if (!condition.isEmpty && isKnown(condition.field)) condition,
    ];
    final size = _pageSize;
    return GridQuery(
      sorts: [
        for (final sort in _sorts)
          if (isKnown(sort.field)) sort,
      ],
      filter: conditions.isEmpty
          ? null
          : (conditions.length == 1
              ? conditions.first
              : FilterGroup.and(conditions)),
      search: _search,
      searchFields: [
        for (final c in visibleColumns)
          if (c.filterable) c.field,
      ],
      groups: [
        for (final group in _groups)
          if (isKnown(group.field)) group,
      ],
      aggregations: _aggregations,
      // Infinite mode asks for one slice at a time, from where the last one
      // ended. It used to ask from the top for everything loaded so far, so
      // ten slices of 100 transferred 5,500 rows to show 1,000 - O(n^2)
      // against a remote API, and the whole list re-sorted on every scroll.
      // A query change starts again from the top, because a slice fetched
      // under the old order describes rows that are no longer there.
      offset: isInfinite
          ? (_appending ? _loadedRows.length : 0)
          : (size == null || size <= 0 || isGrouped ? 0 : _pageIndex * size),
      limit: isGrouped
          ? null
          : (isInfinite
              ? loadMoreSize
              : (size != null && size > 0 ? size : null)),
      lazyGroups: isLazilyGrouped,
    );
  }

  /// Re-runs the query and rebuilds [visibleRows].
  ///
  /// Concurrent fetches are token-guarded, so a slow response from an earlier
  /// query can never overwrite the result of a newer one, and the superseded
  /// fetch is handed a cancelled [FetchSignal] so a source that honours it
  /// can stop work it no longer has to finish.
  ///
  /// With [coalesce] true and [fetchDebounce] set, the fetch is deferred and
  /// folded into any other coalescing refresh that arrives inside the window.
  /// That is what keeps a filter row from sending one request per keystroke.
  /// A local source is never debounced: it answers inside the frame, so
  /// delaying it would only make typing feel slow.
  Future<void> refresh({bool coalesce = false}) {
    final delay = fetchDebounce;
    if (coalesce &&
        delay != null &&
        delay > Duration.zero &&
        !_dataSource.isLocal) {
      // The in-flight request is answering a query the user has already moved
      // on from.
      _cancelFetch('superseded by a newer query');
      _debounceTimer?.cancel();
      final completer = _debounced ??= Completer<void>();
      _loading = true;
      _error = null;
      notifyListeners(changes: const {GridChange.status});
      _debounceTimer = Timer(delay, () {
        _debounceTimer = null;
        _debounced = null;
        _fetch().whenComplete(() {
          if (!completer.isCompleted) completer.complete();
        });
      });
      return completer.future;
    }
    _debounceTimer?.cancel();
    _debounceTimer = null;
    // A direct refresh answers the coalesced one too. Cancelling the timer
    // without completing the future left every caller awaiting the debounced
    // refresh hanging forever.
    final pending = _debounced;
    _debounced = null;
    final fetch = _fetch();
    if (pending == null) return fetch;
    return fetch.whenComplete(() {
      if (!pending.isCompleted) pending.complete();
    });
  }

  Timer? _debounceTimer;
  Completer<void>? _debounced;
  FetchSignal? _signal;

  /// Whether a debounced refresh is waiting to be sent.
  bool get isFetchPending => _debounceTimer != null;

  // -- Loading more ---------------------------------------------------------

  /// Rows gathered so far in infinite mode, slice by slice.
  List<T> _loadedRows = const [];

  /// Whether the fetch being built is appending a slice rather than starting
  /// the list again.
  bool _appending = false;

  /// Whether the source has said there is nothing left.
  bool _exhausted = false;

  bool _loadingMore = false;

  /// How many rows have been gathered in infinite mode.
  int get loadedRowCount => _loadedRows.length;

  /// Whether a [loadMore] is in flight, for a spinner at the tail.
  bool get isLoadingMore => _loadingMore;

  /// Whether asking for more rows would do anything.
  ///
  /// False while one request is already out, so a scroll that reaches the end
  /// twice in two frames asks once.
  bool get canLoadMore {
    if (!isInfinite || isGrouped || _loadingMore || _exhausted) return false;
    final capabilities = _dataSource.capabilities;
    if (!capabilities.supportsLoadMore) return false;
    // A local source knows its own total; a remote one answers for itself.
    if (capabilities.isLocal) return _loadedRows.length < matchedCount;
    return _dataSource.hasMore || _loadedRows.length < matchedCount;
  }

  /// Appends another slice of rows.
  ///
  /// Returns when the rows are on screen, or immediately if there is nothing
  /// to ask for. The adapter calls this when the viewport reaches the end;
  /// the engine owns how much to ask for and when asking is pointless.
  Future<void> loadMore() async {
    if (!canLoadMore) return;
    _loadingMore = true;
    _appending = true;
    notifyListeners(changes: const {GridChange.status});
    try {
      await _fetch();
    } finally {
      _appending = false;
      _loadingMore = false;
      if (!isDisposed) {
        notifyListeners(changes: const {GridChange.status});
      }
    }
  }

  /// Forgets the current position in the data: the page, and any slices
  /// accumulated by [loadMore].
  ///
  /// Called by everything that changes which rows match or in what order,
  /// because a slice fetched under the old query describes rows that are no
  /// longer in those positions.
  void _resetPaging() {
    _pageIndex = 0;
    if (isInfinite) {
      _loadedRows = const [];
      _exhausted = false;
    }
  }

  /// Drops back to the first slice, as a pull-to-refresh does.
  ///
  /// The gesture belongs to the adapter; what it means - forget what was
  /// accumulated and ask again - belongs here.
  Future<void> reload() {
    if (isInfinite) {
      _loadedRows = const [];
      _exhausted = false;
    }
    // Everything fetched a piece at a time is refetched too, keeping which
    // branches and groups are open: reload used to leave a lazy tree showing
    // the children it had already loaded, whatever the server now held.
    _loadedGroups.clear();
    _groupErrors.clear();
    _loadingGroups.clear();
    _loadedChildren.clear();
    _childErrors.clear();
    _dataSource.bumpRevision();
    return refresh();
  }

  void _cancelFetch(String reason) {
    _signal?.cancel(reason);
    _signal = null;
  }

  Future<void> _fetch() async {
    final token = ++_fetchToken;
    final source = _dataSource;
    _cancelFetch('superseded by a newer query');

    // A source that can answer now does; resolving it inline avoids a frame
    // of empty grid on the very first build. The capability is declared, not
    // inferred from the type - see [LatticeDataSource.isSynchronous].
    if (source.isSynchronous) {
      _loading = false;
      _error = null;
      _apply(source.fetchSync(query));
      return;
    }

    final signal = FetchSignal();
    _signal = signal;
    _loading = true;
    _error = null;
    notifyListeners(changes: const {GridChange.status});
    try {
      final result = await source.fetch(query.copyWith(signal: signal));
      if (token != _fetchToken || isDisposed) return;
      _loading = false;
      // The groups the source just sent supersede anything cached for the
      // query they replace - including loads still in flight, which answer
      // the query the user has moved on from.
      _loadedGroups.clear();
      _groupErrors.clear();
      _loadingGroups.clear();
      _apply(result);
    } on FetchCancelled catch (error) {
      // A fetch the grid itself cancelled has no answer and is not a failure:
      // the refresh that replaced it owns the state now. One the grid did
      // *not* cancel is a real failure dressed as a cancellation - a source
      // that maps an aborted HTTP call onto FetchCancelled - and swallowing
      // it left the spinner running for good.
      if (token != _fetchToken || isDisposed) return;
      if (signal.isCancelled) return;
      _loading = false;
      _error = error;
      if (!keepRowsOnError) _clearResult();
      notifyListeners(changes: const {GridChange.rows, GridChange.status});
    } catch (error) {
      if (token != _fetchToken || isDisposed) return;
      _loading = false;
      _error = error;
      if (!keepRowsOnError) _clearResult();
      notifyListeners(changes: const {GridChange.rows, GridChange.status});
    }
  }

  /// Forgets the last result, so nothing describes rows that are not shown.
  ///
  /// A failed fetch used to empty the rows and keep `_result`, so the footer
  /// still read "6 rows" and the aggregates still summed the rows that had
  /// just disappeared.
  /// Guards the re-slice in [_apply] against recursion.
  bool _reslicing = false;

  /// Folds an incoming slice into the rows gathered so far.
  ///
  /// A slice shorter than asked for means the source has run out, which is
  /// how a backend that cannot report a total says "that is all".
  GridResult<T> _accumulate(GridResult<T> incoming) {
    final slice = loadMoreSize!;
    if (_appending) {
      _loadedRows = [..._loadedRows, ...incoming.rows];
    } else {
      _loadedRows = incoming.rows;
    }
    if (incoming.rows.length < slice) _exhausted = true;
    return GridResult<T>(
      rows: _loadedRows,
      totalCount: incoming.totalCount,
      filteredCount: incoming.filteredCount,
      groups: incoming.groups,
      aggregates: incoming.aggregates,
      stats: incoming.stats,
      sourceIndexOf: incoming.sourceIndexOf,
    );
  }

  void _clearResult() {
    _result = null;
    _visibleRows = const [];
    _loadedGroups.clear();
    _loadingGroups.clear();
  }

  void _apply(GridResult<T> incoming) {
    // Read the identities the user is pointing at before the rows change
    // under them.
    final tracked = _trackedRowKeys();

    final result = isInfinite ? _accumulate(incoming) : incoming;
    _result = result;

    // The page the user is on may no longer exist: rows removed elsewhere, or
    // a filter that now matches less, left pageIndex past pageCount and the
    // grid showing nothing at all while rows sat on an earlier page. A
    // synchronous source can re-slice now; a remote one is asked again.
    var applied = result;
    final lastPage = pageCount - 1;
    if (_pageIndex > lastPage) {
      _pageIndex = lastPage < 0 ? 0 : lastPage;
      if (_dataSource.isSynchronous && !_reslicing) {
        _reslicing = true;
        try {
          applied = _dataSource.fetchSync(query);
          _result = applied;
        } finally {
          _reslicing = false;
        }
      } else if (!_reslicing) {
        scheduleMicrotask(() {
          if (!isDisposed) refresh();
        });
      }
    }
    _visibleRows = _rowsFor(applied);

    if (tracked != null) {
      final positions = _rowPositions();
      // A group header has no identity to follow, so it keeps its position.
      // A data row whose identity is gone - filtered out, or deleted
      // elsewhere - is dropped rather than left pointing at its neighbour.
      int? movedFrom(int index) {
        final identity = tracked[index];
        return identity == null ? index : positions[identity];
      }

      selection.remapRows(movedFrom, rowCount: _visibleRows.length);

      final session = _edit;
      if (session != null) {
        final movedTo = movedFrom(session.cell.row);
        if (movedTo == null) {
          // Keeping the editor open over an unrelated row would write the
          // half-typed value into it.
          _edit = null;
        } else {
          session.relocate(movedTo);
        }
      }
    }
    selection.clampTo(_visibleRows.length);
    notifyListeners(changes: const {
      GridChange.rows,
      GridChange.selection,
      GridChange.status,
    });
    if (isLazilyGrouped) _requestOpenGroups();
    if (isLazyTree) _requestOpenBranches();
  }

  // -- Lazy grouping --------------------------------------------------------

  /// Contents of the groups fetched so far, keyed by [GroupNode.path].
  final Map<String, GroupChildren<T>> _loadedGroups = {};
  final Set<String> _loadingGroups = <String>{};

  /// Whether grouping is being resolved a group at a time by the source.
  ///
  /// True when [lazyGrouping] is on, the grid is grouped, and the source says
  /// it can answer a [GridQuery.lazyGroups] query. A local source always
  /// groups in full: it already holds every row, so there is nothing to defer.
  bool get isLazilyGrouped =>
      lazyGrouping &&
      isGrouped &&
      !_dataSource.isLocal &&
      _dataSource.supportsLazyGroups;

  /// Whether the grid is waiting for the contents of [path].
  bool isGroupLoading(String path) => _loadingGroups.contains(path);

  /// Grafts the contents fetched for a group onto the header the source sent.
  List<GroupNode<T>> _mergeLoadedGroups(List<GroupNode<T>> nodes) {
    if (_loadedGroups.isEmpty) return nodes;
    return [
      for (final node in nodes)
        () {
          final loaded = _loadedGroups[node.path];
          if (loaded != null) {
            return node.withContents(
              children: _mergeLoadedGroups(loaded.groups),
              rows: loaded.rows,
              aggregates: loaded.aggregates,
            );
          }
          if (node.children.isEmpty) return node;
          return node.withChildren(_mergeLoadedGroups(node.children));
        }(),
    ];
  }

  /// Asks the source for the contents of every open group it has not sent.
  ///
  /// Driven from the rows rather than from the tree, so only groups the user
  /// can actually see are fetched: an open group inside a closed one costs
  /// nothing until its parent is opened.
  void _requestOpenGroups() {
    final pending = <GroupNode<T>>[];
    for (final row in _visibleRows) {
      if (row is! GroupGridRow<T>) continue;
      if (!row.expanded || row.isLoaded) continue;
      final path = row.node.path;
      if (_loadingGroups.contains(path)) continue;
      if (_loadedGroups.containsKey(path)) continue;
      // A group that failed is not retried on every rebuild; see
      // [invalidateGroup].
      if (_groupErrors.containsKey(path)) continue;
      pending.add(row.node);
    }
    if (pending.isEmpty) return;

    for (final node in pending) {
      _loadingGroups.add(node.path);
    }
    // Re-flatten before the requests go out, so an open group says it is
    // loading rather than looking empty. Every path is marked by now, so this
    // cannot ask for the same group twice.
    _rebuildRows();
    for (final node in pending) {
      _loadGroup(node);
    }
  }

  Future<void> _loadGroup(GroupNode<T> node) async {
    final source = _dataSource;
    final generation = _sourceGeneration;
    final token = _fetchToken;
    final signal = FetchSignal();
    final pending = query.copyWith(signal: signal);
    try {
      final children = await source.fetchGroupChildren(pending, node);
      // The answer describes the query that asked for it. A search or a
      // filter that landed while this was in flight makes it an answer to a
      // question nobody is asking any more, and grafting it onto the new
      // headers showed pre-search rows after the search.
      if (isDisposed ||
          source != _dataSource ||
          generation != _sourceGeneration ||
          token != _fetchToken) {
        return;
      }
      _loadedGroups[node.path] = children;
    } on FetchCancelled {
      return;
    } catch (error) {
      if (isDisposed || generation != _sourceGeneration) return;
      if (token != _fetchToken) return;
      // A group that would not load is a failure of this group, not of the
      // grid: the other groups are still good.
      _groupErrors[node.path] = error;
    } finally {
      _loadingGroups.remove(node.path);
      if (!isDisposed && generation == _sourceGeneration) _rebuildRows();
    }
  }

  final Map<String, Object?> _groupErrors = {};

  /// Error from the last attempt to load [path], if it failed.
  Object? groupError(String path) => _groupErrors[path];

  /// Forgets a group's contents so they are fetched again when it is next
  /// open. Called after a write, or by a UI's retry.
  void invalidateGroup(String path) {
    _loadedGroups.remove(path);
    _groupErrors.remove(path);
    _rebuildRows();
  }

  /// Turns a result into the flat list of rows to render.
  List<GridRow<T>> _rowsFor(GridResult<T> result) {
    final hierarchy = tree;
    final details = detailHeight;
    final key = rowKey;
    final hasDetails =
        details != null && key != null && _openDetails.isNotEmpty;
    final substitute = _pendingWrites.isEmpty ? null : _substituteWrite;
    final sourceIndexOf = result.sourceIndexOf;

    if (result.isGrouped) {
      // Pending writes are substituted into the tree before it is flattened.
      // Doing it only in the flat row lists meant an optimistic edit was
      // invisible in a grouped or tree grid: the cell showed the old value
      // until the server answered, which is the whole thing the overlay
      // exists to prevent.
      var groups = _mergeLoadedGroups(result.groups);
      if (substitute != null) {
        groups = [for (final node in groups) node.mapRows(substitute)];
      }
      if (!hasDetails) {
        // Lazy: a toggle rebuilds an index over the groups, not a wrapper per
        // visible row. See [GroupedRowList].
        return GroupedRowList<T>(
          groups,
          expansion,
          loadingPaths: _loadingGroups,
          sourceIndexOf: sourceIndexOf,
        );
      }
      // Detail panels are interleaved into a materialised list; a grid with
      // panels open is a grid with few enough rows for that to be fine.
      final rows = flattenGroups<T>(
        groups,
        expansion,
        loadingPaths: _loadingGroups,
        sourceIndexOf: sourceIndexOf,
      );
      return withDetailRows<T>(
        rows,
        open: _openDetails,
        height: details,
        keyOf: key,
      );
    }

    if (hierarchy != null) {
      final rows = flattenTree<T>(
        rows: substitute == null
            ? result.rows
            : [for (final row in result.rows) substitute(row)],
        spec: hierarchy,
        keyOf: rowKey!,
        expansion: treeExpansion,
        loadedChildren: _loadedChildren,
        loadingKeys: _loadingChildren,
        substitute: substitute,
        sourceIndexOf: sourceIndexOf,
        // A nested model's children never reach the data source, so the sort
        // has to be applied to each level as the tree is flattened.
        childComparator: _sorts.isEmpty || !hierarchy.isNested
            ? null
            : buildComparator<T>(_sorts, columnsByField),
      );
      return hasDetails
          ? withDetailRows<T>(
              rows,
              open: _openDetails,
              height: details,
              keyOf: key,
            )
          : rows;
    }

    if (!hasDetails) {
      // Lazy: an ungrouped 50k-row grid must not allocate 50k wrappers on
      // every change. See [LazyDataRowList].
      return LazyDataRowList<T>(
        result.rows,
        offset: query.offset,
        substitute: substitute,
        sourceIndexOf: sourceIndexOf,
      );
    }
    // Still lazy with panels open: the positions are resolved arithmetically
    // rather than by building a list. See [DetailRowList].
    return DetailRowList<T>(
      result.rows,
      openAt: [
        for (var i = 0; i < result.rows.length; i++)
          if (_openDetails.contains(key(result.rows[i]))) i,
      ],
      height: details,
      keyOf: key,
      offset: query.offset,
      substitute: substitute,
      sourceIndexOf: sourceIndexOf,
    );
  }

  /// Identities of the rows the selection, the active cell and any open edit
  /// are pointing at, keyed by their current index.
  ///
  /// Null when nothing needs tracking - no [rowKey], or nothing selected -
  /// which is what keeps the common refresh free of a scan over every row.
  Map<int, Object>? _trackedRowKeys() {
    final key = rowKey;
    if (key == null) return null;
    // Only the rows whose identity has to be followed: for a select-all that
    // is the handful of exceptions, not every row in the grid.
    final indices = <int>{...selection.followedRows};
    final active = selection.activeCell;
    if (active != null) indices.add(active.row);
    final anchor = selection.anchor;
    if (anchor != null) indices.add(anchor.row);
    final range = selection.range;
    if (range != null) {
      indices.add(range.anchor.row);
      indices.add(range.focus.row);
    }
    final session = _edit;
    if (session != null) indices.add(session.cell.row);
    if (indices.isEmpty) return null;

    final out = <int, Object>{};
    for (final index in indices) {
      if (index < 0 || index >= _visibleRows.length) continue;
      final row = _visibleRows[index];
      if (row is DataGridRow<T>) {
        out[index] = key(row.data);
      } else if (row is GroupGridRow<T>) {
        // A header has an identity too - its path - and keeping its raw
        // index meant collapsing a group above it slid the selection onto a
        // different group's header.
        out[index] = _HeaderIdentity(row.path);
      }
    }
    return out.isEmpty ? null : out;
  }

  /// Where each row now sits, by identity.
  Map<Object, int> _rowPositions() {
    final key = rowKey;
    if (key == null) return const {};
    final out = <Object, int>{};
    for (var i = 0; i < _visibleRows.length; i++) {
      final row = _visibleRows[i];
      // First occurrence wins, so a duplicated key degrades to the topmost
      // row rather than to an arbitrary one.
      if (row is DataGridRow<T>) {
        out.putIfAbsent(key(row.data), () => i);
      } else if (row is GroupGridRow<T>) {
        out.putIfAbsent(_HeaderIdentity(row.path), () => i);
      }
    }
    return out;
  }

  void _onSourceChanged() => refresh();

  // -- Sorting --------------------------------------------------------------

  /// Applies the header-click sort cycle to [field].
  ///
  /// [additive] is the ctrl/cmd-click behaviour that builds a multi-level
  /// sort instead of replacing it.
  void toggleSort(String field, {bool additive = false}) {
    final column = this.column(field);
    if (column == null || !column.sortable) return;
    _sorts = cycleSort(_sorts, field, additive: additive);
    _resetPaging();
    refresh();
  }

  void setSorts(List<SortSpec> sorts) {
    _sorts = List<SortSpec>.of(sorts);
    _resetPaging();
    refresh();
  }

  void clearSorts() => setSorts(const []);

  /// Which sort level [field] occupies, or null when it is unsorted. Adapters
  /// use this to number the arrows in a multi-column sort.
  int? sortPriority(String field) {
    final index = _sorts.indexWhere((s) => s.field == field);
    return index < 0 ? null : index + 1;
  }

  SortSpec? sortFor(String field) =>
      _sorts.where((s) => s.field == field).firstOrNull;

  // -- Filtering ------------------------------------------------------------

  /// Sets the filter row condition for one column. A null or empty condition
  /// clears it.
  void setColumnFilter(String field, FilterCondition? condition) {
    if (condition == null || condition.isEmpty) {
      if (_columnFilters.remove(field) == null) return;
    } else {
      _columnFilters[field] = condition;
    }
    _resetPaging();
    refresh(coalesce: true);
  }

  /// Sets a structured filter that sits alongside the per-column filter row.
  void setFilter(Filter? filter) {
    _filter = filter;
    _resetPaging();
    refresh();
  }

  void clearFilters() {
    if (_filter == null && _columnFilters.isEmpty && _search.isEmpty) return;
    _filter = null;
    _columnFilters.clear();
    _search = '';
    _resetPaging();
    refresh();
  }

  /// Sets the quick-search text applied across filterable columns.
  void setSearch(String text) {
    if (_search == text) return;
    _search = text;
    _resetPaging();
    refresh(coalesce: true);
  }

  // -- Grouping -------------------------------------------------------------

  void groupBy(String field) {
    if (_groups.any((g) => g.field == field)) return;
    final column = this.column(field);
    if (column == null || !column.groupable) return;
    _groups = [..._groups, GroupSpec(field)];
    _resetPaging();
    refresh();
  }

  void setGroups(List<GroupSpec> groups) {
    _groups = List<GroupSpec>.of(groups);
    _resetPaging();
    refresh();
  }

  void ungroup(String field) {
    final next = [
      for (final g in _groups)
        if (g.field != field) g,
    ];
    if (next.length == _groups.length) return;
    setGroups(next);
  }

  void clearGroups() => setGroups(const []);

  /// Opens or closes one group header.
  void toggleGroup(String path) {
    expansion.toggle(path);
    _rebuildRows();
  }

  void setGroupExpanded(String path, bool expanded) {
    expansion.setExpanded(path, expanded);
    _rebuildRows();
  }

  void expandAllGroups() {
    expansion.expandAll();
    _rebuildRows();
  }

  /// Closes every group, including ones not yet on screen.
  void collapseAllGroups() {
    expansion.collapseAll();
    _rebuildRows();
  }

  /// Re-flattens without re-querying: expansion does not change which rows
  /// matched, only which are on screen.
  void _rebuildRows() {
    final result = _result;
    if (result == null || !result.isGrouped) return;
    _apply(result);
  }

  /// Rebuilds the visible rows from the last result, whatever shape it has.
  void _reapply() {
    final result = _result;
    if (result != null) _apply(result);
  }

  // -- Tree rows ------------------------------------------------------------

  /// Children fetched for a lazily loaded tree, keyed by [rowKey].
  final Map<Object, List<T>> _loadedChildren = {};
  final Set<Object> _loadingChildren = <Object>{};
  final Map<Object, Object?> _childErrors = {};

  /// Whether this grid's children arrive asynchronously.
  bool get isLazyTree => isTree && tree!.isLazy;

  /// Whether the grid is waiting for the children of the row with this
  /// identity.
  bool isLoadingChildren(Object key) => _loadingChildren.contains(key);

  /// Error from the last attempt to load that row's children, if it failed.
  Object? childrenError(Object key) => _childErrors[key];

  /// Forgets a row's children so they are fetched again when it is next open.
  void invalidateChildren(Object key) {
    _loadedChildren.remove(key);
    _childErrors.remove(key);
    _reapply();
  }

  /// Asks the loader for the children of every open branch that has none.
  ///
  /// Driven from the rows on screen, like the lazy group loader, so a branch
  /// inside a closed one costs nothing until its parent opens.
  void _requestOpenBranches() {
    final loader = tree?.childrenLoader;
    final key = rowKey;
    if (loader == null || key == null) return;
    final pending = <T>[];
    for (final row in _visibleRows) {
      if (row is! DataGridRow<T>) continue;
      if (!row.hasChildren || !row.expanded) continue;
      final identity = key(row.data);
      if (_loadedChildren.containsKey(identity)) continue;
      if (_loadingChildren.contains(identity)) continue;
      if (_childErrors.containsKey(identity)) continue;
      pending.add(row.data);
    }
    if (pending.isEmpty) return;
    for (final row in pending) {
      _loadingChildren.add(key(row));
    }
    // Re-flatten first, so an open branch says it is loading before the
    // requests go out. Every key is marked by now, so this cannot ask twice.
    _reapply();
    for (final row in pending) {
      _loadChildren(row, key(row), loader);
    }
  }

  Future<void> _loadChildren(
    T row,
    Object key,
    Future<List<T>> Function(T row) loader,
  ) async {
    final generation = _sourceGeneration;
    try {
      final children = await loader(row);
      if (isDisposed || generation != _sourceGeneration) return;
      _loadedChildren[key] = children;
    } on FetchCancelled {
      return;
    } catch (error) {
      if (isDisposed || generation != _sourceGeneration) return;
      // One branch that would not load is not a failure of the grid.
      _childErrors[key] = error;
    } finally {
      if (generation == _sourceGeneration) _loadingChildren.remove(key);
      if (!isDisposed && generation == _sourceGeneration) _reapply();
    }
  }

  /// Opens or closes one branch, addressed by [DataGridRow.treePath].
  void toggleRow(String path) {
    treeExpansion.toggle(path);
    _reapply();
  }

  void setRowExpanded(String path, bool expanded) {
    treeExpansion.setExpanded(path, expanded);
    _reapply();
  }

  /// The [DataGridRow.treePath] of the row with this [rowKey].
  ///
  /// A branch is remembered by its own key rather than by the chain of its
  /// ancestors - repeating the ancestors made the paths grow quadratically
  /// with depth - and the key is encoded with its type so that `1` and `'1'`
  /// cannot name the same branch. Use this rather than assembling a path, or
  /// read [DataGridRow.treePath] from the row itself.
  String treePathFor(Object key) => pathKeySegment(key);

  void expandAllRows() {
    treeExpansion.expandAll();
    _reapply();
  }

  /// Closes every branch, including ones the user has never opened.
  void collapseAllRows() {
    if (tree == null) return;
    treeExpansion.collapseAll();
    _reapply();
  }

  // -- Columns --------------------------------------------------------------

  void setColumns(List<GridColumn<T>> columns) {
    assert(_noDuplicateFields(columns));
    _columns = List<GridColumn<T>>.of(columns);
    _columnsChanged();
    _dataSource.columns = columnsByField;
    // New columns change the geometry as well as the rows, and the batch
    // unions the two into one notification rather than two rebuilds.
    batch(() {
      notifyListeners(changes: const {GridChange.layout});
      refresh();
    });
  }

  /// Records an interactive resize, clamped to the column's bounds.
  void resizeColumn(String field, double width) {
    final column = this.column(field);
    if (column == null || !column.resizable) return;
    _columnWidths[field] = column.clampWidth(width);
    notifyListeners(changes: const {GridChange.layout});
  }

  /// Widens or narrows [field] to fit its contents, and returns the width it
  /// settled on.
  ///
  /// The engine cannot measure text - that is the one thing it has to ask the
  /// toolkit for - so the caller passes [measure], which returns the width of
  /// a string in logical pixels. In Flutter that is a `TextPainter` with the
  /// cell's own style; the engine samples the rows, formats the values and
  /// takes the widest.
  ///
  /// At most [sampleSize] rows are measured, spread evenly across the view
  /// rather than taken from the top, because the widest value in a 50k-row
  /// column is rarely in the first screenful and measuring all of them is not
  /// affordable. The result is a best fit, not a guarantee: a row that was not
  /// sampled can still be clipped.
  ///
  /// [padding] is added to the measured text for the cell's own insets, and
  /// the result is clamped to the column's [GridColumn.minWidth] and
  /// [GridColumn.maxWidth]. Returns null when there is no such column, or it
  /// is not resizable.
  double? autoSizeColumn(
    String field, {
    required double Function(String text) measure,
    int sampleSize = 200,
    double padding = 24,
    bool includeHeader = true,
  }) {
    final column = this.column(field);
    if (column == null || !column.resizable) return null;

    var widest = includeHeader ? measure(column.title) : 0.0;
    final rows = _visibleRows;
    final step = rows.length <= sampleSize ? 1 : rows.length ~/ sampleSize;
    for (var i = 0; i < rows.length; i += step) {
      final row = rows[i];
      if (row is! DataGridRow<T>) continue;
      final width = measure(column.formattedValue(row.data));
      if (width > widest) widest = width;
    }

    final fitted = column.clampWidth(widest + padding);
    _columnWidths[field] = fitted;
    notifyListeners(changes: const {GridChange.layout});
    return fitted;
  }

  /// Fits every visible column, in one notification.
  ///
  /// [measure] is given the column as well as the text, so an adapter can use
  /// each column's own style rather than one style for the grid.
  void autoSizeColumns({
    required double Function(GridColumn<T> column, String text) measure,
    int sampleSize = 200,
    double padding = 24,
    bool includeHeader = true,
  }) {
    final rows = _visibleRows;
    final step = rows.length <= sampleSize ? 1 : rows.length ~/ sampleSize;
    var changed = false;
    for (final column in visibleColumns) {
      if (!column.resizable) continue;
      var widest = includeHeader ? measure(column, column.title) : 0.0;
      for (var i = 0; i < rows.length; i += step) {
        final row = rows[i];
        if (row is! DataGridRow<T>) continue;
        final width = measure(column, column.formattedValue(row.data));
        if (width > widest) widest = width;
      }
      _columnWidths[column.field] = column.clampWidth(widest + padding);
      changed = true;
    }
    if (changed) notifyListeners(changes: const {GridChange.layout});
  }

  void resetColumnWidth(String field) {
    if (_columnWidths.remove(field) != null) {
      notifyListeners(changes: const {GridChange.layout});
    }
  }

  double widthOf(String field) {
    final column = this.column(field);
    if (column == null) return 0;
    return column.clampWidth(_columnWidths[field] ?? column.width);
  }

  void setColumnVisible(String field, bool visible) {
    final index = _columns.indexWhere((c) => c.field == field);
    if (index < 0 || _columns[index].visible == visible) return;
    _columns[index] = _columns[index].copyWith(visible: visible);
    _columnsChanged();
    batch(() {
      notifyListeners(changes: const {GridChange.layout});
      // A hidden column leaves the search fields, so the rows can change too.
      refresh();
    });
  }

  void setColumnPin(String field, ColumnPin pin) {
    final index = _columns.indexWhere((c) => c.field == field);
    if (index < 0 || _columns[index].pin == pin) return;
    _columns[index] = _columns[index].copyWith(pin: pin);
    _columnsChanged();
    notifyListeners(changes: const {GridChange.layout});
  }

  /// Moves a column to a new position in display order.
  /// Moves [field] to [newIndex] in *display* order.
  ///
  /// Display order is what the user drags in, and it is not the declaration
  /// order: a hidden column takes a slot in the list and none on screen, so
  /// moving to index 2 used to land at display position 1 whenever a hidden
  /// column sat before it.
  ///
  /// Pinning still wins: a pinned band is drawn as a band whatever the
  /// declaration order says, so a column cannot be dragged out of its band
  /// without being unpinned first. Within a band this is exact.
  void moveColumn(String field, int newIndex) {
    final from = _columns.indexWhere((c) => c.field == field);
    if (from < 0) return;
    final moved = _columns[from];
    final rest = [
      for (final column in visibleColumns)
        if (column.field != field) column.field,
    ];
    final target =
        newIndex < 0 ? 0 : (newIndex > rest.length ? rest.length : newIndex);
    _columns.removeAt(from);
    final int insertAt;
    if (rest.isEmpty) {
      insertAt = from > _columns.length ? _columns.length : from;
    } else if (target >= rest.length) {
      insertAt = _columns.indexWhere((c) => c.field == rest.last) + 1;
    } else {
      insertAt = _columns.indexWhere((c) => c.field == rest[target]);
    }
    _columns.insert(insertAt < 0 ? _columns.length : insertAt, moved);
    _columnsChanged();
    notifyListeners(changes: const {GridChange.layout});
  }

  /// Header rows spanning several columns, drawn above the column titles,
  /// outermost first.
  List<HeaderRow> get stackedHeaders => List.unmodifiable(_stackedHeaders);

  set stackedHeaders(List<HeaderRow> rows) {
    _stackedHeaders = List<HeaderRow>.of(rows);
    assert(() {
      final problems = describeHeaderProblems<T>(_stackedHeaders, _columns);
      if (problems.isNotEmpty) {
        throw StateError('Stacked headers:\n  ${problems.join('\n  ')}');
      }
      return true;
    }());
    notifyListeners(changes: const {GridChange.layout});
  }

  /// Resolves panes and widths for a viewport [width] wide.
  GridLayout<T> layoutFor(double width) => computeLayout<T>(
        _columns,
        viewportWidth: width,
        widthOverrides: _columnWidths,
        fit: columnFit,
      );

  // -- Rows -----------------------------------------------------------------

  GridRow<T>? rowAt(int index) =>
      index < 0 || index >= _visibleRows.length ? null : _visibleRows[index];

  /// The data row at [index], or null when that row is a group header.
  T? dataAt(int index) {
    final row = rowAt(index);
    return row is DataGridRow<T> ? row.data : null;
  }

  /// Data rows currently selected, group headers skipped.
  List<T> get selectedData => [
        for (final index in selection.selectedRows)
          if (dataAt(index) != null) dataAt(index)!,
      ];

  /// Fields in display order, which range selection needs to resolve columns.
  List<String> get visibleFields => [for (final c in visibleColumns) c.field];

  void selectRow(int index,
      [SelectionModifiers modifiers = SelectionModifiers.none]) {
    selection.selectRow(index, modifiers);
    notifyListeners(changes: const {GridChange.selection});
  }

  void selectCell(CellAddress cell,
      [SelectionModifiers modifiers = SelectionModifiers.none]) {
    selection.selectCell(cell, visibleFields, modifiers);
    notifyListeners(changes: const {GridChange.selection});
  }

  void extendSelectionTo(CellAddress cell) {
    selection.extendTo(cell, visibleFields);
    notifyListeners(changes: const {GridChange.selection});
  }

  void selectAllRows() {
    selection.selectAll(_visibleRows.length);
    notifyListeners(changes: const {GridChange.selection});
  }

  /// How much of the grid is selected, for a select-all checkbox.
  SelectionCoverage get selectionCoverage =>
      selection.coverageOf(_visibleRows.length);

  /// What a header checkbox should do when tapped.
  ///
  /// Anything short of everything selects the rest; a full selection clears.
  /// That is the behaviour of every spreadsheet and mail client, and it means
  /// the control never needs a separate "deselect all".
  void toggleSelectAll() {
    if (selectionCoverage == SelectionCoverage.all) {
      clearSelection();
    } else {
      selectAllRows();
    }
  }

  /// Selects or deselects one row, leaving the rest alone.
  ///
  /// What a row checkbox does, as distinct from a click on the row, which
  /// replaces the selection.
  void setRowSelected(int index, bool selected) {
    if (selection.isRowSelected(index) == selected) return;
    selection.selectRow(index, SelectionModifiers.toggling);
    notifyListeners(changes: const {GridChange.selection});
  }

  void clearSelection() {
    selection.clear();
    notifyListeners(changes: const {GridChange.selection});
  }

  /// Moves the active cell by [rowDelta]/[columnDelta], as an arrow key does.
  void moveActiveCell(int rowDelta, int columnDelta, {bool extend = false}) {
    final fields = visibleFields;
    if (fields.isEmpty || _visibleRows.isEmpty) return;
    final current = selection.activeCell;
    final row =
        ((current?.row ?? 0) + rowDelta).clamp(0, _visibleRows.length - 1);
    final columnIndex = current == null
        ? 0
        : (fields.indexOf(current.field) + columnDelta)
            .clamp(0, fields.length - 1);
    final next = CellAddress(row, fields[columnIndex]);
    if (extend) {
      extendSelectionTo(next);
    } else {
      selectCell(next);
    }
  }

  /// Moves the active cell by whole screenfuls, as PageUp and PageDown do.
  ///
  /// [rowsPerPage] comes from the adapter, which is the only side that knows
  /// how many rows the viewport is showing. Negative [pages] moves up.
  void movePages(int pages, {required int rowsPerPage, bool extend = false}) {
    if (rowsPerPage <= 0) return;
    moveActiveCell(pages * rowsPerPage, 0, extend: extend);
  }

  /// Moves the active cell to the first or last column of its row, as Home and
  /// End do.
  void moveToLineEdge({required bool start, bool extend = false}) {
    final fields = visibleFields;
    if (fields.isEmpty || _visibleRows.isEmpty) return;
    final row = selection.activeCell?.row ?? 0;
    final next = CellAddress(row, start ? fields.first : fields.last);
    if (extend) {
      extendSelectionTo(next);
    } else {
      selectCell(next);
    }
  }

  /// Moves the active cell to the very first or very last cell of the grid, as
  /// ctrl-Home and ctrl-End do.
  void moveToGridEdge({required bool start, bool extend = false}) {
    final fields = visibleFields;
    if (fields.isEmpty || _visibleRows.isEmpty) return;
    final next = start
        ? CellAddress(0, fields.first)
        : CellAddress(_visibleRows.length - 1, fields.last);
    if (extend) {
      extendSelectionTo(next);
    } else {
      selectCell(next);
    }
  }

  /// Moves the active cell to the next editable cell in reading order, as Tab
  /// does, and returns where it landed.
  ///
  /// Skips columns that cannot be edited and rows that are group headers,
  /// wrapping to the next row at the end of one. With [wrap] true it also
  /// wraps from the last editable cell round to the first, which is what makes
  /// Tab a way to walk a form; with it false the walk stops at the end and
  /// returns null, leaving the selection where it was.
  ///
  /// Returns null when the grid has no editable cell at all, which is also how
  /// an adapter can tell that Tab should move focus out of the grid instead.
  CellAddress? moveToNextEditableCell({
    bool backwards = false,
    bool wrap = true,
  }) {
    // A column with a setter is only editable if the source can save it -
    // the same door beginEdit refuses at. Walking into cells that cannot be
    // edited gave the user a tab order to nowhere.
    if (!canEdit) return null;
    final fields = [
      for (final column in visibleColumns)
        if (column.editable) column.field,
    ];
    if (fields.isEmpty || _visibleRows.isEmpty) return null;

    final current = selection.activeCell;
    final all = visibleFields;
    var row = current?.row ?? 0;
    // Where in the editable fields the active cell sits. A cell in a column
    // that is not editable still has a place in the order: the next editable
    // column to its right.
    var slot = current == null ? -1 : fields.indexOf(current.field);
    if (current != null && slot < 0) {
      final at = all.indexOf(current.field);
      slot = -1;
      for (var i = 0; i < fields.length; i++) {
        if (all.indexOf(fields[i]) < at) slot = i;
      }
    }

    final step = backwards ? -1 : 1;
    final total = _visibleRows.length * fields.length;
    for (var moved = 0; moved < total; moved++) {
      slot += step;
      if (slot >= fields.length) {
        slot = 0;
        row++;
      } else if (slot < 0) {
        slot = fields.length - 1;
        row--;
      }
      if (row >= _visibleRows.length) {
        if (!wrap) return null;
        row = 0;
      } else if (row < 0) {
        if (!wrap) return null;
        row = _visibleRows.length - 1;
      }
      if (dataAt(row) == null) continue;
      final next = CellAddress(row, fields[slot]);
      selectCell(next);
      return next;
    }
    return null;
  }

  // -- Frozen rows ----------------------------------------------------------

  /// Rows pinned to the top of the viewport, taken from the start of
  /// [visibleRows].
  ///
  /// Freezing is by position rather than by identity, which is what makes it
  /// useful: pin two rows and sort, and the pinned rows are whatever now
  /// sorts first. A row pinned by identity would instead jump around, which
  /// is the opposite of what the name promises.
  int get frozenRowCount => _frozenRowCount;

  set frozenRowCount(int value) {
    final clamped = value < 0 ? 0 : value;
    if (clamped == _frozenRowCount) return;
    _frozenRowCount = clamped;
    notifyListeners(changes: const {GridChange.layout, GridChange.rows});
  }

  /// Rows pinned to the bottom of the viewport, taken from the end of
  /// [visibleRows]. A totals row usually lives here.
  int get frozenRowCountBottom => _frozenRowCountBottom;

  set frozenRowCountBottom(int value) {
    final clamped = value < 0 ? 0 : value;
    if (clamped == _frozenRowCountBottom) return;
    _frozenRowCountBottom = clamped;
    notifyListeners(changes: const {GridChange.layout, GridChange.rows});
  }

  /// How many rows are actually frozen at the top, once the row count is
  /// taken into account.
  ///
  /// Freezing more rows than exist would leave nothing to scroll, so the two
  /// frozen bands together are capped at one row fewer than the grid has.
  int get effectiveFrozenTop {
    if (_frozenRowCount <= 0 || rowCount == 0) return 0;
    return _frozenRowCount > rowCount - 1 ? rowCount - 1 : _frozenRowCount;
  }

  /// How many rows are actually frozen at the bottom. The top band wins when
  /// the two would overlap, because it is the one the user is looking at.
  int get effectiveFrozenBottom {
    if (_frozenRowCountBottom <= 0 || rowCount == 0) return 0;
    final room = rowCount - effectiveFrozenTop - 1;
    if (room <= 0) return 0;
    return _frozenRowCountBottom > room ? room : _frozenRowCountBottom;
  }

  /// The rows pinned to the top, in display order.
  ///
  /// A read-only [RowSlice] onto [visibleRows], not a copy: copying a window
  /// onto a lazy row list builds every row in it, and an adapter reads these
  /// bands every frame.
  List<GridRow<T>> get frozenTopRows =>
      RowSlice<T>(_visibleRows, 0, effectiveFrozenTop);

  /// The rows pinned to the bottom, in display order.
  List<GridRow<T>> get frozenBottomRows => RowSlice<T>(
        _visibleRows,
        _visibleRows.length - effectiveFrozenBottom,
        _visibleRows.length,
      );

  /// The rows that actually scroll, between the two frozen bands.
  List<GridRow<T>> get scrollableRows => RowSlice<T>(
        _visibleRows,
        effectiveFrozenTop,
        _visibleRows.length - effectiveFrozenBottom,
      );

  /// Whether the row at [index] in [visibleRows] is frozen.
  bool isRowFrozen(int index) =>
      index < effectiveFrozenTop ||
      index >= _visibleRows.length - effectiveFrozenBottom;

  // -- Conditional formatting -----------------------------------------------

  /// Range of the values currently shown in [field].
  ///
  /// A result that carries stats for the column wins: a remote source knows
  /// the range over the whole filtered set, while the grid only holds the
  /// page it was sent.
  ColumnStats statsFor(String field) =>
      _result?.stats[field] ?? _dataSource.statsFor(field);

  /// The distinct values of [field] for a checkbox filter list, computed over
  /// the rows that match every filter except this column's own.
  ///
  /// Empty when the source cannot answer.
  /// [DistinctValues.truncated] says whether there were more than [limit].
  DistinctValues distinctValuesFor(String field, {int limit = 500}) =>
      _dataSource.distinctValuesFor(field, limit: limit);

  /// The filter operators worth offering for [field], most useful first.
  ///
  /// Resolved from the column's [ColumnType], so an adapter builds its menu
  /// from the engine's model of the column instead of its own switch.
  List<FilterOperator> operatorsForField(String field) {
    final column = this.column(field);
    return column == null ? const [] : operatorsFor(column.type);
  }

  /// How the cell at [field] in [row] should be emphasised.
  ///
  /// Returns [CellDecoration.none] when the column has no rule, so an adapter
  /// can call this for every visible cell without a null check and without
  /// paying for columns that are not formatted.
  CellDecoration decorationFor(String field, T row) {
    final column = this.column(field);
    final rule = column?.rule;
    if (column == null || rule == null) return CellDecoration.none;
    return rule.decorate(column.value(row), statsFor(field)) ??
        CellDecoration.none;
  }

  // -- Editing --------------------------------------------------------------

  /// Opens an edit session, if the cell is editable. Returns null otherwise.
  ///
  /// A cell is editable when its column has a setter *and* the data source can
  /// write rows back. Refusing at the door is deliberate: an editor the grid
  /// cannot save is a worse outcome than no editor, because the user only
  /// finds out after typing.
  EditSession<T>? beginEdit(CellAddress cell) {
    final column = this.column(cell.field);
    final data = dataAt(cell.row);
    if (column == null || data == null || !column.editable) return null;
    if (!_dataSource.canCommit) return null;
    _edit = EditSession<T>(
      cell: cell,
      column: column,
      row: data,
      initialValue: column.value(data),
    );
    notifyListeners(changes: const {GridChange.edit});
    return _edit;
  }

  /// Updates the in-flight value, re-running validation.
  void updateEdit(Object? value) {
    _edit?.update(value);
    notifyListeners(changes: const {GridChange.edit});
  }

  /// Validates and writes the edit back through [LatticeDataSource.commit].
  ///
  /// A rejected edit keeps the session open with its error set, so the user
  /// can correct the value instead of losing it.
  ///
  /// The write itself is asynchronous, because a remote source has a round
  /// trip to make, and this returns as soon as the value has passed
  /// validation. The new value is on screen from that moment: it is held as a
  /// pending write and substituted into whatever the source returns next, so
  /// the re-fetch that follows a write cannot show the old value again. If the
  /// write throws, the pending value is dropped - the cell goes back to what
  /// the source holds - and the reason appears in [writeError]. Await
  /// [pendingWrite] to observe the outcome.
  EditResult<T> commitEdit() {
    final session = _edit;
    if (session == null) return const EditResult<Never>.cancelled();
    final result = session.commit();
    if (result.isRejected) {
      notifyListeners(changes: const {GridChange.edit});
      return result;
    }
    _edit = null;
    final row = result.row;
    if (row == null) {
      notifyListeners(changes: const {GridChange.edit});
      return result;
    }
    if (session.value == session.originalValue) {
      // Nothing changed, so there is nothing to save and nothing to undo.
      // Writing anyway sent a request to the server and refetched the grid
      // for a cell the user had only looked at.
      notifyListeners(changes: const {GridChange.edit});
      return result;
    }
    _history.record(EditAction<T>(
      label: 'Edit ${session.column.title}',
      changes: [
        CellEdit<T>(
          row: row,
          field: session.cell.field,
          before: session.originalValue,
          after: session.value,
        ),
      ],
    ));
    _pendingWrite = _write(
      session.row,
      row,
      before: {session.cell.field: session.originalValue},
    );
    return result;
  }

  /// Rows written but not yet confirmed by the source, keyed by identity.
  ///
  /// Each entry remembers which write owns it, so that a write finishing
  /// cannot clear the entry a newer write for the same row has since put
  /// there. It used to remove the key unconditionally, which made a slow
  /// first write wipe the second one: the cell went back to showing the
  /// first value while the second was still in flight.
  final Map<Object, _PendingWrite<T>> _pendingWrites = {};
  int _writeSequence = 0;
  Object? _writeError;
  Future<void>? _pendingWrite;

  /// Whether an edit has been committed and not yet confirmed by the source.
  bool get hasPendingWrites => _pendingWrites.isNotEmpty;

  /// Error thrown by the last write, if it failed.
  ///
  /// Distinct from [error], which is a failed fetch: a rejected write leaves
  /// the rows on screen intact and only means one value did not save.
  Object? get writeError => _writeError;

  void clearWriteError() {
    if (_writeError == null) return;
    _writeError = null;
    notifyListeners(changes: const {GridChange.status});
  }

  /// The write in flight, for tests and for a UI that wants to await it.
  Future<void>? get pendingWrite => _pendingWrite;

  /// Whether cells can be edited at all, i.e. the source can write rows back.
  bool get canEdit => _dataSource.canCommit;

  /// Identity used to match a pending write to a fetched row.
  ///
  /// Falls back to the row object itself when there is no [rowKey], which is
  /// right for a source that hands back the same instances and is the reason
  /// an immutable model wants a [rowKey].
  Object _identityOf(T row) => rowKey?.call(row) ?? row as Object;

  T _substituteWrite(T row) => _pendingWrites[_identityOf(row)]?.row ?? row;

  Future<void> _write(
    T original,
    T updated, {
    Map<String, Object?>? before,
  }) =>
      _writeAll(
        [RowUpdate<T>(original, updated)],
        before: before == null ? null : [before],
      );

  /// Sends committed rows to the source, showing them immediately and rolling
  /// them back if the source refuses them.
  ///
  /// One call is one change: a paste across twenty rows goes down as a single
  /// batch and the grid re-queries once, because twenty write-through
  /// refreshes would also be twenty re-sorts.
  ///
  /// [before] holds each row's previous values by field, which is what a
  /// rollback needs for a model whose setter mutates in place: dropping the
  /// overlay puts the *overlay* back, not the row, and the object stayed
  /// mutated with the value the source had just refused.
  Future<void> _writeAll(
    List<RowUpdate<T>> writes, {
    List<Map<String, Object?>>? before,
  }) async {
    if (writes.isEmpty) return;
    final source = _dataSource;
    if (!source.canCommit) {
      // beginEdit refuses a read-only source, so reaching this means the
      // source was swapped mid-edit.
      _writeError = UnsupportedError(
        '${source.runtimeType} cannot save edits.',
      );
      notifyListeners(changes: const {GridChange.status});
      return;
    }

    if (source.isLocal) {
      // A local source answers synchronously and its own write-through
      // refresh already shows the new values; an overlay would only buy a
      // second rebuild.
      try {
        await source.commitAll(writes);
      } catch (error) {
        if (isDisposed) return;
        _rollback(writes, before);
        _writeError = error;
        notifyListeners(changes: const {GridChange.rows, GridChange.status});
      }
      return;
    }

    final sequence = ++_writeSequence;
    final keys = [for (final write in writes) _identityOf(write.original)];
    for (var i = 0; i < writes.length; i++) {
      _pendingWrites[keys[i]] = _PendingWrite<T>(writes[i].updated, sequence);
    }
    _writeError = null;
    _reapply();

    /// Drops only the entries this write still owns.
    void releaseOwn() {
      for (final key in keys) {
        if (_pendingWrites[key]?.sequence == sequence) {
          _pendingWrites.remove(key);
        }
      }
    }

    try {
      final stored = await source.commitAll(writes);
      if (isDisposed) return;
      // The source may have normalised the values; show what it returned -
      // unless a newer write for the same row has taken the slot, in which
      // case the newer value is the one on screen and the one to keep.
      for (var i = 0; i < keys.length && i < stored.length; i++) {
        if (_pendingWrites[keys[i]]?.sequence == sequence) {
          _pendingWrites[keys[i]] = _PendingWrite<T>(stored[i], sequence);
        }
      }
      // Re-query, so an edit that changed a sort or filter key moves its row.
      // The pending values cover the gap until the source's own copies carry
      // them.
      await refresh();
      if (isDisposed) return;
      releaseOwn();
      _reapply();
    } catch (error) {
      if (isDisposed) return;
      releaseOwn();
      _rollback(writes, before);
      _writeError = error;
      _reapply();
    }
  }

  /// Puts the previous values back through the columns' setters.
  ///
  /// For an immutable model this is a no-op in effect - the setter returns a
  /// copy and the row the source holds was never touched - and for a model
  /// that mutates in place it is the only way back: the row object itself
  /// carries the refused value until something overwrites it.
  void _rollback(
      List<RowUpdate<T>> writes, List<Map<String, Object?>>? before) {
    if (before == null) return;
    final byField = columnsByField;
    for (var i = 0; i < writes.length && i < before.length; i++) {
      for (final entry in before[i].entries) {
        byField[entry.key]?.setValue?.call(writes[i].original, entry.value);
      }
    }
  }

  // -- Paste ----------------------------------------------------------------

  /// Writes clipboard text into the grid, starting at [at] or at the active
  /// cell.
  ///
  /// The inverse of [copySelectionAsText]: the text is split into rows and
  /// cells, each cell is parsed into its column's type by [coerceValue] and
  /// put through that column's validator, and the result is written as one
  /// change that one [undo] takes back.
  ///
  /// Columns are filled rightwards from the target in screen order and rows
  /// downwards. A block that runs past the edge of the grid is clipped rather
  /// than growing it - the engine has no way to invent a row of `T` - and
  /// [PasteResult.cellsClipped] says how much was left out.
  ///
  /// With [allOrNothing] true, the default, a single bad cell writes nothing:
  /// half a pasted block is harder to recover from than none of it, because
  /// the user cannot see where it stopped. Pass false to write what fits and
  /// read [PasteResult.rejections] for the rest.
  PasteResult pasteText(
    String text, {
    CellAddress? at,
    bool allOrNothing = true,
    String delimiter = '\t',
  }) {
    final target = at ?? selection.activeCell;
    if (target == null) return const PasteResult.noTarget();
    if (!_dataSource.canCommit) {
      return PasteResult(
        rejections: [
          PasteRejection(
            cell: target,
            text: text,
            reason: '${_dataSource.runtimeType} cannot save edits',
          ),
        ],
      );
    }

    final block = parseClipboardText(text, delimiter: delimiter);
    if (block.isEmpty) return const PasteResult();

    final fields = visibleFields;
    final firstColumn = fields.indexOf(target.field);
    if (firstColumn < 0) return const PasteResult.noTarget();

    final byField = columnsByField;
    final rejections = <PasteRejection>[];
    final changes = <CellEdit<T>>[];
    // Several cells can land in one row, and that row has to be written once,
    // with all of them applied.
    final patches = <_RowPatch<T>>[];
    final slots = <Object, int>{};
    var clipped = 0;

    // A group header or a detail panel is not a row that can be written to,
    // and the clipboard row aimed at it belongs to the next row that can:
    // treating it as "no row here" dropped a row of the user's data in the
    // middle of a paste, silently.
    var cursor = target.row;
    for (var r = 0; r < block.length; r++) {
      while (cursor < _visibleRows.length &&
          _visibleRows[cursor] is! DataGridRow<T>) {
        cursor++;
      }
      final rowIndex = cursor;
      final data = dataAt(rowIndex);
      if (data == null) {
        clipped += block[r].length;
        continue;
      }
      cursor++;
      final identity = _identityOf(data);
      for (var c = 0; c < block[r].length; c++) {
        final columnIndex = firstColumn + c;
        if (columnIndex >= fields.length) {
          clipped++;
          continue;
        }
        final field = fields[columnIndex];
        final column = byField[field];
        final cell = CellAddress(rowIndex, field);
        final raw = block[r][c];
        if (column == null || !column.editable) {
          rejections.add(PasteRejection(
            cell: cell,
            text: raw,
            reason: 'Column is not editable',
          ));
          continue;
        }
        final value = coerceValue(raw, column.type);
        if (value == null && raw.trim().isNotEmpty) {
          rejections.add(PasteRejection(
            cell: cell,
            text: raw,
            reason: 'Not a ${column.type.name}',
          ));
          continue;
        }
        final error = column.validator?.call(value);
        if (error != null) {
          rejections.add(PasteRejection(cell: cell, text: raw, reason: error));
          continue;
        }
        final before = column.value(data);
        if (before == value) continue;
        var slot = slots[identity];
        if (slot == null) {
          slot = patches.length;
          slots[identity] = slot;
          patches.add(_RowPatch<T>(data));
        }
        patches[slot].values[field] = value;
        changes.add(CellEdit<T>(
          row: data,
          field: field,
          before: before,
          after: value,
        ));
      }
    }

    if (rejections.isNotEmpty && allOrNothing) {
      return PasteResult(
        cellsClipped: clipped,
        rejections: rejections,
      );
    }
    if (changes.isEmpty) {
      return PasteResult(cellsClipped: clipped, rejections: rejections);
    }

    _history.record(EditAction<T>(label: 'Paste', changes: changes));
    final before = _beforeValuesFor(patches);
    _pendingWrite = _writeAll(_updatesFor(patches), before: before);
    notifyListeners(changes: const {GridChange.rows, GridChange.status});
    return PasteResult(
      rowsChanged: patches.length,
      cellsChanged: changes.length,
      cellsClipped: clipped,
      rejections: rejections,
      applied: true,
    );
  }

  List<RowUpdate<T>> _updatesFor(List<_RowPatch<T>> patches) => [
        for (final patch in patches)
          RowUpdate<T>(patch.row, _withValues(patch.row, patch.values)),
      ];

  /// The values each patch is about to overwrite, by field.
  ///
  /// Read before the setters run, because a setter that mutates in place
  /// destroys the only copy of them.
  List<Map<String, Object?>> _beforeValuesFor(List<_RowPatch<T>> patches) => [
        for (final patch in patches)
          {
            for (final field in patch.values.keys)
              field: column(field)?.value(patch.row),
          },
      ];

  /// Applies several cell values to one row, through the columns' setters.
  ///
  /// A setter that returns null has mutated the row in place, so the chain
  /// carries on with the row it was given.
  T _withValues(T row, Map<String, Object?> values) {
    var updated = row;
    for (final entry in values.entries) {
      final setValue = column(entry.key)?.setValue;
      if (setValue == null) continue;
      updated = setValue(updated, entry.value) ?? updated;
    }
    return updated;
  }

  // -- Undo and redo --------------------------------------------------------

  final EditHistory<T> _history = EditHistory<T>();

  /// Undo and redo over committed edits.
  ///
  /// Read it for [EditHistory.canUndo] and the labels of the next steps; call
  /// [undo] and [redo] rather than its own take methods, so the change is
  /// actually written back.
  EditHistory<T> get history => _history;

  /// Takes back the last committed edit or paste, as one step.
  ///
  /// Returns false when there is nothing to undo, or when not one of the rows
  /// the action touched could be found. The history is only moved when
  /// something was actually written, so an undo that cannot be applied leaves
  /// the step where it was rather than consuming it - which used to make the
  /// edit permanently unrepeatable, with `canUndo` false and `canRedo` true.
  ///
  /// Rows are resolved through the data source, not through what is on
  /// screen, so an undo reaches a row on another page, inside a closed group
  /// or filtered out of view. A source that pages a backend cannot offer that
  /// - see [LatticeDataSource.localRows] - and [lastReplay] then says how
  /// many cells were skipped.
  bool undo() {
    final action = _history.peekUndo();
    if (action == null) return false;
    final outcome = _replay(action.inverse);
    if (!outcome.didAnything) return false;
    _history.commitUndo();
    return true;
  }

  /// Re-applies the edit [undo] took back.
  bool redo() {
    final action = _history.peekRedo();
    if (action == null) return false;
    final outcome = _replay(action);
    if (!outcome.didAnything) return false;
    _history.commitRedo();
    return true;
  }

  bool get canUndo => _history.canUndo;
  bool get canRedo => _history.canRedo;

  ReplayOutcome _lastReplay = const ReplayOutcome.nothing();

  /// What came of the last [undo] or [redo]: how many cells were written and
  /// how many could not be found.
  ///
  /// A partial undo is a real outcome - some of the rows an action touched
  /// may be gone - and a bare bool could not report it.
  ReplayOutcome get lastReplay => _lastReplay;

  ReplayOutcome _replay(EditAction<T>? action) {
    if (action == null || action.isEmpty) {
      return _lastReplay = const ReplayOutcome.nothing();
    }
    final patches = <_RowPatch<T>>[];
    final slots = <Object, int>{};
    var applied = 0;
    var unresolved = 0;

    for (final change in action.changes) {
      final current = _currentRowFor(change.row);
      if (current == null) {
        unresolved++;
        continue;
      }
      applied++;
      final identity = _identityOf(current);
      var slot = slots[identity];
      if (slot == null) {
        slot = patches.length;
        slots[identity] = slot;
        patches.add(_RowPatch<T>(current));
      }
      patches[slot].values[change.field] = change.after;
    }
    if (patches.isEmpty) {
      return _lastReplay = ReplayOutcome(applied: 0, unresolved: unresolved);
    }

    final before = _beforeValuesFor(patches);
    _pendingWrite = _writeAll(_updatesFor(patches), before: before);
    notifyListeners(changes: const {GridChange.rows, GridChange.status});
    return _lastReplay =
        ReplayOutcome(applied: applied, unresolved: unresolved);
  }

  /// The instance the grid currently holds for [row], matched by [rowKey]
  /// where there is one.
  ///
  /// Looks through the data source rather than through the visible rows: an
  /// undo has to reach a row that is filtered out, on another page or inside
  /// a closed group, and searching the view silently skipped it.
  T? _currentRowFor(T row) {
    final key = rowKey;
    if (key == null) return row;
    final wanted = key(row);
    final index = _keyIndex();
    if (index != null) return index[wanted];
    for (final visible in _visibleRows) {
      if (visible is DataGridRow<T> && key(visible.data) == wanted) {
        return visible.data;
      }
    }
    return null;
  }

  Map<Object, T>? _keyIndexCache;
  int _keyIndexRevision = -1;
  int _keyIndexGeneration = -1;

  /// Every row the source holds, by [rowKey], or null when the source cannot
  /// enumerate its rows.
  ///
  /// Built once per source revision and shared by everything that has to find
  /// a row it is not showing.
  Map<Object, T>? _keyIndex() {
    final key = rowKey;
    if (key == null) return null;
    final rows = _dataSource.localRows;
    if (rows == null) return null;
    if (_keyIndexCache != null &&
        _keyIndexRevision == _dataSource.revision &&
        _keyIndexGeneration == _sourceGeneration) {
      return _keyIndexCache;
    }
    final index = <Object, T>{};
    for (final row in rows) {
      index[key(row)] = row;
    }
    _keyIndexCache = index;
    _keyIndexRevision = _dataSource.revision;
    _keyIndexGeneration = _sourceGeneration;
    return index;
  }

  void cancelEdit() {
    if (_edit == null) return;
    _edit!.cancel();
    _edit = null;
    notifyListeners(changes: const {GridChange.edit});
  }

  bool isEditing(CellAddress cell) => _edit?.cell == cell;

  // -- Export ---------------------------------------------------------------

  /// Exports the current view as CSV, matching what is on screen.
  ///
  /// Columns are written in screen order, so a pinned column exports where
  /// the user sees it. Pass [ExportOptions.fields] to override that.
  String exportCsv({ExportOptions options = const ExportOptions()}) {
    final exporter = CsvExporter<T>(
      options.fields == null ? visibleColumns : _columns,
      options: options,
    );
    final result = _result;
    if (result == null) return '';
    return exporter.exportResult(result, expansion);
  }

  /// Copies the selected range (or rows) as tab-separated clipboard text.
  String copySelectionAsText({bool includeHeader = false}) {
    final fields = visibleFields;
    final byField = columnsByField;
    final rows = <List<String>>[];
    final range = selection.range;

    // A group header is not a row of data. Emitting a line of empty tabs for
    // it put a blank row at the top of the clipboard, which pastes as a blank
    // row; the header's own label goes in the first cell instead, which is
    // what a spreadsheet user expects of a copied outline.
    List<String>? cellsFor(int rowIndex, List<String> fieldSet) {
      if (rowIndex < 0 || rowIndex >= _visibleRows.length) return null;
      final row = _visibleRows[rowIndex];
      if (row is GroupGridRow<T>) {
        return [
          '${row.label} (${row.rowCount})',
          ...List<String>.filled(
            fieldSet.isEmpty ? 0 : fieldSet.length - 1,
            '',
          ),
        ];
      }
      final data = dataAt(rowIndex);
      if (data == null) return null;
      return [for (final f in fieldSet) byField[f]?.formattedValue(data) ?? ''];
    }

    if (range != null) {
      final covered = range.coveredFields;
      if (includeHeader) {
        rows.add([for (final f in covered) byField[f]?.title ?? f]);
      }
      for (var r = range.firstRow; r <= range.lastRow; r++) {
        final cells = cellsFor(r, covered);
        if (cells != null) rows.add(cells);
      }
    } else {
      if (includeHeader) {
        rows.add([for (final f in fields) byField[f]?.title ?? f]);
      }
      for (final index in selection.selectedRows) {
        final cells = cellsFor(index, fields);
        if (cells != null) rows.add(cells);
      }
    }
    return toClipboardText<T>(rows);
  }

  // -- Saved views ----------------------------------------------------------

  /// The current arrangement, ready to be stored as JSON.
  ///
  /// Covers everything the user set: the ordering, the filters and the search,
  /// the grouping and which groups they closed, the page, and the column
  /// widths, order, pinning and visibility. What it cannot cover is code - an
  /// [Aggregation]'s reducer, a column's accessors, a [GroupSpec]'s bucketing
  /// functions - which stay with the definitions the grid is built from.
  GridViewState saveState() {
    return GridViewState(
      sorts: _sorts,
      filter: _filter,
      columnFilters: Map<String, FilterCondition>.of(_columnFilters),
      search: _search,
      groups: _groups,
      collapsedGroupPaths: expansion.overrides.toList(),
      columns: [
        for (final c in _columns)
          ColumnViewState(
            field: c.field,
            // Only a width the user actually dragged.
            width: _columnWidths[c.field],
            visible: c.visible,
            pin: c.pin,
          ),
      ],
      pageIndex: _pageIndex,
      pageSize: _pageSize,
      frozenRowCount: _frozenRowCount,
      frozenRowCountBottom: _frozenRowCountBottom,
      columnFit: columnFit,
      groupsExpandedByDefault: expansion.expandedByDefault,
    );
  }

  /// Applies a saved arrangement and re-queries once.
  ///
  /// Columns in the view that the grid does not have are ignored, and columns
  /// the grid has that the view does not know about keep their definitions and
  /// follow the restored ones - so a view saved before a column was added
  /// still restores, with the new column at the end.
  ///
  /// [resolveGroup] is given each restored [GroupSpec] and returns the one to
  /// use, which is how a grouping with a `keyOf` survives the round trip: the
  /// JSON remembers the field, your code supplies the function.
  void restoreState(
    GridViewState state, {
    GroupSpec Function(GroupSpec restored)? resolveGroup,
  }) {
    if (state.columns.isNotEmpty) {
      final byField = {for (final c in _columns) c.field: c};
      final restored = <GridColumn<T>>[];
      _columnWidths.clear();
      for (final saved in state.columns) {
        final column = byField.remove(saved.field);
        if (column == null) continue;
        restored.add(column.copyWith(visible: saved.visible, pin: saved.pin));
        final width = saved.width;
        if (width != null) _columnWidths[saved.field] = width;
      }
      // Columns the view never saw keep their place relative to each other.
      for (final column in _columns) {
        if (byField.containsKey(column.field)) restored.add(column);
      }
      _columns = restored;
      _columnsChanged();
      _dataSource.columns = columnsByField;
    }

    _sorts = List<SortSpec>.of(state.sorts);
    _filter = state.filter;
    _columnFilters
      ..clear()
      ..addAll(state.columnFilters);
    _search = state.search;
    _groups = [
      for (final g in state.groups) resolveGroup == null ? g : resolveGroup(g),
    ];
    expansion.setOverrides(
      state.collapsedGroupPaths,
      expandedByDefault: state.groupsExpandedByDefault,
    );
    _pageSize = state.pageSize;
    _pageIndex = state.pageIndex < 0 ? 0 : state.pageIndex;
    _frozenRowCount = state.frozenRowCount;
    _frozenRowCountBottom = state.frozenRowCountBottom;
    columnFit = state.columnFit;
    // One query for the whole restore: setting these one at a time would send
    // a request per property.
    //
    // The layout notification is part of that one change. Restoring widths,
    // the column order and pinning is exactly a layout change, and without
    // saying so an adapter that only relays out on GridChange.layout kept
    // drawing the geometry the view replaced.
    notifyListeners(changes: const {GridChange.layout});
    refresh();
  }

  /// Swaps the data source, e.g. from a local list to a server-backed one.
  ///
  /// Everything derived from the old source is dropped: its lazily loaded
  /// groups and tree children, the errors they reported, writes still in
  /// flight, which detail panels were open, and the undo history - whose
  /// actions name rows this source has never heard of. A loader started for
  /// the old source checks the generation before it answers, so a reply that
  /// is already in the air cannot graft the old data onto the new source.
  void setDataSource(LatticeDataSource<T> source) {
    _dataSource.removeListener(_onSourceChanged);
    _sourceGeneration++;
    _dataSource = source;
    _dataSource.columns = columnsByField;
    _dataSource.addListener(_onSourceChanged);
    _loadedGroups.clear();
    _groupErrors.clear();
    _loadingGroups.clear();
    _loadedChildren.clear();
    _loadingChildren.clear();
    _childErrors.clear();
    _openDetails.clear();
    _pendingWrites.clear();
    _writeError = null;
    _history.clear();
    _cancelFetch('the data source was replaced');
    _resetPaging();
    refresh();
  }

  /// Bumped by [setDataSource], so an in-flight loader can tell whether the
  /// source it was started for is still the one on screen.
  int _sourceGeneration = 0;

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    // A caller awaiting a debounced refresh is owed an answer even when the
    // answer is "never": leaving the completer pending hung that caller for
    // the life of the isolate and leaked the test that wrote it.
    final pending = _debounced;
    _debounced = null;
    if (pending != null && !pending.isCompleted) pending.complete();
    _cancelFetch('the grid was disposed');
    _dataSource.removeListener(_onSourceChanged);
    super.dispose();
  }
}

/// A group header's identity, so the selection can follow it the way it
/// follows a data row.
///
/// A value type rather than the bare path string, so that a header can never
/// be confused with a row whose key happens to be the same string.
class _HeaderIdentity {
  const _HeaderIdentity(this.path);

  final String path;

  @override
  bool operator ==(Object other) =>
      other is _HeaderIdentity && other.path == path;

  @override
  int get hashCode => Object.hash('header', path);
}

/// One row written and not yet confirmed, and the write that owns it.
class _PendingWrite<T> {
  const _PendingWrite(this.row, this.sequence);

  final T row;

  /// Which write put this here, so a finishing write only clears its own.
  final int sequence;
}

/// A row and the cell values bound for it.
///
/// A paste or an undo can touch several cells of the same row, and the row
/// has to be written once with all of them applied - not once per cell.
class _RowPatch<T> {
  _RowPatch(this.row);

  final T row;
  final Map<String, Object?> values = {};
}

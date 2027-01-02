/// Moving rows by hand.
///
/// Dragging a row to a new position looks like the simplest thing a grid
/// does, and it is the one most often wrong, because the order the user drags
/// in is not always the order the data is in. Under a sort, position is a
/// function of the values; under a filter, the row above the drop point on
/// screen may have a dozen hidden rows between it and the drop; under
/// grouping, "above" spans two groups that a move cannot reconcile without
/// changing the grouped value. Each of those is refused by name here rather
/// than silently producing an order nobody asked for.
///
/// Two ways to hold the order, both supported:
///
/// - **Positional.** The source list is the order, and a move splices it.
///   Immediate and exact, and it lasts as long as the list does — a reload
///   from a server loses it.
/// - **Ranked.** A column holds a number, the rows are sorted by it, and a
///   move writes one new rank. It survives a reload, it goes through the
///   ordinary edit path, and so it gets undo and a server commit for free.
///   [rankBetween] is what makes it one write rather than a renumber of
///   everything below the drop.
library;

/// Which side of the target row the dragged row lands on.
///
/// A drop is expressed relative to a row rather than as an index because that
/// is what a UI knows: the pointer is over a row, in its top or bottom half.
/// An index would have to be computed from that, and computing it is the part
/// that goes wrong under a filter.
enum RowDropEdge { before, after }

/// Why a move was refused.
///
/// Named cases, not a boolean, because a UI has something different to say for
/// each: "clear the sort to reorder" is actionable, "that row is gone" is not.
enum RowMoveRefusal {
  /// The grid has no `rowKey`, so a row cannot be named across a fetch.
  noIdentity,

  /// The data source does not keep an order of its own to change.
  unsupportedSource,

  /// A sort is active: position is derived from the values, not chosen.
  sorted,

  /// Rows are grouped: a move across groups is a change to the group value.
  grouped,

  /// Rows are a tree: moving one is reparenting, which this is not.
  tree,

  /// The dragged row is not in the data.
  rowNotFound,

  /// The row dropped onto is not in the data.
  targetNotFound,

  /// Source and target are the same row.
  sameRow,

  /// The move would not change the order.
  noChange,

  /// Ranked mode was asked for without a rank field.
  noRankField,
}

/// A sentence for each refusal, for a status line or a cursor.
String refusalMessage(RowMoveRefusal refusal) {
  switch (refusal) {
    case RowMoveRefusal.noIdentity:
      return 'Rows cannot be reordered without a rowKey: there is no way to '
          'name the row that moved.';
    case RowMoveRefusal.unsupportedSource:
      return 'This data source does not keep a row order of its own, so there '
          'is nothing for a move to change.';
    case RowMoveRefusal.sorted:
      return 'Clear the sort to reorder rows by hand. While a sort is active '
          'the order comes from the values.';
    case RowMoveRefusal.grouped:
      return 'Rows cannot be reordered while grouped. Moving a row between '
          'groups would change the value it is grouped by.';
    case RowMoveRefusal.tree:
      return 'Rows cannot be reordered in a tree. Moving a node means choosing '
          'a new parent, which is a different operation.';
    case RowMoveRefusal.rowNotFound:
      return 'The row that moved is no longer in the data.';
    case RowMoveRefusal.targetNotFound:
      return 'The row it was dropped onto is no longer in the data.';
    case RowMoveRefusal.sameRow:
      return 'A row cannot be dropped onto itself.';
    case RowMoveRefusal.noChange:
      return 'The row is already there.';
    case RowMoveRefusal.noRankField:
      return 'Ranked reordering needs a rank field to write to.';
  }
}

/// One row's move, in source-list indices.
///
/// [toIndex] is the index the row takes **in the list once it has been taken
/// out**, which is the only definition that does not need to say which
/// direction the move went. Expressed against the original list, a downward
/// move lands one short and an upward move lands exactly — the off-by-one that
/// makes "drag to the bottom" put a row second from the bottom.
class RowMove<T> {
  RowMove({
    required this.row,
    required this.fromIndex,
    required this.toIndex,
  }) {
    if (fromIndex < 0) {
      throw ArgumentError.value(
        fromIndex,
        'fromIndex',
        'A row move needs a non-negative source index',
      );
    }
    if (toIndex < 0) {
      throw ArgumentError.value(
        toIndex,
        'toIndex',
        'A row move needs a non-negative target index',
      );
    }
  }

  final T row;
  final int fromIndex;
  final int toIndex;

  /// Whether applying this would change anything.
  bool get isNoop => fromIndex == toIndex;

  /// The move that puts the row back.
  ///
  /// Both indices are post-removal positions, so the inverse is the pair
  /// swapped — no direction correction, which is the reason for that
  /// convention.
  RowMove<T> get inverse =>
      RowMove<T>(row: row, fromIndex: toIndex, toIndex: fromIndex);

  @override
  String toString() => 'RowMove($fromIndex -> $toIndex)';
}

/// What came of asking for a move.
///
/// Either a move to apply or a named refusal, never both, and never a bare
/// null: a drag that does nothing should be able to say why on the status
/// line.
class RowMoveResult<T> {
  const RowMoveResult._(this.move, this.refusal);

  factory RowMoveResult.of(RowMove<T> move) => RowMoveResult<T>._(move, null);

  factory RowMoveResult.refused(RowMoveRefusal refusal) =>
      RowMoveResult<T>._(null, refusal);

  final RowMove<T>? move;
  final RowMoveRefusal? refusal;

  bool get ok => move != null;

  /// The refusal as a sentence, or null when there was none.
  String? get message {
    final reason = refusal;
    return reason == null ? null : refusalMessage(reason);
  }

  @override
  String toString() => move != null
      ? 'RowMoveResult($move)'
      : 'RowMoveResult(refused: $refusal)';
}

/// What [resolveRowMove] needs to know about the grid's state.
class RowMoveContext<T> {
  const RowMoveContext({
    required this.rows,
    required this.keyFor,
    this.isSorted = false,
    this.isGrouped = false,
    this.isTree = false,
  });

  /// The rows in source order.
  final List<T> rows;

  /// The key of a row, or null when the grid has no row identity.
  final Object? Function(T row) keyFor;

  final bool isSorted;
  final bool isGrouped;
  final bool isTree;
}

/// Turns a drop onto a row into a move of the source list, or refuses it.
///
/// Pure: it reads the context and returns a result, and it is the same
/// function whether the caller is this package's controller or an adapter for
/// another framework.
///
/// The filtered case is the one worth stating. Indices come from looking both
/// rows up in the **source** list, never from their positions on screen, so a
/// row dropped after the last visible row of a filtered view lands directly
/// after that row and before the hidden rows that follow it. The alternative —
/// treating the visible position as the position — moves a row past rows
/// nobody can see, and the order changes again when the filter is cleared.
RowMoveResult<T> resolveRowMove<T>(
  RowMoveContext<T> context,
  Object? movedKey,
  Object? targetKey,
  RowDropEdge edge,
) {
  if (context.isTree) return RowMoveResult<T>.refused(RowMoveRefusal.tree);
  if (context.isGrouped) {
    return RowMoveResult<T>.refused(RowMoveRefusal.grouped);
  }
  if (context.isSorted) return RowMoveResult<T>.refused(RowMoveRefusal.sorted);
  if (movedKey == targetKey) {
    return RowMoveResult<T>.refused(RowMoveRefusal.sameRow);
  }

  var fromIndex = -1;
  var targetIndex = -1;
  var sawKey = false;
  for (var i = 0; i < context.rows.length; i++) {
    final key = context.keyFor(context.rows[i]);
    if (key == null) continue;
    sawKey = true;
    if (key == movedKey) {
      fromIndex = i;
    } else if (key == targetKey) {
      targetIndex = i;
    }
  }
  if (!sawKey && context.rows.isNotEmpty) {
    return RowMoveResult<T>.refused(RowMoveRefusal.noIdentity);
  }
  if (fromIndex < 0) {
    return RowMoveResult<T>.refused(RowMoveRefusal.rowNotFound);
  }
  if (targetIndex < 0) {
    return RowMoveResult<T>.refused(RowMoveRefusal.targetNotFound);
  }

  // Both indices are against the original list. `toIndex` is a post-removal
  // position, so anything at or after the row being moved shifts down by one.
  final insertBefore =
      edge == RowDropEdge.before ? targetIndex : targetIndex + 1;
  final toIndex = insertBefore > fromIndex ? insertBefore - 1 : insertBefore;

  final move = RowMove<T>(
    row: context.rows[fromIndex],
    fromIndex: fromIndex,
    toIndex: toIndex,
  );
  return move.isNoop
      ? RowMoveResult<T>.refused(RowMoveRefusal.noChange)
      : RowMoveResult<T>.of(move);
}

/// Applies a move to a copy of [rows].
///
/// A copy rather than a splice in place: the row list a data source hands out
/// is read-only by contract, and a controller that mutated it would change
/// what every other reader sees before the change was recorded.
List<T> applyRowMove<T>(List<T> rows, RowMove<T> move) {
  if (move.fromIndex >= rows.length) {
    throw ArgumentError.value(
      move.fromIndex,
      'move.fromIndex',
      'A row move starts past the end of ${rows.length} rows',
    );
  }
  final next = [...rows];
  final moved = next.removeAt(move.fromIndex);
  final at = move.toIndex < next.length ? move.toIndex : next.length;
  next.insert(at, moved);
  return next;
}

/// Moves several rows at once, keeping their relative order.
///
/// A multi-row drag is not a loop over single moves: each move shifts the
/// indices the next one was computed against. The selected rows are lifted out
/// together and put back as a block, which is also what the user sees — the
/// three rows they dragged stay in the order they were in, whether they were
/// adjacent or picked out of different parts of the list.
///
/// [toIndex] is a post-removal position, as it is for one row: the index in
/// the list with every moved row already taken out.
List<T> applyRowMoves<T>(List<T> rows, List<int> fromIndices, int toIndex) {
  if (fromIndices.isEmpty) return rows;
  final seen = <int>{};
  for (final index in fromIndices) {
    if (index < 0 || index >= rows.length) {
      throw ArgumentError.value(
        index,
        'fromIndices',
        'outside 0..${rows.length - 1}',
      );
    }
    if (!seen.add(index)) {
      throw ArgumentError.value(index, 'fromIndices', 'given twice');
    }
  }
  if (toIndex < 0) {
    throw ArgumentError.value(
      toIndex,
      'toIndex',
      'A row move needs a non-negative target index',
    );
  }

  final ordered = seen.toList()..sort();
  final block = [for (final index in ordered) rows[index]];
  final rest = <T>[];
  for (var i = 0; i < rows.length; i++) {
    if (!seen.contains(i)) rest.add(rows[i]);
  }
  final at = toIndex < rest.length ? toIndex : rest.length;
  rest.insertAll(at, block);
  return rest;
}

/// Where a block of rows lands, given the row it was dropped onto.
///
/// The answer is a post-removal index, so it is computed against the list with
/// the dragged rows already gone — which is why it cannot be read off the
/// original list.
int resolveBlockTarget(
  List<int> fromIndices,
  int targetIndex,
  RowDropEdge edge,
) {
  final insertBefore =
      edge == RowDropEdge.before ? targetIndex : targetIndex + 1;
  var shift = 0;
  for (final index in fromIndices) {
    if (index < insertBefore) shift++;
  }
  final at = insertBefore - shift;
  return at < 0 ? 0 : at;
}

/// The gap [rankBetween] leaves between rows when it has a free choice.
///
/// A whole number per row, spaced, so that the first few thousand moves
/// bisect gaps rather than exhausting them.
const double rankStep = 1024;

/// A rank that sorts between [before] and [after].
///
/// This is the whole reason ranked mode is one write and not a renumber: a row
/// dropped between two others needs a number between their two numbers, and
/// the rows below it keep the numbers they had.
///
/// `null` means "nothing there": a null [before] is a drop at the top, a null
/// [after] is a drop at the bottom, and both null is the first row.
///
/// Returns null when the gap has closed — when two adjacent ranks are
/// consecutive doubles with nothing between them. That is not an error and it
/// is not a reason to round: it means the column needs [normaliseRanks] run
/// over it, and a caller that ignored a silently rounded value would put the
/// row in the wrong place instead.
double? rankBetween(double? before, double? after) {
  if (before != null && !before.isFinite) {
    throw ArgumentError.value(before, 'before', 'A rank must be finite');
  }
  if (after != null && !after.isFinite) {
    throw ArgumentError.value(after, 'after', 'A rank must be finite');
  }
  if (before == null && after == null) return 0;
  if (before == null) return after! - rankStep;
  if (after == null) return before + rankStep;
  if (before >= after) {
    throw ArgumentError(
      'Ranks must be given in order: $before is not below $after.',
    );
  }
  final middle = before + (after - before) / 2;
  return middle > before && middle < after ? middle : null;
}

/// Evenly spaced ranks for [count] rows, for when a gap has closed.
///
/// Renumbering is the expensive path — one write per row — so it is a
/// deliberate call a caller makes when [rankBetween] says the gap is gone, not
/// something that happens quietly on a move that looked cheap.
List<double> normaliseRanks(int count) {
  if (count < 0) {
    throw ArgumentError.value(
      count,
      'count',
      'A rank normalisation needs a non-negative count',
    );
  }
  return [for (var i = 0; i < count; i++) i * rankStep];
}

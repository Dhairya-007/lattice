/// Crosstabs: a field's distinct values turned into columns.
///
/// Grouping puts categories down the side. A pivot puts a second field's
/// values across the top as well, and aggregates what falls in each cell —
/// revenue by region down the side, by quarter across the top.
///
/// Built on the pieces that were already here: [GroupSpec] decides the buckets
/// and their order, [Aggregation] decides what a cell holds. The work this
/// module does is the part those two do not cover, which is mostly the three
/// things below.
///
/// **Totals are computed over rows, never by adding up cells.** A row total
/// made by summing the cells of that row is right for `sum` and `count` and
/// wrong for everything else: the average of four quarterly averages is not the
/// year's average unless the quarters had equal row counts, and the maximum of
/// four maxima is only right by luck of being the same operation twice. Every
/// total here is its aggregation applied to the rows it covers.
///
/// **An empty cell is absent, not zero.** "No rows matched this combination"
/// and "the rows summed to zero" are different facts about the data, and a
/// table that renders them identically cannot be read.
///
/// **Columns are capped.** Pivoting on a high-cardinality field asks for one
/// column per distinct value; on an id column that is one per row. The cap is
/// applied after ordering, so what survives is the first N in column order
/// rather than an arbitrary N, and [PivotTable.truncatedColumns] says how many
/// were left out instead of the table quietly being incomplete.
library;

import 'aggregate.dart';
import 'compare.dart';
import 'group.dart';
import 'sort.dart';

/// How many columns a pivot will generate before it stops and says so.
const int defaultPivotColumnLimit = 100;

/// A pivot's shape, validated once.
class PivotSpec {
  PivotSpec({
    required this.rows,
    required this.column,
    required this.values,
    this.columnLimit = defaultPivotColumnLimit,
    this.rowTotals = false,
    this.columnTotals = false,
    this.compareColumns,
  }) {
    if (values.isEmpty) {
      throw ArgumentError.value(
        values,
        'values',
        'A pivot needs at least one value aggregation: a crosstab with '
            'nothing in its cells is an empty grid',
      );
    }
    if (columnLimit <= 0) {
      throw ArgumentError.value(
        columnLimit,
        'columnLimit',
        'A pivot column limit must be positive',
      );
    }
    final ids = <String>{};
    for (final value in values) {
      if (!ids.add(value.id)) {
        throw ArgumentError.value(
          value.id,
          'values',
          'Two pivot values share this id. Give one of them an explicit id',
        );
      }
    }
  }

  /// Fields grouped down the side, outermost first. More than one nests, the
  /// same way grouping does.
  final List<GroupSpec> rows;

  /// The field whose distinct values become the columns.
  final GroupSpec column;

  /// What each cell holds. More than one puts several numbers in each cell.
  final List<Aggregation> values;

  /// How many columns to generate at most.
  ///
  /// A pivot that would exceed it is truncated rather than refused: a partial
  /// crosstab with a stated count of what is missing is more use than an
  /// error, and far more use than ten thousand columns.
  final int columnLimit;

  /// Whether a total belongs on the right of each row.
  ///
  /// [PivotRow.total] is computed either way, because a grouped row needs its
  /// own subtotal to be worth drawing; this is the flag an adapter reads to
  /// decide whether to draw a total column.
  final bool rowTotals;

  /// A total row under the table, filling [PivotTable.columnTotals].
  final bool columnTotals;

  /// Orders the column headers. Defaults to the engine's value comparator.
  final Comparator<Object?>? compareColumns;

  /// The value ids, in order, for a header or an export.
  List<String> get valueIds => [for (final value in values) value.id];

  @override
  String toString() {
    final down = rows.isEmpty
        ? '(none)'
        : [for (final spec in rows) spec.field].join(', ');
    return 'PivotSpec($down × ${column.field}, ${values.length} values)';
  }
}

/// One generated column: a distinct value of the pivoted field.
class PivotColumn {
  const PivotColumn({
    required this.key,
    required this.label,
    required this.id,
    required this.count,
  });

  /// The bucket key, as `GroupSpec.keyFor` produced it.
  final Object? key;

  /// What to put in the header.
  final String label;

  /// A stable identifier, safe to use as a map key.
  final String id;

  /// How many source rows fell in this column, across every row group.
  final int count;

  @override
  String toString() => 'PivotColumn($label, $count rows)';
}

/// One row of the crosstab, which may have rows of its own.
///
/// [cells] is keyed by [PivotColumn.id]. A column with no matching rows has no
/// entry at all rather than an entry holding zeros — see the note on empty
/// cells in this library's description.
class PivotRow<T> {
  const PivotRow({
    required this.path,
    required this.key,
    required this.label,
    required this.depth,
    required this.rows,
    required this.children,
    required this.cells,
    required this.total,
  });

  /// Path through the row groupings, as a group path.
  final String path;

  final Object? key;
  final String label;

  /// 0 for an outermost row group.
  final int depth;

  /// The source rows under this row, including those under its children.
  final List<T> rows;

  final List<PivotRow<T>> children;

  /// Aggregates per column, keyed by column id. Absent means no rows.
  final Map<String, AggregateResult> cells;

  /// This row across every column.
  ///
  /// Computed from [rows], not from [cells]: see the note on totals. Present
  /// whether or not `rowTotals` was asked for, because a grouped row needs its
  /// own subtotal to be worth drawing.
  final AggregateResult total;

  bool get isLeaf => children.isEmpty;

  /// One cell's value, or null when no rows fell in it.
  ///
  /// Null rather than zero, and null rather than throwing: a crosstab is mostly
  /// holes, and asking about one is the normal case.
  Object? value(String columnId, String aggregationId) =>
      cells[columnId]?[aggregationId];

  @override
  String toString() =>
      'PivotRow($label, ${rows.length} rows, ${cells.length} cells)';
}

/// A built crosstab.
class PivotTable<T> {
  const PivotTable({
    required this.spec,
    required this.columns,
    required this.truncatedColumns,
    required this.rows,
    required this.sourceRows,
    required this.columnTotals,
    required this.grandTotal,
  });

  final PivotSpec spec;

  /// Generated columns, in column order.
  final List<PivotColumn> columns;

  /// How many distinct values of the pivoted field did not become columns.
  ///
  /// Zero unless the column limit was reached. A table showing a non-zero count
  /// here is incomplete, and should say so on screen rather than look finished.
  final int truncatedColumns;

  /// The row groups, outermost first, each with its children.
  final List<PivotRow<T>> rows;

  /// Every source row the pivot covers, after truncation.
  final List<T> sourceRows;

  /// Column totals, keyed by column id. Computed over rows.
  final Map<String, AggregateResult> columnTotals;

  /// Every row, every column. Computed over rows.
  final AggregateResult grandTotal;

  /// Whether any column was left out.
  bool get isTruncated => truncatedColumns > 0;

  /// The rows flattened depth-first, which is drawing order.
  List<PivotRow<T>> get flatRows {
    final out = <PivotRow<T>>[];
    void walk(List<PivotRow<T>> rows) {
      for (final row in rows) {
        out.add(row);
        walk(row.children);
      }
    }

    walk(rows);
    return out;
  }

  /// A column by its id.
  PivotColumn? column(String id) {
    for (final column in columns) {
      if (column.id == id) return column;
    }
    return null;
  }

  @override
  String toString() {
    final tail = isTruncated ? ', $truncatedColumns columns omitted)' : ')';
    return 'PivotTable(${rows.length} row groups × '
        '${columns.length} columns$tail';
  }
}

class _Bucket<T> {
  _Bucket(this.key, this.label);

  final Object? key;
  final String label;
  final List<T> rows = [];
}

/// Builds a crosstab from [rows].
///
/// [read] is how a value is taken out of a row — the same function the rest of
/// the engine is given, so a pivot sees computed columns the way everything
/// else does.
PivotTable<T> buildPivot<T>(
  List<T> rows,
  PivotSpec spec,
  Object? Function(T row, String field) read,
) {
  // Columns first: which buckets exist, in what order, and which survive the
  // cap. Everything else is computed against the surviving set, so a truncated
  // column contributes to no cell and to no total — a total that included
  // columns the table does not show would not add up on screen.
  final buckets = <String, _Bucket<T>>{};
  for (final row in rows) {
    final key = spec.column.keyFor(read(row, spec.column.field));
    final id = pathKeySegment(key);
    (buckets[id] ??= _Bucket<T>(key, spec.column.labelFor(key))).rows.add(row);
  }

  final compare = spec.compareColumns ?? compareValues;
  final ordered = buckets.entries.toList()
    ..sort((a, b) => compare(a.value.key, b.value.key));
  final kept = ordered.take(spec.columnLimit).toList();
  final truncatedColumns = ordered.length - kept.length;

  final columns = [
    for (final entry in kept)
      PivotColumn(
        key: entry.value.key,
        label: entry.value.label,
        id: entry.key,
        count: entry.value.rows.length,
      ),
  ];
  final keptIds = {for (final column in columns) column.id};

  String columnOf(T row) =>
      pathKeySegment(spec.column.keyFor(read(row, spec.column.field)));

  final sourceRows = truncatedColumns == 0
      ? rows
      : [
          for (final row in rows)
            if (keptIds.contains(columnOf(row))) row
        ];

  Map<String, AggregateResult> cellsFor(List<T> covered) {
    final byColumn = <String, List<T>>{};
    for (final row in covered) {
      final id = columnOf(row);
      if (!keptIds.contains(id)) continue;
      (byColumn[id] ??= <T>[]).add(row);
    }
    return {
      for (final entry in byColumn.entries)
        entry.key: computeAggregates(entry.value, spec.values, read),
    };
  }

  List<PivotRow<T>> build(
    List<T> covered,
    List<GroupSpec> specs,
    int depth,
    String parentPath,
  ) {
    if (specs.isEmpty) return const [];
    final level = specs.first;

    final rowBuckets = <String, _Bucket<T>>{};
    for (final row in covered) {
      final key = level.keyFor(read(row, level.field));
      final id = pathKeySegment(key);
      (rowBuckets[id] ??= _Bucket<T>(key, level.labelFor(key))).rows.add(row);
    }

    final sorted = rowBuckets.values.toList()
      ..sort(
        (a, b) => level.direction == SortDirection.descending
            ? compareValues(b.key, a.key)
            : compareValues(a.key, b.key),
      );

    return [
      for (final bucket in sorted)
        () {
          final segment = groupPathSegment(level.field, bucket.key);
          final path = parentPath.isEmpty ? segment : '$parentPath/$segment';
          return PivotRow<T>(
            path: path,
            key: bucket.key,
            label: bucket.label,
            depth: depth,
            rows: bucket.rows,
            children: build(bucket.rows, specs.sublist(1), depth + 1, path),
            cells: cellsFor(bucket.rows),
            total: computeAggregates(bucket.rows, spec.values, read),
          );
        }(),
    ];
  }

  return PivotTable<T>(
    spec: spec,
    columns: columns,
    truncatedColumns: truncatedColumns,
    rows: build(sourceRows, spec.rows, 0, ''),
    sourceRows: sourceRows,
    columnTotals: spec.columnTotals ? cellsFor(sourceRows) : const {},
    grandTotal: computeAggregates(sourceRows, spec.values, read),
  );
}

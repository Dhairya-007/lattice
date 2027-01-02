import 'package:lattice_core/lattice_core.dart';
import 'package:test/test.dart';

class Sale {
  const Sale(this.region, this.quarter, this.rep, this.amount);

  final String region;
  final String? quarter;
  final String rep;
  final num amount;
}

List<Sale> sales() => const [
      Sale('North', 'Q1', 'Ada', 100),
      Sale('North', 'Q1', 'Bo', 300),
      Sale('North', 'Q2', 'Ada', 50),
      Sale('South', 'Q1', 'Cy', 20),
      Sale('South', 'Q3', 'Cy', 80),
      Sale('South', 'Q3', 'Ada', 0),
    ];

Object? read(Sale row, String field) {
  switch (field) {
    case 'region':
      return row.region;
    case 'quarter':
      return row.quarter;
    case 'rep':
      return row.rep;
    case 'amount':
      return row.amount;
  }
  return null;
}

final sum = Aggregation('amount');
final avg = Aggregation('amount', type: AggregateType.average, id: 'avg');
final max = Aggregation('amount', type: AggregateType.max, id: 'max');
final count = Aggregation('amount', type: AggregateType.count, id: 'count');

PivotSpec bySales({
  List<GroupSpec>? rows,
  List<Aggregation>? values,
  int columnLimit = defaultPivotColumnLimit,
  bool columnTotals = false,
  Comparator<Object?>? compareColumns,
}) {
  return PivotSpec(
    rows: rows ?? const [GroupSpec('region')],
    column: const GroupSpec('quarter'),
    values: values ?? [sum],
    columnLimit: columnLimit,
    columnTotals: columnTotals,
    compareColumns: compareColumns,
  );
}

void main() {
  group('the shape of a crosstab', () {
    test('turns the pivoted field into columns, in order', () {
      final table = buildPivot(sales(), bySales(), read);
      expect([for (final c in table.columns) c.label], ['Q1', 'Q2', 'Q3']);
      expect([for (final c in table.columns) c.count], [3, 1, 2]);
    });

    test('puts the row fields down the side', () {
      final table = buildPivot(sales(), bySales(), read);
      expect([for (final r in table.rows) r.label], ['North', 'South']);
      expect(table.rows.every((r) => r.depth == 0), isTrue);
    });

    test('nests several row fields', () {
      final table = buildPivot(
        sales(),
        bySales(rows: const [GroupSpec('region'), GroupSpec('rep')]),
        read,
      );
      expect([for (final r in table.rows[0].children) r.label], ['Ada', 'Bo']);
      expect(table.rows[0].children[0].depth, 1);
      expect([
        for (final r in table.flatRows) r.label
      ], [
        'North',
        'Ada',
        'Bo',
        'South',
        'Ada',
        'Cy',
      ]);
    });

    test('honours a descending row grouping', () {
      final table = buildPivot(
        sales(),
        bySales(
          rows: const [
            GroupSpec('region', direction: SortDirection.descending),
          ],
        ),
        read,
      );
      expect([for (final r in table.rows) r.label], ['South', 'North']);
    });

    test('orders columns with a comparator when given one', () {
      final table = buildPivot(
        sales(),
        bySales(compareColumns: (a, b) => '$b'.compareTo('$a')),
        read,
      );
      expect([for (final c in table.columns) c.label], ['Q3', 'Q2', 'Q1']);
    });

    test('finds a column by id, and says what it is', () {
      final table = buildPivot(sales(), bySales(), read);
      expect(table.column(table.columns.first.id), same(table.columns.first));
      expect(table.column('nope'), isNull);
      expect(table.toString(), contains('3 columns'));
    });
  });

  group('cells', () {
    test('aggregate what falls in each one', () {
      final table = buildPivot(sales(), bySales(), read);
      final north = table.rows[0];
      expect(north.value(table.columns[0].id, sum.id), 400);
      expect(north.value(table.columns[1].id, sum.id), 50);
    });

    test('are absent, not zero, when no rows matched', () {
      // North sold nothing in Q3. That is not the same fact as South's Q3 Ada
      // row, which is an amount of 0, and a table showing both as "0" cannot
      // be read.
      final table = buildPivot(sales(), bySales(), read);
      final q3 = table.columns[2].id;
      expect(table.rows[0].cells.containsKey(q3), isFalse);
      expect(table.rows[0].value(q3, sum.id), isNull);
      expect(table.rows[1].value(q3, sum.id), 80);
    });

    test('distinguish a zero total from an absent one', () {
      final table = buildPivot(const [
        Sale('North', 'Q1', 'Ada', 0),
      ], bySales(), read);
      final q1 = table.columns[0].id;
      expect(table.rows[0].value(q1, sum.id), 0);
      expect(table.rows[0].cells.containsKey(q1), isTrue);
    });

    test('hold several values at once', () {
      final table = buildPivot(
        sales(),
        bySales(values: [sum, avg, count]),
        read,
      );
      final q1 = table.columns[0].id;
      expect(table.rows[0].value(q1, sum.id), 400);
      expect(table.rows[0].value(q1, 'avg'), 200);
      expect(table.rows[0].value(q1, 'count'), 2);
    });
  });

  group('totals', () {
    test('are computed over rows, not by adding up cells', () {
      // North: Q1 holds 100 and 300, Q2 holds 50. The cell averages are 200
      // and 50, whose mean is 125. The average over the three rows is 150, and
      // that is the number the year actually averaged.
      final table = buildPivot(sales(), bySales(values: [avg]), read);
      final north = table.rows[0];
      expect(north.total['avg'], 150);

      final cellAverages = [
        for (final column in table.columns)
          if (north.value(column.id, 'avg') case final num value) value,
      ];
      final meanOfCells =
          cellAverages.reduce((a, b) => a + b) / cellAverages.length;
      expect(meanOfCells, 125);
      expect(north.total['avg'], isNot(meanOfCells));
    });

    test('are right for max too, which hides the bug by accident', () {
      final table = buildPivot(sales(), bySales(values: [max]), read);
      expect(table.rows[0].total['max'], 300);
    });

    test('give a parent row the total of its children', () {
      final table = buildPivot(
        sales(),
        bySales(rows: const [GroupSpec('region'), GroupSpec('rep')]),
        read,
      );
      final north = table.rows[0];
      expect(north.total[sum.id], 450);
      var childSum = 0;
      for (final child in north.children) {
        childSum += child.total[sum.id]! as int;
      }
      expect(childSum, 450);
    });

    test('include column totals only when asked', () {
      expect(buildPivot(sales(), bySales(), read).columnTotals, isEmpty);
      final table = buildPivot(sales(), bySales(columnTotals: true), read);
      expect(table.columnTotals[table.columns[0].id]?[sum.id], 420);
    });

    test('always include a grand total, over every row', () {
      expect(buildPivot(sales(), bySales(), read).grandTotal[sum.id], 550);
    });
  });

  group('the column cap', () {
    test('keeps the first N in column order, not an arbitrary N', () {
      final table = buildPivot(sales(), bySales(columnLimit: 2), read);
      expect([for (final c in table.columns) c.label], ['Q1', 'Q2']);
      expect(table.truncatedColumns, 1);
      expect(table.isTruncated, isTrue);
      expect(table.toString(), contains('1 columns omitted'));
    });

    test('drops the truncated rows from every total, so the table adds up', () {
      // Q3 is cut, so its 80 and 0 leave the grand total: 550 less 80 is 470.
      // A total that counted them would not match the columns on screen.
      final table = buildPivot(sales(), bySales(columnLimit: 2), read);
      expect(table.grandTotal[sum.id], 470);
      expect(table.sourceRows, hasLength(4));
      expect([for (final r in table.rows) r.label], ['North', 'South']);
      expect(table.rows[1].total[sum.id], 20);
    });

    test('is not truncated when everything fits', () {
      final table = buildPivot(sales(), bySales(), read);
      expect(table.truncatedColumns, 0);
      expect(table.isTruncated, isFalse);
      expect(table.sourceRows, hasLength(6));
    });
  });

  group('what a spec refuses', () {
    test('refuses a pivot with nothing in its cells', () {
      expect(
        () => PivotSpec(
          rows: const [GroupSpec('region')],
          column: const GroupSpec('quarter'),
          values: const [],
        ),
        throwsArgumentError,
      );
    });

    test('refuses two values that would collide on one id', () {
      expect(() => bySales(values: [sum, sum]), throwsArgumentError);
    });

    test('refuses a limit that is not positive', () {
      expect(() => bySales(columnLimit: 0), throwsArgumentError);
      expect(() => bySales(columnLimit: -1), throwsArgumentError);
    });

    test('describes itself', () {
      expect(bySales().toString(), 'PivotSpec(region × quarter, 1 values)');
      expect(bySales().valueIds, [sum.id]);
    });
  });

  group('edge cases', () {
    test('builds an empty table from no rows', () {
      final table = buildPivot(<Sale>[], bySales(), read);
      expect(table.columns, isEmpty);
      expect(table.rows, isEmpty);
      expect(table.flatRows, isEmpty);
      expect(table.truncatedColumns, 0);
    });

    test('buckets a null pivot value under its blank label', () {
      final table = buildPivot(const [
        Sale('North', null, 'Ada', 5),
      ], bySales(), read);
      expect(table.columns[0].label, '(blank)');
      expect(table.columns[0].key, isNull);
    });

    test('is its totals alone when no row field is given', () {
      final table = buildPivot(sales(), bySales(rows: const []), read);
      expect(table.rows, isEmpty);
      expect(table.grandTotal[sum.id], 550);
      expect(table.columns, hasLength(3));
    });

    test('gives each row a path that identifies it', () {
      final table = buildPivot(
        sales(),
        bySales(rows: const [GroupSpec('region'), GroupSpec('rep')]),
        read,
      );
      final paths = [for (final r in table.flatRows) r.path];
      expect(paths.toSet(), hasLength(paths.length));
      expect(table.rows[0].children[0].path, contains(table.rows[0].path));
    });

    test('marks leaves', () {
      final table = buildPivot(
        sales(),
        bySales(rows: const [GroupSpec('region'), GroupSpec('rep')]),
        read,
      );
      expect(table.rows[0].isLeaf, isFalse);
      expect(table.rows[0].children[0].isLeaf, isTrue);
      expect(table.rows[0].toString(), contains('North'));
    });
  });
}

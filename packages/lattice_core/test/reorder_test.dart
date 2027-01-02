import 'package:lattice_core/lattice_core.dart';
import 'package:test/test.dart';

class Row {
  const Row(this.id);

  final int id;
}

List<Row> rows(List<int> ids) => [for (final id in ids) Row(id)];

List<int> ids(List<Row> list) => [for (final row in list) row.id];

RowMoveContext<Row> context(
  List<Row> list, {
  bool sorted = false,
  bool grouped = false,
  bool tree = false,
  bool keyed = true,
}) {
  return RowMoveContext<Row>(
    rows: list,
    keyFor: (row) => keyed ? row.id : null,
    isSorted: sorted,
    isGrouped: grouped,
    isTree: tree,
  );
}

void main() {
  group('resolving a drop onto a row', () {
    test('moves a row up, landing before its target', () {
      final list = rows([1, 2, 3, 4]);
      final result = resolveRowMove(context(list), 4, 2, RowDropEdge.before);
      expect(result.ok, isTrue);
      expect(ids(applyRowMove(list, result.move!)), [1, 4, 2, 3]);
    });

    test('moves a row up, landing after its target', () {
      final list = rows([1, 2, 3, 4]);
      final result = resolveRowMove(context(list), 4, 2, RowDropEdge.after);
      expect(ids(applyRowMove(list, result.move!)), [1, 2, 4, 3]);
    });

    test('moves a row down, landing after its target', () {
      final list = rows([1, 2, 3, 4]);
      final result = resolveRowMove(context(list), 1, 3, RowDropEdge.after);
      expect(ids(applyRowMove(list, result.move!)), [2, 3, 1, 4]);
    });

    test('drops the first row onto the last and leaves it last', () {
      // The off-by-one this convention exists for: an index taken against the
      // original list would land second from the bottom.
      final list = rows([1, 2, 3, 4]);
      final result = resolveRowMove(context(list), 1, 4, RowDropEdge.after);
      expect(ids(applyRowMove(list, result.move!)), [2, 3, 4, 1]);
    });

    test('drops the last row onto the first and leaves it first', () {
      final list = rows([1, 2, 3, 4]);
      final result = resolveRowMove(context(list), 4, 1, RowDropEdge.before);
      expect(ids(applyRowMove(list, result.move!)), [4, 1, 2, 3]);
    });
  });

  group('what a move refuses to do', () {
    test('refuses while a sort is active, and says what to do about it', () {
      final result = resolveRowMove(
        context(rows([1, 2, 3]), sorted: true),
        1,
        3,
        RowDropEdge.after,
      );
      expect(result.ok, isFalse);
      expect(result.refusal, RowMoveRefusal.sorted);
      expect(result.message, contains('Clear the sort'));
    });

    test('refuses while grouped', () {
      final result = resolveRowMove(
        context(rows([1, 2, 3]), grouped: true),
        1,
        3,
        RowDropEdge.after,
      );
      expect(result.refusal, RowMoveRefusal.grouped);
    });

    test('refuses in a tree, because that is reparenting', () {
      final result = resolveRowMove(
        context(rows([1, 2, 3]), tree: true),
        1,
        3,
        RowDropEdge.after,
      );
      expect(result.refusal, RowMoveRefusal.tree);
    });

    test('refuses without row identity', () {
      final result = resolveRowMove(
        context(rows([1, 2, 3]), keyed: false),
        1,
        3,
        RowDropEdge.after,
      );
      expect(result.refusal, RowMoveRefusal.noIdentity);
    });

    test('refuses a drop onto the row itself', () {
      final result =
          resolveRowMove(context(rows([1, 2, 3])), 2, 2, RowDropEdge.after);
      expect(result.refusal, RowMoveRefusal.sameRow);
    });

    test('names which of the two rows is missing', () {
      final list = rows([1, 2, 3]);
      expect(
        resolveRowMove(context(list), 9, 2, RowDropEdge.after).refusal,
        RowMoveRefusal.rowNotFound,
      );
      expect(
        resolveRowMove(context(list), 2, 9, RowDropEdge.after).refusal,
        RowMoveRefusal.targetNotFound,
      );
    });

    test('refuses a move that would change nothing', () {
      final list = rows([1, 2, 3]);
      final result = resolveRowMove(context(list), 2, 1, RowDropEdge.after);
      expect(result.refusal, RowMoveRefusal.noChange);
    });

    test('has a sentence for every refusal', () {
      for (final refusal in RowMoveRefusal.values) {
        expect(refusalMessage(refusal).length, greaterThan(10));
      }
    });
  });

  group('a filtered view', () {
    test('lands a row against its source neighbour, not its visible one', () {
      // Rows 2, 3, 5 and 6 are filtered out but still in the source list.
      // Dropping 7 after 1 has to put it between 1 and 2, which is the same
      // thing on screen as "between 1 and 4" and only one of them survives
      // the filter being cleared.
      final list = rows([1, 2, 3, 4, 5, 6, 7]);
      final result = resolveRowMove(context(list), 7, 1, RowDropEdge.after);
      expect(
        ids(applyRowMove(list, result.move!)),
        [1, 7, 2, 3, 4, 5, 6],
      );
    });

    test('does not leapfrog the rows a filter is hiding', () {
      final list = rows([1, 2, 3, 4, 5, 6, 7]);
      final result = resolveRowMove(context(list), 1, 4, RowDropEdge.after);
      expect(
        ids(applyRowMove(list, result.move!)),
        [2, 3, 4, 1, 5, 6, 7],
      );
    });
  });

  group('RowMove', () {
    test('inverts by swapping its indices', () {
      final list = rows([1, 2, 3, 4]);
      final move = RowMove<Row>(row: list[0], fromIndex: 0, toIndex: 3);
      final moved = applyRowMove(list, move);
      expect(ids(moved), [2, 3, 4, 1]);
      expect(ids(applyRowMove(moved, move.inverse)), [1, 2, 3, 4]);
    });

    test('round-trips every single-row move on a list of six', () {
      final list = rows([1, 2, 3, 4, 5, 6]);
      for (var from = 0; from < list.length; from++) {
        for (var to = 0; to < list.length; to++) {
          final move =
              RowMove<Row>(row: list[from], fromIndex: from, toIndex: to);
          final moved = applyRowMove(list, move);
          expect(moved, hasLength(list.length));
          expect(ids(applyRowMove(moved, move.inverse)), ids(list));
        }
      }
    });

    test('knows when it does nothing', () {
      final move = RowMove<Row>(row: const Row(1), fromIndex: 2, toIndex: 2);
      expect(move.isNoop, isTrue);
      expect(move.toString(), 'RowMove(2 -> 2)');
    });

    test('refuses a negative index', () {
      expect(
        () => RowMove<Row>(row: const Row(1), fromIndex: -1, toIndex: 0),
        throwsArgumentError,
      );
      expect(
        () => RowMove<Row>(row: const Row(1), fromIndex: 0, toIndex: -1),
        throwsArgumentError,
      );
    });

    test('refuses to apply a move that starts past the end', () {
      final move = RowMove<Row>(row: const Row(1), fromIndex: 9, toIndex: 0);
      expect(() => applyRowMove(rows([1, 2]), move), throwsArgumentError);
    });

    test('carries either a move or a refusal, never both', () {
      final ok = RowMoveResult<Row>.of(
        RowMove<Row>(row: const Row(1), fromIndex: 0, toIndex: 1),
      );
      expect(ok.refusal, isNull);
      expect(ok.message, isNull);
      final no = RowMoveResult<Row>.refused(RowMoveRefusal.sorted);
      expect(no.move, isNull);
      expect(no.ok, isFalse);
      expect(no.toString(), contains('refused'));
    });
  });

  group('moving several rows at once', () {
    test('keeps the block in its own order, not the drag order', () {
      expect(ids(applyRowMoves(rows([1, 2, 3, 4, 5]), [3, 0], 2)),
          [2, 3, 1, 4, 5]);
    });

    test('lifts non-adjacent rows out and puts them back together', () {
      expect(
        ids(applyRowMoves(rows([1, 2, 3, 4, 5, 6]), [0, 2, 4], 3)),
        [2, 4, 6, 1, 3, 5],
      );
    });

    test('is not a loop over single moves', () {
      // Applied one at a time against indices computed up front this would
      // scramble: each move shifts what the next one was measured against.
      expect(
        ids(applyRowMoves(rows([1, 2, 3, 4, 5]), [0, 1], 3)),
        [3, 4, 5, 1, 2],
      );
    });

    test('clamps a target past the end', () {
      expect(ids(applyRowMoves(rows([1, 2, 3]), [0], 99)), [2, 3, 1]);
    });

    test('returns the list untouched when nothing moves', () {
      final list = rows([1, 2, 3]);
      expect(applyRowMoves(list, [], 1), same(list));
    });

    test('refuses an index outside the list, or one given twice', () {
      final list = rows([1, 2, 3]);
      expect(() => applyRowMoves(list, [5], 0), throwsArgumentError);
      expect(() => applyRowMoves(list, [1, 1], 0), throwsArgumentError);
      expect(() => applyRowMoves(list, [0], -1), throwsArgumentError);
    });

    test('resolves a block target against the list with the block gone', () {
      // Rows at 0 and 1 dragged onto row 3, dropped below it. With both
      // lifted out, row 3 sits at index 1, so the block lands at 2.
      expect(resolveBlockTarget([0, 1], 3, RowDropEdge.after), 2);
      expect(resolveBlockTarget([0, 1], 3, RowDropEdge.before), 1);
      expect(resolveBlockTarget([3, 4], 1, RowDropEdge.before), 1);
      expect(resolveBlockTarget([0], 0, RowDropEdge.before), 0);
    });
  });

  group('ranks', () {
    test('puts a row between two others without touching either', () {
      final rank = rankBetween(0, rankStep)!;
      expect(rank, greaterThan(0));
      expect(rank, lessThan(rankStep));
    });

    test('steps away from a single neighbour', () {
      expect(rankBetween(null, 0), -rankStep);
      expect(rankBetween(0, null), rankStep);
      expect(rankBetween(null, null), 0);
    });

    test('keeps ordering through repeated bisection', () {
      var low = 0.0;
      const high = rankStep;
      for (var i = 0; i < 40; i++) {
        final next = rankBetween(low, high);
        if (next == null) break;
        expect(next, greaterThan(low));
        expect(next, lessThan(high));
        low = next;
      }
    });

    test('says the gap has closed instead of rounding into it', () {
      // Two consecutive doubles have nothing between them. Rounding would put
      // the row equal to a neighbour, and equal ranks are an arbitrary order.
      const before = 1.0;
      final after = 1.0 + 2.220446049250313e-16;
      expect(after, greaterThan(before));
      expect(rankBetween(before, after), isNull);
    });

    test('refuses ranks given out of order, or not finite', () {
      expect(() => rankBetween(5, 5), throwsArgumentError);
      expect(() => rankBetween(5, 1), throwsArgumentError);
      expect(() => rankBetween(double.nan, 1), throwsArgumentError);
      expect(() => rankBetween(0, double.infinity), throwsArgumentError);
    });

    test('renumbers with room to bisect again', () {
      final ranks = normaliseRanks(4);
      expect(ranks, [0, rankStep, rankStep * 2, rankStep * 3]);
      expect(rankBetween(ranks[0], ranks[1]), isNotNull);
      expect(normaliseRanks(0), isEmpty);
      expect(() => normaliseRanks(-1), throwsArgumentError);
    });
  });
}

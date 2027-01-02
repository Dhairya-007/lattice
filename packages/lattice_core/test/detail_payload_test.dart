import 'dart:async';

import 'package:lattice_core/lattice_core.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

GridController<Product> gridWith(
  Future<Object?> Function(Product row) loader,
) {
  return GridController<Product>(
    columns: [
      GridColumn<Product>(field: 'name', title: 'Name', value: (p) => p.name),
    ],
    dataSource: InMemoryDataSource<Product>(sampleProducts()),
    rowKey: (p) => p.id,
    detailHeight: 120,
    detailLoader: loader,
  );
}

/// A loader whose futures are completed by the test, one row at a time.
class Gate {
  final Map<int, Completer<Object?>> _pending = {};
  final List<int> calls = [];

  Future<Object?> load(Product row) {
    calls.add(row.id);
    return (_pending[row.id] = Completer<Object?>()).future;
  }

  void settle(int id, Object? value) => _pending[id]?.complete(value);

  void fail(int id, Object error) => _pending[id]?.completeError(error);
}

/// Lets the loader's future and the controller's continuation both run.
Future<void> settle() => Future<void>.delayed(Duration.zero);

void main() {
  group('loading a panel', () {
    test('asks only when the panel opens', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      expect(gate.calls, isEmpty);
      expect(grid.hasLazyDetails, isTrue);

      grid.toggleDetail(1);
      expect(gate.calls, [1]);
      expect(grid.isDetailLoading(1), isTrue);
      expect(grid.detailPayload(1), isNull);

      gate.settle(1, ['a', 'b']);
      await settle();
      expect(grid.isDetailLoading(1), isFalse);
      expect(grid.detailPayload(1), ['a', 'b']);
      expect(grid.hasDetailPayload(1), isTrue);
    });

    test('does not ask for panels nobody opened', () {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid.toggleDetail(3);
      expect(gate.calls, [3]);
    });

    test('notifies when the contents arrive', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      var notifications = 0;
      grid.addListener(() => notifications++);
      grid.toggleDetail(1);
      final before = notifications;
      gate.settle(1, 'done');
      await settle();
      expect(notifications, greaterThan(before));
    });

    test('keeps the contents when the panel closes, and reopens instantly',
        () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid.toggleDetail(1);
      gate.settle(1, 'kept');
      await settle();

      grid.toggleDetail(1);
      expect(grid.isDetailOpen(1), isFalse);
      expect(grid.detailPayload(1), 'kept');

      grid.toggleDetail(1);
      expect(grid.isDetailLoading(1), isFalse);
      expect(gate.calls, [1]);
    });

    test('loads through setDetailOpen too', () {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid.setDetailOpen(2, true);
      expect(gate.calls, [2]);
      grid
        ..setDetailOpen(2, false)
        ..setDetailOpen(2, false);
      expect(gate.calls, [2]);
    });
  });

  group('a panel that fails', () {
    test('records the error on the row, not on the grid', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid.toggleDetail(1);
      gate.fail(1, StateError('no line items'));
      await settle();
      expect((grid.detailError(1) as StateError).message, 'no line items');
      expect(grid.error, isNull);
      expect(grid.isDetailLoading(1), isFalse);
      // The table is still perfectly readable.
      expect(grid.rowCount, greaterThan(0));
    });

    test('does not retry on every open', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid.toggleDetail(1);
      gate.fail(1, StateError('nope'));
      await settle();

      grid
        ..toggleDetail(1)
        ..toggleDetail(1);
      expect(gate.calls, [1]);
    });

    test('tries again after invalidateDetail', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid.toggleDetail(1);
      gate.fail(1, StateError('nope'));
      await settle();

      grid.invalidateDetail(1);
      expect(grid.detailError(1), isNull);
      expect(gate.calls, [1, 1]);
    });

    test('a cancelled fetch is not an error', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid.toggleDetail(1);
      gate.fail(1, const FetchCancelled('superseded'));
      await settle();
      expect(grid.detailError(1), isNull);
      expect(grid.detailPayload(1), isNull);
    });
  });

  group('races', () {
    test('drops a result whose panel was reopened while it was in flight',
        () async {
      // The first request is still out when the user closes the panel,
      // invalidates it and opens it again. Applying the first answer on
      // arrival would show yesterday's line items under today's request.
      //
      // This is the test that found the stuck spinner in the TypeScript
      // sibling: invalidating dropped the token, which makes the in-flight
      // request discard its own result including the branch that clears the
      // loading flag, leaving the key loading with nothing left to clear it.
      final pending = <Completer<Object?>>[];
      final grid = gridWith((row) {
        final completer = Completer<Object?>();
        pending.add(completer);
        return completer.future;
      });
      addTearDown(grid.dispose);

      grid
        ..toggleDetail(1) // request A
        ..toggleDetail(1) // closed
        ..invalidateDetail(1)
        ..toggleDetail(1); // request B
      expect(pending, hasLength(2));

      pending[0].complete('stale');
      await settle();
      expect(grid.detailPayload(1), isNull);
      expect(grid.isDetailLoading(1), isTrue);

      pending[1].complete('fresh');
      await settle();
      expect(grid.detailPayload(1), 'fresh');
    });

    test('asks once while a request is already out', () {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid
        ..toggleDetail(1)
        ..setDetailOpen(1, false)
        ..setDetailOpen(1, true);
      expect(gate.calls, [1]);
    });

    test('drops a result that arrives after the grid is disposed', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      grid.toggleDetail(1);
      grid.dispose();
      gate.settle(1, 'too late');
      await settle();
      expect(grid.detailPayload(1), isNull);
    });
  });

  group('without a loader', () {
    test('says so, and panels still open', () {
      final grid = GridController<Product>(
        columns: [
          GridColumn<Product>(
            field: 'name',
            title: 'Name',
            value: (p) => p.name,
          ),
        ],
        dataSource: InMemoryDataSource<Product>(sampleProducts()),
        rowKey: (p) => p.id,
        detailHeight: 120,
      );
      addTearDown(grid.dispose);
      expect(grid.hasLazyDetails, isFalse);
      grid.toggleDetail(1);
      expect(grid.isDetailOpen(1), isTrue);
      expect(grid.detailPayload(1), isNull);
      expect(grid.isDetailLoading(1), isFalse);
    });

    test('needs row identity to key a payload', () {
      final grid = GridController<Product>(
        columns: [
          GridColumn<Product>(
            field: 'name',
            title: 'Name',
            value: (p) => p.name,
          ),
        ],
        dataSource: InMemoryDataSource<Product>(sampleProducts()),
        detailHeight: 120,
        detailLoader: (row) async => 'x',
      );
      addTearDown(grid.dispose);
      expect(grid.hasLazyDetails, isFalse);
    });
  });

  group('invalidating everything', () {
    test('refetches only the panels that are open', () async {
      final gate = Gate();
      final grid = gridWith(gate.load);
      addTearDown(grid.dispose);
      grid
        ..toggleDetail(1)
        ..toggleDetail(2);
      gate.settle(1, 'one');
      gate.settle(2, 'two');
      await settle();
      grid.toggleDetail(2); // closed, payload kept

      grid.invalidateAllDetails();
      expect(grid.detailPayload(1), isNull);
      expect(grid.detailPayload(2), isNull);
      expect(gate.calls, [1, 2, 1]);
    });
  });
}

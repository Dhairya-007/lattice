import 'dart:convert';
import 'dart:typed_data';

import 'package:lattice_core/lattice_core.dart';
import 'package:test/test.dart';

class Item {
  const Item({
    required this.name,
    required this.price,
    required this.stock,
    required this.active,
    required this.added,
  });

  final String name;
  final num price;
  final int? stock;
  final bool active;
  final DateTime added;
}

List<GridColumn<Item>> columns() => [
      GridColumn<Item>(field: 'name', title: 'Name', value: (r) => r.name),
      GridColumn<Item>(
        field: 'price',
        title: 'Price',
        value: (r) => r.price,
        format: (v) => '\$$v',
      ),
      GridColumn<Item>(field: 'stock', title: 'Stock', value: (r) => r.stock),
      GridColumn<Item>(
          field: 'active', title: 'Active', value: (r) => r.active),
      GridColumn<Item>(field: 'added', title: 'Added', value: (r) => r.added),
    ];

List<Item> sampleRows() => [
      Item(
        name: 'Keyboard',
        price: 80,
        stock: 12,
        active: true,
        added: DateTime(2026, 1, 15),
      ),
      Item(
        name: 'Mouse',
        price: 25.5,
        stock: null,
        active: false,
        added: DateTime(2026, 6, 2, 14, 30),
      ),
    ];

/// Reads back the stored entries, the way a reader finds them: by name.
///
/// Names and contents are decoded from the bytes, never sliced out of a
/// decoded string: the header bytes before them are not characters, so string
/// offsets do not line up.
Map<String, String> entriesOf(Uint8List bytes) {
  final out = <String, String>{};
  final view = ByteData.view(bytes.buffer, bytes.offsetInBytes, bytes.length);
  var at = 0;
  while (at + 30 <= bytes.length) {
    if (view.getUint32(at, Endian.little) != 0x04034b50) break;
    final size = view.getUint32(at + 18, Endian.little);
    final nameLength = view.getUint16(at + 26, Endian.little);
    final extraLength = view.getUint16(at + 28, Endian.little);
    final nameStart = at + 30;
    final name = utf8.decode(
      bytes.sublist(nameStart, nameStart + nameLength),
    );
    final dataStart = nameStart + nameLength + extraLength;
    out[name] = utf8.decode(bytes.sublist(dataStart, dataStart + size));
    at = dataStart + size;
  }
  return out;
}

String sheetOf(Uint8List bytes) =>
    entriesOf(bytes)['xl/worksheets/sheet1.xml'] ?? '';

String oneValue(Object? value) {
  final column = GridColumn<Object?>(
    field: 'v',
    title: 'V',
    value: (r) => r,
  );
  return sheetOf(XlsxExporter<Object?>([column]).exportRows([value]));
}

void main() {
  group('the package', () {
    test('holds every part a workbook needs, in reading order', () {
      final bytes = XlsxExporter<Item>(columns()).exportRows(sampleRows());
      expect(entriesOf(bytes).keys, [
        '[Content_Types].xml',
        '_rels/.rels',
        'xl/workbook.xml',
        'xl/_rels/workbook.xml.rels',
        'xl/styles.xml',
        'xl/worksheets/sheet1.xml',
      ]);
    });

    test('starts with the local file header signature, as a zip must', () {
      final bytes = XlsxExporter<Item>(columns()).exportRows(sampleRows());
      expect(bytes.sublist(0, 4), [0x50, 0x4b, 0x03, 0x04]);
    });

    test('ends with the end-of-central-directory record', () {
      final bytes = XlsxExporter<Item>(columns()).exportRows(sampleRows());
      expect(bytes.sublist(bytes.length - 22, bytes.length - 18), [
        0x50,
        0x4b,
        0x05,
        0x06,
      ]);
    });

    test('records a CRC a reader can check', () {
      // A zip entry whose CRC does not match its bytes is a corrupt archive,
      // and a workbook that fails the check is the "we found a problem with
      // some content" dialog rather than a spreadsheet. CRC-32 of "hello" is
      // 0x3610a686, a value fixed by the standard.
      final one = zipStored([ZipEntry('a.txt', utf8.encode('hello'))]);
      final view = ByteData.view(one.buffer, one.offsetInBytes, one.length);
      expect(view.getUint32(14, Endian.little), 0x3610a686);
    });

    test('counts its entries in both directories', () {
      final bytes = zipStored([
        ZipEntry('a.txt', utf8.encode('a')),
        ZipEntry('b.txt', utf8.encode('bb')),
      ]);
      final view = ByteData.view(
        bytes.buffer,
        bytes.offsetInBytes,
        bytes.length,
      );
      expect(view.getUint16(bytes.length - 22 + 8, Endian.little), 2);
      expect(view.getUint16(bytes.length - 22 + 10, Endian.little), 2);
    });

    test('packages an empty archive without falling over', () {
      expect(zipStored(const []).length, 22);
    });
  });

  group('typed cells', () {
    test('write a number as a number', () {
      final sheet = sheetOf(
        XlsxExporter<Item>(columns()).exportRows(sampleRows()),
      );
      expect(sheet, contains('<c r="B2"><v>80</v></c>'));
      expect(sheet, contains('<c r="B3"><v>25.5</v></c>'));
    });

    test('write a boolean as a boolean', () {
      final sheet = sheetOf(
        XlsxExporter<Item>(columns()).exportRows(sampleRows()),
      );
      expect(sheet, contains('<c r="D2" t="b"><v>1</v></c>'));
      expect(sheet, contains('<c r="D3" t="b"><v>0</v></c>'));
    });

    test('write text as an inline string, whitespace preserved', () {
      expect(oneValue('  padded  '), contains('preserve">  padded  </t>'));
    });

    test('leave a null cell out rather than writing an empty one', () {
      // Mouse has no stock. An empty string in C3 would read as "" in Excel,
      // which is not blank: COUNTBLANK and ISBLANK both tell them apart, and
      // so does a chart.
      final sheet = sheetOf(
        XlsxExporter<Item>(columns()).exportRows(sampleRows()),
      );
      expect(sheet, contains('r="C2"'));
      expect(sheet, isNot(contains('r="C3"')));
    });

    test('write a date as a serial with a date format', () {
      // 2026-01-15 is 46037 days after 1899-12-30.
      final sheet = sheetOf(
        XlsxExporter<Item>(columns()).exportRows(sampleRows()),
      );
      expect(sheet, contains('<c r="E2" s="2"><v>46037</v></c>'));
    });

    test('write a whole day without a trailing .0', () {
      // Accepted by Excel either way, but it is noise in every date cell and
      // it makes the part differ from the same export written elsewhere.
      expect(oneValue(DateTime(2026, 1, 15)), contains('<v>46037</v>'));
      expect(oneValue(DateTime(2026, 1, 15)), isNot(contains('46037.0')));
    });

    test('use the date-and-time format when there is a time', () {
      final sheet = sheetOf(
        XlsxExporter<Item>(columns()).exportRows(sampleRows()),
      );
      expect(sheet, contains('<c r="E3" s="3"><v>46175.6041'));
    });

    test('write formatted text when asked', () {
      final sheet = sheetOf(
        XlsxExporter<Item>(
          columns(),
          const XlsxExportOptions(formatted: true),
        ).exportRows(sampleRows()),
      );
      expect(sheet, contains('<is><t xml:space="preserve">\$80</t></is>'));
    });
  });

  group('values a spreadsheet cannot hold', () {
    test('a non-finite double goes out as text, not as a number', () {
      // <v>NaN</v> is not a number and makes the part unreadable: Excel
      // rejects the whole workbook rather than the one cell.
      expect(oneValue(double.nan), contains('>NaN</t>'));
      expect(oneValue(double.infinity), contains('>Infinity</t>'));
      expect(oneValue(double.nan), isNot(contains('<v>NaN</v>')));
    });

    test('an int past 2^53 goes out as text rather than rounded', () {
      expect(oneValue(9007199254740993), contains('>9007199254740993</t>'));
      expect(oneValue(12), contains('<v>12</v>'));
    });

    test('a pre-1900 date goes out as ISO text, not a wrong serial', () {
      // Excel's 1900 system contains 1900-02-29. Before 1900-03-01 there is no
      // serial that means the right day, so a number here would be a lie.
      final sheet = oneValue(DateTime.utc(1899));
      expect(sheet, contains('1899-01-01'));
      expect(sheet, contains('t="inlineStr"'));
    });

    test('the control characters XML 1.0 forbids are stripped', () {
      // A raw 0x00 makes the package unreadable. Dropping it loses a
      // character; keeping it loses the file.
      expect(oneValue('a\u0000b\u0007c'), contains('>abc</t>'));
    });

    test('tab, newline and carriage return are kept, being legal', () {
      expect(oneValue('a\tb\nc'), contains('a\tb\nc'));
    });

    test('the five XML entities are escaped', () {
      expect(
        oneValue('<a & "b" \'c\'>'),
        contains('&lt;a &amp; &quot;b&quot; &apos;c&apos;&gt;'),
      );
    });

    test('a value that looks like a formula is not prefixed', () {
      // An inline string is not a formula. Prefixing it would change the data
      // for no gain, which is the thing a CSV export has to do and this does
      // not.
      expect(oneValue('=cmd|/c calc'), contains('>=cmd|/c calc</t>'));
      expect(oneValue('=cmd|/c calc'), isNot(contains("'=cmd")));
    });
  });

  group('the sheet around the cells', () {
    test('freezes the header by default, and not when there is none', () {
      final withHeader = sheetOf(
        XlsxExporter<Item>(columns()).exportRows(sampleRows()),
      );
      expect(withHeader, contains('state="frozen"'));
      final without = sheetOf(
        XlsxExporter<Item>(
          columns(),
          const XlsxExportOptions(includeHeader: false),
        ).exportRows(sampleRows()),
      );
      expect(without, isNot(contains('state="frozen"')));
      expect(without, contains('<c r="A1"'));
    });

    test('writes the header in its own style', () {
      final sheet = sheetOf(
        XlsxExporter<Item>(columns()).exportRows(sampleRows()),
      );
      expect(sheet, contains('<c r="A1" s="1" t="inlineStr">'));
      expect(sheet, contains('>Name</t>'));
    });

    test('sizes columns, never to zero', () {
      final narrow = GridColumn<Item>(
        field: 'name',
        title: 'Name',
        value: (r) => r.name,
        width: 10,
      );
      final sheet = sheetOf(
        XlsxExporter<Item>([narrow]).exportRows(sampleRows()),
      );
      expect(
          sheet, contains('<col min="1" max="1" width="4" customWidth="1"/>'));
    });

    test('takes widths when given them', () {
      final sheet = sheetOf(
        XlsxExporter<Item>(
          columns(),
          const XlsxExportOptions(columnWidths: [40]),
        ).exportRows(sampleRows()),
      );
      expect(sheet, contains('<col min="1" max="1" width="40"'));
    });

    test('exports the chosen fields, in the order given', () {
      final sheet = sheetOf(
        XlsxExporter<Item>(
          columns(),
          const XlsxExportOptions(fields: ['price', 'name']),
        ).exportRows(sampleRows()),
      );
      expect(sheet.indexOf('>Price</t>'), lessThan(sheet.indexOf('>Name</t>')));
    });

    test('refuses a field that is not a column', () {
      expect(
        () => XlsxExporter<Item>(
          columns(),
          const XlsxExportOptions(fields: ['nope']),
        ),
        throwsArgumentError,
      );
    });
  });

  group('worksheet names', () {
    test('accepts an ordinary name', () {
      expect(sheetNameProblem('Q1 sales'), isNull);
      final bytes = XlsxExporter<Item>(
        columns(),
        const XlsxExportOptions(sheetName: 'Q1 sales'),
      ).exportRows(sampleRows());
      expect(entriesOf(bytes)['xl/workbook.xml'], contains('name="Q1 sales"'));
    });

    test('refuses what Excel refuses, by name', () {
      expect(sheetNameProblem(''), contains('cannot be empty'));
      expect(sheetNameProblem('x' * 32), contains('at most 31'));
      expect(sheetNameProblem('a/b'), contains(r'[ ] : * ? / \'));
      expect(sheetNameProblem("'quoted'"), contains('apostrophe'));
      expect(
        () => XlsxExporter<Item>(
          columns(),
          const XlsxExportOptions(sheetName: 'a:b'),
        ),
        throwsArgumentError,
      );
    });

    test('escapes a name that is legal but XML-hostile', () {
      final bytes = XlsxExporter<Item>(
        columns(),
        const XlsxExportOptions(sheetName: 'A & B'),
      ).exportRows(sampleRows());
      expect(entriesOf(bytes)['xl/workbook.xml'], contains('A &amp; B'));
    });
  });

  group('column references', () {
    test('count past Z the way a spreadsheet does', () {
      expect(columnLetter(1), 'A');
      expect(columnLetter(26), 'Z');
      expect(columnLetter(27), 'AA');
      expect(columnLetter(52), 'AZ');
      expect(columnLetter(53), 'BA');
      expect(columnLetter(702), 'ZZ');
      expect(columnLetter(703), 'AAA');
      expect(columnLetter(16384), 'XFD');
    });

    test('are one-based', () {
      expect(() => columnLetter(0), throwsArgumentError);
      expect(() => columnLetter(-1), throwsArgumentError);
    });
  });

  group('date serials', () {
    test('agree with Excel from 1900-03-01 on', () {
      expect(toExcelSerial(DateTime(1900, 3)), 61);
      expect(toExcelSerial(DateTime(2026, 1, 15)), 46037);
    });

    test('have no answer before that, and say so', () {
      expect(toExcelSerial(DateTime(1900, 2, 28)), isNull);
      expect(toExcelSerial(DateTime(1800)), isNull);
    });

    test('carry the time as a fraction of a day', () {
      expect(toExcelSerial(DateTime(2026, 1, 15, 12))! - 46037,
          closeTo(0.5, 1e-9));
    });
  });
}

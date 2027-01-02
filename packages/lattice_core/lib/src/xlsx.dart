/// Export to a real `.xlsx` workbook, with no dependency to add.
///
/// CSV is text; the reader decides what it means. That is the whole problem
/// with it. `00123` arrives as the number 123, a part number like `1-2` arrives
/// as a date, and a long digit string arrives in scientific notation — all
/// before anyone has looked at the file. A workbook carries the type with the
/// value, so none of those are decisions the reader gets to make.
///
/// What this writes is a minimal, valid OOXML package: content types, a
/// workbook, one worksheet, and a small style table for dates and for the
/// header row. Cells are typed — numbers as numbers, dates as date-formatted
/// serials, booleans as booleans, everything else as an inline string.
///
/// Two things worth knowing before reading the code.
///
/// **Entries are stored, not deflated.** A ZIP entry may be stored
/// uncompressed, and Excel opens such a package happily. Deflating would mean
/// either a dependency — which `lattice_core` does not take — or a compressor
/// written here, and a compressor written here is a lot of code between the
/// user's data and a file that has to open. The cost is file size on a format
/// that is mostly short strings.
///
/// **Formula injection does not apply.** An inline string is not a formula: an
/// `=cmd|...` cell arrives in Excel as the text `=cmd|...`, not as something to
/// run. The prefixing a CSV export needs is needed because CSV has no way to
/// say "this is text"; here the format says it, so values go out unaltered and
/// round-trip exactly.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'column.dart';

/// How a workbook is built.
class XlsxExportOptions {
  const XlsxExportOptions({
    this.includeHeader = true,
    this.fields,
    this.sheetName = 'Sheet1',
    this.formatted = false,
    this.freezeHeader = true,
    this.columnWidths,
  });

  /// A header row of column titles.
  final bool includeHeader;

  /// Columns to export, in order. Defaults to every visible column.
  final List<String>? fields;

  /// Worksheet name.
  ///
  /// Excel rejects a name over 31 characters, one containing any of
  /// `[ ] : * ? / \`, one that is empty, and one wrapped in apostrophes. An
  /// invalid name is refused here rather than written, because the failure
  /// otherwise arrives as "we found a problem with some content" when the user
  /// opens the file, with nothing naming the sheet.
  final String sheetName;

  /// Write each column's formatted text instead of its typed value.
  ///
  /// False by default, which is the opposite of what a CSV export usually
  /// wants. A workbook can carry a number and display it formatted at the same
  /// time, so formatting to text throws away the thing the format exists to
  /// keep.
  final bool formatted;

  /// Freeze the header row so it stays visible while scrolling.
  ///
  /// True by default when there is a header, because a sheet of more than a
  /// screenful is the normal case for an export.
  final bool freezeHeader;

  /// Column widths, in characters. Taken from each column's pixel width at
  /// roughly 7 px per character when not given.
  final List<double>? columnWidths;
}

/// Excel's limits, which are the format's and not this library's.
const int _maxRows = 1048576;
const int _maxColumns = 16384;
const int _maxSheetName = 31;
final RegExp _forbiddenInSheetName = RegExp(r'[\[\]:*?/\\]');

/// Excel's 1900 date system contains 1900-02-29, a day that did not exist: the
/// bug was in Lotus 1-2-3 and was kept deliberately for compatibility. Dates
/// from 1900-03-01 on are therefore days since 1899-12-30, and dates before it
/// have no correct serial at all — so they are written as text rather than as
/// a number that is silently one day out.
final int _excelEpochUtcMs = DateTime.utc(1899, 12, 30).millisecondsSinceEpoch;
final int _firstSaneSerialUtcMs =
    DateTime.utc(1900, 3, 1).millisecondsSinceEpoch;
const int _msPerDay = 86400000;

/// [value] as an Excel date serial, or null when Excel cannot represent it.
///
/// Null for anything before 1900-03-01. A caller that gets null should write
/// the date as text; this library does.
double? toExcelSerial(DateTime value) {
  final utc = DateTime.utc(
    value.year,
    value.month,
    value.day,
    value.hour,
    value.minute,
    value.second,
    value.millisecond,
  ).millisecondsSinceEpoch;
  if (utc < _firstSaneSerialUtcMs) return null;
  return (utc - _excelEpochUtcMs) / _msPerDay;
}

/// `A`, `B`, ... `Z`, `AA`, for a one-based column index.
String columnLetter(int index) {
  if (index < 1) {
    throw ArgumentError.value(
        index, 'index', 'A column reference is one-based');
  }
  var n = index;
  final out = StringBuffer();
  final parts = <String>[];
  while (n > 0) {
    final remainder = (n - 1) % 26;
    parts.add(String.fromCharCode(65 + remainder));
    n = (n - remainder) ~/ 26;
  }
  for (final part in parts.reversed) {
    out.write(part);
  }
  return out.toString();
}

/// Checks a worksheet name against Excel's rules, returning the reason it is
/// invalid or null when it is fine.
String? sheetNameProblem(String name) {
  if (name.isEmpty) return 'A worksheet name cannot be empty.';
  if (name.length > _maxSheetName) {
    return 'A worksheet name is at most $_maxSheetName characters; '
        '"$name" is ${name.length}.';
  }
  if (_forbiddenInSheetName.hasMatch(name)) {
    return r'A worksheet name cannot contain any of [ ] : * ? / \ — '
        '"$name" does.';
  }
  if (name.startsWith("'") || name.endsWith("'")) {
    return 'A worksheet name cannot start or end with an apostrophe.';
  }
  return null;
}

/// XML text escaping, including the control characters XML 1.0 forbids.
String _xmlText(String value) {
  final out = StringBuffer();
  for (final rune in value.runes) {
    switch (rune) {
      case 0x26:
        out.write('&amp;');
        continue;
      case 0x3c:
        out.write('&lt;');
        continue;
      case 0x3e:
        out.write('&gt;');
        continue;
      case 0x22:
        out.write('&quot;');
        continue;
      case 0x27:
        out.write('&apos;');
        continue;
    }
    // Tab, newline and carriage return are legal; the rest of C0 is not, and a
    // raw one makes the whole package unreadable rather than one cell odd.
    if (rune < 0x20 && rune != 0x09 && rune != 0x0a && rune != 0x0d) continue;
    out.writeCharCode(rune);
  }
  return out.toString();
}

final Uint32List _crcTable = () {
  final table = Uint32List(256);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1;
    }
    table[i] = c;
  }
  return table;
}();

int _crc32(List<int> bytes) {
  var c = 0xffffffff;
  for (final byte in bytes) {
    c = _crcTable[(c ^ byte) & 0xff] ^ (c >> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

/// One file inside a [zipStored] archive.
class ZipEntry {
  const ZipEntry(this.name, this.bytes);

  final String name;
  final List<int> bytes;
}

/// A ZIP archive with every entry stored rather than deflated.
///
/// Exported because a workbook is not the only thing worth packaging, and
/// because it is the part of this library most worth testing on its own.
Uint8List zipStored(List<ZipEntry> entries) {
  final locals = <Uint8List>[];
  final centrals = <Uint8List>[];
  var offset = 0;

  for (final entry in entries) {
    final nameBytes = utf8.encode(entry.name);
    final crc = _crc32(entry.bytes);
    final size = entry.bytes.length;

    final local = Uint8List(30 + nameBytes.length + size);
    final localView = ByteData.view(local.buffer);
    localView.setUint32(0, 0x04034b50, Endian.little); // signature
    localView.setUint16(4, 20, Endian.little); // version needed
    localView.setUint16(6, 0x0800, Endian.little); // UTF-8 names
    localView.setUint16(8, 0, Endian.little); // stored
    localView.setUint16(10, 0, Endian.little); // time
    localView.setUint16(12, 0x0021, Endian.little); // date: 1980-01-01, fixed
    localView.setUint32(14, crc, Endian.little);
    localView.setUint32(18, size, Endian.little);
    localView.setUint32(22, size, Endian.little);
    localView.setUint16(26, nameBytes.length, Endian.little);
    localView.setUint16(28, 0, Endian.little); // extra length
    local.setRange(30, 30 + nameBytes.length, nameBytes);
    local.setRange(30 + nameBytes.length, local.length, entry.bytes);
    locals.add(local);

    final central = Uint8List(46 + nameBytes.length);
    final centralView = ByteData.view(central.buffer);
    centralView.setUint32(0, 0x02014b50, Endian.little);
    centralView.setUint16(4, 20, Endian.little); // version made by
    centralView.setUint16(6, 20, Endian.little); // version needed
    centralView.setUint16(8, 0x0800, Endian.little);
    centralView.setUint16(10, 0, Endian.little);
    centralView.setUint16(12, 0, Endian.little);
    centralView.setUint16(14, 0x0021, Endian.little);
    centralView.setUint32(16, crc, Endian.little);
    centralView.setUint32(20, size, Endian.little);
    centralView.setUint32(24, size, Endian.little);
    centralView.setUint16(28, nameBytes.length, Endian.little);
    centralView.setUint32(42, offset, Endian.little);
    central.setRange(46, central.length, nameBytes);
    centrals.add(central);

    offset += local.length;
  }

  var centralSize = 0;
  for (final part in centrals) {
    centralSize += part.length;
  }
  final end = Uint8List(22);
  final endView = ByteData.view(end.buffer);
  endView.setUint32(0, 0x06054b50, Endian.little);
  endView.setUint16(8, entries.length, Endian.little);
  endView.setUint16(10, entries.length, Endian.little);
  endView.setUint32(12, centralSize, Endian.little);
  endView.setUint32(16, offset, Endian.little);

  var total = centralSize + 22;
  for (final part in locals) {
    total += part.length;
  }
  final out = Uint8List(total);
  var at = 0;
  for (final part in [...locals, ...centrals, end]) {
    out.setRange(at, at + part.length, part);
    at += part.length;
  }
  return out;
}

/// Style slots written into `xl/styles.xml`, referenced by a cell's `s=`.
const int _styleDefault = 0;
const int _styleHeader = 1;
const int _styleDate = 2;
const int _styleDateTime = 3;

/// Writes a grid's rows as an `.xlsx` workbook.
class XlsxExporter<T> {
  XlsxExporter(List<GridColumn<T>> columns,
      [this.options = const XlsxExportOptions()])
      : columns = _chooseColumns(columns, options) {
    final problem = sheetNameProblem(options.sheetName);
    if (problem != null) {
      throw ArgumentError.value(options.sheetName, 'sheetName', problem);
    }
  }

  final List<GridColumn<T>> columns;
  final XlsxExportOptions options;

  static List<GridColumn<T>> _chooseColumns<T>(
    List<GridColumn<T>> columns,
    XlsxExportOptions options,
  ) {
    final fields = options.fields;
    final chosen = fields == null
        ? [
            for (final column in columns)
              if (column.visible) column
          ]
        : [
            for (final field in fields)
              columns.firstWhere(
                (column) => column.field == field,
                orElse: () => throw ArgumentError.value(
                  field,
                  'fields',
                  'No column with this field to export',
                ),
              ),
          ];
    if (chosen.length > _maxColumns) {
      throw ArgumentError.value(
        chosen.length,
        'columns',
        'A worksheet holds at most $_maxColumns columns',
      );
    }
    return chosen;
  }

  /// The workbook, as bytes.
  ///
  /// A `Uint8List` rather than a file: the engine never touches the
  /// filesystem, so writing it is the adapter's or the application's job.
  Uint8List exportRows(List<T> rows) {
    final dataRows = options.includeHeader ? rows.length + 1 : rows.length;
    if (dataRows > _maxRows) {
      throw ArgumentError.value(
        dataRows,
        'rows',
        'A worksheet holds at most $_maxRows rows',
      );
    }

    return zipStored([
      ZipEntry('[Content_Types].xml', utf8.encode(_contentTypes)),
      ZipEntry('_rels/.rels', utf8.encode(_rootRels)),
      ZipEntry('xl/workbook.xml', utf8.encode(_workbookXml())),
      ZipEntry('xl/_rels/workbook.xml.rels', utf8.encode(_workbookRels)),
      ZipEntry('xl/styles.xml', utf8.encode(_styles)),
      ZipEntry('xl/worksheets/sheet1.xml', utf8.encode(_sheetXml(rows))),
    ]);
  }

  String _workbookXml() =>
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
      'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
      '<sheets><sheet name="${_xmlText(options.sheetName)}" sheetId="1" r:id="rId1"/></sheets>'
      '</workbook>';

  int _widthFor(GridColumn<T> column, int index) {
    final given = options.columnWidths;
    if (given != null && index < given.length && given[index] > 0) {
      return given[index].round();
    }
    // Excel's column width is in characters of the default font; 7 px per
    // character is the conventional approximation, and a width of 0 would hide
    // the column rather than size it.
    final derived = (column.width / 7).round();
    return derived < 4 ? 4 : derived;
  }

  String _sheetXml(List<T> rows) {
    final parts = StringBuffer()
      ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..write(
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">',
      );

    if (options.includeHeader && options.freezeHeader) {
      parts
        ..write('<sheetViews><sheetView workbookViewId="0">')
        ..write(
          '<pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>',
        )
        ..write('</sheetView></sheetViews>');
    }

    parts.write('<cols>');
    for (var index = 0; index < columns.length; index++) {
      final at = index + 1;
      parts.write(
        '<col min="$at" max="$at" width="${_widthFor(columns[index], index)}" customWidth="1"/>',
      );
    }
    parts.write('</cols><sheetData>');

    var rowNumber = 1;
    if (options.includeHeader) {
      parts.write('<row r="$rowNumber">');
      for (var index = 0; index < columns.length; index++) {
        parts.write(
          _inlineStringCell(
            '${columnLetter(index + 1)}$rowNumber',
            columns[index].title,
            _styleHeader,
          ),
        );
      }
      parts.write('</row>');
      rowNumber++;
    }

    for (final row in rows) {
      parts.write('<row r="$rowNumber">');
      for (var index = 0; index < columns.length; index++) {
        parts.write(
          _cellXml('${columnLetter(index + 1)}$rowNumber', columns[index], row),
        );
      }
      parts.write('</row>');
      rowNumber++;
    }

    parts.write('</sheetData></worksheet>');
    return parts.toString();
  }

  String _cellXml(String reference, GridColumn<T> column, T row) {
    if (options.formatted) {
      final text = column.formattedValue(row);
      return text.isEmpty
          ? ''
          : _inlineStringCell(reference, text, _styleDefault);
    }

    final value = column.value(row);
    if (value == null) return '';

    if (value is bool) {
      return '<c r="$reference" t="b"><v>${value ? 1 : 0}</v></c>';
    }
    if (value is num) {
      // NaN and the infinities have no numeric cell: written as a number they
      // make the package unreadable, so they go out as the text they read as.
      if (value is double && !value.isFinite) {
        return _inlineStringCell(reference, '$value', _styleDefault);
      }
      // Beyond 2^53 a double cannot hold what Excel would store, so the digits
      // go out as text rather than as a number quietly rounded.
      if (value is int && value.abs() > 9007199254740992) {
        return _inlineStringCell(reference, '$value', _styleDefault);
      }
      return '<c r="$reference"><v>$value</v></c>';
    }
    if (value is DateTime) {
      final serial = toExcelSerial(value);
      if (serial == null) {
        return _inlineStringCell(
          reference,
          value.toIso8601String(),
          _styleDefault,
        );
      }
      final midnight = value.hour == 0 &&
          value.minute == 0 &&
          value.second == 0 &&
          value.millisecond == 0;
      final style = midnight ? _styleDate : _styleDateTime;
      // A whole day prints as "46037.0" from a double; the trailing ".0" is
      // accepted by Excel but it is noise in every date cell of the file, and
      // it makes the part differ from the same export written elsewhere.
      final text = serial == serial.roundToDouble()
          ? serial.toInt().toString()
          : serial.toString();
      return '<c r="$reference" s="$style"><v>$text</v></c>';
    }
    return _inlineStringCell(reference, '$value', _styleDefault);
  }
}

String _inlineStringCell(String reference, String text, int style) {
  final styleAttribute = style == _styleDefault ? '' : ' s="$style"';
  // xml:space="preserve" so a value that is or ends in whitespace survives.
  return '<c r="$reference"$styleAttribute t="inlineStr">'
      '<is><t xml:space="preserve">${_xmlText(text)}</t></is></c>';
}

const String _contentTypes =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
    '<Default Extension="xml" ContentType="application/xml"/>'
    '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
    '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
    '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
    '</Types>';

const String _rootRels =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
    '</Relationships>';

const String _workbookRels =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
    '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
    '</Relationships>';

// Four cell formats, in the order the _style* constants name them: plain, bold
// header, date, date and time. 14 and 22 are Excel's built-in date formats, so
// the file does not have to define them and a reader's locale still applies.
const String _styles = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
    '<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>'
    '<font><b/><sz val="11"/><name val="Calibri"/></font></fonts>'
    '<fills count="1"><fill><patternFill patternType="none"/></fill></fills>'
    '<borders count="1"><border/></borders>'
    '<cellStyleXfs count="1"><xf/></cellStyleXfs>'
    '<cellXfs count="4">'
    '<xf xfId="0"/>'
    '<xf xfId="0" fontId="1" applyFont="1"/>'
    '<xf xfId="0" numFmtId="14" applyNumberFormat="1"/>'
    '<xf xfId="0" numFmtId="22" applyNumberFormat="1"/>'
    '</cellXfs></styleSheet>';

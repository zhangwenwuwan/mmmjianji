/// 极简 xlsx → CSV 文本（只读第一个工作表）。
///
/// 微信「个人对账」导出的账单是 xlsx：本质是 zip（`xl/sharedStrings.xml` + `xl/worksheets/sheet1.xml`）。
/// 不引第三方 Excel 库，只做账单需要的事：按行/列取出单元格文本，拼成 CSV 交给
/// `parseBillCsv`。解析失败返回 null，调用方给「换个文件」的提示，不静默导错。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

/// 传入原始字节，返回可解析的 CSV 文本；不是合法 xlsx 时返回 null。
String? xlsxToCsv(Uint8List bytes) {
  try {
    // 先确认是 zip（xlsx 魔数 PK\x03\x04）；Android 的 xls（旧二进制）走不到这里
    if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) return null;

    final archive = ZipDecoder().decodeBytes(bytes);
    final files = <String, ArchiveFile>{
      for (final f in archive.files) f.name: f,
    };

    // 共享字符串表：单元格 t="s" 时，v 是这里的下标
    final shared = <String>[];
    final ssFile = files['xl/sharedStrings.xml'];
    if (ssFile != null) {
      final doc = XmlDocument.parse(_xmlText(ssFile));
      for (final si in doc.findAllElements('si')) {
        // 富文本会拆成多个 <t>，拼起来
        shared.add(si.findAllElements('t').map((e) => e.innerText).join());
      }
    }

    // 工作表：优先 sheet1，找不到就按名字排序取第一个
    ArchiveFile? sheet = files['xl/worksheets/sheet1.xml'];
    if (sheet == null) {
      final names = files.keys
          .where((n) => n.startsWith('xl/worksheets/') && n.endsWith('.xml'))
          .toList()
        ..sort();
      if (names.isEmpty) return null;
      sheet = files[names.first];
    }

    final doc = XmlDocument.parse(_xmlText(sheet!));
    final rows = <List<String>>[];
    var dateCol = -1; // 表头里「交易时间/日期」所在列，用来把 Excel 序列号转回日期

    for (final row in doc.findAllElements('row')) {
      final cells = <int, String>{};
      var maxCol = -1;
      for (final c in row.findElements('c')) {
        final col = _colIndex(c.getAttribute('r') ?? '');
        if (col < 0) continue;
        cells[col] = _cellText(c, shared);
        if (col > maxCol) maxCol = col;
      }
      if (maxCol < 0) {
        rows.add(const []);
        continue;
      }
      final list = List<String>.generate(maxCol + 1, (i) => cells[i] ?? '');
      if (dateCol < 0) {
        for (var i = 0; i < list.length; i++) {
          final h = list[i];
          if (h.contains('交易时间') || h == '日期' || h == '时间') {
            dateCol = i;
            break;
          }
        }
      } else if (dateCol < list.length) {
        // 日期列是数字时，多半是 Excel 日期序列号（如 45931.52）
        final n = double.tryParse(list[dateCol]);
        if (n != null && n > 20000 && n < 80000) {
          list[dateCol] = _excelSerialToDateTime(n);
        }
      }
      rows.add(list);
    }

    if (rows.isEmpty) return null;
    return _rowsToCsv(rows);
  } catch (_) {
    return null;
  }
}

/// 一个单元格的文本：共享字符串 / 内联字符串 / 数字原样。
String _cellText(XmlElement c, List<String> shared) {
  final type = c.getAttribute('t');
  final v = _firstInner(c, 'v');
  if (type == 's') {
    final idx = int.tryParse(v);
    if (idx != null && idx >= 0 && idx < shared.length) return shared[idx];
    return '';
  }
  if (type == 'inlineStr') {
    return c.findAllElements('t').map((e) => e.innerText).join();
  }
  // str / e / 纯数字：原样返回，日期序列号由调用处按列判断
  return v;
}

String _firstInner(XmlElement parent, String name) {
  for (final e in parent.findElements(name)) {
    return e.innerText;
  }
  return '';
}

String _xmlText(ArchiveFile f) => utf8.decode(f.content, allowMalformed: true);

/// A1 / AA12 → 0 / 26；解析不出列字母返回 -1。
int _colIndex(String ref) {
  var col = 0;
  var sawLetter = false;
  for (final ch in ref.split('')) {
    final code = ch.codeUnitAt(0);
    if (code >= 65 && code <= 90) {
      col = col * 26 + (code - 64);
      sawLetter = true;
    } else {
      break;
    }
  }
  return sawLetter ? col - 1 : -1;
}

/// Excel 日期序列号 → `yyyy-MM-dd HH:mm:ss`。纪元是 1899-12-30（已补偿 1900 闰年 bug）。
String _excelSerialToDateTime(double serial) {
  final base = DateTime(1899, 12, 30);
  final dt = base.add(Duration(milliseconds: (serial * 86400000).round()));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
      '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
}

String _rowsToCsv(List<List<String>> rows) {
  String esc(String v) {
    if (v.contains(',') || v.contains('"') || v.contains('\n')) {
      return '"${v.replaceAll('"', '""')}"';
    }
    return v;
  }

  final buf = StringBuffer();
  for (final r in rows) {
    buf
      ..write(r.map(esc).join(','))
      ..write('\r\n');
  }
  return buf.toString();
}

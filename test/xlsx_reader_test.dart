import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jianji/core/bill_csv.dart';
import 'package:jianji/core/xlsx_reader.dart';
import 'package:jianji/ui/bill_import_page.dart' show parseBillPayload;

Uint8List _buildXlsx(String sheetXml, {String? sharedXml}) {
  final archive = Archive();
  if (sharedXml != null) {
    archive.addFile(
        ArchiveFile.bytes('xl/sharedStrings.xml', utf8.encode(sharedXml)));
  }
  archive.addFile(
      ArchiveFile.bytes('xl/worksheets/sheet1.xml', utf8.encode(sheetXml)));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  group('xlsx 账单读取', () {
    // 表头 + 一条数据的共享字符串
    const shared = '''<?xml version="1.0" encoding="UTF-8"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<si><t>交易时间</t></si><si><t>交易类型</t></si><si><t>交易对方</t></si>
<si><t>商品</t></si><si><t>收/支</t></si><si><t>金额(元)</t></si>
<si><t>支付方式</t></si><si><t>当前状态</t></si>
<si><t>2026-10-01 12:30:00</t></si><si><t>商户消费</t></si>
<si><t>某某餐厅</t></si><si><t>午饭</t></si><si><t>零钱</t></si>
<si><t>支付成功</t></si>
</sst>''';

    test('共享字符串 + 内联字符串 + 文本日期，能解析成微信账单', () {
      const sheet = '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>
<row r="1">
<c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>2</v></c>
<c r="D1" t="s"><v>3</v></c><c r="E1" t="s"><v>4</v></c><c r="F1" t="s"><v>5</v></c>
<c r="G1" t="s"><v>6</v></c><c r="H1" t="s"><v>7</v></c>
</row>
<row r="2">
<c r="A2" t="s"><v>8</v></c><c r="B2" t="s"><v>9</v></c><c r="C2" t="s"><v>10</v></c>
<c r="D2" t="s"><v>11</v></c><c r="E2" t="inlineStr"><is><t>支出</t></is></c>
<c r="F2"><v>35.00</v></c><c r="G2" t="s"><v>12</v></c><c r="H2" t="s"><v>13</v></c>
</row>
</sheetData></worksheet>''';

      final csv = xlsxToCsv(_buildXlsx(sheet, sharedXml: shared));
      expect(csv, isNotNull);
      final r = parseBillCsv(csv!);
      expect(r.source, 'wechat');
      expect(r.rows.length, 1);
      expect(r.rows.single.cents, 3500);
      expect(r.rows.single.flow, 'out');
      expect(r.rows.single.day, DateTime(2026, 10, 1));
    });

    test('Excel 日期序列号按日期列还原', () {
      final serial =
          DateTime(2026, 10, 1).difference(DateTime(1899, 12, 30)).inDays;
      final sheet = '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>
<row r="1">
<c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>2</v></c>
<c r="D1" t="s"><v>3</v></c><c r="E1" t="s"><v>4</v></c><c r="F1" t="s"><v>5</v></c>
<c r="G1" t="s"><v>6</v></c><c r="H1" t="s"><v>7</v></c>
</row>
<row r="2">
<c r="A2"><v>$serial</v></c><c r="B2" t="s"><v>9</v></c><c r="C2" t="s"><v>10</v></c>
<c r="D2" t="s"><v>11</v></c><c r="E2" t="inlineStr"><is><t>支出</t></is></c>
<c r="F2"><v>12.50</v></c><c r="G2" t="s"><v>12</v></c><c r="H2" t="s"><v>13</v></c>
</row>
</sheetData></worksheet>''';

      final csv = xlsxToCsv(_buildXlsx(sheet, sharedXml: shared));
      expect(csv, isNotNull);
      final r = parseBillCsv(csv!);
      expect(r.rows.single.day, DateTime(2026, 10, 1));
      expect(r.rows.single.cents, 1250);
    });

    test('不是 zip（坏文件/纯文本）直接返回 null，不抛异常', () {
      expect(xlsxToCsv(Uint8List.fromList([0x41, 0x42, 0x43, 0x44])), isNull);
    });

    test('parseBillPayload 按文件头分流：zip 走 xlsx，其余走文本', () {
      const sheet = '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>
<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
</sheetData></worksheet>''';
      const sharedOnly = '''<?xml version="1.0" encoding="UTF-8"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<si><t>交易时间</t></si><si><t>金额</t></si></sst>''';
      final xlsx = _buildXlsx(sheet, sharedXml: sharedOnly);
      expect(parseBillPayload(xlsx), contains('交易时间'));

      final text = Uint8List.fromList(utf8.encode('日期,金额\n2026-01-01,10'));
      expect(parseBillPayload(text), contains('2026-01-01'));
    });
  });
}

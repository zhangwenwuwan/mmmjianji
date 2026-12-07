/// GBK / GB18030（双字节部分）解码。纯 Dart，不引原生插件。
///
/// 支付宝导出的交易明细 CSV 是 GBK：`utf8.decode` 直接抛异常，旧代码退回 latin1
/// 得到满屏乱码还照常入库。这里用内置码表（`gbk_table.g.dart`）正确还原中文。
///
/// 为什么不用 `charset_converter`：那是原生插件，会给 APK 塞新原生库，
/// 让「Gradle 卡死时换 so 救包」的兜底失效。码表方案只增加约 50KB 的 Dart 数据。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'gbk_table.g.dart';

Uint16List? _cached;

Uint16List _table() {
  if (_cached != null) return _cached!;
  final bytes = base64Decode(gbkTableBase64);
  final table = Uint16List(bytes.length ~/ 2);
  for (var i = 0; i < table.length; i++) {
    table[i] = bytes[i * 2] | (bytes[i * 2 + 1] << 8);
  }
  return _cached = table;
}

/// 解 GBK 字节；无法映射的字节用 U+FFFD 替换，不抛异常。
String decodeGbkBytes(Uint8List bytes) {
  final table = _table();
  final buf = StringBuffer();
  var i = 0;
  while (i < bytes.length) {
    final b = bytes[i];
    if (b < 0x80) {
      buf.writeCharCode(b);
      i++;
      continue;
    }
    if (i + 1 < bytes.length) {
      final lead = b;
      final trail = bytes[i + 1];
      // GBK 双字节：首字节 0x81-0xFE，次字节 0x40-0xFE（0x7F 不使用）
      if (lead >= 0x81 &&
          lead <= 0xFE &&
          trail >= 0x40 &&
          trail <= 0xFE &&
          trail != 0x7F) {
        final index =
            (lead - 0x81) * 190 + (trail - 0x40 - (trail > 0x7F ? 1 : 0));
        final cp = table[index];
        if (cp != 0) {
          buf.writeCharCode(cp);
          i += 2;
          continue;
        }
      }
    }
    buf.write('\uFFFD');
    i++;
  }
  return buf.toString();
}

/// 账单文本解码：UTF-8 优先，失败退回 GBK。
///
/// 退回 GBK 后统计替换字符比例：超过 3% 说明根本不是文本（二进制/其他编码），
/// 返回 null，别把乱码当账单导进去。
String? decodeBillText(Uint8List bytes) {
  try {
    return utf8.decode(bytes, allowMalformed: false);
  } catch (_) {
    // 不是 UTF-8，继续试 GBK
  }
  final text = decodeGbkBytes(bytes);
  if (text.isEmpty) return null;
  var total = 0;
  var bad = 0;
  for (final r in text.runes) {
    total++;
    if (r == 0xFFFD) bad++;
  }
  if (total == 0 || bad * 100 > total * 3) return null;
  return text;
}

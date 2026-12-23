/// 账单 CSV 解析（微信 / 支付宝 / 简记自身导出）。
///
/// 纯函数，不碰数据库、不碰文件：输入一段 CSV 文本，输出可导入的流水。
/// 单独抽出来是为了能穷举测试——导入错一笔比少导一笔更麻烦。
library;

import 'rules.dart';

class BillRow {
  const BillRow({
    required this.day,
    required this.cents,
    required this.flow,
    this.category = '',
    this.counterparty = '',
    this.memo = '',
    this.method = '',
    this.tags = '',
    this.reimburse = 0,
    this.currency = '',
    this.timeMinutes,
  });

  final DateTime day;
  final int cents;

  /// 账单自带的时分（0-1439）；没有就 null，首页显示 `--:--`。
  final int? timeMinutes;

  /// 'in' / 'out'（转账行会被过滤掉：账单里没有转账语义）
  final String flow;
  final String category;
  final String counterparty;
  final String memo;
  final String method;
  final String tags;
  final int reimburse;

  /// 简记自身导出的 CSV 带「币种」列，导入时还回去；平台账单通常没有，留空跟随账户。
  final String currency;
}

class BillParseResult {
  const BillParseResult({
    required this.rows,
    required this.skipped,
    required this.warnings,
    this.source = 'unknown',
  });

  final List<BillRow> rows;

  /// 被跳过的行数（表头、不计收支、解析失败）
  final int skipped;
  final List<String> warnings;
  final String source;

  int get totalIn =>
      rows.where((r) => r.flow == 'in').fold(0, (s, r) => s + r.cents);
  int get totalOut =>
      rows.where((r) => r.flow == 'out').fold(0, (s, r) => s + r.cents);
}

/// 拆 CSV 行，支持双引号包裹与转义引号
List<String> splitCsvLine(String line) {
  final out = <String>[];
  final buf = StringBuffer();
  var inQuotes = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          buf.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        buf.write(ch);
      }
    } else {
      if (ch == '"') {
        inQuotes = true;
      } else if (ch == ',') {
        out.add(buf.toString().trim());
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
  }
  out.add(buf.toString().trim());
  return out;
}

int? _parseAmount(String raw) {
  var t = raw
      .replaceAll('¥', '')
      .replaceAll('￥', '')
      .replaceAll('元', '')
      .replaceAll('"', '')
      .replaceAll(',', '')
      .trim();
  if (t.isEmpty) return null;
  // ⚠️ 别用 double 乘 100：
  //   8.615 * 100 = 861.4999… → round 成 861（应为 862）
  //   1.005 * 100 = 100.4999… → 100（应为 101）
  // 全 app 其它地方都走整数拆小数点的 parseAmountToCents，只有这里绕过去了。
  final cents = parseAmountToCents(t);
  if (cents == null) return null;
  // 账单金额都是正数；方向由「收/支」列决定
  return cents.abs();
}

/// 账单日期 + 可选时分。
class _ParsedDate {
  const _ParsedDate(this.day, this.minutes);
  final DateTime day;
  final int? minutes;
}

_ParsedDate? _parseDate(String raw) {
  var t = raw.trim().replaceAll('"', '');
  if (t.isEmpty) return null;
  // 其他记账软件常见日期写法：2026/12/3、2026.12.03、2026年12月3日
  t = t
      .replaceAll('年', '-')
      .replaceAll('月', '-')
      .replaceAll('日', ' ')
      .replaceAll('号', ' ')
      .replaceAll('/', '-');
  t = t.replaceFirstMapped(
    RegExp(r'^(\d{4})\.(\d{1,2})\.(\d{1,2})'),
    (m) => '${m[1]}-${m[2]}-${m[3]}',
  );
  // 日期和时间之间可能是空格或 T（ISO），连续分隔符合并成一次
  final parts =
      t.split(RegExp(r'[ T]+')).where((s) => s.isNotEmpty).toList();
  final p = parts.first.split('-');
  if (p.length < 3) return null;
  final y = int.tryParse(p[0]);
  final m = int.tryParse(p[1]);
  final d = int.tryParse(p[2]);
  if (y == null || m == null || d == null) return null;
  // 年份也要挡：DateTime(999999999, 1, 1) 会直接抛 RangeError。
  if (y < 1 || y > 9999) return null;
  if (m < 1 || m > 12 || d < 1) return null;
  // 还要挡住 2 月 31 日这种：DateTime(2026, 2, 31) 会**静默滚到 3 月 3 日**，
  // 那笔账就被记到下个月的统计里，而用户在界面上完全看不出来。
  if (d > DateTime(y, m + 1, 0).day) return null;

  // 账单时间是 "2026-12-03 11:11:30"：只取到分钟（Entry 的时间字段就是分钟）。
  int? minutes;
  if (parts.length > 1) {
    final tp = parts[1].split(':');
    if (tp.length >= 2) {
      final h = int.tryParse(tp[0]);
      final mi = int.tryParse(tp[1]);
      if (h != null && mi != null && h >= 0 && h < 24 && mi >= 0 && mi < 60) {
        minutes = h * 60 + mi;
      }
    }
  }
  return _ParsedDate(DateTime(y, m, d), minutes);
}

/// 解析独立「时间」列的时分（11:11 / 11:11:30 / 11：11），返回 0-1439。
int? _parseClock(String raw) {
  final t = raw.trim().replaceAll('"', '');
  if (t.isEmpty) return null;
  final m = RegExp(r'^(\d{1,2})[:：](\d{2})').firstMatch(t);
  if (m == null) return null;
  final h = int.tryParse(m.group(1)!);
  final mi = int.tryParse(m.group(2)!);
  if (h == null || mi == null || h < 0 || h > 23 || mi < 0 || mi > 59) {
    return null;
  }
  return h * 60 + mi;
}

/// 作废状态词：这些行是退款单 / 失败单 / 关闭单，不能当真实收支入账。
/// 支付宝常见「交易关闭 / 退款成功 / 已全额退款」，微信常见「已全额退款 / 已退款」。
const _kVoidStatusWords = <String>[
  '已全额退款',
  '退款成功',
  '已退款',
  '部分退款',
  '交易关闭',
  '支付失败',
  '转账失败',
  '交易失败',
  '已撤销',
  '已取消',
  '退款中',
  '已退回',
  // 微信「对方已退还」：转了又退回来，原转账不该计支出
  '已退还',
  '等待付款',
];

/// 找表头：返回列名 → 下标
///
/// 除了微信/支付宝/简记自身，还要认「钱迹、鲨鱼、随手记」等常见记账软件的
/// 导出列名（日期/时间、类型/收支、类别/分类、金额、备注/摘要）。
Map<String, int> _mapHeader(List<String> cells) {
  final map = <String, int>{};
  final names = [for (final s in cells) s.replaceAll('"', '').trim()];
  // 同时有「日期」和「时间」两列时，时间列是时分（11:11:30）；
  // 只有「时间」一列时，它才是完整的日期时间（如 2026-12-03 11:11:30）。
  final hasDateCol = names.any(
      (c) => c.contains('日期') || c.contains('交易时间') || c.contains('记账时间'));
  for (var i = 0; i < names.length; i++) {
    final c = names[i];
    if (c.isEmpty) continue;
    final lower = c.toLowerCase();
    if (c.contains('交易时间') || c.contains('日期') || lower == 'date') {
      map.putIfAbsent('date', () => i);
    } else if (c == '时间' || c == '时刻' || lower == 'time') {
      map.putIfAbsent(hasDateCol ? 'time' : 'date', () => i);
    } else if (c.contains('金额') || lower == 'amount' || lower == 'money') {
      map.putIfAbsent('amount', () => i);
    } else if (c.contains('收/支') ||
        c.contains('收支') ||
        c == '类型' ||
        c == '方向' ||
        lower == 'type') {
      map.putIfAbsent('flow', () => i);
    } else if (c.contains('分类') ||
        c.contains('类别') ||
        c == '类目' ||
        lower == 'category') {
      map.putIfAbsent('category', () => i);
    } else if (c.contains('交易对方') || c.contains('对方')) {
      map.putIfAbsent('counterparty', () => i);
    } else if (c.contains('商品说明') ||
        c.contains('商品') ||
        c == '备注' ||
        c == '摘要' ||
        c == '说明' ||
        c == '描述' ||
        lower == 'memo' ||
        lower == 'note' ||
        lower == 'remark') {
      map.putIfAbsent('memo', () => i);
    } else if (c.contains('支付方式') ||
        c.contains('收/付款方式') ||
        c.contains('付款方式') ||
        c == '账户' ||
        lower == 'account') {
      map.putIfAbsent('method', () => i);
    } else if (c == '标签' || lower == 'tag' || lower == 'tags') {
      map.putIfAbsent('tags', () => i);
    } else if (c == '报销') {
      map.putIfAbsent('reimburse', () => i);
    } else if (c == '币种' || lower == 'currency') {
      map.putIfAbsent('currency', () => i);
    } else if (c.contains('交易状态') || c.contains('当前状态') || c == '状态') {
      map.putIfAbsent('status', () => i);
    }
  }
  return map;
}

/// 其他记账软件的分类名 → 简记内置分类名。对不上就返回 null（记为未分类）。
///
/// 简记内置是单字（食/行/住/购/玩/医/学/礼），钱迹/鲨鱼等导出是「餐饮美食」
/// 「交通出行」这种两字以上，不归一的话导进来全是未分类。
const _kBillCategoryAliases = <String, String>{
  '餐饮': '食', '美食': '食', '饮食': '食', '吃饭': '食', '餐饮美食': '食',
  '食品': '食', '外卖': '食', '买菜': '食', '零食': '食',
  '交通': '行', '出行': '行', '打车': '行', '公交': '行', '地铁': '行',
  '加油': '行', '停车': '行', '交通出行': '行', '路费': '行',
  '住房': '住', '房租': '住', '居住': '住', '水电': '住', '物业': '住',
  '家居': '住', '房贷': '住',
  '购物': '购', '日用': '购', '日用品': '购', '服饰': '购', '超市': '购',
  '网购': '购', '数码': '购', '美妆': '购',
  '娱乐': '玩', '休闲': '玩', '旅行': '玩', '旅游': '玩', '电影': '玩',
  '游戏': '玩', '运动': '玩', '酒店旅游': '玩',
  '医疗': '医', '健康': '医', '看病': '医', '药品': '医', '医药': '医',
  '教育': '学', '学习': '学', '培训': '学', '学费': '学', '书籍': '学',
  '学习培训': '学',
  '人情': '礼', '礼物': '礼', '社交': '礼', '礼品': '礼', '请客': '礼',
  '工资': '工资', '薪水': '工资', '薪酬': '工资', '奖金': '工资',
  '副业': '副业', '兼职': '副业', '外快': '副业',
  '理财': '理财', '投资': '理财', '利息': '理财', '基金': '理财',
  '股票': '理财', '收益': '理财',
  '红包': '红包',
  '其他': '其他', '其它': '其他',
};

/// 把外部分类名归一到简记的内置分类名；认不出返回 null。
String? normalizeBillCategory(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return null;
  final direct = _kBillCategoryAliases[t];
  if (direct != null) return direct;
  // 名称里含关键词也算：「交通出行-打车」→ 行
  for (final e in _kBillCategoryAliases.entries) {
    if (e.key.length >= 2 && t.contains(e.key)) return e.value;
  }
  return null;
}

String _pick(List<String> cells, Map<String, int> map, String key) {
  final i = map[key];
  if (i == null || i >= cells.length) return '';
  return cells[i].replaceAll('"', '').trim();
}

/// 解析账单文本。识别不了表头时返回空结果 + 警告。
/// 解析跑在 isolate 里，任何未捕获异常都会冒到 UI 变成「点了解析没反应」——这里兜住。
BillParseResult parseBillCsv(String text) {
  try {
    return _parseBillCsv(text);
  } catch (e) {
    return BillParseResult(
      rows: const [],
      skipped: 0,
      warnings: ['解析失败：${e.toString()}'],
    );
  }
}

BillParseResult _parseBillCsv(String text) {
  final warnings = <String>[];
  var skipped = 0;
  final rows = <BillRow>[];

  final lines = text
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  if (lines.isEmpty) {
    return BillParseResult(
        rows: const [], skipped: 0, warnings: const ['内容是空的']);
  }

  // 找表头行：前 30 行里第一个能识别出「日期 + 金额」的
  var headerIndex = -1;
  var map = <String, int>{};
  for (var i = 0; i < lines.length && i < 30; i++) {
    final m = _mapHeader(splitCsvLine(lines[i]));
    if (m.containsKey('date') && m.containsKey('amount')) {
      headerIndex = i;
      map = m;
      break;
    }
  }
  if (headerIndex < 0) {
    return BillParseResult(
      rows: const [],
      skipped: 0,
      warnings: const ['没找到表头：需要包含「交易时间/日期」和「金额」两列'],
    );
  }

  var source = 'generic';
  final headerLine = lines[headerIndex];
  // 先判支付宝：它同时有「交易对方」和「商品说明」，
  // 如果先判微信会被误识别成微信（踩过）。
  if (headerLine.contains('收/付款方式') || headerLine.contains('交易分类')) {
    source = 'alipay';
  } else if (headerLine.contains('交易对方') && headerLine.contains('商品')) {
    source = 'wechat';
  }

  for (var i = headerIndex + 1; i < lines.length; i++) {
    final cells = splitCsvLine(lines[i]);
    final parsed = _parseDate(_pick(cells, map, 'date'));
    final cents = _parseAmount(_pick(cells, map, 'amount'));
    if (parsed == null || cents == null || cents == 0) {
      skipped++;
      if (warnings.length < 5) warnings.add('第 ${i + 1} 行日期或金额无效，已跳过');
      continue;
    }

    final flowRaw = _pick(cells, map, 'flow');
    final statusRaw = _pick(cells, map, 'status');
    // 不计收支 / 作废状态的行不该进账。
    // 旧代码只查「已全额退款」，注释里写的「退款成功」等压根没实现——
    // 退款单、关闭单会混进流水，支出凭空虚高。
    if (flowRaw.contains('不计') || _kVoidStatusWords.any(statusRaw.contains)) {
      skipped++;
      continue;
    }
    final flowLower = flowRaw.toLowerCase();
    String flow;
    if (flowRaw.contains('收入') ||
        flowRaw == '收' ||
        flowRaw == '入' ||
        flowLower.contains('income')) {
      flow = 'in';
    } else if (flowRaw.contains('支出') ||
        flowRaw == '支' ||
        flowRaw == '出' ||
        flowLower.contains('expense')) {
      flow = 'out';
    } else if (flowRaw.contains('转账')) {
      // 简记自身导出 / 平台账单里的转账行：账单没有转账语义，跳过
      skipped++;
      continue;
    } else if (map.containsKey('flow') &&
        (flowRaw.isEmpty || flowRaw == '/' || flowRaw == '-' || flowRaw == '—')) {
      // 微信中性交易（零钱充值/提现/转账）：「收/支」列是 "/" 或空。
      // 旧代码默认落 'out'，把资产内部转移记成真实支出——月度支出直接虚高。
      skipped++;
      continue;
    } else {
      // 通用 CSV 压根没有收支列：保持原有行为，按支出处理
      flow = 'out';
    }

    final reimburseText = _pick(cells, map, 'reimburse');
    rows.add(BillRow(
      day: parsed.day,
      cents: cents,
      timeMinutes:
          parsed.minutes ?? _parseClock(_pick(cells, map, 'time')),
      flow: flow,
      category: _pick(cells, map, 'category'),
      counterparty: _pick(cells, map, 'counterparty'),
      memo: _pick(cells, map, 'memo'),
      method: _pick(cells, map, 'method'),
      tags: _pick(cells, map, 'tags'),
      reimburse: reimburseText.contains('待报销')
          ? 1
          : (reimburseText.contains('已报销') ? 2 : 0),
      currency: _pick(cells, map, 'currency'),
    ));
  }

  if (rows.isEmpty) {
    warnings.add('没有解析出任何记录，检查一下是不是原始的账单 CSV');
  }
  return BillParseResult(
      rows: rows, skipped: skipped, warnings: warnings, source: source);
}

/// 导入时的备注：对方 + 商品说明拼一起，避免只剩「商户单号」这种没信息的内容
String billMemoOf(BillRow row) {
  final parts = <String>[
    if (row.counterparty.isNotEmpty) row.counterparty,
    if (row.memo.isNotEmpty && row.memo != row.counterparty) row.memo,
  ];
  final text = parts.join(' · ');
  return text.length > 60 ? text.substring(0, 60) : text;
}

/// 找出与已有记录重复的账单行：同一天 + 同金额 + 同方向，按顺序一对一消耗。
/// 返回 (账单行下标, 已有记录下标) 对。
///
/// 为什么不比备注：老用户手动记账的备注（「午饭」）和账单里的商户名
/// （「某某餐厅」）永远对不上，比备注等于永远发现不了重复。
List<({int row, int existing})> matchDuplicateRows(
  List<BillRow> rows,
  List<({DateTime day, int cents, String flow})> existing,
) {
  final pool = <String, List<int>>{};
  for (var i = 0; i < existing.length; i++) {
    final e = existing[i];
    final key = '${dayKey(e.day)}|${e.cents}|${e.flow}';
    (pool[key] ??= <int>[]).add(i);
  }
  final pairs = <({int row, int existing})>[];
  for (var i = 0; i < rows.length; i++) {
    final r = rows[i];
    final list = pool['${dayKey(r.day)}|${r.cents}|${r.flow}'];
    if (list != null && list.isNotEmpty) {
      pairs.add((row: i, existing: list.removeAt(0)));
    }
  }
  return pairs;
}

/// 找出「App 里没有、别名也归不过去」的分类，导入时按账单原名自动新建。
///
/// [knownKeys] 是现有分类的 `flow:title` 集合。输出按 flow+原名去重，
/// 顺序保持首次出现的顺序。
List<({String flow, String title})> collectNewCategories(
  List<BillRow> rows,
  Set<String> knownKeys,
) {
  bool resolvable(String flow, String cat) {
    if (knownKeys.contains('$flow:$cat')) return true;
    final n = normalizeBillCategory(cat);
    return n != null && knownKeys.contains('$flow:$n');
  }

  final seen = <String>{};
  final out = <({String flow, String title})>[];
  for (final r in rows) {
    final cat = r.category.trim();
    if (cat.isEmpty) continue;
    final key = '${r.flow}:$cat';
    if (seen.contains(key)) continue;
    if (resolvable(r.flow, cat)) continue;
    seen.add(key);
    out.add((flow: r.flow, title: cat));
  }
  return out;
}

/// 去重指纹：同一天、同金额、同备注、**同收支方向**视为重复。
/// 方向必须进指纹：同一天给同一人付 100、又收回 100（备注相同）是两笔真账，
/// 旧指纹把它们当一笔，退款收入会被静默吃掉。
String billFingerprint(DateTime day, int cents, String memo, {String flow = ''}) =>
    '${dayKey(day)}|$cents|$memo|$flow';

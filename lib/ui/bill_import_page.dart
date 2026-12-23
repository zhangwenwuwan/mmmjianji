import 'app_glyph.dart';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/rules.dart';
import '../core/bill_csv.dart';
import '../core/gbk_codec.dart';
import '../core/xlsx_reader.dart';
import '../data/store.dart';
import '../services/app_log.dart';
import '../state/ledger_state.dart';
import '../state/settings.dart';
import 'common.dart';
import 'motion.dart';
import 'pocket_manage_page.dart' show showPocketEditor;
import 'theme.dart';

/// 账单导入：把微信 / 支付宝导出的 CSV 粘进来，批量入账。
/// 顶层纯函数：按文件头判断 xlsx / 文本，返回可解析的 CSV 文本。
///
/// 放顶层而不是类里，是为了让它能在 isolate 里跑时不牵扯 State 的上下文
/// （`ConsumerState` 带 WidgetRef / Controller，是 isolate 不可发送的对象）。
String? parseBillPayload(Uint8List bytes) {
  final isZip = bytes.length >= 4 && bytes[0] == 0x50 && bytes[1] == 0x4B;
  return isZip ? xlsxToCsv(bytes) : decodeBillText(bytes);
}

class BillImportPage extends ConsumerStatefulWidget {
  const BillImportPage({super.key});

  @override
  ConsumerState<BillImportPage> createState() => _BillImportPageState();
}

class _BillImportPageState extends ConsumerState<BillImportPage> {
  final _ctrl = TextEditingController();
  BillParseResult? _result;
  int? _pocketId;
  bool _importing = false;

  /// 与已有流水「同日期 + 同金额 + 同方向」的候选项。
  /// 老用户可能早就手动记过同一笔，备注对不上、指纹匹配不到，必须按日期+金额找。
  List<({BillRow row, int index, Entry match})> _dupes = const [];

  /// 用户勾选「跳过」的行下标（默认全选 = 不重复记账）。
  Set<int> _skip = <int>{};

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text ?? '';
    if (text.trim().isEmpty) {
      _toast('剪贴板里没有内容');
      return;
    }
    _ctrl.text = text;
    await _parse();
  }

  Future<void> _parse() async {
    // 几 MB 的账单逐行切分/日期金额解析是纯 CPU 活，放在按钮回调里会
    // 直接冻住整页（连 _importing 的转圈都不动）。parseBillCsv 是顶层纯函数、
    // 输入输出都是基础类型，正好挪去后台 isolate。
    final text = _ctrl.text;
    BillParseResult result;
    try {
      result = await Isolate.run(() => parseBillCsv(text));
    } catch (e) {
      // 同上：isolate 发不出去时退回主线程，不能因为闭包上下文把解析整个废掉
      AppLog.warn('import', '解析 isolate 失败，退回主线程: $e');
      result = parseBillCsv(text);
    }
    if (!mounted) return;
    setState(() {
      _result = result;
      _dupes = const [];
      _skip = <int>{};
    });
    await _findDuplicates(result);
  }

  /// 找出与已有流水重复的行：同一天 + 同金额 + 同收支方向。
  /// 不比备注——手动记账的备注和账单里的商户名根本对不上。
  Future<void> _findDuplicates(BillParseResult result) async {
    if (result.rows.isEmpty) return;
    try {
      final store = await ref.read(storeProvider.future);
      final book = await ref.read(activeBookProvider.future);
      final days = result.rows.map((r) => r.day).toList()..sort();
      final existing =
          await store.entriesBetween(book.id, days.first, days.last);

      // 匹配逻辑抽在 bill_csv.matchDuplicateRows 里，可单测
      final pairs = matchDuplicateRows(
        result.rows,
        [
          for (final e in existing)
            (day: e.day, cents: e.amountCents, flow: e.flow),
        ],
      );
      if (!mounted) return;
      setState(() {
        _dupes = [
          for (final p in pairs)
            (
              row: result.rows[p.row],
              index: p.row,
              match: existing[p.existing],
            ),
        ];
        // 默认全部勾选跳过：重复记账比漏记更难发现
        _skip = {for (final p in pairs) p.row};
      });
    } catch (e) {
      AppLog.warn('import', '重复检测失败（不影响导入）: $e');
    }
  }

  /// 选一个账单文件（CSV / TXT / 微信「个人对账」导出的 xlsx）读进来。
  Future<void> _pickFile() async {
    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['csv', 'txt', 'xlsx'],
        // 不预读 bytes：支付宝账单可能有几 MB，withData:true 会在某些 content:// URI
        // 上抛异常，直接掉进下面的 catch 变成「选文件失败」——用户完全看不出原因。
        // withReadStream 兜底：有些机型拿不到缓存 path，只能按流读。
        withData: false,
        withReadStream: true,
      );
      if (picked == null || picked.files.isEmpty) return;
      final f = picked.files.first;

      Uint8List? bytes;
      if (f.path != null) {
        bytes = await File(f.path!).readAsBytes();
      } else if (f.bytes != null) {
        bytes = f.bytes;
      } else if (f.readStream != null) {
        final chunks = <int>[];
        await for (final chunk in f.readStream!) {
          chunks.addAll(chunk);
        }
        bytes = Uint8List.fromList(chunks);
      }
      if (bytes == null || bytes.isEmpty) {
        _toast('读不到文件内容');
        return;
      }

      // 账单一般只有几十 KB，主线程解析就是几十毫秒，根本不需要 isolate。
      // 反而 `Isolate.run` 的闭包会把 ConsumerState 的上下文带进去，真机上直接抛
      // 「Illegal argument in isolate message」——1.4.84 两个账单都倒在这。
      // 只有超大文件（>200KB）才走 isolate，且失败必须能退回主线程。
      final payload = bytes;
      String? text;
      if (payload.length < 200 * 1024) {
        text = parseBillPayload(payload);
      } else {
        try {
          text = await Isolate.run(() => parseBillPayload(payload));
        } catch (e) {
          AppLog.warn('import', '解析 isolate 失败，退回主线程: $e');
          text = parseBillPayload(payload);
        }
      }
      if (!mounted) return;
      if (text == null) {
        _toast('文件读不出内容，试试用 WPS 另存为 UTF-8 的 CSV 再导入');
        return;
      }
      _ctrl.text = text;
      setState(() {
        _result = null;
        _dupes = const [];
        _skip = <int>{};
      });
      _toast('已读入 ${text.length} 个字符，点「解析」开始');
    } catch (e) {
      AppLog.error('import', '选择文件失败', e);
      if (!mounted) return;
      // 把真实原因露出来（截断），否则用户只能看到「换个文件试试」这种废话
      final msg = e.toString().replaceAll('\n', ' ');
      _toast('选文件失败：${msg.length > 60 ? msg.substring(0, 60) : msg}');
    }
  }

  Future<void> _import() async {
    final result = _result;
    if (result == null || result.rows.isEmpty) return;
    final pocketId = _pocketId;
    if (pocketId == null) {
      _toast('先选一个账户');
      return;
    }
    setState(() => _importing = true);
    try {
      final store = await ref.read(storeProvider.future);
      final book = await ref.read(activeBookProvider.future);
      final pockets = await store.allPockets(includeArchived: false);
      Pocket? pocket;
      for (final p in pockets) {
        if (p.id == pocketId) pocket = p;
      }
      if (pocket == null) {
        _toast('账户不存在了，请重新选择');
        return;
      }

      // 现有分类按名字建索引，账单里的「交易分类」能对上就直接用
      final buckets = <Bucket>[
        ...await store.buckets(book.id, 'out'),
        ...await store.buckets(book.id, 'in'),
      ];
      // 按「方向 + 名称」索引：支出和收入都有「其他」，只按名称会互相覆盖
      final bucketByKey = {
        for (final b in buckets) '${b.flow}:${b.title}': b,
      };
      // 精确名优先；对不上再走外部分类名归一（餐饮美食 → 食）
      Bucket? resolveBucket(String flow, String category) {
        if (category.isEmpty) return null;
        final direct = bucketByKey['$flow:$category'];
        if (direct != null) return direct;
        final normalized = normalizeBillCategory(category);
        if (normalized == null) return null;
        return bucketByKey['$flow:$normalized'];
      }

      // 认不出的分类自动新建（用账单上的原名），别让它们全堆进「未分类」。
      // 先精确匹配 / 别名归一；都不行才新建。
      final toCreate = collectNewCategories(
        [
          for (var i = 0; i < result.rows.length; i++)
            if (!_skip.contains(i)) result.rows[i],
        ],
        bucketByKey.keys.toSet(),
      );
      final created = <String>[];
      for (final nc in toCreate) {
        final glyph = nc.flow == 'in' ? 'ic:in_other' : 'ic:out_other';
        try {
          final id = await store.addBucket(
            bookId: book.id,
            title: nc.title,
            glyph: glyph,
            flow: nc.flow,
          );
          bucketByKey['${nc.flow}:${nc.title}'] = Bucket(
            id: id,
            bookId: book.id,
            title: nc.title,
            glyph: glyph,
            flow: nc.flow,
            archived: false,
          );
          created.add(nc.title);
        } catch (e) {
          // 建分类失败不拦导入：这一笔会落到「未分类」
          AppLog.warn('import', '自动新建分类失败: ${nc.title} $e');
        }
      }

      // 与已有流水的重复由用户在「可能重复」列表里勾选决定（_skip）；
      // 这里只在批内再做一次指纹去重，防止账单文件自身有重复行。
      final seen = <String>{};

      var duplicated = 0;
      final pending = <BillEntryInput>[];
      for (var i = 0; i < result.rows.length; i++) {
        if (_skip.contains(i)) {
          duplicated++;
          continue;
        }
        final row = result.rows[i];
        final memo = billMemoOf(row);
        final fp = billFingerprint(row.day, row.cents, memo, flow: row.flow);
        if (seen.contains(fp)) {
          duplicated++;
          continue;
        }
        final bucket = resolveBucket(row.flow, row.category);
        pending.add(BillEntryInput(
          flow: row.flow,
          amountCents: row.cents,
          memo: memo,
          day: row.day,
          bucketId: bucket?.id,
          tags: row.tags,
          reimburse: row.reimburse,
          // 简记自己导出的 CSV 带币种列，导回来要还回去；平台账单留空跟随账户。
          currency: row.currency.isEmpty ? null : row.currency,
          // 账单自带时分，带上；没有就 null（首页显示 --:--）。
          timeMinutes: row.timeMinutes,
        ));
        seen.add(fp);
      }
      // 勾选跳过（视为重复）的行里，旧记录若缺时分、账单有，就把时分补上。
      // 不补的话：用户以前导入/手记的记录永远停留在 `--:--`，再导同一批又被
      // 当成重复跳过，看着像「新版保留了时分却没生效」。
      final backfill = <int, int>{};
      for (final d in _dupes) {
        if (_skip.contains(d.index) &&
            d.match.timeMinutes == null &&
            d.row.timeMinutes != null) {
          backfill[d.match.id] = d.row.timeMinutes!;
        }
      }

      // 一个事务全落库：中途失败全部回滚，不留「导入失败但进了一半」的烂摊子。
      await store.addBillEntries(book.id, pocket.id, pending);
      final inserted = pending.length;
      final backfilled = await store.backfillEntryTimes(backfill);

      if (!mounted) return;
      bumpRevision(ref);
      setState(() {
        _importing = false;
        _result = null;
        _ctrl.clear();
      });
      // 导入完回明细页，让用户马上看到新记录
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).toast('导入 $inserted 笔'
            '${duplicated > 0 ? '，跳过重复 $duplicated 笔' : ''}'
            '${backfilled > 0 ? '，为 $backfilled 笔旧记录补全时间' : ''}'
            '${created.isNotEmpty ? '，新建分类 ${created.length} 个' : ''}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _importing = false);
      AppLog.error('import', '导入失败', e);
      _toast('导入失败，详情见日志中心');
    }
  }

  void _toast(String text) {
    ScaffoldMessenger.of(context).toast(text);
  }

  /// 分钟数 → 'HH:mm'；没有时分显示 '--:--'（与首页时间轴一致）。
  static String _hm(int? minutes) {
    if (minutes == null) return '--:--';
    return '${(minutes ~/ 60).toString().padLeft(2, '0')}:'
        '${(minutes % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final pocketsAsync = ref.watch(pocketsProvider);
    final pockets = pocketsAsync.valueOrNull ?? const <Pocket>[];
    final result = _result;

    return Scaffold(
      appBar: AppBar(title: const Text('账单导入')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
        children: [
          Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.info_outline,
                        size: 16, color: Palette.brand(context)),
                    const SizedBox(width: 6),
                    const Text('怎么用',
                        style: TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600)),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '微信：我 → 服务 → 钱包 → 账单 → 常见问题 → 下载账单 → 用于个人对账\n'
                  '支付宝：我的 → 账单 → 右上角 … → 开具交易流水证明 → 用于个人对账\n'
                  '其他记账软件：导出 CSV 后直接选，认「日期 + 金额」两列（分类 / 备注 / 收支会尽量识别）。\n'
                  '解压后直接选 CSV 或 xlsx（微信新版是 xlsx），也可以粘贴内容。',
                  style: TextStyle(
                      fontSize: 12,
                      height: 1.6,
                      color: Palette.inkSoft(context)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _paste,
                  icon: const Icon(Icons.content_paste, size: 16),
                  label: const Text('从剪贴板粘贴'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () {
                    _ctrl.clear();
                    setState(() => _result = null);
                  },
                  icon: const Icon(Icons.clear, size: 16),
                  label: const Text('清空'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          // 选文件：从手机里挑一个 CSV（对齐原版的文件导入）
          PressScale(
            scale: 0.97,
            onTap: _pickFile,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: Palette.card(context),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Palette.brand(context)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.folder_open,
                      size: 18, color: Palette.brand(context)),
                  const SizedBox(width: 8),
                  Text('选择账单文件（CSV / xlsx）',
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: Palette.brand(context))),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(child: Divider(color: Palette.hairline(context))),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text('或者直接粘贴',
                    style: TextStyle(
                        fontSize: 10.5, color: Palette.inkFaint(context))),
              ),
              Expanded(child: Divider(color: Palette.hairline(context))),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _ctrl,
            maxLines: 6,
            // 没有 onChanged 的话，直接 Ctrl+V 粘进来不会重建本页，
            // 下面「解析」按钮一直停在 onPressed: null 的禁用态，整条导入链路点不动。
            // 更要紧的是：文本一改，上一次的解析结果必须作废——否则用户粘了新账单
            // 却直接点「导入 N 笔」，导进去的还是上一批。
            onChanged: (_) => setState(() {
              _result = null;
              _dupes = const [];
              _skip = <int>{};
            }),
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
            decoration: const InputDecoration(
              hintText: '把账单 CSV 内容粘到这里…',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 46,
            child: FilledButton(
              onPressed: _ctrl.text.trim().isEmpty ? null : _parse,
              child: const Text('解析'),
            ),
          ),
          if (result != null) ...[
            const SizedBox(height: 16),
            Panel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text('识别结果',
                          style: TextStyle(
                              fontSize: 12, color: Palette.inkSoft(context))),
                      const Spacer(),
                      Text(_sourceLabel(result.source),
                          style: TextStyle(
                              fontSize: 12, color: Palette.inkFaint(context))),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text('${result.rows.length} 笔',
                      style: const TextStyle(
                          fontSize: 20, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 6),
                  Text(
                    // 预览里也一样要挡（审计 P2-8）：导入账单时多半正对着
                    // 别人家的账单/电脑屏幕，汇总金额不该直接铺在界面上。
                    ref.watch(settingsProvider).hideAmounts
                        ? '收入 **** · 支出 ****'
                            '${result.skipped > 0 ? ' · 跳过 ${result.skipped} 行' : ''}'
                        : '收入 ${_yuan(result.totalIn)} · 支出 ${_yuan(result.totalOut)}'
                            '${result.skipped > 0 ? ' · 跳过 ${result.skipped} 行' : ''}',
                    style: TextStyle(
                        fontSize: 12, color: Palette.inkSoft(context)),
                  ),
                  if (result.warnings.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    for (final w in result.warnings.take(3))
                      Text('· $w',
                          style: TextStyle(
                              fontSize: 10.5, color: Palette.expense)),
                  ],
                ],
              ),
            ),
            if (_dupes.isNotEmpty) ...[
              const SizedBox(height: 12),
              Panel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.copy_all_outlined,
                            size: 16, color: Palette.expense),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '发现 ${_dupes.length} 笔可能与已有账单重复',
                            style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: Palette.expense),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '同一天 + 同金额 + 同方向的记录列在下面。勾选的不会导入；'
                      '如果确实是两笔，取消勾选即可。旧记录缺少时分时，'
                      '勾选跳过会顺带把账单上的时间补上。',
                      style: TextStyle(
                          fontSize: 11.5,
                          height: 1.5,
                          color: Palette.inkSoft(context)),
                    ),
                    Row(
                      children: [
                        TextButton(
                          onPressed: () => setState(
                              () => _skip = {for (final d in _dupes) d.index}),
                          child: const Text('全部跳过',
                              style: TextStyle(fontSize: 12)),
                        ),
                        TextButton(
                          onPressed: () => setState(() => _skip = <int>{}),
                          child: const Text('全部导入',
                              style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                    for (final d in _dupes)
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _skip.contains(d.index),
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            _skip.add(d.index);
                          } else {
                            _skip.remove(d.index);
                          }
                        }),
                        title: Text(
                          '${dayKey(d.row.day)} · ${centsToText(d.row.cents)} 元'
                          ' · ${d.row.flow == 'in' ? '收入' : '支出'}',
                          style: const TextStyle(fontSize: 13),
                        ),
                        subtitle: Text(
                          '账单：${_hm(d.row.timeMinutes)}'
                          '${billMemoOf(d.row).isEmpty ? '（无备注）' : billMemoOf(d.row)}\n'
                          '已有：${_hm(d.match.timeMinutes)}'
                          '${d.match.memo.isEmpty ? '（无备注）' : d.match.memo}'
                          '${_skip.contains(d.index) && d.match.timeMinutes == null && d.row.timeMinutes != null ? '（将补全时间）' : ''}',
                          style: const TextStyle(fontSize: 11),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            SectionLabel('导入到哪个账户'),
            if (pockets.isEmpty)
              // 一个账户都没有（新装 App 的初始状态）：不渲染空列表，
              // 直接给「先去建账户」的出口，否则用户粘完账单发现没地方导。
              Panel(
                child: Row(
                  children: [
                    Icon(Icons.account_balance_wallet_outlined,
                        size: 18, color: Palette.brand(context)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('还没有账户，先建一个再导入',
                          style: TextStyle(
                              fontSize: 13, color: Palette.inkSoft(context))),
                    ),
                    TextButton(
                      onPressed: () => showPocketEditor(context, ref, null),
                      child: const Text('添加账户'),
                    ),
                  ],
                ),
              )
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final p in pockets.where((p) => !p.archived))
                    ChoiceChip(
                      label: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AppGlyph(p.glyph, size: 16),
                          const SizedBox(width: 4),
                          Flexible(
                              child: Text(p.title,
                                  overflow: TextOverflow.ellipsis)),
                        ],
                      ),
                      selected: _pocketId == p.id,
                      onSelected: (_) => setState(() => _pocketId = p.id),
                    ),
                ],
              ),
            const SizedBox(height: 16),
            SizedBox(
              height: 50,
              child: FilledButton(
                onPressed: result.rows.isEmpty || _importing ? null : _import,
                child: Text(_importing
                    ? '导入中…'
                    : '导入 ${result.rows.length - _skip.length} 笔'
                        '${_skip.isNotEmpty ? '（跳过 ${_skip.length} 笔重复）' : ''}'),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '导入前会把「同一天 + 同金额 + 同方向」的已有记录列出来，由你决定跳过还是照常导入；'
              '已退款 / 交易关闭的作废单会自动跳过，所以合计可能比账单少。'
              '分类名能对上就自动归类（餐饮→食、交通→行 这类常见名会自动对应），对不上记为「未分类」。',
              style: TextStyle(
                  fontSize: 12, height: 1.5, color: Palette.inkFaint(context)),
            ),
          ],
        ],
      ),
    );
  }

  static String _sourceLabel(String s) => switch (s) {
        'wechat' => '微信账单',
        'alipay' => '支付宝账单',
        _ => '通用 CSV',
      };

  // 统一走 centsToText：预览里金额也要带千分位，和别处一致
  static String _yuan(int cents) => centsToText(cents, alwaysTwoDecimals: true);
}

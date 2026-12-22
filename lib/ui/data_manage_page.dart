import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/rules.dart';
import '../state/ledger_state.dart';
import 'bill_import_page.dart';
import 'book_manage_page.dart';
import 'bucket_manage_page.dart';
import 'common.dart';
import 'category_migration_page.dart';
import 'statement_share_page.dart';
import 'data_actions.dart' show exportBackup, exportCsv, importFromFile;
import 'motion.dart';
import 'pocket_manage_page.dart';
import 'recycle_bin_page.dart';
import 'tag_manage_page.dart';
import 'template_manage_page.dart';
import 'theme.dart';

/// 数据管理：概况、自动备份、孤儿清理、导入导出集中在这一页。
class DataManagePage extends ConsumerStatefulWidget {
  const DataManagePage({super.key});

  @override
  ConsumerState<DataManagePage> createState() => _DataManagePageState();
}

class _DataManagePageState extends ConsumerState<DataManagePage> {
  @override
  Widget build(BuildContext context) {
    final countsAsync = ref.watch(tableCountsProvider);
    final bytesAsync = ref.watch(databaseBytesProvider);
    final orphanAsync = ref.watch(orphanStatsProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('数据管理')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
        children: [
          SectionLabel('管理'),
          Panel(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const PocketManagePage())),
                  child: ListTile(
                    leading: const Icon(Icons.account_balance_wallet_outlined),
                    title: const Text('账户管理'),
                    subtitle: const Text('增改账户、信用卡、期初余额'),
                  ),
                ),
                const Divider(height: 1, indent: 16),
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const BucketManagePage())),
                  child: ListTile(
                    leading: const Icon(Icons.sell_outlined),
                    title: const Text('分类管理'),
                    subtitle: const Text('支出 / 收入分类自定义'),
                  ),
                ),
                const Divider(height: 1, indent: 16),
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const BookManagePage())),
                  child: ListTile(
                    leading: const Icon(Icons.menu_book_outlined),
                    title: const Text('账本与汇率'),
                    subtitle: const Text('多账本、主币种、外币折算'),
                  ),
                ),
                const Divider(height: 1, indent: 16),
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const TagManagePage())),
                  child: ListTile(
                    leading: const Icon(Icons.sell_outlined),
                    title: const Text('标签'),
                    subtitle: const Text('改名 / 删除 / 按标签看账'),
                  ),
                ),
                const Divider(height: 1, indent: 16),
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const CategoryMigrationPage())),
                  child: ListTile(
                    leading: const Icon(Icons.swap_horiz),
                    title: const Text('分类迁移'),
                    subtitle: const Text('把这类的流水整批改到另一类'),
                  ),
                ),
                const Divider(height: 1, indent: 16),
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context).push(AppPageRoute(
                      page: StatementSharePage(month: DateTime.now()))),
                  child: const ListTile(
                    leading: Icon(Icons.ios_share),
                    title: Text('账单分享'),
                    subtitle: Text('把一个月的账发成图片，家人不用装 App'),
                  ),
                ),
                const Divider(height: 1, indent: 16),
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const RecycleBinPage())),
                  child: ListTile(
                    leading: const Icon(Icons.delete_sweep_outlined),
                    title: const Text('回收站'),
                    subtitle: const Text('已删除的流水，可恢复或永久删除'),
                  ),
                ),
                const Divider(height: 1, indent: 16),
                PressScale(
                  scale: 0.98,
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const TemplateManagePage())),
                  child: const ListTile(
                    leading: Icon(Icons.bookmark_outlined),
                    title: Text('记账模板'),
                    subtitle: Text('把常用的账户/分类/金额存成快捷项'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          SectionLabel('概况'),
          Panel(
            child: Column(
              children: [
                Row(
                  children: [
                    _stat(context, '流水',
                        countsAsync.valueOrNull?['entries'] ?? 0),
                    _stat(context, '账户',
                        countsAsync.valueOrNull?['pockets'] ?? 0),
                    _stat(context, '分类',
                        countsAsync.valueOrNull?['buckets'] ?? 0),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    _stat(
                        context, '账本', countsAsync.valueOrNull?['books'] ?? 0),
                    _stat(
                        context, '借贷', countsAsync.valueOrNull?['debts'] ?? 0),
                    _stat(
                        context, '愿望', countsAsync.valueOrNull?['wishes'] ?? 0),
                  ],
                ),
                const Divider(height: 22),
                Row(
                  children: [
                    Icon(Icons.storage_outlined,
                        size: 16, color: Palette.inkSoft(context)),
                    const SizedBox(width: 6),
                    Text('数据库占用',
                        style: TextStyle(
                            fontSize: 12, color: Palette.inkSoft(context))),
                    const Spacer(),
                    Text(formatBytes(bytesAsync.valueOrNull ?? 0),
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.w600)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          SectionLabel('数据检查'),
          Panel(
            child: orphanAsync.when(
              skipLoadingOnReload: true,
              loading: () => const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  children: [
                    Skeleton(height: 18, expand: true, radius: 6),
                    SizedBox(height: 8),
                    Skeleton(height: 18, expand: true, radius: 6),
                  ],
                ),
              ),
              error: (e, _) => LoadError(error: e, compact: true),
              data: (s) {
                final total = s.badPocket + s.badBucket;
                if (total == 0) {
                  return Row(
                    children: [
                      Icon(Icons.check_circle_outline,
                          size: 18, color: Palette.income),
                      const SizedBox(width: 8),
                      Text('没有发现孤儿数据',
                          style: TextStyle(
                              fontSize: 13, color: Palette.ink(context))),
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('发现 $total 条流水指向了不存在的账户或分类',
                        style:
                            TextStyle(fontSize: 13, color: Palette.expense)),
                    const SizedBox(height: 4),
                    Text('账户缺失 ${s.badPocket} 条 · 分类缺失 ${s.badBucket} 条',
                        style: TextStyle(
                            fontSize: 12, color: Palette.inkFaint(context))),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: () async {
                          // 先取 messenger：await 之后再用 context 会踩 lint（也不安全）
                          final messenger = ScaffoldMessenger.of(context);
                          final store = await ref.read(storeProvider.future);
                          final book =
                              await ref.read(activeBookProvider.future);
                          final n = await store.fixOrphans(book.id);
                          bumpRevision(ref);
                          messenger.toast('已修复 $n 条');
                        },
                        child: const Text('一键修复'),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text('修复方式：账户缺失的归到第一个账户，分类缺失的记为「未分类」。',
                        style: TextStyle(
                            fontSize: 10.5,
                            height: 1.5,
                            color: Palette.inkFaint(context))),
                  ],
                );
              },
            ),
          ),
          const SizedBox(height: 18),
          SectionLabel('备份与导入'),
          Panel(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.file_upload_outlined),
                  title: const Text('导出备份'),
                  // 加密成 .jjbk 文件，别人打开看不到明细；不含凭证图片。
                  subtitle: const Text('生成加密文件 · 可存网盘 / 发给自己'),
                  onTap: () => exportBackup(context, ref),
                ),
                const Divider(height: 1, indent: 16),
                ListTile(
                  leading: const Icon(Icons.table_view_outlined),
                  title: const Text('导出账单 CSV'),
                  subtitle: const Text('Excel / WPS 直接打开 · 也能导进其他记账软件'),
                  onTap: () => exportCsv(context, ref),
                ),
                const Divider(height: 1, indent: 16),
                ListTile(
                  leading: const Icon(Icons.file_download_outlined),
                  title: const Text('导入备份'),
                  subtitle: const Text('选择备份文件恢复 · 会覆盖当前数据'),
                  onTap: () => importFromFile(context, ref),
                ),
                const Divider(height: 1, indent: 16),
                ListTile(
                  leading: const Icon(Icons.account_balance_outlined),
                  title: const Text('账单导入'),
                  subtitle: const Text('微信 / 支付宝 / 其他记账软件 CSV'),
                  onTap: () => Navigator.of(context)
                      .push(AppPageRoute(page: const BillImportPage())),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stat(BuildContext context, String label, int value) {
    return Expanded(
      child: Column(
        children: [
          Text('$value',
              style:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          Text(label,
              style:
                  TextStyle(fontSize: 10.5, color: Palette.inkFaint(context))),
        ],
      ),
    );
  }

}

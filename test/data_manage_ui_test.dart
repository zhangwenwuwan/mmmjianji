import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jianji/ui/data_manage_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 数据管理页的界面契约：
/// 「备份与导入」分组 = 导出加密备份 / 导出账单 CSV / 导入备份 / 账单导入。
/// 加密备份不再明文可复制；旧导出页的「导出数据 / 日志中心 / 导出配置 /
/// 存储管理 / 清空所有数据」这些入口都不该再出现。
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'onboarded_v1': true});
    final dir = await databaseFactory.getDatabasesPath();
    try {
      await databaseFactory.deleteDatabase('$dir/jianji_ledger.db');
    } catch (_) {}
  });

  testWidgets('备份与导入四项齐全，旧的明文入口都消失', (tester) async {
    // DataManagePage 用 ListView 懒加载，「备份与导入」分组在页面很靠下的位置。
    // Flutter 测试默认视口只有 800×600，那个位置的 widget 不会被 build，
    // find.text 自然找不到 —— 不是界面缺了，是视口太小。按项目真机尺寸放大。
    // setSurfaceSize 会在测试框架 tearDown 时自动还原，不污染其它用例。
    await tester.binding.setSurfaceSize(const Size(1080, 2340));
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(home: DataManagePage()),
    ));
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    // 收尾：只推真实时间，让排队的 sqflite 查询真正跑完。
    // 只推假时钟替代不了真实 IO，10s timeoutCompleter 没被取消就会报
    // "A Timer is still pending"（全量并发、页面多一项查询时更容易撞上）。
    for (var i = 0; i < 16; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
    }
    await tester.pump();

    // 新界面：确实存在
    expect(find.text('备份与导入'), findsOneWidget);
    expect(find.text('导出备份'), findsWidgets);
    expect(find.text('导出账单 CSV'), findsOneWidget);
    expect(find.text('导入备份'), findsOneWidget);
    expect(find.text('账单导入'), findsOneWidget);
    expect(find.textContaining('加密'), findsWidgets);

    // 旧界面：都不该再出现
    for (final old in [
      '复制备份到剪贴板',
      '从剪贴板导入',
      '导出 CSV',
      '导出数据',
      '日志中心',
      '导出配置',
      '从剪贴板导入配置',
      '存储管理',
      '清空所有数据',
    ]) {
      expect(find.text(old), findsNothing, reason: '$old 不该还在界面上');
    }
  });
}

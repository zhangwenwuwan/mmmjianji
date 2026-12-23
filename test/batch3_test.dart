import 'package:flutter_test/flutter_test.dart';
import 'package:jianji/core/bill_csv.dart';

/// 第 3 批回归：账单导入的两个「算错账」入口。
void main() {
  group('账单 CSV 日期校验', () {
    const header = '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态\n';

    test('2 月 31 日必须跳过（不能被 DateTime 静默滚到 3 月 3 日）', () {
      final r = parseBillCsv(
        '$header'
        '2026-02-31 10:00:00,商户消费,某店,午饭,支出,35.00,零钱,支付成功\n'
        '2026-02-28 10:00:00,商户消费,某店,晚饭,支出,20.00,零钱,支付成功\n',
      );
      // 旧实现：DateTime(2026, 2, 31) → 2026-03-03，这笔账会跑进 3 月统计
      expect(r.rows.length, 1, reason: '只有 2/28 那条合法');
      expect(r.skipped, 1);
      expect(r.rows.single.day, DateTime(2026, 2, 28));
    });

    test('闰年 2 月 29 日合法', () {
      final r = parseBillCsv(
        '$header'
        '2024-02-29 10:00:00,商户消费,某店,午饭,支出,35.00,零钱,支付成功\n',
      );
      expect(r.rows.length, 1);
      expect(r.rows.single.day, DateTime(2024, 2, 29));
    });

    test('4 月 31 日也跳过（小月）', () {
      final r = parseBillCsv(
        '$header'
        '2026-04-31 10:00:00,商户消费,某店,午饭,支出,35.00,零钱,支付成功\n'
        '2026-04-30 10:00:00,商户消费,某店,晚饭,支出,20.00,零钱,支付成功\n',
      );
      expect(r.rows.length, 1);
      expect(r.rows.single.day, DateTime(2026, 4, 30));
    });
  });

  group('账单 CSV 金额解析', () {
    const header = '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态\n';

    test('两位小数按分精确落库', () {
      final r = parseBillCsv(
        '$header'
        '2026-10-01 10:00:00,商户消费,某店,a,支出,1234.56,零钱,支付成功\n'
        '2026-10-02 10:00:00,商户消费,某店,b,支出,0.29,零钱,支付成功\n'
        '2026-10-03 10:00:00,商户消费,某店,c,支出,1.15,零钱,支付成功\n',
      );
      expect(r.rows.map((e) => e.cents).toList(), [123456, 29, 115]);
    });

    test('千分位逗号与货币符号都能容错', () {
      final r = parseBillCsv(
        '$header'
        '2026-10-01 10:00:00,商户消费,某店,a,支出,"¥1,234.50",零钱,支付成功\n',
      );
      expect(r.rows.single.cents, 123450);
    });
  });

  group('账单导入：中性交易 / 作废状态 / 指纹', () {
    const header = '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态\n';

    test('微信中性交易（收/支 为 "/"）跳过，不记成支出', () {
      final r = parseBillCsv(
        '$header'
        '2026-10-01 10:00:00,零钱充值,微信零钱,充值,/,100.00,零钱,支付成功\n'
        '2026-10-02 10:00:00,商户消费,某店,午饭,支出,35.00,零钱,支付成功\n',
      );
      expect(r.rows.length, 1, reason: '充值/提现是资产内部转移，不是消费');
      expect(r.skipped, 1);
      expect(r.rows.single.cents, 3500);
    });

    test('退款成功 / 交易关闭 / 支付失败 状态都跳过', () {
      final r = parseBillCsv(
        '交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态\n'
        '2026-10-01 10:00:00,退款,某店,退款,支出,35.00,余额,退款成功\n'
        '2026-10-02 10:00:00,购物,某店,关闭单,支出,20.00,余额,交易关闭\n'
        '2026-10-03 10:00:00,购物,某店,失败单,支出,10.00,余额,支付失败\n'
        '2026-10-04 10:00:00,餐饮,某店,正常,支出,15.00,余额,交易成功\n',
      );
      expect(r.rows.length, 1);
      expect(r.skipped, 3);
      expect(r.rows.single.cents, 1500);
    });

    test('年份异常直接跳过，不让 isolate 抛 RangeError', () {
      final r = parseBillCsv(
        '$header'
        '999999999-10-01 10:00:00,商户消费,某店,a,支出,10.00,零钱,支付成功\n'
        '2026-10-01 10:00:00,商户消费,某店,b,支出,20.00,零钱,支付成功\n',
      );
      expect(r.rows.length, 1);
      expect(r.skipped, 1);
    });

    test('简记自身导出的币种列能还原', () {
      final r = parseBillCsv(
        '日期,类型,金额,币种,分类,备注\n'
        '2026-10-01,支出,12.34,USD,餐饮,海外午饭\n',
      );
      expect(r.rows.single.currency, 'USD');
    });

    test('账单时间保留到分钟；只有日期的行留空', () {
      const text = '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态\n'
          '2026-10-01 12:30:00,商户消费,某店,午饭,支出,35.00,零钱,支付成功\n'
          '2026-10-02,商户消费,某店,晚饭,支出,20.00,零钱,支付成功\n';
      final r = parseBillCsv(text);
      expect(r.rows[0].timeMinutes, 750, reason: '12:30 = 750 分钟');
      expect(r.rows[1].timeMinutes, isNull);
    });

    test('「对方已退还」与「部分退款」也跳过', () {
      final r = parseBillCsv(
        '$header'
        '2026-10-01 10:00:00,转账,张三,还款,支出,100.00,零钱,对方已退还\n'
        '2026-10-02 10:00:00,商户消费,某店,a,支出,50.00,零钱,部分退款\n'
        '2026-10-03 10:00:00,商户消费,某店,b,支出,20.00,零钱,支付成功\n',
      );
      expect(r.rows.length, 1);
      expect(r.skipped, 2);
    });

    test('已有流水按「同日期+同金额+同方向」识别重复；一条只消耗一次', () {
      BillRow row(DateTime d, int cents, String flow) =>
          BillRow(day: d, cents: cents, flow: flow);
      final existing = [
        (day: DateTime(2026, 10, 1), cents: 3500, flow: 'out'),
      ];

      // 备注不同也认（手动记的备注和账单商户名对不上）
      final hit = matchDuplicateRows(
        [row(DateTime(2026, 10, 1), 3500, 'out')],
        existing,
      );
      expect(hit.length, 1);
      expect(hit.single.existing, 0);

      // 方向不同不认
      expect(
        matchDuplicateRows([row(DateTime(2026, 10, 1), 3500, 'in')], existing),
        isEmpty,
      );
      // 金额 / 日期不同不认
      expect(
        matchDuplicateRows([row(DateTime(2026, 10, 1), 3501, 'out')], existing),
        isEmpty,
      );
      expect(
        matchDuplicateRows([row(DateTime(2026, 10, 2), 3500, 'out')], existing),
        isEmpty,
      );
      // 账单里两行同款、库里只有一笔：只能标一行
      expect(
        matchDuplicateRows([
          row(DateTime(2026, 10, 1), 3500, 'out'),
          row(DateTime(2026, 10, 1), 3500, 'out'),
        ], existing)
            .length,
        1,
      );
    });

    test('其他记账软件 CSV：类别 / 摘要 / 收支 列名别名', () {
      const text = '日期,类别,金额,收支,摘要\n'
          '2026-10-01,餐饮美食,35.00,支出,午饭\n'
          '2026-10-02,交通出行,12.50,支出,打车\n'
          '2026-10-03,工资,8000,收入,十月工资\n';
      final r = parseBillCsv(text);
      expect(r.source, 'generic');
      expect(r.rows.length, 3);
      expect(r.rows[0].category, '餐饮美食');
      expect(r.rows[0].memo, '午饭');
      expect(r.rows[0].flow, 'out');
      expect(r.rows[1].flow, 'out');
      expect(r.rows[2].flow, 'in');
      expect(r.rows[2].cents, 800000);
    });

    test('其他日期写法：2026.12.03 与 2026年12月3日', () {
      const text = '日期,金额,备注\n'
          '2026.12.03,35.00,a\n'
          '2026年12月4日,20.00,b\n';
      final r = parseBillCsv(text);
      expect(r.rows.length, 2);
      expect(r.rows[0].day, DateTime(2026, 12, 3));
      expect(r.rows[1].day, DateTime(2026, 12, 4));
    });

    test('外部分类名归一：餐饮美食→食、交通出行→行、认不出→null', () {
      expect(normalizeBillCategory('餐饮美食'), '食');
      expect(normalizeBillCategory('交通出行'), '行');
      expect(normalizeBillCategory('工资'), '工资');
      expect(normalizeBillCategory('某某奇怪分类'), isNull);
      expect(normalizeBillCategory(''), isNull);
    });

    test('独立「时间」列（日期 + 时分）会合并进分钟', () {
      const text = '日期,时间,金额,收/支,备注\n'
          '2026-10-01,12:30:00,35.00,支出,午饭\n';
      final r = parseBillCsv(text);
      expect(r.rows.single.day, DateTime(2026, 10, 1));
      expect(r.rows.single.timeMinutes, 750);
    });

    test('只有「时间」一列时，它是完整日期时间', () {
      const text = '时间,金额,备注\n'
          '2026-10-01 12:30:00,35.00,午饭\n';
      final r = parseBillCsv(text);
      expect(r.rows.single.day, DateTime(2026, 10, 1));
      expect(r.rows.single.timeMinutes, 750);
    });

    test('收支列「入 / 出」也认', () {
      const text = '日期,金额,收支,备注\n'
          '2026-10-01,35.00,出,午饭\n'
          '2026-10-02,100,入,退款\n';
      final r = parseBillCsv(text);
      expect(r.rows[0].flow, 'out');
      expect(r.rows[1].flow, 'in');
    });

    test('认不出的分类才收集新建：已知 / 可归一的不新建', () {
      List<BillRow> rows(List<String> cats) => [
            for (var i = 0; i < cats.length; i++)
              BillRow(
                  day: DateTime(2026, 10, 1 + i),
                  cents: 100,
                  flow: 'out',
                  category: cats[i]),
          ];
      final out = collectNewCategories(
        rows(['食', '餐饮', '宠物', '宠物', '咖啡']),
        {'out:食', 'out:行', 'out:其他'},
      );
      // 食：精确命中；餐饮：归一为食；宠物/咖啡：新建并按首次出现顺序去重
      expect(out.map((e) => e.title).toList(), ['宠物', '咖啡']);
    });

    test('去重指纹含收支方向：同天同金额同备注的收与出是两笔', () {
      final day = DateTime(2026, 10, 1);
      final out = billFingerprint(day, 1000, 'x', flow: 'out');
      final inn = billFingerprint(day, 1000, 'x', flow: 'in');
      expect(out == inn, isFalse);
      expect(billFingerprint(day, 1000, 'x', flow: 'out'), out);
    });
  });
}

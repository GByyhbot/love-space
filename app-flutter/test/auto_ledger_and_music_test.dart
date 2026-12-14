import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/together/auto_ledger_service.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/chat/song_picker_sheet.dart';
import 'package:love_space/features/together/ledger_page.dart';
import 'package:love_space/features/together/together_controller.dart';

class _FakeAuthNotifier extends AuthNotifier {
  @override
  AuthPhase build() => AuthPhase.authed;
}

class _FakeTogetherController extends TogetherController {
  @override
  TogetherState build() => const TogetherState();

  @override
  Future<void> bootstrap() async {}
}

class _FakeAutoLedgerController extends AutoLedgerController {
  _FakeAutoLedgerController(this._initial);
  final AutoLedgerState _initial;

  @override
  AutoLedgerState build() => _initial;

  @override
  Future<void> refresh() async {}
}

void main() {
  test('旧版候选保留手动确认，新版付款凭证允许自动入账', () {
    expect(AutoLedgerItem.fromMap({'amount': 55}).paymentConfirmed, isFalse);
    expect(AutoLedgerItem.fromMap({'amount': 55, 'payment_confirmed': true}).paymentConfirmed, isTrue);
  });
  test('AutoLedgerItem 与代付标签解析正确', () {
    final item = AutoLedgerItem.fromMap({
      'id': 'cap-1',
      'amount': 38.5,
      'category': '餐饮',
      'date': '2026-12-09',
      'order_no': 'MT2026120988776655',
      'merchant': '麦当劳',
      'item_name': '双人套餐',
      'source_app': 'meituan',
      'pay_mode': 'meituan_daifu',
      'daifu_role': 'payer',
      'content': '[美团代付·帮TA付] 麦当劳 · 双人套餐',
    });

    expect(item.amount, 38.5);
    expect(item.isDaifu, isTrue);
    expect(payModeLabel(item.payMode, item.daifuRole), '美团代付·帮TA付');
    expect(payModeLabel('taobao_daifu', 'requester'), '淘宝帮付·请TA付');
    expect(payModeLabel('douyin_daifu', 'payer'), '抖音帮付·帮TA付');
    expect(sourceAppLabel(item.sourceApp), '美团');
  });

  test('MusicSearchResult 支持网易云/开源曲库 id 与 provider 字段', () {
    final r = MusicSearchResult.fromJson({
      'id': '186016',
      'provider': 'netease',
      'title': '晴天',
      'artist': '周杰伦',
      'album': '叶惠美',
      'preview': 'https://music.163.com/song/media/outer/url?id=186016.mp3',
      'art': 'https://p1.music.126.net/cover.jpg',
      'dur': 269,
    });
    expect(r.id, '186016');
    expect(r.provider, 'netease');
    expect(r.title, '晴天');
    expect(r.dur, 269);
  });

  testWidgets('LedgerPage 展示待确认自动记账卡片（含美团代付标签与单号）与自动记账入口',
      (tester) async {
    final pendingItem = AutoLedgerItem(
      id: 'p1',
      amount: 52.0,
      category: '餐饮',
      date: '2026-12-09',
      orderNo: 'MT20261209123456',
      merchant: '海底捞',
      itemName: '双人火锅',
      sourceApp: 'meituan',
      payMode: 'meituan_daifu',
      daifuRole: 'payer',
      content: '[美团代付·帮TA付] 海底捞 · 双人火锅',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(_FakeAuthNotifier.new),
          togetherControllerProvider.overrideWith(_FakeTogetherController.new),
          autoLedgerControllerProvider.overrideWith(
            () => _FakeAutoLedgerController(
              AutoLedgerState(
                status: const AutoLedgerStatus(
                  supported: true,
                  enabled: true,
                  pendingCount: 1,
                ),
                pending: [pendingItem],
              ),
            ),
          ),
        ],
        child: const MaterialApp(home: LedgerPage()),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('ledger-auto-btn')), findsOneWidget);
    expect(find.byKey(const Key('ledger-scope-switch')), findsOneWidget);
    expect(find.text('共同账单'), findsOneWidget);
    expect(find.text('我的账单'), findsOneWidget);
    expect(find.textContaining('待确认自动记账（1）'), findsOneWidget);
    expect(find.text('美团代付·帮TA付'), findsOneWidget);
    expect(find.text('记我的'), findsOneWidget);
    expect(find.text('记共同'), findsOneWidget);
    expect(find.textContaining('MT20261209123456'), findsOneWidget);
  });
}

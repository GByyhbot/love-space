/// 设置主页（2.4.0 设置搬家 + 入口拆分段）：整体接替退役的全量
/// /settings 长页。本页**只做分组索引，不放任何设置内容本体**——
/// 九行落点 + 页脚「关于」（版本号 + 检查更新，原全量页「关于」节搬入）。
///
/// 路由沿用 `/settings`（旧长页退役，路径语义无缝接管）：
/// · 外观组：空间信息（弹窗，沿 spaceEditRequestedProvider 机制）/
///   主题与外观 / 主页背景 / 聊天背景 / 聊天气泡（后四张独立页）；
/// · 连接与提醒组：提醒设置（→ /channels）/ 线路与连接 / 消息通知；
/// · 数据与账号组：数据导出（独立页）/ 备份与存储（→ /backups，admin
///   门控沿用 main.dart redirect）/ 邀请另一半入住（→ /settings/invite）。
/// 页头文案「设置 / 管理空间、账号和数据。」（沿用原页副题逐字）。
library;

import '../shell/glass_page_scaffold.dart';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/config.dart';
import '../../core/theme/glass_tokens.dart';
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/glass_button.dart';
import '../chat/chat_toast.dart' show chatToastProvider;
import '../together/auto_ledger_sheet.dart' show showAutoLedgerSheet;
import '../together/music_settings_sheet.dart' show showMusicSettingsSheet;
import '../update/update_service.dart' show manualCheck;
import 'settings_state.dart';

class SettingsHomePage extends ConsumerStatefulWidget {
  const SettingsHomePage({super.key});

  @override
  ConsumerState<SettingsHomePage> createState() => _SettingsHomePageState();
}

class _SettingsHomePageState extends ConsumerState<SettingsHomePage> {
  // ── 页脚「关于」（原全量页「关于」节整节搬入，逻辑零改动） ─────────
  ApkStatus? _status;
  String _pkgVersion = '';
  String? _updateError;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _loadPackageInfo();
    Future.microtask(_checkUpdate);
  }

  Future<void> _loadPackageInfo() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) {
        setState(() {
          _pkgVersion = info.version;
        });
      }
    } catch (_) {
      // 读不到时保持空值，UI 显示「版本加载中…」
    }
  }

  Future<void> _checkUpdate() async {
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/status');
      if (mounted) {
        setState(() {
          _status = ApkStatus.fromJson(r.data);
          _updateError = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _updateError = api.errorDetail(e));
    }
  }

  Future<void> _copyLink(String link) async {
    await Clipboard.setData(ClipboardData(text: link));
    ref.read(chatToastProvider.notifier).show('下载链接已复制，可以直接发给对方');
  }

  /// 手动检查更新（2.4.3 提交三）：接 GitHub Releases 新数据源，
  /// 不受节流、有明确反馈——有新版弹更新 sheet；无新版顶部 toast
  /// 「已是最新版本」；失败 toast 原因简述。
  Future<void> _manualUpdateCheck() async {
    if (_checking) return;
    if (Platform.isIOS) return; // iOS 不检查（平台判断收口）
    setState(() => _checking = true);
    String status;
    try {
      status = await manualCheck(ref, context, _pkgVersion);
    } catch (_) {
      status = 'error';
    }
    if (!mounted) return;
    setState(() => _checking = false);
    if (status == 'up-to-date') {
      ref.read(chatToastProvider.notifier).show('已是最新版本');
    } else if (status == 'error') {
      ref
          .read(chatToastProvider.notifier)
          .show('检查更新失败：请稍后再试（网络原因）');
    }
    // has-update 已弹层，无需 toast
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight;
    return GlassPageScaffold(
      wrapBackground: false,
      backgroundColor: appleCanvasColor(theme),
      title: '设置',
      body: ApplePageBackground(
        child: RefreshIndicator(
          edgeOffset: topInset,
          onRefresh: _checkUpdate,
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              16,
              topInset + 8,
              16,
              Spacing.pageBottom,
            ),
            children: [
              // 页头副题（沿用原全量页逐字；标题在 AppBar）
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 14),
                child: Text(
                  '管理空间、账号和数据。',
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
              AppleGroupedSection(
                title: '外观',
                tier: GlassTier.thin,
                children: [
                  AppleGroupedRow(
                    key: const Key('settings-home-space'),
                    icon: Icons.home_rounded,
                    tone: AppleIconTone.coral,
                    title: '空间信息',
                    subtitle: '空间名称与相恋日期',
                    onTap: () => context.push('/settings/space'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-theme'),
                    icon: Icons.palette_rounded,
                    tone: AppleIconTone.purple,
                    title: '主题与外观',
                    subtitle: '主题色、夜间模式与动效',
                    onTap: () => context.push('/settings/theme'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-cover'),
                    icon: Icons.photo_rounded,
                    tone: AppleIconTone.sky,
                    title: '主页背景',
                    subtitle: '换一张首页封面照片',
                    onTap: () => context.push('/settings/cover'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-chat-bg'),
                    icon: Icons.wallpaper_rounded,
                    tone: AppleIconTone.teal,
                    title: '聊天背景',
                    subtitle: '聊天壁纸与文字对比度',
                    onTap: () => context.push('/settings/chat-wallpaper'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-chat-bubble'),
                    icon: Icons.chat_bubble_rounded,
                    tone: AppleIconTone.pink,
                    title: '聊天气泡',
                    subtitle: '两千多款气泡皮肤随手挑',
                    onTap: () => context.push('/settings/chat-bubble'),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              AppleGroupedSection(
                title: '连接与提醒',
                tier: GlassTier.thin,
                children: [
                  AppleGroupedRow(
                    key: const Key('settings-home-remind'),
                    icon: Icons.notifications_rounded,
                    tone: AppleIconTone.rose,
                    title: '提醒设置',
                    subtitle: '通知渠道与提醒偏好',
                    onTap: () => context.push('/channels'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-links'),
                    icon: Icons.wifi_tethering_rounded,
                    tone: AppleIconTone.blue,
                    title: '线路与连接',
                    subtitle: '链路检测与手动切线路',
                    onTap: () => context.push('/settings/links'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-notify'),
                    icon: Icons.mark_chat_unread_rounded,
                    tone: AppleIconTone.indigo,
                    title: '消息通知',
                    subtitle: 'App 后台收 TA 的消息提醒',
                    onTap: () => context.push('/settings/notify'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-music'),
                    icon: Icons.library_music_rounded,
                    tone: AppleIconTone.rose,
                    title: '在线音乐设置',
                    subtitle: '网易云 / 开源曲库、自建 API、自动下载入库',
                    onTap: () => showMusicSettingsSheet(context),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-auto-ledger'),
                    icon: Icons.auto_awesome_rounded,
                    tone: AppleIconTone.teal,
                    title: '自动记账设置',
                    subtitle: '无障碍屏幕识别、代付识别、默认个人/共同账单',
                    onTap: () => showAutoLedgerSheet(context),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              const PeerVerifyCard(),
              const SizedBox(height: 18),
              AppleGroupedSection(
                title: '数据与账号',
                tier: GlassTier.thin,
                children: [
                  AppleGroupedRow(
                    key: const Key('settings-home-export'),
                    icon: Icons.inventory_2_rounded,
                    tone: AppleIconTone.amber,
                    title: '数据导出',
                    subtitle: '记录打包、Markdown 与日历订阅',
                    onTap: () => context.push('/settings/export'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-backups'),
                    icon: Icons.cloud_done_rounded,
                    tone: AppleIconTone.slate,
                    title: '备份与存储',
                    subtitle: '完整备份与存储占用（管理员）',
                    onTap: () => context.push('/backups'),
                  ),
                  AppleGroupedRow(
                    key: const Key('settings-home-invite'),
                    icon: Icons.favorite_rounded,
                    tone: AppleIconTone.rose,
                    title: '邀请另一半入住',
                    subtitle: '生成专属邀请链接发给 TA',
                    onTap: () => context.push('/settings/invite'),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              _aboutCard(context),
            ],
          ),
        ),
      ),
    );
  }

  // ── 关于（原全量页 _aboutCard 原样搬入；app.js:2593-2612 / :2569） ──
  Widget _aboutCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = _status;
    // 2.4.3 提交三：版本比对改接 GitHub Releases 新数据源（弹层/toast），
    // /api/status 的 apk_version 不再驱动「可更新到」提示；服务端版本展示
    // 与「复制 App 下载链接」原样保留（B3 口径）。
    final link = s == null ? '' : apkDownloadLink(s, AppConfig.builtinMainRoute);
    return AppleGroupedSection(
      title: '关于',
      tier: GlassTier.thin,
      children: [
        Padding(
          padding: const EdgeInsets.all(Spacing.cardPad),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const AppleIconBadge(
                  icon: Icons.favorite_rounded,
                  tone: AppleIconTone.rose,
                  size: 38,
                ),
                title: const Text('恋爱空间'),
                subtitle: Text(
                  _pkgVersion.isEmpty ? '版本加载中…' : '版本 $_pkgVersion',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            if (_updateError != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _updateError!,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.error),
                ),
              ),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                // 2.4.3 提交三：检查更新改接 GitHub Releases 新数据源
                // （手动检查不受节流、有明确反馈；iOS 不显示不检查）。
                // /api/status 的服务端版本展示（ initState 的 _checkUpdate）
                // 原样保留不动，仅不再驱动更新提示。
                if (!Platform.isIOS)
                  GlassButton(
                    key: const Key('settings-check-update'),
                    label: _checking ? '检查中…' : '检查更新',
                    variant: GlassButtonVariant.primary,
                    enableBlur: false,
                    tier: GlassTier.regular,
                    onPressed: _checking ? null : () => _manualUpdateCheck(),
                  ),
                GlassButton(
                  key: const Key('settings-copy-apk'),
                  label: '复制 App 下载链接',
                  variant: GlassButtonVariant.secondary,
                  enableBlur: false,
                  tier: GlassTier.clear,
                  onPressed: link.isEmpty ? null : () => _copyLink(link),
                ),
              ],
            ),
            const SizedBox(height: Spacing.gap),
            Text(
              '网页功能自动更新；原生功能需下载新版 APK，可在检查更新中获取，'
              '也可复制下载链接发给对方在手机浏览器打开。',
              style: Theme.of(context)
                  .textTheme
                  .labelSmall
                  ?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
      ],
    );
  }
}

/// 位置授权和停止共享统一在报备设置处理。
class PeerVerifyCard extends StatelessWidget {
  const PeerVerifyCard({super.key});

  @override
  Widget build(BuildContext context) => AppleGroupedSection(
        title: '定位与陪伴',
        tier: GlassTier.thin,
        children: [
          AppleGroupedRow(
            icon: Icons.my_location_rounded,
            tone: AppleIconTone.emerald,
            title: '报备设置',
            subtitle: '查看共享范围、管理授权与系统权限',
            onTap: () => context.push('/settings/peer-share'),
          ),
        ],
      );
}

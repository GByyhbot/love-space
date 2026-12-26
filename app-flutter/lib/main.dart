/// love_space · Flutter 双平台客户端（方案 v2 · 阶段 1 脚手架）
library;

import 'dart:math' as math;

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:audio_service/audio_service.dart' show AudioService, AudioServiceConfig;
import 'core/audio/song_audio_handler.dart' show SongAudioHandler;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'core/album/album_data.dart' show PhotoItem;
import 'core/theme/glass_theme.dart';
import 'core/theme/glass_tokens.dart';
import 'core/theme/liquid_glass_shader.dart';
import 'core/theme/tokens.dart';
import 'core/ui/apple_ui.dart' show ApplePageBackground;
import 'core/ui/glass_transition.dart' show buildGlassTransitionPage;
import 'core/together/together_data.dart' show TogetherRecord;
import 'features/account/profile_page.dart';
import 'features/settings/appearance_page.dart';
import 'features/settings/backups_page.dart';
import 'features/settings/chat_bubble_page.dart';
import 'features/settings/chat_wallpaper_page.dart';
import 'features/settings/cover_page.dart';
import 'features/settings/export_page.dart';
import 'features/settings/invite_page.dart';
import 'features/settings/links_page.dart';
import 'features/settings/notify_settings_page.dart';
import 'features/settings/settings_home_page.dart';
import 'features/settings/space_info_page.dart';
import 'features/settings/settings_state.dart';
import 'features/album/album_viewer_page.dart';
import 'features/album/album_privacy_gate.dart';
import 'features/album/photo_map_page.dart';
import 'features/auth/auth_state.dart';
import 'features/auth/login_page.dart';
import 'features/home/on_this_day_page.dart';
import 'features/home/yearbook_page.dart';
import 'features/chat/chat_toast.dart' show ChatToastHost, ChatToastTone, chatToastProvider;
import 'features/chat/messages_page.dart';
import 'features/notify/channels_page.dart';
import 'features/notify/notices_page.dart';
import 'features/personal/personal_page.dart';
import 'features/period/period_analysis_page.dart';
import 'features/period/period_page.dart';
import 'features/shell/shell_page.dart';
import 'features/together/anniversary_page.dart';
import 'features/together/calendar_page.dart';
import 'features/together/dashboard_page.dart';
import 'features/together/ledger_page.dart';
import 'features/together/trip_page.dart';
import 'features/together/music_page.dart';
import 'features/together/peer_hub_page.dart';
import 'features/together/peer_preview_page.dart';
import 'features/settings/peer_sensitive_page.dart';
import 'features/together/question_habit_pages.dart';
import 'features/together/quest_page.dart';
import 'features/together/tool_pages.dart';
import 'features/together/weekly_page.dart';
import 'features/watch/watch_browser_page.dart';
import 'features/watch/watch_plugin_manager_page.dart';
import 'features/watch/watch_room_page.dart';
import 'core/audio/audio_init_status.dart' show AudioInitStatus, audioInitStatusProvider;
import 'core/audio/song_playback.dart' show songPlaybackProvider;
import 'core/notify/notify_service.dart'
    show NotifyCoordinator, notifyRouteHandler, notifyNoticeTapHandler;
// 2.8.1：系统通知/冷启动点击与通知中心共用同一套落点判定
import 'core/api/api_client.dart' as api;
import 'core/notify/notify_decision.dart'
    show NoticeTarget, NoticeTargetKind, noticeTargetOf;
import 'features/shell/shell_nav_state.dart'
    show nextShellTabRequest, shellTabRequestProvider;
import 'core/notify/notify_status.dart';
import 'core/peer/peer_state_collector.dart';
import 'features/chat/voice_playback.dart' show voiceInterruptHook;

/// 2.4.5 甲组：通知/前台服务全局初始化先于首帧（Android only；失败不影响主链）。
/// 冷启动点击通知的 launch 详情只有在 initialize 完成后才可恢复。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final images=PaintingBinding.instance.imageCache;
  images.maximumSizeBytes=80*1024*1024;
  // 2.4.14：audio_service 原生架构（旧桥接包已移除——其
  // 「接管全局 platform + 只许单 AudioPlayer」模型与本 App 多 player 不兼容）。
  // 歌曲专用 handler 持全 App 唯一歌曲 player，通知/锁屏广播为单一事实源；
  // 语音家族/选歌试听回归普通 just_audio，互不相干；失败不影响主链。
  // 3.x：默认开启「失败自动重试」（指数退避最多 10 次）。本项目错误提示与
  // 重试策略全在 UI/服务层显式做，provider 层再自动重试会推迟错误呈现、
  // 并放大后端压力 → 这里显式关掉，保持 2.x 语义（返回 null = 不重试）。
  final container = ProviderContainer(retry: (_, _) => null);
  await prepareStartup(
    shader: LiquidGlassShader.init,
    notifications: NotifyCoordinator.platformInit,
    audio: () => _initAudio(container),
  );
  voiceInterruptHook = () => container.read(songPlaybackProvider.notifier).stop();
  // 2.5.9 裁定⑥：static 回调（onTaskData）写 provider 用
  NotifyCoordinator.notifyStatusContainer = container;
  runApp(UncontrolledProviderScope(container: container, child: const LoveApp()));
  WidgetsBinding.instance.addPostFrameCallback((_) {
    void alert(String text) => container.read(chatToastProvider.notifier)
        .show(text, tone: ChatToastTone.error);
    if (container.read(audioInitStatusProvider).error != null) {
      alert('系统播放器启动失败，锁屏播放控制可能不可用');
    }
    unawaited(peerStateCollectionAutoStart(
      dio: () => container.read(api.dioProvider.future),
      onFailure: alert,
    ));
  });
}

/// 三项初始化相互独立。首帧前仍等待通知冷启动信息、音频接线及着色器加载。
Future<void> prepareStartup({
  required Future<void> Function() shader,
  required Future<void> Function() notifications,
  required Future<void> Function() audio,
}) async {
  await Future.wait<void>([
    Future<void>.sync(shader),
    Future<void>.sync(notifications).catchError((Object _) {}),
    Future<void>.sync(audio),
  ]);
}

Future<void> _initAudio(ProviderContainer container) async {
  // 2.4.15：init 成败与错误原文必须落盘可见（设置页「关于」区渲染），
  // 禁止裸 catch 吞错——2.4.14 真机「零媒体会话零报错」即吞错所致。
  try {
    final songHandler = await AudioService.init(
      builder: () => SongAudioHandler(),
      config: AudioServiceConfig(
        androidNotificationChannelId: 'cn.iepose.lovespace.audio',
        androidNotificationChannelName: '音乐播放',
        androidNotificationChannelDescription: '正在播放的歌曲与播放控制',
        androidNotificationOngoing: true,
        // 暂停时保留前台服务（裁定⑥并存口径 + 避免后台重启限制）
        androidStopForegroundOnPause: false,
        androidResumeOnClick: true,  // 点通知回 App
      ),
    );
    // 引擎接线（container 同源）：handler 注入 + 播语音停歌钩子
    container.read(songPlaybackProvider.notifier).attachHandler(songHandler);
    container.read(audioInitStatusProvider.notifier).state =
        const AudioInitStatus(ready: true);
  } catch (e) {
    // ignore: avoid_print
    print('AudioService.init failed: $e');
    container.read(audioInitStatusProvider.notifier).state =
        AudioInitStatus(error: e.toString());
  }
}

/// 二级页统一转场页构建器：开启动效时走玻璃轻缩放滑入（禁用外层 OpacityLayer，
/// 避免 Impeller 破坏页内液态玻璃折射）；关闭动效或系统减弱动效时零动画直切。
Page<void> buildSecondaryRoutePage(
  BuildContext context,
  GoRouterState state,
  Widget child,
) =>
    context.motionOn
        ? buildGlassTransitionPage<void>(key: state.pageKey, child: child)
        : NoTransitionPage<void>(key: state.pageKey, child: child);

GoRoute _secondaryRoute({
  required String path,
  required Widget Function(BuildContext context, GoRouterState state) builder,
}) =>
    GoRoute(
      path: path,
      pageBuilder: (context, state) =>
          buildSecondaryRoutePage(context, state, builder(context, state)),
    );

/// 认证驱动的路由重定向：checking → splash；out → /login；authed → 主框架。
final routerProvider = Provider<GoRouter>((ref) {
  final notifier = ValueNotifier(0);
  var enteringFromSplash = false;
  ref.listen(authProvider, (_, phase) {
    if (phase == AuthPhase.out) {
      unawaited(ref.read(songPlaybackProvider.notifier).stop());
    }
    notifier.value++;
  });
  final router = GoRouter(
    initialLocation: '/home',
    refreshListenable: notifier,
    redirect: (context, state) {
      final phase = ref.read(authProvider);
      final location = state.matchedLocation;
      final onLogin = location == '/login';
      // splash 是 checking 的临时落点：任何非 checking 阶段到达 splash 都必须离开，
      // 否则冷启动恢复成功（authed）会永远卡在转圈页（2026-11-11 真机事故根因）
      final onTransient = onLogin || location == '/splash';
      if (phase == AuthPhase.checking) return onLogin ? null : '/splash';
      if (phase == AuthPhase.out) {
        enteringFromSplash = false;
        return onLogin ? null : '/login';
      }
      if (location != '/home') enteringFromSplash = location == '/splash';
      // 段 C（2.2.7）：非 admin 直达 /backups → 回 /settings。
      // 选「直达也进不去」：不发任何 /api/storage 请求、不崩。保留既有
      // splash/authed 分支逻辑不动（splash 死锁教训），门控只在 authed 后判。
      if (location == '/backups' &&
          ref.read(authProvider.notifier).me?.user.admin != true) {
        return '/settings';
      }
      return onTransient ? '/home' : null;
    },
    routes: [
      GoRoute(path: '/splash', builder: (_, _) => const _SplashPage()),
      GoRoute(path: '/login', builder: (_, _) => const LoginPage()),
      GoRoute(
        path: '/home',
        pageBuilder: (context, state) {
          final reveal = enteringFromSplash && context.motionOn;
          return CustomTransitionPage(
            key: state.pageKey,
            child: const ShellPage(),
            transitionDuration: reveal
                ? const Duration(milliseconds: 700)
                : Duration.zero,
            reverseTransitionDuration: Duration.zero,
            transitionsBuilder: (context, animation, _, child) {
              return _SplashReveal(
                animation: reveal ? animation : kAlwaysCompleteAnimation,
                child: child,
              );
            },
          );
        },
      ),
      // 2.4.3 双卡二级页：首页历史卡/年报卡 context.push 进入；
      // AppBar 自动返回按钮 + 系统手势都能回上一页。
      _secondaryRoute(
          path: '/on-this-day', builder: (_, _) => const OnThisDayPage()),
      _secondaryRoute(path: '/yearbook', builder: (_, _) => const YearbookPage()),
      // 聊天（悄悄话）：二级页，Shell AppBar 私聊图标 push 进入（对齐 Web 顶栏入口）
      _secondaryRoute(path: '/messages', builder: (_, _) => const MessagesPage()),
      _secondaryRoute(path: '/profile', builder: (_, _) => const ProfilePage()),
      // 2.4.0 设置拆分段：全量长设置页退役，/settings 由设置主页接管
      // （分组索引 + 关于页脚）；六张内容独立页挂子路径，一律 push。
      _secondaryRoute(
          path: '/settings', builder: (_, _) => const SettingsHomePage()),
      _secondaryRoute(
          path: '/settings/theme', builder: (_, _) => const AppearancePage()),
      _secondaryRoute(
          path: '/settings/cover', builder: (_, _) => const CoverPage()),
      _secondaryRoute(
          path: '/settings/links', builder: (_, _) => const LinksPage()),
      // 2.4.5 乙组第 3 项：消息通知独立页（权限/服务状态/测试通知/小米放行引导）
      _secondaryRoute(
          path: '/settings/notify',
          builder: (_, _) => const NotifySettingsPage()),
      // 2.8.0 P1 / 真改版式令：落入四页签报备中心「设置」页签（tab 3），兼容旧路由
      _secondaryRoute(
          path: '/settings/peer-share',
          builder: (_, _) => const PeerHubPage(initialTab: 3)),
      _secondaryRoute(
          path: '/settings/export', builder: (_, _) => const ExportPage()),
      _secondaryRoute(
          path: '/settings/invite', builder: (_, _) => const InvitePage()),
      _secondaryRoute(
          path: '/settings/space', builder: (_, _) => const SpaceInfoPage()),
      _secondaryRoute(
          path: '/settings/chat-wallpaper',
          builder: (_, _) => const ChatWallpaperPage()),
      _secondaryRoute(
          path: '/settings/chat-bubble',
          builder: (_, _) => const ChatBubblePage()),
      // 「数据管理与通知渠道」章 段 A：通知渠道 / 通知中心二级页。
      // 一律 context.push（主页在路由栈）；AppBar 自动返回按钮 +
      // 系统返回手势都能回上一页（widget 用例两条独立路径）。
      _secondaryRoute(path: '/channels', builder: (_, _) => const ChannelsPage()),
      _secondaryRoute(path: '/notices', builder: (_, _) => const NoticesPage()),
      // 「数据管理与通知渠道」章 段 C（2.2.7）：完整备份与存储占用
      // （仅 admin；非 admin 直达由上方 redirect 挡回 /settings）。
      // 一律 context.push 语义，AppBar 自动返回 + 系统手势可回。
      _secondaryRoute(path: '/backups', builder: (_, _) => const BackupsPage()),
      // 条目 8 段 8-A（D1）：生理期独立二级页。hub 🌸 宽卡与聊天 ⊕ 面板
      // 两入口都 context.push('/period')；AppBar 自动返回 + 系统手势可回上一页。
      _secondaryRoute(path: '/period', builder: (_, _) => const PeriodPage()),
      // 条目 8 段 C：生理数据分析独立二级页。主页 analysis-entry 卡
      // context.push('/period/analysis')；AppBar 自动返回 + 系统手势可回主页。
      _secondaryRoute(
        path: '/period/analysis',
        builder: (_, _) => const PeriodAnalysisPage(),
      ),
      // 条目 7 段 7-A / 7-B / 7-C：个人角落五个二级页（一律 context.push，
      // 主页在栈；AppBar 自动返回按钮 + 系统手势都能回上一页）
      _secondaryRoute(
        path: '/personal/diary-form',
        builder: (_, state) {
          final extra = (state.extra as Map?) ?? const {};
          return DiaryFormPage(record: extra['record'] as TogetherRecord?);
        },
      ),
      _secondaryRoute(
        path: '/personal/publish',
        builder: (_, state) {
          final extra = (state.extra as Map?) ?? const {};
          return DraftPublishPage(draft: extra['draft']! as TogetherRecord);
        },
      ),
      _secondaryRoute(
        path: '/personal/surprise-form',
        builder: (_, state) {
          final extra = (state.extra as Map?) ?? const {};
          return SurpriseFormPage(record: extra['record'] as TogetherRecord?);
        },
      ),
      // 7-C 个人心愿：创建表单 / 解锁页（push，不是 go/pushReplacement）
      _secondaryRoute(
        path: '/personal/wish-form',
        builder: (_, _) => const PersonalWishFormPage(),
      ),
      _secondaryRoute(
        path: '/personal/wish-unlock',
        builder: (_, state) {
          final extra = (state.extra as Map?) ?? const {};
          return PersonalWishUnlockPage(
            rid: (extra['rid'] ?? '').toString(),
            title: (extra['title'] ?? '').toString(),
          );
        },
      ),
      // 「我们」工具页（条目 6 · 段 A/B）：hub 宫格 push 进入，二级页规范
      _secondaryRoute(
          path: '/together/mood', builder: (_, _) => const MoodPage()),
      _secondaryRoute(
          path: '/together/note', builder: (_, _) => const NotePage()),
      _secondaryRoute(
          path: '/together/wish', builder: (_, _) => const WishPage()),
      _secondaryRoute(
        path: '/together/anniversary',
        builder: (_, _) => const AnniversaryPage(),
      ),
      _secondaryRoute(
        path: '/together/calendar',
        builder: (_, _) => const CalendarPage(),
      ),
      _secondaryRoute(
        path: '/together/question',
        builder: (_, _) => const QuestionPage(),
      ),
      _secondaryRoute(
          path: '/together/habit', builder: (_, _) => const HabitPage()),
      _secondaryRoute(
          path: '/together/quest', builder: (_, _) => const QuestPage()),
      _secondaryRoute(
          path: '/together/trips', builder: (_, _) => const TripPage()),
      _secondaryRoute(
          path: '/together/trips/:id',
          builder: (_, state) => TripPage(id: state.pathParameters['id']!)),
      _secondaryRoute(
          path: '/together/ledger', builder: (_, _) => const LedgerPage()),
      _secondaryRoute(
          path: '/together/music', builder: (_, _) => const MusicPage()),
      _secondaryRoute(path: '/watch', builder: (_, _) => const WatchRoomPage()),
      _secondaryRoute(
          path: '/watch/browse', builder: (_, _) => const WatchBrowserPage()),
      _secondaryRoute(
          path: '/watch/plugins',
          builder: (_, _) => const WatchPluginManagerPage()),
      _secondaryRoute(
        path: '/together/dashboard',
        builder: (_, _) => const DashboardPage(),
      ),
      _secondaryRoute(
          path: '/together/weekly', builder: (_, _) => const WeeklyPage()),
      // 2.8.0 / 真改版式令：一屏四页签报备中心（今日/轨迹/手机/设置），
      // 全部既有路径映射到对应 initialTab，零断链。
      _secondaryRoute(
        path: '/together/peer-report',
        builder: (_, _) => const PeerHubPage(initialTab: 0),
      ),
      _secondaryRoute(
        path: '/together/peer-report/track',
        builder: (_, _) => const PeerHubPage(initialTab: 1),
      ),
      _secondaryRoute(
        path: '/together/peer-report/phone',
        builder: (_, _) => const PeerHubPage(initialTab: 2),
      ),
      // 报备设置页的两个子页：对方视角预览 / 敏感软件多选
      _secondaryRoute(
        path: '/settings/peer-share/preview',
        builder: (_, _) => const PeerPreviewPage(),
      ),
      _secondaryRoute(
        path: '/settings/peer-share/sensitive',
        builder: (_, _) => const PeerSensitivePage(),
      ),
      // 相册查看器（条目 5 · 段 B 甲档）：Hero 共享元素转场 + 跨相册翻页 +
      // InteractiveViewer 缩放 + 下拉跟手关闭 + 计数/caption/预加载 + 下载顶部通知。
      // 二级页一律 context.push：保留主页在路由栈，返回按钮/系统手势回网格。
      // 2.9.2 照片地图（规格 §3.2）：二级页 push，系统返回回相册。
      _secondaryRoute(
        path: '/album/map',
        builder: (_, state) {
          final extra = (state.extra as Map?) ?? const {};
          final album = (extra['album'] as String?) ?? '';
          return AlbumPrivacyGate(
            albumId: album,
            child: PhotoMapPage(
              album: album,
              showTrips: state.uri.queryParameters['trips'] == '1',
            ),
          );
        },
      ),
      GoRoute(
        path: '/album/viewer',
        pageBuilder: (context, state) {
          final extra = (state.extra as Map?) ?? const {};
          final photos =
              (extra['photos'] as List?)?.cast<PhotoItem>() ??
              const <PhotoItem>[];
          final index = (extra['index'] as int?) ?? 0;
          final albumId = (extra['albumId'] as String?) ?? '';
          final viewer = AlbumPrivacyGate(
            albumId: albumId,
            child: AlbumViewerPage(
              photos: photos,
              initialIndex: index,
              albumId: albumId,
              thumbnailRadius: (extra['thumbnailRadius'] as num?)?.toDouble() ?? 14,
            ),
          );
          if (!context.motionOn) {
            return NoTransitionPage(key: state.pageKey, child: viewer);
          }
          return CustomTransitionPage(
            key: state.pageKey,
            child: viewer,
            transitionDuration: kAlbumViewerTransitionDuration,
            reverseTransitionDuration: kAlbumViewerReverseTransitionDuration,
            transitionsBuilder: (_, animation, _, child) => FadeTransition(
              opacity: animation.drive(CurveTween(curve: Curves.easeOutCubic)),
              child: child,
            ),
          );
        },
      ),
    ],
  );
  ref.onDispose(() {
    router.dispose();
    notifier.dispose();
  });
  return router;
});

ThemeData buildAppTheme(
  Color seed,
  Brightness brightness, {
  bool motion = true,
}) {
  final cs = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: brightness,
  );
  final dark = brightness == Brightness.dark;
  final canvasColor = Color.alphaBlend(
    cs.primary.withValues(alpha: dark ? 0.03 : 0.012),
    dark ? cs.surface : cs.surfaceContainerLow,
  );
  final sheetSurface = Color.alphaBlend(
    cs.primary.withValues(alpha: dark ? 0.04 : 0.025),
    dark ? cs.surfaceContainerHigh : Colors.white,
  ).withValues(alpha: dark ? 0.96 : 0.97);
  final sheetBorder = dark
      ? Colors.white.withValues(alpha: GlassStrokeTokens.sheetBorderDarkAlpha)
      : Colors.white.withValues(alpha: GlassStrokeTokens.sheetBorderLightAlpha);
  return ThemeData(
    useMaterial3: true,
    colorScheme: cs,
    scaffoldBackgroundColor: canvasColor,
    textTheme: const TextTheme(
      titleLarge: TextStyle(fontWeight: FontWeight.w700, letterSpacing: -.35),
      titleMedium: TextStyle(fontWeight: FontWeight.w600, letterSpacing: 0),
      titleSmall: TextStyle(fontWeight: FontWeight.w600, letterSpacing: 0),
      bodyLarge: TextStyle(letterSpacing: 0, height: 1.45),
      bodyMedium: TextStyle(letterSpacing: 0, height: 1.45),
      bodySmall: TextStyle(letterSpacing: .1, height: 1.4),
      labelLarge: TextStyle(fontWeight: FontWeight.w600, letterSpacing: 0),
    ),
    tabBarTheme: TabBarThemeData(
      labelColor: cs.primary,
      unselectedLabelColor: cs.onSurfaceVariant,
      labelStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      unselectedLabelStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
      indicatorSize: TabBarIndicatorSize.label,
      dividerColor: cs.outlineVariant.withValues(alpha: .48),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: cs.onSurfaceVariant,
      selectedColor: cs.primary,
      horizontalTitleGap: 12,
      minLeadingWidth: 28,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      backgroundColor: cs.inverseSurface,
      actionTextColor: cs.inversePrimary,
      contentTextStyle: TextStyle(color: cs.onInverseSurface, fontSize: 14),
      elevation: 3,
    ),
    textSelectionTheme: TextSelectionThemeData(
      selectionColor: cs.primary.withValues(alpha: dark ? .36 : .18),
      cursorColor: cs.primary,
      selectionHandleColor: cs.primary,
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      elevation: 0,
      foregroundColor: cs.onSurface,
      systemOverlayStyle: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
        statusBarBrightness: dark ? Brightness.dark : Brightness.light,
      ),
    ),
    extensions: <ThemeExtension<dynamic>>[
      GlassThemeExtension.fromBrightness(
        brightness,
        reduceMotion: !motion,
      ),
    ],
    // 圆角 token 化（段 B G3）：Card 落 12 事实标准（2.1 基线），统一晶透玻璃卡面与清晰白亮边。
    cardTheme: CardThemeData(
      color: (dark ? cs.surfaceContainerHigh : Colors.white)
          .withValues(alpha: dark ? 0.82 : 0.90),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: BorderSide(
          color: Colors.white.withValues(alpha: dark ? 0.24 : 0.32),
          width: GlassStrokeTokens.cardRimWidth,
        ),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(
          Size(AppTouch.minTarget, AppTouch.minTarget),
        ),
        textStyle: const WidgetStatePropertyAll(
          TextStyle(fontWeight: FontWeight.w600),
        ),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.small),
          ),
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return cs.onSurface.withValues(alpha: dark ? 0.18 : 0.14);
          }
          return null;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return cs.onSurface.withValues(alpha: dark ? 0.45 : 0.48);
          }
          return null;
        }),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(
          Size(AppTouch.minTarget, AppTouch.minTarget),
        ),
        textStyle: const WidgetStatePropertyAll(
          TextStyle(fontWeight: FontWeight.w600),
        ),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.small),
          ),
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return dark
                ? cs.surfaceContainerHighest.withValues(alpha: 0.32)
                : cs.surfaceContainerHighest.withValues(alpha: 0.50);
          }
          return dark
              ? Colors.white.withValues(alpha: 0.12)
              : Colors.white.withValues(alpha: 0.26);
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return cs.onSurface.withValues(alpha: dark ? 0.42 : 0.46);
          }
          return cs.onSurface;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return BorderSide(
              color: cs.outline.withValues(alpha: dark ? 0.22 : 0.28),
              width: 1,
            );
          }
          return BorderSide(
            color: dark
                ? Colors.white.withValues(alpha: 0.22)
                : cs.outline.withValues(alpha: 0.52),
            width: 1,
          );
        }),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(
          Size(AppTouch.minTarget, AppTouch.minTarget),
        ),
        textStyle: const WidgetStatePropertyAll(
          TextStyle(fontWeight: FontWeight.w600),
        ),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.small),
          ),
        ),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return cs.onSurface.withValues(alpha: dark ? 0.42 : 0.46);
          }
          return null;
        }),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
        side: WidgetStatePropertyAll(
          BorderSide(color: cs.outlineVariant.withValues(alpha: .68)),
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return null;
          if (states.contains(WidgetState.selected)) return cs.primaryContainer;
          return cs.surface.withValues(alpha: dark ? .36 : .52);
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return null;
          return states.contains(WidgetState.selected)
              ? cs.onPrimaryContainer : cs.onSurfaceVariant;
        }),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: dark
          ? Colors.white.withValues(alpha: 0.14)
          : Colors.white.withValues(alpha: 0.24),
      disabledColor: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      selectedColor: cs.primaryContainer,
      labelStyle: TextStyle(color: cs.onSurface),
      secondaryLabelStyle: TextStyle(color: cs.onPrimaryContainer),
      side: BorderSide(
        color: Colors.white.withValues(alpha: dark ? 0.24 : 0.32),
        width: GlassStrokeTokens.cardRimWidth,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      hintStyle: TextStyle(color: cs.onSurfaceVariant),
      floatingLabelStyle: TextStyle(color: cs.primary, fontWeight: FontWeight.w600),
      filled: true,
      fillColor: dark
          ? cs.surfaceContainerHighest.withValues(alpha: 0.65)
          : Colors.white.withValues(alpha: 0.92),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(
          color: dark
              ? Colors.white.withValues(alpha: 0.18)
              : cs.outlineVariant.withValues(alpha: 0.65),
        ),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(
          color: dark
              ? Colors.white.withValues(alpha: 0.18)
              : cs.outlineVariant.withValues(alpha: 0.65),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: cs.primary, width: 1.5),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      showDragHandle: false,
      backgroundColor: sheetSurface,
      surfaceTintColor: Colors.transparent,
      modalBarrierColor: glassModalBarrier(brightness),
      clipBehavior: Clip.antiAlias,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.xl),
        ),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: sheetSurface,
      surfaceTintColor: Colors.transparent,
      elevation: dark ? 6 : 3,
      titleTextStyle: TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w700,
        color: cs.onSurface,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.large),
        side: BorderSide(color: sheetBorder, width: 0.8),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: sheetSurface,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.black.withValues(alpha: dark ? 0.34 : 0.12),
      elevation: dark ? 6 : 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.large),
        side: BorderSide(color: sheetBorder, width: 0.9),
      ),
    ),
    datePickerTheme: DatePickerThemeData(
      backgroundColor: sheetSurface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.large),
      ),
    ),
    timePickerTheme: TimePickerThemeData(
      backgroundColor: sheetSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.xl),
        side: BorderSide(color: sheetBorder, width: 0.8),
      ),
    ),
    dividerTheme: DividerThemeData(
      thickness: 1,
      space: 1,
      color: cs.outlineVariant.withValues(alpha: 0.45),
    ),
    // 动效开关（space.motion）：关掉时页面转场/水波纹都退化。
    splashFactory: motion ? null : NoSplash.splashFactory,
    pageTransitionsTheme: motion
        ? const PageTransitionsTheme()
        : const PageTransitionsTheme(
            builders: <TargetPlatform, PageTransitionsBuilder>{
              TargetPlatform.android: _NoMotionTransitionsBuilder(),
              TargetPlatform.iOS: _NoMotionTransitionsBuilder(),
            },
          ),
  );
}

class LoveApp extends ConsumerWidget {
  const LoveApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    ref.listen(notifyStatusProvider, (before, current) {
      if (current.error.isNotEmpty && !current.running &&
          before?.error != current.error) {
        ref.read(chatToastProvider.notifier).show(
          '消息通知服务异常，请检查通知权限并重新打开应用',
          tone: ChatToastTone.error,
        );
      }
    });
    // 2.4.5 甲组：通知点击路由（回调由 local_notifications 层调用）
    notifyRouteHandler = (route) => router.push(route);
    // 2.8.1：记录级系统通知点击——payload 只有 record_id + event，
    // 先取记录判 kind，再走与通知中心完全相同的落点判定（两态一致）。
    // 冷启动时首帧可能还没挂载导航器，故取 context 前留一次短暂退避。
    notifyNoticeTapHandler = (recordId, event) async {
      void goTarget(NoticeTarget target) {
        if (target.shellTab != null) {
          ref.read(shellTabRequestProvider.notifier).state =
              nextShellTabRequest(
            tab: target.shellTab!,
            personalSubTab: target.personalSubTab,
          );
          router.go('/home');
          return;
        }
        if (target.route.isNotEmpty) {
          router.push(target.route);
        } else {
          router.push('/notices');
        }
      }

      final first = noticeTargetOf(event, recordId);
      if (first.kind == NoticeTargetKind.route) {
        goTarget(first);
        return;
      }
      if (recordId.isEmpty) {
        router.push('/notices');
        return;
      }
      String? recordKind;
      var gone = false;
      try {
        final dio = await ref.read(api.dioProvider.future);
        final r = await dio.get('/api/records/$recordId');
        if (r.statusCode == 200 && r.data is Map) {
          recordKind = ((r.data as Map)['kind'] ?? '').toString();
        } else if (r.statusCode == 404) {
          gone = true;
        }
      } catch (_) {
        recordKind = null;
      }
      BuildContext? ctx = router.routerDelegate.navigatorKey.currentContext;
      if (ctx == null) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
        ctx = router.routerDelegate.navigatorKey.currentContext;
      }
      if (recordKind == null) {
        if (gone && ctx != null && ctx.mounted) {
          ref
              .read(chatToastProvider.notifier)
              .show('这条记录已不存在', tone: ChatToastTone.warning);
          return;
        }
        goTarget(const NoticeTarget(
            kind: NoticeTargetKind.route, route: '/home', shellTab: 1));
        return;
      }
      final second = noticeTargetOf(event, recordId, recordKind);
      goTarget(second);
    };
    // 🔴 段 D：ThemeData 真的吃到 space.theme / custom_color。
    // spaceAppearanceProvider / appearancePrefsProvider 任一变化都会让
    // MaterialApp 立刻重建（Riverpod 驱动），主题色 + 夜间模式正确叠加。
    final appearance = ref.watch(effectiveAppearanceProvider);
    final lightSeed = themeSeedColor(
      appearance.theme,
      appearance.color,
    );
    final darkSeed = themeSeedColor(
      appearance.theme,
      appearance.color,
      dark: true,
    );
    final themeMode = ref.watch(appThemeModeProvider);
    final fontScale = ref.watch(appFontScaleProvider);
    final motion = appearance.motion;

    return MaterialApp.router(
      title: '恋爱空间',
      theme: buildAppTheme(lightSeed, Brightness.light, motion: motion),
      darkTheme: buildAppTheme(darkSeed, Brightness.dark, motion: motion),
      themeMode: themeMode,
      routerConfig: router,
      // 2.3.7：日期选择器等 Material 组件中文（zh-CN 本地化）。
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('zh', 'CN')],
      locale: const Locale('zh', 'CN'),
      // `applyFontScale() :124-127` 等价：--fs-scale 乘数（1 / 1.08 / 1.16）。
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(fontScale)),
        child: Builder(builder: (ctx) => _buildShell(ctx, child)),
      ),
    );
  }

  /// 全局唯一顶部通知宿主（见原 builder 注释）。
  static Widget _buildShell(BuildContext context, Widget? child) => Stack(
    children: [
      child ?? const SizedBox.shrink(),
      const Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: SafeArea(child: ChatToastHost()),
      ),
    ],
  );
}

/// `motion=false` 时无转场动画（对齐 Web `motion` 关掉轻柔动效）。
class _NoMotionTransitionsBuilder extends PageTransitionsBuilder {
  const _NoMotionTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

class _SplashPage extends StatelessWidget {
  const _SplashPage();

  @override
  Widget build(BuildContext context) {
    return ApplePageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Center(
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 1),
            duration: context.motionOn
                ? const Duration(milliseconds: 600)
                : Duration.zero,
            child: const _SplashMark(),
            builder: (_, value, child) => Transform.scale(
              scale: 1 + 0.09 * math.sin(math.pi * value),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}


class _SplashMark extends StatelessWidget {
  const _SplashMark();

  @override
  Widget build(BuildContext context) => Icon(
    Icons.favorite_rounded,
    size: 58,
    color: Theme.of(context).colorScheme.primary,
    semanticLabel: '恋爱空间',
  );
}

class _SplashReveal extends StatelessWidget {
  const _SplashReveal({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Theme.of(context).scaffoldBackgroundColor,
    child: Stack(
      fit: StackFit.expand,
      children: [
        const Center(child: _SplashMark()),
        ClipPath(clipper: _SplashClipper(animation), child: child),
      ],
    ),
  );
}

class _SplashClipper extends CustomClipper<Path> {
  _SplashClipper(this.animation) : super(reclip: animation);

  final Animation<double> animation;

  @override
  Path getClip(Size size) {
    final corner = (Offset.zero & size).center.distance;
    final radius = 29 + corner * Curves.easeInCubic.transform(animation.value);
    return Path()..addOval(Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: radius,
    ));
  }

  @override
  bool shouldReclip(covariant _SplashClipper oldClipper) =>
      oldClipper.animation != animation;
}

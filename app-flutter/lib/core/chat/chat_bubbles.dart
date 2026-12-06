/// 气泡皮肤数据（段三 · Step 9，纯函数可单测）。
/// 契约（chat.js bubblePicker + app.js chatSkinAttrs 实读）：
/// · GET /api/bubbles → {groups:[{id, count, items:[名]}]}（一次全量名单，
///   客户端分批渲染：BP_PAGE=90，滚动到底续载）；
/// · 图：/api/bubbles/<组>/<名>（整张气泡图，128×112，四角带装饰）；
/// · 落库：chat_bubble='<组>/<名>'、chat_bubble_fg='dark'|'light'、
///   chat_bubble_swap=bool（PUT /api/space 全量覆盖）；
/// · 左右两张图：右侧是同名 -r.png 镜像（skin.replace(/\.png$/,'-r.png')）；
///   swap 时把两张图对调（不生成新素材）；
/// · 九宫格：border-image-slice:42 fill、border-width:16px、repeat:stretch。
library;

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 气泡显示三档：无气泡（纯文字）/ 默认气泡（高对比原生轮廓）/ 自定义皮肤。
/// 服务端 PUT /api/profile 的 bubble_skin 仅接受 '<组>/<名>.png' 或 ''（不部署后端），
/// 因此本地按 userId 持久化「无气泡 / 默认 / 皮肤」偏好，并在无气泡/默认态阻断
/// space.chat_bubble 空间级回退，使「不使用气泡」与「默认气泡」真正生效。
enum ChatBubbleMode { none, native, skin }

String _bubbleModePrefKey(String userId) => 'chat_bubble_mode_$userId';

ChatBubbleMode? parseChatBubbleMode(String? raw) => switch (raw) {
      'none' => ChatBubbleMode.none,
      'native' => ChatBubbleMode.native,
      'skin' => ChatBubbleMode.skin,
      _ => null,
    };

/// 按 userId 缓存的气泡模式覆盖表（键=userId）。
final chatBubbleModeMapProvider =
    StateProvider<Map<String, ChatBubbleMode>>((_) => const {});

/// 从本地持久化读入当前用户的气泡模式覆盖（幂等，读到后写入 provider）。
Future<ChatBubbleMode?> loadChatBubbleMode(
  String userId, {
  void Function(ChatBubbleMode mode)? onLoaded,
}) async {
  if (userId.isEmpty) return null;
  try {
    final prefs = await SharedPreferences.getInstance();
    final mode =
        parseChatBubbleMode(prefs.getString(_bubbleModePrefKey(userId)));
    if (mode != null && onLoaded != null) onLoaded(mode);
    return mode;
  } catch (_) {
    return null;
  }
}

/// 持久化当前用户的气泡模式覆盖。
Future<void> saveChatBubbleMode(String userId, ChatBubbleMode mode) async {
  if (userId.isEmpty) return;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_bubbleModePrefKey(userId), mode.name);
  } catch (_) {
    // 测试环境未注册 SharedPreferences 插件时静默降级为内存 provider。
  }
}

/// 综合本地模式覆盖与服务端皮肤解析出当前「我」的实际气泡档位：
/// - `none`：显式不使用气泡（阻断 space.chat_bubble 回退，纯文字无气泡）
/// - `native`：显式默认气泡（阻断 space.chat_bubble 回退，走高对比默认气泡）
/// - `skin` / 未覆盖：有有效皮肤走皮肤，否则走默认气泡。
ChatBubbleMode resolveMyBubbleMode({
  required ChatBubbleMode? localOverride,
  required ChatSkin resolvedSkin,
}) {
  if (localOverride == ChatBubbleMode.none) return ChatBubbleMode.none;
  if (localOverride == ChatBubbleMode.native) return ChatBubbleMode.native;
  return resolvedSkin.enabled ? ChatBubbleMode.skin : ChatBubbleMode.native;
}

/// 皮肤配置（落库三件套）
class ChatSkin {
  const ChatSkin({this.skin = '', this.fg = 'dark', this.swap = true});
  final String skin; // '<组>/<名>'；''=不用皮肤
  final String fg; // dark / light
  final bool swap;

  bool get enabled => skin.isNotEmpty;

  /// 作者消息渲染图（2.4.6 各发各的）：swap=true 用 -r 镜像图，false 用原图。
  /// 与查看者无关——同一条消息在两台手机上渲染同一张图（验收标准「两台看到
  /// 的一致」）；swap 是作者对「自己的气泡用哪张图」的偏好（yang 拍板按人三键）。
  String get authorMessageUrl =>
      swap ? skin.replaceAll(RegExp(r'\.png$'), '-r.png') : skin;

  ChatSkin copyWith({String? skin, String? fg, bool? swap}) => ChatSkin(
        skin: skin ?? this.skin,
        fg: fg ?? this.fg,
        swap: swap ?? this.swap,
      );

  static ChatSkin fromSpace(Map<String, dynamic> space) => ChatSkin(
        skin: (space['chat_bubble'] ?? '').toString(),
        fg: (space['chat_bubble_fg'] ?? 'dark').toString(),
        swap: space['chat_bubble_swap'] != false,
      );

  /// 2.4.6 气泡各发各的（作者原则，纯函数三态可单测）：
  /// 每条消息的气泡皮肤 = 该消息作者的按人皮肤；作者未设置（skin 空）→
  /// 回退现行空间级选择；空间级也没有 → 默认皮肤。
  /// fg/swap 同样按人优先：作者未设对应键则回退空间级（yang 拍板「按人三键」）。
  /// [skin] 作者 bubbleSkin；[fg] 作者 bubbleFg（''=未设）；[swap] 作者
  /// bubbleSwap（null=未设）；[fallback] 空间级 ChatSkin（fromSpace）。
  static ChatSkin fromAuthor(
      {String skin = '', String fg = '', bool? swap, required ChatSkin fallback}) {
    if (skin.isEmpty) return fallback; // 作者未设 → 空间级回退（可能仍是默认）
    return ChatSkin(
      skin: skin,
      fg: fg.isEmpty ? fallback.fg : fg,
      swap: swap ?? fallback.swap,
    );
  }
}

/// 分批渲染页大小（对齐 Web BP_PAGE=90）
const int bubblePageSize = 90;

/// 滚动到底后的下一批可见数（纯函数，分批加载参数可单测）
int nextBubbleVisible(int total, int shown) {
  if (shown >= total) return shown;
  return (shown + bubblePageSize).clamp(0, total);
}

/// 组 + 单元格
class BubbleGroup {
  const BubbleGroup({required this.id, required this.count, required this.items});
  final String id;
  final int count;
  final List<String> items;

  factory BubbleGroup.fromJson(Map<String, dynamic> j) => BubbleGroup(
        id: (j['id'] ?? '').toString(),
        count: (j['count'] as num?)?.toInt() ?? 0,
        items: ((j['items'] ?? const []) as List).map((e) => e.toString()).toList(),
      );
}

/// GET /api/bubbles（缺组容错跳过，绝不抛异常中断选择器）
Future<List<BubbleGroup>> fetchBubbleGroups(Dio dio) async {
  final r = await dio.get('/api/bubbles');
  final data = (r.data ?? const {}) as Map;
  return ((data['groups'] ?? const []) as List)
      .whereType<Map>()
      .map((g) => BubbleGroup.fromJson(g.cast<String, dynamic>()))
      .toList();
}

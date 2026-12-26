part of 'messages_page.dart';

// ── 行组件 ─────────────────────────────────────────────────────────

/// 撤回态行：「你/对方撤回了一条消息」（对齐 Web chat-recall）
class _RecallLine extends StatelessWidget {
  const _RecallLine({required this.mine, this.immersive = false});
  final bool mine;
  final bool immersive;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Center(
        child: Text('${mine ? '你' : '对方'}撤回了一条消息',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: immersive
                    ? Colors.white60
                    : Theme.of(context).colorScheme.outline)),
      ),
    );
  }
}

/// 引用块（段三：点击跳回原消息+高亮；对齐 Web chat-quote，文本 slice60 由
/// quoteSnippet 保证存储端截断，展示端同样截断）
class _QuoteBlock extends StatelessWidget {
  const _QuoteBlock({
    required this.quote,
    required this.onJump,
    this.skinned = false,
    this.mine = false,
    this.skinFg,
  });
  final (String, String) quote;
  final VoidCallback onJump;
  final bool skinned;
  final bool mine;
  final Color? skinFg;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Web .chat-panel.skin-on .chat-quote（style.css:2538-2540）：
    // 底色跟着气泡走，别再压一层固定黑灰；默认 rgba(0,0,0,.055)，
    // mine 侧 rgba(255,255,255,.16)；color:inherit（=气泡字色）、
    // border-left-color:currentColor、opacity:.9。
    final Color bg;
    final Color border;
    final Color fg;
    if (skinned) {
      bg = mine
          ? Colors.white.withValues(alpha: 0.16)
          : Colors.black.withValues(alpha: 0.055);
      fg = skinFg ?? skinDarkFg;
      border = fg;
    } else {
      bg = theme.colorScheme.surface.withValues(alpha: 0.55);
      fg = theme.colorScheme.outline;
      border = theme.colorScheme.primary;
    }
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onJump,
      child: Opacity(
        opacity: skinned ? 0.9 : 1.0,
        child: Container(
          // 不写死 width:double.infinity——气泡宽度由内容自适应（外层
          // ChatBubbleFrame 的 ConstrainedBox 夹上下限），引用块随正文一起收缩。
          margin: const EdgeInsets.only(bottom: 4),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
            border:
                Border(left: BorderSide(width: 3, color: border)),
          ),
          child: Text('↩ ${quoteSnippet(quote.$2)}',
              maxLines: 2, overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: fg)),
        ),
      ),
    );
  }
}

/// 消息行（段三）：气泡支持皮肤九宫格/长按 1.02 微放大/引用块/位置与歌卡
class _BubbleRow extends ConsumerWidget {
  const _BubbleRow({
    required this.me,
    required this.record,
    required this.mine,
    required this.skin,
    required this.mode,
    required this.immersive,
    required this.darkBackdrop,
    required this.pressed,
    required this.flashTick,
    required this.onLongPress,
    required this.onJump,
    required this.onDoubleTapAt,
  });
  final MeData me;
  final ChatRecord record;
  final bool mine;
  final ChatSkin skin;
  final ChatBubbleMode mode;
  final bool immersive;
  final bool darkBackdrop;
  final bool pressed;
  final int flashTick; // >0 表示本行正在闪烁（值变化触发动画）
  final VoidCallback onLongPress;
  final void Function(String id) onJump; // 引用块跳回原消息+高亮
  final void Function(Offset globalPosition) onDoubleTapAt; // 2.4.10 双击爱心

  // 2.4.10 第 09 项：消息下方爱心回应（我点赞过 → 小心形 + 计数）。
  Widget _withHeartChip(BuildContext context, Widget bubble) {
    final liked = record.likes.isNotEmpty;
    final sent = mine && record.clientId.isNotEmpty;
    if (!liked && !sent) return bubble;
    return Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment:
            mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          bubble,
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (sent) Icon(Icons.done_all_rounded,
                  size: 14, color: Theme.of(context).colorScheme.outline,
                  semanticLabel: '已发送'),
              if (sent && liked) const SizedBox(width: 6),
              if (liked) Icon(Icons.favorite_rounded,
                  size: 12, color: Theme.of(context).colorScheme.primary),
              if (record.likes.length > 1) ...[
                const SizedBox(width: 2),
                Text('${record.likes.length}',
                    style: Theme.of(context)
                        .textTheme
                        .labelSmall
                        ?.copyWith(
                            color: Theme.of(context).colorScheme.primary)),
              ],
            ]),
          ),
        ]);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final visual = chatVisualOf(record);
    final author = mine
        ? me.user
        : (me.byId(record.author) ??
            SpaceUser(id: record.author, name: '?', username: ''));
    final base = ref.watch(chatBaseProvider).value;

    // 贴纸：整条无气泡（对齐 Web chat-sticker），按分侧对齐，支持长按操作菜单
    if (visual.sticker != null) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
          child: Row(
            mainAxisAlignment:
                mine ? MainAxisAlignment.end : MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (mine) ...[
                StickerView(sticker: visual.sticker!),
                const SizedBox(width: 6),
                _ChatAvatar(user: author, size: 34),
              ] else ...[
                _ChatAvatar(user: author, size: 34),
                const SizedBox(width: 6),
                StickerView(sticker: visual.sticker!),
              ],
            ],
          ),
        ),
      );
    }

    // 皮肤九宫格（对齐 Web border-image slice 42 fill / width 16px）：
    // 2.4.6 各发各的：skin 已按作者解析（build 里 mine ? mySkin : peerSkin），
    // 作者消息图 = 作者 swap 决定的 authorMessageUrl（与查看者无关，
    // 两台手机同一条消息渲染同一张图）。
    // 渲染走 SkinBubble 自绘九宫格：Flutter 的 centerSlice 没有 border-image-width
    // 「42px 源角 → 16px 目标角」的缩放语义，角饰会按原像素绘制而比例失调
    //（皮肤真机取证根因）；SkinBubble 内部按 url 走低频缓存 + Cookie 头。
    final useSkin = mode == ChatBubbleMode.skin && skin.enabled && base != null;
    final noBubble = mode == ChatBubbleMode.none;
    final skinName = skin.authorMessageUrl;
    final lightText = skin.fg == 'light';

    final nativeStyle = defaultChatBubbleStyle(
      theme,
      mine: mine,
      immersive: immersive,
      darkBackdrop: darkBackdrop,
      pressed: pressed,
    );
    // 皮肤态字色（Web .skinned 写死 #2B2029 / .skinned.light #fff + 淡投影）；
    // 无气泡态按背景明暗给高对比纯文字；默认态取 nativeStyle.textColor。
    final bodyStyle = useSkin
        ? skinTextStyle(theme.textTheme.bodyMedium, fgLight: lightText)
        : noBubble
            ? noBubbleTextStyle(
                theme,
                immersive: immersive,
                darkBackdrop: darkBackdrop,
              )
            : (theme.textTheme.bodyMedium ?? const TextStyle())
                .copyWith(color: nativeStyle.textColor);
    final skinFg = lightText ? skinLightFg : skinDarkFg;

    // 歌卡 / 位置卡 / 一起看邀请卡：整条卡片渲染
    Widget? card;
    if (visual.watchInvite != null) {
      card = WatchInviteCardView(
        invite: visual.watchInvite!,
        foreground: bodyStyle.color,
      );
    } else if (visual.song != null) {
      card = SongCardView(song: visual.song!);
    } else if (visual.location != null) {
      card = LocationCardView(
        location: visual.location!,
        foreground: bodyStyle.color,
      );
    }

    // 气泡内容（皮肤态 / 默认态共用同一份 child，保证两者宽度口径一致）
    final content = Column(
      crossAxisAlignment:
          mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (visual.quote != null)
          _QuoteBlock(
              quote: visual.quote!,
              onJump: () => onJump(visual.quote!.$1),
              skinned: useSkin,
              mine: mine,
              skinFg: skinFg),
        ?card,
        for (final line in visual.textLines)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1),
            child: Text(line, style: bodyStyle),
          ),
        if (visual.imageMids.isNotEmpty)
          () {
            final viewerImages = <ChatMedia>[
              for (final mid in visual.imageMids)
                record.media.where((m) => m.id == mid).firstOrNull ??
                    ChatMedia(
                      id: mid,
                      name: '',
                      mime: 'image/jpeg',
                      size: 0,
                      status: 'ready',
                      preview: '',
                    ),
            ];
            if (visual.imageMids.length == 1) {
              return Padding(
                padding: const EdgeInsets.only(top: 4),
                child: MediaImageView(
                  mid: visual.imageMids.first,
                  onTap: () => openImageViewer(
                    context,
                    viewerImages,
                    initialIndex: 0,
                  ),
                ),
              );
            }
            return Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (var idx = 0; idx < visual.imageMids.length; idx++)
                    MediaImageView(
                      mid: visual.imageMids[idx],
                      size: 96,
                      onTap: () => openImageViewer(
                        context,
                        viewerImages,
                        initialIndex: idx,
                      ),
                    ),
                ],
              ),
            );
          }(),
        if (visual.videoMids.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Wrap(
                spacing: 4,
                children: [
                  for (final mid in visual.videoMids)
                    VideoCardView(mid: mid, size: 180)
                ]),
          ),
        if (visual.voiceMids.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Wrap(
                spacing: 4,
                children: [
                  for (final mid in visual.voiceMids)
                    VoiceChipView(mid: mid, mine: mine)
                ]),
          ),
      ],
    );

    final bubbleBody = useSkin
        ? SkinBubble(
            url: bubbleSkinUrl(base, skinName),
            fgLight: lightText,
            child: content,
          )
        : noBubble
            ? Padding(
                key: const Key('chat-bubble-none'),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: DefaultTextStyle.merge(
                  style: bodyStyle,
                  child: content,
                ),
              )
            : AnimatedContainer(
                key: const Key('chat-bubble-native'),
                duration: Motion.fast,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: nativeStyle.background,
                  border: Border.all(
                    color: nativeStyle.borderColor,
                    width: 1,
                  ),
                  boxShadow: nativeStyle.shadows,
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(AppRadius.lg),
                    topRight: const Radius.circular(AppRadius.lg),
                    bottomLeft: Radius.circular(mine ? 16 : 4),
                    bottomRight: Radius.circular(mine ? 4 : 16),
                  ),
                ),
                child: DefaultTextStyle.merge(
                  style: bodyStyle,
                  child: content,
                ),
              );

    final bubble = _FlashWrapper(
      flashTick: flashTick,
      child: AnimatedScale(
        scale: pressed ? 1.02 : 1.0,
        duration: Motion.fast,
        // 宽度随聊天内容自适应：Column 在 loose 约束下自身宽度 = 最大子宽，
        // 由 ConstrainedBox 夹到 Web .chat-bubble 的 44px 下限与
        // .chat-line 85%/92% 上限（短消息窄、长文本宽至上限）。
        // 皮肤图由 SkinBubble 的 CustomPaint 跟着这个最终矩形铺开——旧
        // centerSlice 把 42px 源角按原像素画，角饰吃掉大半气泡、正文挤成
        // 窄缝，才是「气泡不随内容扩展」的视觉根因。
        // 不用 IntrinsicWidth：它给子树无界宽，歌卡/位置卡内的 Expanded 会炸。
        child: mine
            ? RepaintBoundary(
                key: _MessagesPageState._recallCaptureKey,
                child: ChatBubbleFrame(child: bubbleBody),
              )
            : ChatBubbleFrame(child: bubbleBody),
      ),
    );
    final avatar = _ChatAvatar(user: author, size: 34);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: GestureDetector(
        onLongPress: onLongPress,
        // 2.4.10 第 09 项：双击爱心回应（与长按菜单共存，无 onTap 无延迟代价）
        onDoubleTapDown: (d) => onDoubleTapAt(d.globalPosition),
        onDoubleTap: () {},
        behavior: HitTestBehavior.opaque, // 整行热区，防内层透明区域吞长按
        child: Row(
          mainAxisAlignment:
              mine ? MainAxisAlignment.end : MainAxisAlignment.start,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: mine
              ? [
                  Flexible(child: _withHeartChip(context, bubble)),
                  const SizedBox(width: 6),
                  avatar
                ]
              : [
                  avatar,
                  const SizedBox(width: 6),
                  Flexible(child: _withHeartChip(context, bubble))
                ],
        ),
      ),
    );
  }
}

/// 高亮闪烁包装（对齐 Web @keyframes chatFlash：1.4s，20%/60% 处最亮）
class _FlashWrapper extends StatefulWidget {
  const _FlashWrapper({required this.flashTick, required this.child});
  final int flashTick;
  final Widget child;

  @override
  State<_FlashWrapper> createState() => _FlashWrapperState();
}

class _FlashWrapperState extends State<_FlashWrapper>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1400));
  late final Animation<double> _a = TweenSequence<double>([
    TweenSequenceItem(
        tween: Tween<double>(begin: 0, end: 1)
            .chain(CurveTween(curve: const Interval(0, 0.2, curve: Curves.easeOut))),
        weight: 20),
    TweenSequenceItem(tween: ConstantTween(1.0), weight: 40),
    TweenSequenceItem(
        tween: Tween<double>(begin: 1, end: 0)
            .chain(CurveTween(curve: const Interval(0.6, 1, curve: Curves.easeIn))),
        weight: 40),
  ]).animate(_c);

  @override
  void didUpdateWidget(_FlashWrapper old) {
    super.didUpdateWidget(old);
    if (widget.flashTick > 0 && widget.flashTick != old.flashTick) {
      _c.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 高亮底色用 DecoratedBox（不能 Container 负 margin 外扩：margin 非负断言
    // 会炸掉整行构建——段三复验缺陷 3 根因）
    return AnimatedBuilder(
      animation: _a,
      builder: (context, child) {
        final t = _c.isAnimating ? _a.value : 0.0;
        return DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.lg),
            color: t > 0
                ? theme.colorScheme.primaryContainer.withValues(alpha: 0.9 * t)
                : null,
          ),
          child: child,
        );
      },
      child: widget.child,
    );
  }
}

/// 待发行：与正式气泡共用同一套皮肤渲染（第一帧即自定义皮肤，不闪原生底），
/// 上传中=进度百分比；发送中=时钟图标；失败=标红「未发出」+「点击重试」。
class _PendingBubbleRow extends ConsumerWidget {
  const _PendingBubbleRow({
    super.key,
    required this.me,
    required this.row,
    required this.skin,
    required this.mode,
    required this.immersive,
    required this.darkBackdrop,
    required this.onRetry,
  });
  final MeData me;
  final ChatPendingRow row;
  final ChatSkin skin;
  final ChatBubbleMode mode;
  final bool immersive;
  final bool darkBackdrop;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final base = ref.watch(chatBaseProvider).value;
    final useSkin = mode == ChatBubbleMode.skin && skin.enabled && base != null;
    final noBubble = mode == ChatBubbleMode.none;
    final lightText = skin.fg == 'light';
    final summaryLines = <String>[
      if (row.content.isNotEmpty) row.content,
      if (row.mediaFiles.isNotEmpty) '[附件] ${row.mediaFiles.length} 个',
    ];
    final nativeStyle = defaultChatBubbleStyle(
      theme,
      mine: true,
      immersive: immersive,
      darkBackdrop: darkBackdrop,
      failed: row.failed,
    );
    final textStyle = useSkin
        ? skinTextStyle(theme.textTheme.bodyMedium, fgLight: lightText)
        : noBubble
            ? noBubbleTextStyle(
                theme,
                immersive: immersive,
                darkBackdrop: darkBackdrop,
              )
            : (theme.textTheme.bodyMedium ?? const TextStyle())
                .copyWith(color: nativeStyle.textColor);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final line in summaryLines)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1),
            child: Text(line, style: textStyle),
          ),
      ],
    );
    final bubbleBody = useSkin
        ? SkinBubble(
            url: bubbleSkinUrl(base, skin.authorMessageUrl),
            fgLight: lightText,
            child: content,
          )
        : noBubble
            ? Padding(
                key: const Key('chat-bubble-none'),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: content,
              )
            : Container(
                key: const Key('chat-bubble-native'),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: nativeStyle.background,
                  border: Border.all(
                    color: nativeStyle.borderColor,
                    width: 1,
                  ),
                  boxShadow: nativeStyle.shadows,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(AppRadius.lg),
                    topRight: Radius.circular(AppRadius.lg),
                    bottomLeft: Radius.circular(AppRadius.lg),
                    bottomRight: Radius.circular(4),
                  ),
                ),
                child: content,
              );
    final Widget status;
    if (row.failed) {
      status = Row(mainAxisSize: MainAxisSize.min, children: [
        Text('未发出',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.error)),
        const SizedBox(width: 6),
        Icon(Icons.error_outline_rounded, size: 14, color: theme.colorScheme.error),
        const SizedBox(width: 4),
        GestureDetector(
          onTap: onRetry,
          child: Text('点击重试',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.primary)),
        ),
      ]);
    } else if (row.isUploading) {
      status = Text('上传中 ${(row.progress * 100).clamp(0, 100).round()}%',
          style: theme.textTheme.bodySmall
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant));
    } else {
      status = Icon(Icons.schedule_rounded,
          size: 14, color: theme.colorScheme.outline, semanticLabel: '发送中');
    }
    final item = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                ChatBubbleFrame(child: bubbleBody),
                const SizedBox(height: 2),
                status,
              ],
            ),
          ),
          const SizedBox(width: 6),
          _ChatAvatar(user: me.user, size: 34),
        ],
      ),
    );
    if (!context.motionOn) return item;
    return TweenAnimationBuilder<double>(
      duration: const Duration(milliseconds: 250),
      tween: Tween(begin: 0, end: 1),
      child: item,
      builder: (_, value, child) => Transform.translate(
        offset: Offset(0, 20 * (1 - Curves.easeOutBack.transform(value))),
        child: Opacity(opacity: value, child: child),
      ),
    );
  }
}

class _ChatAvatar extends ConsumerStatefulWidget {
  const _ChatAvatar({required this.user, this.size = 34});
  final SpaceUser user;
  final double size;

  @override
  ConsumerState<_ChatAvatar> createState() => _ChatAvatarState();
}

class _ChatAvatarState extends ConsumerState<_ChatAvatar> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final size = widget.size;
    final id = widget.user.avatar;
    // 低频缓存（item 5）：头像走 LowFreqCacheManager 落盘 + 槽位删旧留新
    if (id.isNotEmpty && ref.watch(chatBaseProvider).value != null) {
      final base = ref.watch(chatBaseProvider).value!;
      final url = mediaUrl(base, id);
      final headers = ref.watch(mediaCookieHeadersProvider).value;
      // ignore: discarded_futures
      LowFreqCache.retainLatest('avatar:${widget.user.id}', url, headers: headers);
      return ClipOval(
        child: CachedNetworkImage(
          imageUrl: url,
          httpHeaders: headers,
          cacheManager: LowFreqCacheManager.instance,
          width: size,
          height: size,
          memCacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
              .round()
              .clamp(64, 256),
          fit: BoxFit.cover,
          placeholder: (_, _) => _fallback(theme, size),
          errorWidget: (_, _, _) => _fallback(theme, size),
        ),
      );
    }
    return _fallback(theme, size);
  }

  Widget _fallback(ThemeData theme, double size) => CircleAvatar(
        radius: size / 2,
        backgroundColor: theme.colorScheme.primaryContainer,
        child: Text(
          widget.user.name.isEmpty ? '?' : widget.user.name.characters.first,
          style: TextStyle(
              fontSize: size * 0.38,
              color: theme.colorScheme.onPrimaryContainer),
        ),
      );
}

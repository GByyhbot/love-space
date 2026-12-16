/// 聊天气泡设置页（2.4.0 设置拆分段）：气泡皮肤功能本体进设置内独立页，
/// 与聊天页右上角「聊天气泡」面板共用同一 [BubbleSkinSheet] 组件与同一
/// 数据源（GET /api/bubbles + PUT /api/space 的 chat_bubble* 三键）——
/// 任一处修改另一处即时一致，禁止复制第二套实现。保存反馈走顶部 toast，
/// 失败保留页面内容。
library;

import '../shell/glass_page_scaffold.dart';
import 'package:flutter/material.dart';

import '../chat/bubble_skin_sheet.dart';

class ChatBubblePage extends StatelessWidget {
  const ChatBubblePage({super.key});

  @override
  Widget build(BuildContext context) {
    return const GlassPageScaffold(
      title: '聊天气泡',
      body: SafeArea(
        bottom: false,
        // BubbleSkinSheet(embedded) 内部是 Column+Expanded（网格撑满），
        // 底部安全区交由内嵌 GlassActionBar 统一消费，避免悬空露缝。
        child: BubbleSkinSheet(embedded: true),
      ),
    );
  }
}

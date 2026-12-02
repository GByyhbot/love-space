import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/media/photo_loc_permission.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;

/// 2.9.3：原图入口的权限确认流程（供 photo_upload_sheet / composer_sheet 共用）。
///
/// 顺序照修复令：**先给一句人话说明 → 再申请一次 → 无论结果都放行**。
/// · 已授：直接返回 true，不打扰；
/// · 未授且本进程没问过：弹顶层通知说明，然后申请；
/// · 本次已问过 / 用户拒绝：返回 false，但调用方仍照常打开选图（只是这次可能没定位）。
///
/// 返回值只用于日志/提示，不用于阻断。
Future<bool> ensurePhotoLocationPermission(WidgetRef ref, BuildContext context) async {
  if (!await PhotoLocPermissionGate.shouldAsk()) {
    final st = await PhotoLocPermissionGate.status();
    return PhotoLocPermissionGate.decide(st) == PhotoLocPermAction.proceed;
  }
  PhotoLocPermissionGate.markAsked();
  if (context.mounted) {
    ref.read(chatToastProvider.notifier).show(
          '允许读取照片位置，才能把拍摄地点一起存进相册地图',
          tone: ChatToastTone.info,
        );
    // 让这句说明先被看见，再弹系统权限框（不阻断流程，只是等一拍）
    await Future<void>.delayed(const Duration(milliseconds: 900));
  }
  final result = await PhotoLocPermissionGate.request();
  if (result == 'partial' && context.mounted) {
    ref.read(chatToastProvider.notifier).show(
          '已选「仅部分照片」：所选照片可正常读取位置，如需更换可到系统设置调整',
          tone: ChatToastTone.info,
        );
  }
  return result == 'granted' || result == 'partial';
}

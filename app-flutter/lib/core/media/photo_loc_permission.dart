import 'dart:io';

import 'package:flutter/services.dart';

/// 2.9.3 原图入口定位权限网关（修复令 2026-12-02）。
///
/// 定界：应用未持 `ACCESS_MEDIA_LOCATION` 时，安卓经系统选图通道（SAF / 相册
/// Provider）交付的媒体会被抹除 EXIF 定位——实测交付件 GPS 已是 0/0 空占位。
/// 所以「原图（保留位置）」入口必须在调起选择器**之前**确认该权限。
///
/// 设计要点（与令一致）：
/// · 拒绝不阻断：无论最终授还是拒，都照常打开选图（只是这次可能没定位）；
/// · 不反复弹：本次进程只主动申请一次，之后直接按当前状态走；
/// · 网关判定抽成纯函数 [decidePhotoLocPermission]，便于单测（不依赖通道）。
class PhotoLocPermissionGate {
  PhotoLocPermissionGate._();

  static const channelName = 'cn.iepose.lovespace/photo_loc_perm';
  static const MethodChannel _channel = MethodChannel(channelName);

  /// 本次进程内是否已经主动申请过（防止反复弹系统框）。
  static bool _askedThisSession = false;

  /// 纯逻辑：状态串 → 动作。`granted` 直接放行，其余都要走一次申请。
  static PhotoLocPermAction decide(String status) {
    return status == 'granted'
        ? PhotoLocPermAction.proceed
        : PhotoLocPermAction.ask;
  }

  /// 读当前状态（通道失败一律按未授处理，不抛）。
  static Future<String> status() async {
    if (!Platform.isAndroid) return 'granted';
    try {
      final v = await _channel.invokeMethod<String>('status');
      return v ?? 'denied';
    } catch (_) {
      return 'denied';
    }
  }

  /// 申请一次（失败/拒绝都返回 denied，不抛）。
  static Future<String> request() async {
    if (!Platform.isAndroid) return 'granted';
    try {
      final v = await _channel.invokeMethod<String>('request');
      return v ?? 'denied';
    } catch (_) {
      return 'denied';
    }
  }

  /// 需要申请时返回 true（供调用方先弹说明文案）；已授或本次已问过返回 false。
  static Future<bool> shouldAsk() async {
    if (!Platform.isAndroid) return false;
    if (_askedThisSession) return false;
    final st = await status();
    return decide(st) == PhotoLocPermAction.ask;
  }

  /// 标记「本次已问过」，避免同一进程反复申请。
  static void markAsked() => _askedThisSession = true;

  /// 测试用：重置会话标记。
  static void resetForTest() => _askedThisSession = false;
}

enum PhotoLocPermAction { proceed, ask }

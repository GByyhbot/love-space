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

  /// 纯逻辑：状态串 → 动作。`granted` 与 Android 14+ `partial`（已选部分照片）直接放行，其余走一次申请。
  static PhotoLocPermAction decide(String status) {
    return (status == 'granted' || status == 'partial')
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

  /// 2.9.4：按选中条目的 URI / 本地副本指纹从系统 MediaStore 解析原图 WGS-84 坐标。
  ///
  /// 任何异常、非 Android 平台、权限未授或无有效坐标均静默返回 null，绝不阻断上传。
  static Future<({double lat, double lng})?> resolveGps({
    String? uri,
    required String path,
    required String name,
    required int size,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel.invokeMethod<Map<Object?, Object?>>(
        'resolveGps',
        {
          'uri': uri,
          'path': path,
          'name': name,
          'size': size,
        },
      );
      if (res == null) return null;
      final lat = (res['lat'] as num?)?.toDouble();
      final lng = (res['lng'] as num?)?.toDouble();
      if (lat == null || lng == null || lat.isNaN || lng.isNaN || lat.isInfinite || lng.isInfinite) {
        return null;
      }
      if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) return null;
      if (lat.abs() < 1e-6 && lng.abs() < 1e-6) return null;
      return (lat: lat, lng: lng);
    } catch (_) {
      return null;
    }
  }

  /// 测试用：重置会话标记。
  static void resetForTest() => _askedThisSession = false;
}

enum PhotoLocPermAction { proceed, ask }

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart' show DioException;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/ui/apple_ui.dart';
import '../settings/settings_widgets.dart' show filledFieldDecoration;

class MusicLoginSheet extends ConsumerStatefulWidget {
  const MusicLoginSheet({super.key, required this.platform, required this.sms});
  final String platform;
  final bool sms;

  @override
  ConsumerState<MusicLoginSheet> createState() => _MusicLoginSheetState();
}

class _MusicLoginSheetState extends ConsumerState<MusicLoginSheet> {
  final phone = TextEditingController();
  final code = TextEditingController();
  final userId = TextEditingController();
  Timer? timer;
  String ticket = '', hint = '';
  Uint8List? qrBytes;
  bool busy = false;
  int remaining = 0;
  int _pollErrors = 0;

  Uint8List? _decodeQr(String raw) {
    final cleaned = raw.contains(',') ? raw.split(',').last : raw;
    if (cleaned.trim().isEmpty) return null;
    try {
      return base64Decode(cleaned.trim());
    } catch (_) {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    if (!widget.sms) Future.microtask(() => submit('qr'));
  }

  @override
  void dispose() {
    timer?.cancel();
    phone.dispose();
    code.dispose();
    userId.dispose();
    super.dispose();
  }

  Future<void> submit(String action) async {
    if (busy || !mounted) return;
    if (action == 'qr') {
      timer?.cancel();
      qrBytes = null;
      _pollErrors = 0;
      hint = '正在获取二维码…';
    }
    setState(() => busy = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      if (!mounted) return;
      final data = api.readPayload<Map>(
        await dio.post(
          '/api/music/login',
          data: {
            'platform': widget.platform,
            'action': action,
            if (action == 'sms') 'phone': phone.text.trim(),
            if (action == 'poll' || action == 'verify') 'ticket': ticket,
            if (action == 'verify') ...{
              'code': code.text.trim(),
              'userid': userId.text.trim(),
            },
          },
        ),
      );
      if (!mounted) return;
      final status = (data['status'] ?? '').toString();
      if (status == 'success') {
        Navigator.of(context).pop(true);
        return;
      }
      if (action == 'sms') {
        ticket = (data['ticket'] ?? '').toString();
        code.clear();
        hint = '验证码已发送，3 分钟内有效。';
        remaining = 60;
        timer?.cancel();
        timer = Timer.periodic(const Duration(seconds: 1), (t) {
          if (mounted) setState(() => remaining--);
          if (!mounted || remaining <= 0) t.cancel();
        });
      } else if (!widget.sms) {
        _pollErrors = 0;
        if (action == 'qr') {
          ticket = (data['ticket'] ?? '').toString();
          qrBytes = _decodeQr((data['image'] ?? '').toString());
          if (qrBytes == null) {
            hint = '二维码格式异常，请点击刷新重试';
            return;
          }
        }
        if (status == 'expired' || status == 'failed') {
          timer?.cancel();
          hint = status == 'expired' ? '二维码已过期，请点击下方刷新' : '登录已取消或失败，请刷新重试';
          return;
        }
        final nick = (data['nickname'] ?? '').toString().trim();
        hint = status == 'scanned'
            ? (nick.isNotEmpty ? '已扫码（$nick），请在网易云 App 确认' : '已扫码，请在官方客户端确认')
            : '请使用官方音乐客户端扫码';
        timer?.cancel();
        timer = Timer(const Duration(seconds: 3), () => submit('poll'));
      }
    } catch (e) {
      if (!mounted) return;
      final statusCode = e is DioException ? (e.response?.statusCode ?? 0) : 0;
      if (action == 'poll' && statusCode != 410 && qrBytes != null && _pollErrors < 3) {
        _pollErrors++;
        hint = '网络波动，正在继续检查扫码状态…';
        timer?.cancel();
        timer = Timer(const Duration(seconds: 3), () => submit('poll'));
      } else {
        timer?.cancel();
        hint = api.errorDetail(e);
        if (!widget.sms && action == 'qr') qrBytes = null;
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final kugou = widget.platform == 'kugou';
    final name = kugou ? '酷狗' : '网易云';
    return AppleSheetContainer(
      title: '$name · ${widget.sms ? "短信登录" : "扫码登录"}',
      subtitle: widget.sms && !kugou
          ? '登录后两人共享网易云会员播放权限。若遇网易云风控拦截，建议改用「扫码登录」。'
          : '登录后两人共享该音乐账号的播放权限，请确认后继续。',
      onClose: () => Navigator.pop(context),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.sms) ...[
              TextField(
                controller: phone,
                keyboardType: TextInputType.phone,
                enabled: !busy,
                onChanged: (_) => setState(() {
                  timer?.cancel();
                  remaining = 0;
                  ticket = '';
                  hint = '';
                }),
                decoration: filledFieldDecoration(hint: '中国大陆手机号'),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: code,
                      keyboardType: TextInputType.number,
                      autofillHints: const [AutofillHints.oneTimeCode],
                      decoration: filledFieldDecoration(hint: '短信验证码'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: busy || remaining > 0
                        ? null
                        : () => submit('sms'),
                    child: Text(remaining > 0 ? '$remaining 秒' : '获取验证码'),
                  ),
                ],
              ),
              if (kugou) ...[
                const SizedBox(height: 10),
                TextField(
                  controller: userId,
                  keyboardType: TextInputType.number,
                  decoration: filledFieldDecoration(hint: '酷狗用户 ID（多账号时填写）'),
                ),
              ],
            ] else if (qrBytes != null)
              Image.memory(
                qrBytes!,
                width: 200,
                height: 200,
                filterQuality: FilterQuality.none,
              )
            else if (busy)
              const CircularProgressIndicator(),
            Padding(padding: const EdgeInsets.all(12), child: Text(hint)),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: busy || (widget.sms && ticket.isEmpty)
                    ? null
                    : () => submit(widget.sms ? 'verify' : 'qr'),
                child: Text(widget.sms ? '验证并登录' : '刷新二维码'),
              ),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}

/// 加密相册密码设置、解锁与生物识别管理弹层。
///
/// · 全部录入表单复用共享 showFormSheet（遵循通则 A），不使用毛玻璃滤镜；
/// · 支持两套独立作用域：共享加密相册（双人共用密码）与个人私密相册（仅本人可见、独立密码）；
/// · 本机支持系统指纹/人脸时，优先弹系统 BiometricPrompt，随时可切回相册密码。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/album/album_data.dart';
import '../../core/album/album_lock_service.dart';
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart' show AppleSheetContainer;
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart'
    show filledFieldDecoration, showFormSheet;

/// 确保指定加密作用域已通过验证（若未设密码先引导设密；已开指纹/人脸则先唤起系统识别）。
/// [forceVerify] 为 true 时忽略当前会话已解锁态，强制重新验证（用于取消加密/敏感变更）。
Future<bool> ensureAlbumLockUnlocked(
  BuildContext context,
  WidgetRef ref, {
  required AlbumLockMode scope,
  String? albumTitle,
  bool forceVerify = false,
}) async {
  if (!scope.isLocked) return true;
  final ctrl = ref.read(albumLockProvider.notifier);
  if (!ref.read(albumLockProvider).loaded) {
    await ctrl.refreshStatus();
  }
  if (!context.mounted) return false;
  var st = ref.read(albumLockProvider);

  if (!forceVerify && st.isUnlocked(scope)) return true;

  if (!st.isConfigured(scope)) {
    return showSetAlbumLockPasswordSheet(
      context,
      ref,
      scope: scope,
      isChange: false,
    );
  }

  // 本机已开启系统生物识别 → 先直接唤起系统指纹/人脸
  if (st.isBiometricEnabled(scope)) {
    final bio = await ctrl.authenticateBiometric(scope, albumTitle: albumTitle);
    if (!context.mounted) return false;
    if (bio.ok) return true;
    if (bio.canceled) return false;
    if (!bio.wantsPassword && bio.message.isNotEmpty) {
      ref
          .read(chatToastProvider.notifier)
          .show(bio.message, tone: ChatToastTone.warning);
    }
  }

  if (!context.mounted) return false;
  return showUnlockAlbumSheet(
    context,
    ref,
    scope: scope,
    albumTitle: albumTitle,
  );
}

/// 密码解锁弹层（内含系统指纹/人脸快捷按钮）。
Future<bool> showUnlockAlbumSheet(
  BuildContext context,
  WidgetRef ref, {
  required AlbumLockMode scope,
  String? albumTitle,
}) async {
  final pwdCtrl = TextEditingController();
  final formKey = GlobalKey<FormState>();
  var obscure = true;
  var unlockedByBio = false;
  String? errorText;

  final st = ref.read(albumLockProvider);
  final avail = st.availability;
  final title = albumTitle != null && albumTitle.isNotEmpty
      ? '解锁「$albumTitle」'
      : '解锁${scope.scopeTitle}';

  final submitted = await showFormSheet(
    context,
    title: title,
    saveLabel: '解锁',
    cancelLabel: '取消',
    disposables: [pwdCtrl],
    builder: (ctx) => StatefulBuilder(
      builder: (sctx, setLocal) {
        final theme = Theme.of(sctx);
        final cs = theme.colorScheme;
        return Form(
          key: formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                scope == AlbumLockMode.personal
                    ? '请输入个人私密相册密码（仅自己可见）'
                    : '请输入共享加密相册密码（双人同步）',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: Spacing.md),
              TextFormField(
                key: const Key('album-lock-unlock-input'),
                controller: pwdCtrl,
                autofocus: true,
                obscureText: obscure,
                maxLength: 32,
                decoration: filledFieldDecoration(
                  hint: '输入 4–32 位加密密码',
                  counterText: '',
                  suffixIcon: IconButton(
                    tooltip: obscure ? '显示密码' : '隐藏密码',
                    icon: Icon(
                      obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 20,
                    ),
                    onPressed: () => setLocal(() => obscure = !obscure),
                  ),
                ).copyWith(errorText: errorText),
                validator: (v) {
                  final s = v ?? '';
                  if (s.length < 4) return '请输入至少 4 位密码';
                  return null;
                },
              ),
              if (st.isBiometricEnabled(scope)) ...[
                const SizedBox(height: Spacing.sm),
                OutlinedButton.icon(
                  key: const Key('album-lock-bio-btn'),
                  onPressed: () async {
                    final res = await ref
                        .read(albumLockProvider.notifier)
                        .authenticateBiometric(scope, albumTitle: albumTitle);
                    if (!sctx.mounted) return;
                    if (res.ok) {
                      unlockedByBio = true;
                      Navigator.of(sctx).pop(true);
                    } else if (!res.canceled &&
                        !res.wantsPassword &&
                        res.message.isNotEmpty) {
                      setLocal(() => errorText = res.message);
                    }
                  },
                  icon: Icon(
                    avail.hasFace && !avail.hasFingerprint
                        ? Icons.face_rounded
                        : Icons.fingerprint_rounded,
                    size: 18,
                  ),
                  label: Text('使用系统${avail.label}解锁'),
                ),
              ],
            ],
          ),
        );
      },
    ),
    onSave: (closeOk, _) {},
    asyncSave: () async {
      if (!(formKey.currentState?.validate() ?? false)) return false;
      final err = await ref
          .read(albumLockProvider.notifier)
          .verifyPassword(scope, pwdCtrl.text);
      if (!context.mounted) return false;
      if (err != null) {
        ref
            .read(chatToastProvider.notifier)
            .show(err, tone: ChatToastTone.error);
        return false;
      }
      return true;
    },
  );
  return submitted == true || unlockedByBio;
}

/// 首次设置或修改加密相册密码弹层。
Future<bool> showSetAlbumLockPasswordSheet(
  BuildContext context,
  WidgetRef ref, {
  required AlbumLockMode scope,
  required bool isChange,
}) async {
  final oldCtrl = TextEditingController();
  final pwdCtrl = TextEditingController();
  final confirmCtrl = TextEditingController();
  final formKey = GlobalKey<FormState>();
  final st = ref.read(albumLockProvider);
  final avail = st.availability;
  var enableBio = isChange && st.isBiometricEnabled(scope);
  var obscure = true;

  final submitted = await showFormSheet(
    context,
    title: isChange ? '修改${scope.scopeTitle}密码' : '设置${scope.scopeTitle}密码',
    saveLabel: '保存密码',
    cancelLabel: '取消',
    disposables: [oldCtrl, pwdCtrl, confirmCtrl],
    builder: (ctx) => StatefulBuilder(
      builder: (sctx, setLocal) {
        final theme = Theme.of(sctx);
        final cs = theme.colorScheme;
        return Form(
          key: formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                scope == AlbumLockMode.personal
                    ? '仅用于你自己的个人私密相册，伴侣不可见该相册与照片。'
                    : '所有共享加密相册共用这套密码，并同步到伴侣端。',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: Spacing.md),
              if (isChange) ...[
                Text('当前密码', style: theme.textTheme.labelSmall),
                const SizedBox(height: 6),
                TextFormField(
                  key: const Key('album-lock-old-pwd'),
                  controller: oldCtrl,
                  obscureText: obscure,
                  maxLength: 32,
                  decoration: filledFieldDecoration(
                    hint: '输入当前密码',
                    counterText: '',
                  ),
                  validator: (v) =>
                      (v ?? '').length < 4 ? '请输入当前密码' : null,
                ),
                const SizedBox(height: Spacing.md),
              ],
              Text(isChange ? '新密码（4–32 位）' : '设置密码（4–32 位）',
                  style: theme.textTheme.labelSmall),
              const SizedBox(height: 6),
              TextFormField(
                key: const Key('album-lock-new-pwd'),
                controller: pwdCtrl,
                autofocus: !isChange,
                obscureText: obscure,
                maxLength: 32,
                decoration: filledFieldDecoration(
                  hint: '支持数字或字符，至少 4 位',
                  counterText: '',
                  suffixIcon: IconButton(
                    tooltip: obscure ? '显示密码' : '隐藏密码',
                    icon: Icon(
                      obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 20,
                    ),
                    onPressed: () => setLocal(() => obscure = !obscure),
                  ),
                ),
                validator: (v) {
                  final s = v ?? '';
                  if (s.length < 4 || s.length > 32) {
                    return '密码长度需在 4 到 32 位之间';
                  }
                  return null;
                },
              ),
              const SizedBox(height: Spacing.md),
              Text('确认密码', style: theme.textTheme.labelSmall),
              const SizedBox(height: 6),
              TextFormField(
                key: const Key('album-lock-confirm-pwd'),
                controller: confirmCtrl,
                obscureText: obscure,
                maxLength: 32,
                decoration: filledFieldDecoration(
                  hint: '再次输入密码',
                  counterText: '',
                ),
                validator: (v) {
                  if ((v ?? '') != pwdCtrl.text) return '两次输入的密码不一致';
                  return null;
                },
              ),
              if (avail.available) ...[
                const SizedBox(height: Spacing.sm),
                SwitchListTile.adaptive(
                  key: const Key('album-lock-bio-switch'),
                  contentPadding: EdgeInsets.zero,
                  title: Text('开启系统${avail.label}快捷解锁',
                      style: theme.textTheme.bodyMedium),
                  subtitle: Text('仅在本机生效，可随时切换密码解锁',
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: cs.onSurfaceVariant)),
                  value: enableBio,
                  onChanged: (v) => setLocal(() => enableBio = v),
                ),
              ],
            ],
          ),
        );
      },
    ),
    onSave: (closeOk, _) {},
    asyncSave: () async {
      if (!(formKey.currentState?.validate() ?? false)) return false;
      final ctrl = ref.read(albumLockProvider.notifier);
      final err = await ctrl.setPassword(
        scope,
        password: pwdCtrl.text,
        oldPassword: isChange ? oldCtrl.text : null,
      );
      if (!context.mounted) return false;
      if (err != null) {
        ref
            .read(chatToastProvider.notifier)
            .show(err, tone: ChatToastTone.error);
        return false;
      }
      if (avail.available && enableBio != st.isBiometricEnabled(scope)) {
        final saved = await ctrl.setBiometricEnabled(scope, enableBio);
        if (!context.mounted) return false;
        if (!saved) {
          ref.read(chatToastProvider.notifier).show(
              '密码已保存，快捷解锁设置未更新', tone: ChatToastTone.warning);
          return true;
        }
      }
      if (!context.mounted) return false;
      ref.read(chatToastProvider.notifier).show(
          isChange ? '已修改加密密码' : '已设置${scope.scopeTitle}密码',
          tone: ChatToastTone.success);
      return true;
    },
  );
  return submitted == true;
}

/// 加密相册安全设置弹层（指纹/人脸开关 + 修改密码 + 立即上锁）。
Future<void> showAlbumLockSettingsSheet(
  BuildContext context,
  WidgetRef ref, {
  required AlbumLockMode scope,
  VoidCallback? onLocked,
}) async {
  if (!scope.isLocked) return;
  await ref.read(albumLockProvider.notifier).refreshStatus();
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
    builder: (bctx) => Consumer(
      builder: (cctx, cref, _) {
        final st = cref.watch(albumLockProvider);
        final theme = Theme.of(cctx);
        final cs = theme.colorScheme;
        final avail = st.availability;
        final configured = st.isConfigured(scope);
        final unlocked = st.isUnlocked(scope);
        return AppleSheetContainer(
          title: '${scope.scopeTitle} · 安全设置',
          subtitle: scope == AlbumLockMode.personal
              ? '个人私密相册仅自己可见，独立密码同步至服务端。'
              : '共享加密相册双人共用一套密码，本机生物识别开关各自独立。',
          onClose: () => Navigator.of(cctx).pop(),
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(
                    avail.hasFace && !avail.hasFingerprint
                        ? Icons.face_rounded
                        : Icons.fingerprint_rounded,
                    color: avail.available ? cs.primary : cs.outline,
                  ),
                  title: Text('系统${avail.label}解锁'),
                  subtitle: Text(
                    avail.available
                        ? '打开加密相册时自动调起系统${avail.label}'
                        : (avail.reason.isNotEmpty
                            ? avail.reason
                            : '当前设备暂不支持系统生物识别'),
                    style:
                        theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                  value: st.isBiometricEnabled(scope),
                  onChanged: avail.available && configured
                      ? (v) async {
                          if (v && !st.isUnlocked(scope)) {
                            final ok = await ensureAlbumLockUnlocked(
                              cctx, cref, scope: scope, forceVerify: true,
                            );
                            if (!cctx.mounted || !ok) return;
                          }
                          if (!cctx.mounted) return;
                          final saved = await cref
                              .read(albumLockProvider.notifier)
                              .setBiometricEnabled(scope, v);
                          if (cctx.mounted && !saved) {
                            cref.read(chatToastProvider.notifier).show(
                              '快捷解锁设置未更新，请重试', tone: ChatToastTone.warning,
                            );
                          }
                        }
                      : null,
                ),
                const Divider(height: 16),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.password_rounded, color: cs.primary),
                  title: Text(configured ? '修改加密密码' : '设置加密密码'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () async {
                    Navigator.of(cctx).pop();
                    await showSetAlbumLockPasswordSheet(
                      context,
                      ref,
                      scope: scope,
                      isChange: configured,
                    );
                  },
                ),
                if (unlocked)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.lock_outline_rounded, color: cs.error),
                    title: Text('立即上锁',
                        style: TextStyle(color: cs.error)),
                    onTap: () {
                      cref.read(albumLockProvider.notifier).lockScope(scope);
                      Navigator.of(cctx).pop();
                      onLocked?.call();
                    },
                  ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

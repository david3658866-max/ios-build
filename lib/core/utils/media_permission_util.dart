import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';

import 'permission_guide_util.dart';
import '../../services/diagnostics/ui_breadcrumb.dart';
import '../../widgets/im_confirm_dialog.dart';

/// 聊天媒体相关系统权限。对齐 im-uniapp `permission.js` storage/camera/micro 引导。
enum MediaPermissionKind {
  album,
  camera,
  microphone,
  /// Android 12 及以下选文件；Android 13+ 走 SAF 无需预检。
  storage,
}

/// 聊天发图/拍摄/视频/语音等场景的精确引导文案。
enum MediaPermissionScenario {
  chatAlbumImage,
  chatAlbumVideo,
  chatCameraPhoto,
  chatCameraVideo,
  chatVoiceMessage,
}

class _MediaPermissionMeta {
  const _MediaPermissionMeta(this.name, this.purpose);

  final String name;
  final String purpose;
}

/// 确保媒体权限；未授权时弹窗引导去系统设置。
abstract final class MediaPermissionUtil {
  MediaPermissionUtil._();

  static const _metaMap = {
    MediaPermissionKind.album: _MediaPermissionMeta(
      '相册',
      '用于从相册选择图片',
    ),
    MediaPermissionKind.camera: _MediaPermissionMeta(
      '相机',
      '用于拍摄照片',
    ),
    MediaPermissionKind.microphone: _MediaPermissionMeta(
      '麦克风',
      '用于录制语音',
    ),
    MediaPermissionKind.storage: _MediaPermissionMeta(
      '存储',
      '用于发送文件、保存附件',
    ),
  };

  /// 相机/麦克风等：limited 可视为可用。相册「全部授权」场景请另用 [isFullGrantedStatus]。
  static bool isGrantedStatus(PermissionStatus status) =>
      status.isGranted || status.isLimited;

  /// 聊天发图要求的「允许全部」：不接受 limited / 仅所选。
  static bool isFullGrantedStatus(PermissionStatus status) => status.isGranted;

  /// 聊天场景：按按钮使用精确用途说明与权限组合。
  static Future<bool> ensureScenario(
    BuildContext context,
    MediaPermissionScenario scenario,
  ) async {
    switch (scenario) {
      case MediaPermissionScenario.chatAlbumImage:
        return ensure(
          context,
          MediaPermissionKind.album,
          purpose: '用于从相册选择并发送图片',
          guideFeatureName: '相册',
          requireFullAlbumAccess: true,
        );
      case MediaPermissionScenario.chatAlbumVideo:
        return ensure(
          context,
          MediaPermissionKind.album,
          includeVideo: true,
          purpose: '用于从相册选择并发送视频',
          guideFeatureName: '相册',
          requireFullAlbumAccess: true,
        );
      case MediaPermissionScenario.chatCameraPhoto:
        return ensure(
          context,
          MediaPermissionKind.camera,
          purpose: '用于拍摄并发送照片',
          guideFeatureName: '相机',
        );
      case MediaPermissionScenario.chatCameraVideo:
        return _ensurePermissions(
          context,
          permissions: const [
            Permission.camera,
            Permission.microphone,
          ],
          purpose: '用于拍摄并发送视频',
          guideFeatureName: '相机',
          albumAccess: false,
        );
      case MediaPermissionScenario.chatVoiceMessage:
        return ensure(
          context,
          MediaPermissionKind.microphone,
          purpose: '用于录制并发送语音消息',
          guideFeatureName: '麦克风',
        );
    }
  }

  /// 返回 true 表示可继续；false 表示用户未授权或取消。
  ///
  /// [includeVideo] 为 true 时，Android 13+ 会额外检查视频读取权限（选视频场景）。
  /// [purpose] 可覆盖默认引导用途说明（聊天场景请用 [ensureScenario]）。
  /// [requireFullAlbumAccess] 为 true 时，必须「允许全部」相册；「仅所选」不可发图。
  static Future<bool> ensure(
    BuildContext context,
    MediaPermissionKind kind, {
    bool includeVideo = false,
    String? purpose,
    String? guideFeatureName,
    bool requireFullAlbumAccess = false,
  }) async {
    final permissions = await _permissionsFor(
      kind,
      includeVideo: includeVideo,
    );
    if (!context.mounted) return false;
    final meta = _metaMap[kind]!;
    // permission_handler 阶段允许 limited 过第一关；发图「必须全部」由下方
    // photo_manager isAuth 最终裁定（并可先尝试系统升级弹窗）。
    final ok = await _ensurePermissions(
      context,
      permissions: permissions,
      purpose: purpose ?? meta.purpose,
      guideFeatureName: guideFeatureName ?? meta.name,
      albumAccess: kind == MediaPermissionKind.album,
    );
    if (!ok) return false;
    if (requireFullAlbumAccess && kind == MediaPermissionKind.album) {
      if (!context.mounted) return false;
      return _ensureFullAlbumAccess(
        context,
        purpose: purpose ?? meta.purpose,
        guideFeatureName: guideFeatureName ?? meta.name,
      );
    }
    return true;
  }

  static const _photoOption = PermissionRequestOption(
    androidPermission: AndroidPermission(
      type: RequestType.image,
      mediaLocation: false,
    ),
  );

  /// 聊天发图要求「允许全部」。permission_handler 会把 limited 当已授权，
  /// 这里用 photo_manager 的 [PermissionState.isAuth] 最终卡死部分授权。
  static Future<bool> _ensureFullAlbumAccess(
    BuildContext context, {
    required String purpose,
    required String guideFeatureName,
  }) async {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return true;
    try {
      var state = await PhotoManager.getPermissionState(
        requestOption: _photoOption,
      );
      UiBreadcrumb.add(
        'album_perm_pm',
        detail: 'auth=${state.isAuth},access=${state.hasAccess}',
      );
      if (state.isAuth) return true;

      // 部分授权：先尝试系统升级为全部，再不行才去设置。
      if (state.hasAccess) {
        UiBreadcrumb.add('album_perm_limited_blocked');
        try {
          state = await PhotoManager.requestPermissionExtend(
            requestOption: _photoOption,
          );
        } catch (e) {
          UiBreadcrumb.add('album_perm_upgrade_err', detail: '$e');
        }
        if (state.isAuth) return true;
        if (!context.mounted) return false;
        return _guidePartialAndRecheck(context, purpose: purpose);
      }

      // 无访问：再走一次系统申请（可能弹出「全部 / 所选」）。
      state = await PhotoManager.requestPermissionExtend(
        requestOption: _photoOption,
      );
      if (state.isAuth) return true;
      if (state.hasAccess) {
        UiBreadcrumb.add('album_perm_limited_after_request');
        if (!context.mounted) return false;
        return _guidePartialAndRecheck(context, purpose: purpose);
      }
      if (!context.mounted) return false;
      final albumPerms = await _albumPermissions();
      if (!context.mounted) return false;
      final go = await _showGuide(
        context,
        permissions: albumPerms,
        purpose: purpose,
        guideFeatureName: guideFeatureName,
        albumAccess: true,
      );
      if (go) {
        await PermissionGuideUtil.waitUntilReturnedFromSettings();
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      state = await PhotoManager.getPermissionState(
        requestOption: _photoOption,
      );
      return state.isAuth;
    } catch (e) {
      UiBreadcrumb.add('album_perm_pm_err', detail: '$e');
      // 无法判定时不放行，避免部分授权静默进选图后失败。
      return false;
    }
  }

  static Future<bool> _guidePartialAndRecheck(
    BuildContext context, {
    required String purpose,
  }) async {
    final go = await _showPartialAlbumGuide(context, purpose: purpose);
    if (go != true) return false;
    await PermissionGuideUtil.waitUntilReturnedFromSettings();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final state = await PhotoManager.getPermissionState(
      requestOption: _photoOption,
    );
    UiBreadcrumb.add(
      'album_perm_after_settings',
      detail: 'auth=${state.isAuth},access=${state.hasAccess}',
    );
    return state.isAuth;
  }

  /// 返回 true 表示用户点了「去设置」。
  static Future<bool> _showPartialAlbumGuide(
    BuildContext context, {
    required String purpose,
  }) async {
    final go = await showImConfirmDialog(
      context,
      title: PermissionGuideUtil.contactsPermissionGuideTitle('相册'),
      content:
          '$purpose。当前为「仅所选照片」，发图需选择「允许全部」。请在系统设置中修改相册权限。',
      confirmText: '去设置',
      cancelText: '我知道了',
      useRootNavigator: true,
    );
    if (go == true) {
      await PermissionGuideUtil.openAppSystemSettings();
      return true;
    }
    return false;
  }

  /// 选图失败时引导「仅所选 → 允许全部」；若用户去设置并成功升级为全部则返回 true。
  static Future<bool> guidePartialAlbumAccess(
    BuildContext context, {
    required String purpose,
  }) {
    return _guidePartialAndRecheck(context, purpose: purpose);
  }

  static Future<bool> _ensurePermissions(
    BuildContext context, {
    required List<Permission> permissions,
    required String purpose,
    String? guideFeatureName,
    bool albumAccess = false,
    bool allowLimited = true,
  }) async {
    if (permissions.isEmpty) return true;
    if (await _allGranted(permissions, allowLimited: allowLimited)) {
      return true;
    }

    UiBreadcrumb.add(
      'perm_request',
      detail: guideFeatureName ?? purpose,
    );
    await _requestMissing(permissions, allowLimited: allowLimited);
    if (await _allGranted(permissions, allowLimited: allowLimited)) {
      return true;
    }

    if (!context.mounted) return false;
    // 拒绝后系统常因 USER_FIXED 不再弹框；若只在 permanentlyDenied 时引导，
    // 部分机型会「点相册无反应」。未授权时一律给设置引导。
    final go = await _showGuide(
      context,
      permissions: permissions,
      purpose: purpose,
      guideFeatureName: guideFeatureName,
      albumAccess: albumAccess,
      allowLimited: allowLimited,
    );
    if (go) {
      await PermissionGuideUtil.waitUntilReturnedFromSettings();
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }

    return _allGranted(permissions, allowLimited: allowLimited);
  }

  static Future<List<Permission>> _permissionsFor(
    MediaPermissionKind kind, {
    bool includeVideo = false,
  }) async {
    if (kIsWeb) return const [];

    switch (kind) {
      case MediaPermissionKind.camera:
        return [Permission.camera];
      case MediaPermissionKind.microphone:
        return [Permission.microphone];
      case MediaPermissionKind.album:
        return _albumPermissions(includeVideo: includeVideo);
      case MediaPermissionKind.storage:
        return _storagePermissionsForFile();
    }
  }

  static Future<List<Permission>> _albumPermissions({
    bool includeVideo = false,
  }) async {
    if (Platform.isIOS) return [Permission.photos];
    if (Platform.isAndroid) {
      if (await _androidSdkInt() >= 33) {
        return includeVideo
            ? [Permission.photos, Permission.videos]
            : [Permission.photos];
      }
      return [Permission.storage];
    }
    return const [];
  }

  /// Android 13+ 系统文件选择器（SAF）通常无需存储权限。
  static Future<List<Permission>> _storagePermissionsForFile() async {
    if (!Platform.isAndroid) return const [];
    if (await _androidSdkInt() >= 33) return const [];
    return [Permission.storage];
  }

  static Future<int> _androidSdkInt() async {
    try {
      final info = await DeviceInfoPlugin().androidInfo;
      return info.version.sdkInt;
    } catch (_) {
      return 0;
    }
  }

  static bool _statusOk(PermissionStatus status, {required bool allowLimited}) {
    if (allowLimited) return isGrantedStatus(status);
    return isFullGrantedStatus(status);
  }

  static Future<bool> _allGranted(
    List<Permission> permissions, {
    required bool allowLimited,
  }) async {
    for (final permission in permissions) {
      final status = await permission.status;
      if (!_statusOk(status, allowLimited: allowLimited)) return false;
    }
    return true;
  }

  static Future<void> _requestMissing(
    List<Permission> permissions, {
    required bool allowLimited,
  }) async {
    for (final permission in permissions) {
      var status = await permission.status;
      if (_statusOk(status, allowLimited: allowLimited)) continue;
      if (status.isPermanentlyDenied || status.isRestricted) continue;
      status = await permission.request();
    }
  }

  static Future<List<String>> _missingDisplayNames(
    List<Permission> permissions, {
    required bool albumAccess,
    required bool allowLimited,
  }) async {
    final names = <String>[];
    for (final permission in permissions) {
      final status = await permission.status;
      if (!_statusOk(status, allowLimited: allowLimited)) {
        names.add(_displayName(permission, albumAccess: albumAccess));
      }
    }
    return names;
  }

  static String _displayName(
    Permission permission, {
    required bool albumAccess,
  }) {
    if (permission == Permission.camera) return '相机';
    if (permission == Permission.microphone) return '麦克风';
    if (permission == Permission.storage) return '存储';
    if (permission == Permission.photos || permission == Permission.videos) {
      return '照片和视频';
    }
    return '相关';
  }

  static String _formatQuotedList(List<String> items) {
    if (items.isEmpty) return '相关';
    final unique = items.toSet().toList();
    if (unique.length == 1) return '「${unique.first}」';
    if (unique.length == 2) {
      return '「${unique[0]}」和「${unique[1]}」';
    }
    final head =
        unique.sublist(0, unique.length - 1).map((e) => '「$e」').join('、');
    return '$head和「${unique.last}」';
  }

  static String _buildSettingGuideClause({
    required bool albumAccess,
    required List<String> missing,
  }) {
    if (albumAccess) {
      return '请在系统设置中开启「照片和视频」并选择「允许全部」';
    }
    if (missing.isEmpty) {
      return '请在系统设置中开启相关权限';
    }
    return '请在系统设置中开启${_formatQuotedList(missing)}相关权限';
  }

  static Future<bool> _showGuide(
    BuildContext context, {
    required List<Permission> permissions,
    required String purpose,
    String? guideFeatureName,
    bool albumAccess = false,
    bool allowLimited = true,
  }) async {
    final missing = await _missingDisplayNames(
      permissions,
      albumAccess: albumAccess,
      allowLimited: allowLimited,
    );
    if (!context.mounted) return false;
    final title = albumAccess
        ? PermissionGuideUtil.contactsPermissionGuideTitle(
            guideFeatureName ?? '相册',
          )
        : missing.length > 1
            ? '需要手动开启权限'
            : PermissionGuideUtil.contactsPermissionGuideTitle(
                guideFeatureName ??
                    (missing.isNotEmpty ? missing.first : '相关'),
              );
    final content =
        '$purpose，${_buildSettingGuideClause(albumAccess: albumAccess, missing: missing)}。';

    final go = await showImConfirmDialog(
      context,
      title: title,
      content: content,
      confirmText: '去设置',
      cancelText: '我知道了',
      // 聊天页可能在嵌套 Navigator 内；用根 Navigator 避免弹窗被挡住或看不见。
      useRootNavigator: true,
    );
    if (go == true) {
      await PermissionGuideUtil.openAppSystemSettings();
      return true;
    }
    return false;
  }
}

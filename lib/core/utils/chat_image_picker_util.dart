import 'package:flutter/material.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../../services/diagnostics/ui_breadcrumb.dart';
import '../../theme/im_colors.dart';
import 'chat_media_util.dart';
import 'media_permission_util.dart';

/// 聊天相册选图。对齐 uniapp `uni.chooseImage`（album + 原图 + 网格多选）。
abstract final class ChatImagePickerUtil {
  ChatImagePickerUtil._();

  static const _permissionOption = PermissionRequestOption(
    androidPermission: AndroidPermission(
      type: RequestType.image,
      mediaLocation: false,
    ),
  );

  /// 打开相册网格页多选原图。
  /// 对齐 `sizeType: ['original']`，不使用压缩图。
  static Future<List<ChatPickedImage>> pickAlbumImages(
    BuildContext context, {
    int maxCount = ChatMediaUtil.maxAlbumImageCount,
    void Function(String message)? onToast,
  }) async {
    if (!context.mounted) return const [];

    // photo_manager 拒绝后往往不再弹系统框；先走 permission_handler 可重复申请。
    // 聊天发图要求「允许全部」；「仅所选」直接拦截并引导去设置。
    if (!await MediaPermissionUtil.ensureScenario(
      context,
      MediaPermissionScenario.chatAlbumImage,
    )) {
      onToast?.call('未获得相册权限，请选择「允许全部」照片');
      return const [];
    }
    if (!context.mounted) return const [];

    var raw = await _openPicker(context, maxCount: maxCount);
    if (raw.isStateError) {
      // permission_handler 与 photo_manager 状态不一致时补引导；升级成功则重试一次。
      UiBreadcrumb.add('album_pick_state_error');
      var upgraded = false;
      if (context.mounted) {
        upgraded = await MediaPermissionUtil.guidePartialAlbumAccess(
          context,
          purpose: '用于从相册选择并发送图片',
        );
      }
      if (upgraded && context.mounted) {
        UiBreadcrumb.add('album_pick_retry_after_settings');
        raw = await _openPicker(context, maxCount: maxCount);
      }
    }

    if (raw.isStateError) {
      onToast?.call('未获得相册权限，请在设置中选择「允许全部」照片');
      return const [];
    }
    if (raw.isFailed) {
      onToast?.call('打开相册失败');
      return const [];
    }

    final picked = raw.assets ?? const <AssetEntity>[];
    if (picked.isEmpty) {
      UiBreadcrumb.add('album_pick_cancel');
      return const [];
    }

    UiBreadcrumb.add('album_pick_result', detail: 'count=${picked.length}');
    final images = <ChatPickedImage>[];
    var nullOrigin = 0;
    for (final asset in picked) {
      // 仅原图，对齐 uniapp sizeType: ['original']。
      final file = await asset.originFile;
      if (file == null) {
        nullOrigin++;
        onToast?.call('无法读取原图: ${asset.title}');
        continue;
      }
      images.add(
        ChatPickedImage(
          path: file.path,
          width: asset.width,
          height: asset.height,
        ),
      );
    }
    if (nullOrigin > 0) {
      UiBreadcrumb.add('album_origin_null', detail: 'n=$nullOrigin');
    }
    if (images.isEmpty && picked.isNotEmpty) {
      onToast?.call('无法读取所选图片，请重试或换一张');
    }
    return images;
  }

  static Future<_PickRaw> _openPicker(
    BuildContext context, {
    required int maxCount,
  }) async {
    try {
      final picked = await AssetPicker.pickAssets(
        context,
        permissionRequestOption: _permissionOption,
        pickerConfig: AssetPickerConfig(
          maxAssets: maxCount,
          requestType: RequestType.image,
          themeColor: ImColors.accent,
          textDelegate: const AssetPickerTextDelegate(),
          gridCount: 4,
          pageSize: 80,
        ),
      );
      return _PickRaw.ok(picked ?? const <AssetEntity>[]);
    } on StateError {
      return const _PickRaw.stateError();
    } catch (e) {
      UiBreadcrumb.add('album_pick_fail', detail: '$e');
      return const _PickRaw.failed();
    }
  }
}

class _PickRaw {
  const _PickRaw.ok(this.assets)
      : isStateError = false,
        isFailed = false;

  const _PickRaw.stateError()
      : assets = null,
        isStateError = true,
        isFailed = false;

  const _PickRaw.failed()
      : assets = null,
        isStateError = false,
        isFailed = true;

  final List<AssetEntity>? assets;
  final bool isStateError;
  final bool isFailed;
}

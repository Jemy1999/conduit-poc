import 'dart:io' show Directory, File, Platform;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../chat/services/native_image_viewer_bridge.dart'
    show NativeImageFile, NativeImageViewerBridge;
import 'file_preview_content.dart' show FilePreviewContent;
import 'full_screen_file_preview_page.dart';

/// 打开本地附件的统一预览入口：聊天附件与终端降级预览共用。
///
/// v4.4.13：不再用 showDialog 的小弹框，改为与资料库同款的全屏路由；
/// Word/Excel/PPT 在 iOS 上先交给 QuickLook 保真预览，失败再回落全屏壳。
/// 图片会把同目录的相邻图片组成画廊，保留 initialPage 翻页能力。
Future<void> showLocalFilePreview(
  BuildContext context, {
  required String filePath,
  String? displayName,
  int? initialPage,
  VoidCallback? onShare,
  VoidCallback? onDownload,
}) async {
  final file = File(filePath);
  if (!file.existsSync()) {
    _showPreviewMessage(context, '文件已不存在，无法预览。');
    return;
  }

  Uint8List bytes;
  try {
    bytes = await file.readAsBytes();
  } catch (_) {
    _showPreviewMessage(context, '读取文件失败，无法预览。');
    return;
  }
  if (!context.mounted) return;

  final title = sanitizeUtf16(
    displayName?.isNotEmpty == true
        ? displayName!
        : file.path.split(Platform.pathSeparator).last,
  );

  if (_isOfficeDocument(title)) {
    final shownNatively = await _presentWithQuickLook(title, bytes);
    if (shownNatively) return;
    if (!context.mounted) return;
  }

  List<Uint8List>? galleryPages;
  var galleryIndex = initialPage ?? 0;
  if (_isImageName(title)) {
    final gallery = await _loadSiblingImages(file, bytes);
    galleryPages = gallery.pages;
    galleryIndex = initialPage ?? gallery.initialIndex;
  }
  if (!context.mounted) return;

  final navigator = Navigator.of(context, rootNavigator: true);
  if (!navigator.mounted) return;
  final l10n = AppLocalizations.of(context);
  await navigator.push<void>(
    PageRouteBuilder<void>(
      fullscreenDialog: true,
      opaque: true,
      transitionDuration: const Duration(milliseconds: 220),
      reverseTransitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (_, __, ___) => FullScreenFilePreviewPage(
        fileName: title,
        contentType: _contentTypeForFileName(title),
        bytes: bytes,
        imagePages: galleryPages,
        initialPage: galleryIndex,
        onShare: onShare,
        onDownload: onDownload,
        unavailableText:
            l10n?.terminalPreviewUnavailable ?? '此文件类型暂不支持预览。',
      ),
      transitionsBuilder: (_, animation, __, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}

/// 系统 QuickLook 保真预览；返回 false 时调用方降级到 Flutter 全屏壳。
Future<bool> _presentWithQuickLook(String title, Uint8List bytes) async {
  if (!Platform.isIOS || !NativeImageViewerBridge.instance.supportsNativeViewer) {
    return false;
  }
  final cleaned = title.replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1F]'), '_').trim();
  final name = cleaned.isEmpty ? 'preview' : cleaned;
  final target = File(
    '${Directory.systemTemp.path}/${DateTime.now().microsecondsSinceEpoch}_$name',
  );
  try {
    await target.writeAsBytes(bytes, flush: true);
    return await NativeImageViewerBridge.instance.present(
      files: [NativeImageFile(path: target.path, title: title)],
      initialIndex: 0,
    );
  } catch (_) {
    return false;
  }
}

/// 收集同目录图片，保持文件名字典序并让当前文件成为画廊起始页。
Future<({List<Uint8List> pages, int initialIndex})> _loadSiblingImages(
  File current,
  Uint8List currentBytes,
) async {
  final pages = <Uint8List>[];
  var initialIndex = 0;
  try {
    final candidates = current.parent
        .listSync()
        .whereType<File>()
        .where((candidate) => _isImageName(_fileName(candidate.path)))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final candidate in candidates) {
      if (candidate.path == current.path) {
        initialIndex = pages.length;
        pages.add(currentBytes);
      } else {
        pages.add(await candidate.readAsBytes());
      }
    }
  } catch (_) {
    pages
      ..clear()
      ..add(currentBytes);
    initialIndex = 0;
  }
  if (pages.isEmpty) {
    pages.add(currentBytes);
    initialIndex = 0;
  }
  return (pages: pages, initialIndex: initialIndex);
}

String _fileName(String path) =>
    path.split(Platform.pathSeparator).last;

bool _isImageName(String fileName) {
  final lower = fileName.toLowerCase();
  return const <String>[
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.bmp',
    '.heic',
  ].any(lower.endsWith);
}

bool _isOfficeDocument(String fileName) {
  final lower = fileName.toLowerCase();
  return const <String>[
    '.doc',
    '.docx',
    '.xls',
    '.xlsx',
    '.ppt',
    '.pptx',
    '.rtf',
  ].any(lower.endsWith);
}

void _showPreviewMessage(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));
}

String _contentTypeForFileName(String fileName) {
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.html') || lower.endsWith('.htm')) return 'text/html';
  if (lower.endsWith('.md') || lower.endsWith('.markdown')) {
    return 'text/markdown';
  }
  if (lower.endsWith('.pdf')) return 'application/pdf';
  if (lower.endsWith('.doc')) return 'application/msword';
  if (lower.endsWith('.docx')) {
    return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
  }
  if (lower.endsWith('.xls')) return 'application/vnd.ms-excel';
  if (lower.endsWith('.xlsx')) {
    return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  }
  if (lower.endsWith('.ppt')) return 'application/vnd.ms-powerpoint';
  if (lower.endsWith('.pptx')) {
    return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
  }
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.bmp')) return 'image/bmp';
  if (lower.endsWith('.json')) return 'application/json';
  if (lower.endsWith('.csv')) return 'text/csv';
  return 'text/plain';
}

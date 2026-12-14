import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

// ApiService 由调用方（DownloadableLinkTile）从 apiServiceProvider 读出后注入，
// 本文件只依赖类型，便于用假实现单测下载回退。
import 'package:conduit_core/services/api_service.dart' show ApiService;

import '../../terminal/widgets/full_screen_file_preview_page.dart';

/// 聊天产物预览所需的数据（下载完成后由 [ChatArtifactPreview] 组装）。
class ChatArtifactPreviewData {
  const ChatArtifactPreviewData({
    required this.file,
    required this.bytes,
    required this.contentType,
    this.text,
  });

  /// 已落盘的临时文件（保留原扩展名，供系统分享使用）。
  final File file;

  /// 文件原始字节。
  final Uint8List bytes;

  /// 由 [inferContentType] 推断出的 MIME 类型。
  final String contentType;

  /// 文本类产物的解码文本（二进制产物为 null）。
  final String? text;
}

/// 聊天产物下载 / 类型推断 / 应用内全屏预览的统一入口（v4.4.13）。
///
/// 下载三次回退与魔数校验从 `DownloadableLinkTile` 下沉至此；预览不再首选
/// iOS QuickLook，统一走 [FullScreenFilePreviewPage]，使 .md/.html/.txt/
/// .mermaid/.pdf/图片都能在应用内点开。
class ChatArtifactPreview {
  const ChatArtifactPreview._();

  /// 清洗文件名供落盘与展示复用（单一事实源）。
  static String safeFileName(String raw) => safeArtifactFileName(raw);

  /// 推断 MIME 类型；未知扩展名按纯文本处理，保证「点得开」。
  static String contentTypeOf(String fileName) => inferContentType(fileName);
}

/// 清洗文件名：替换路径/非法字符，空值回退 download。
String safeArtifactFileName(String raw) {
  final cleaned = raw.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_').trim();
  return cleaned.isEmpty ? 'download' : cleaned;
}

/// 依据文件名推断 MIME 类型（.mermaid 走文本降级，保证可预览）。
String inferContentType(String fileName) {
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.md') || lower.endsWith('.markdown')) {
    return 'text/markdown';
  }
  if (lower.endsWith('.html') || lower.endsWith('.htm')) return 'text/html';
  if (lower.endsWith('.pdf')) return 'application/pdf';
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.bmp')) return 'image/bmp';
  if (lower.endsWith('.heic')) return 'image/heic';
  if (lower.endsWith('.csv')) return 'text/csv';
  if (lower.endsWith('.json')) return 'application/json';
  if (lower.endsWith('.xml') || lower.endsWith('.yaml') || lower.endsWith('.yml')) {
    return 'text/plain';
  }
  // .mermaid、.txt 及一切未知类型统一按文本，避免落入「不支持预览」分支。
  return 'text/plain';
}

/// 下载产物到临时目录，保留原扩展名。
///
/// 三次回退：① 带鉴权的 Files API 原始字节 → ② http(s) 直链字节 →
/// ③ 文本 / base64 接口。二进制产物在写出前做魔数校验，避免把鉴权错误体
/// 落盘后「点了没反应」。
///
/// [api] 由调用方从 [apiServiceProvider] 注入；可为空（此时跳过 ①③）。
Future<File> downloadChatArtifactToTemp({
  required String url,
  required String fileName,
  String? attachmentId,
  Map<String, String>? headers,
  ApiService? api,
}) async {
  final safeName = safeArtifactFileName(fileName);
  final directory = await getTemporaryDirectory();
  final target = File(
    '${directory.path}/${DateTime.now().microsecondsSinceEpoch}_$safeName',
  );

  final hasAttachment = attachmentId != null && attachmentId.isNotEmpty;
  final extractedId = _fileIdFromUrl(hasAttachment ? attachmentId! : url);
  final fileId = extractedId.isEmpty ? _fileIdFromUrl(url) : extractedId;

  // ① Files API 原始字节（二进制保真，不做文本/base64 转换）。
  final fromFilesApi = hasAttachment || _isFilesApiUrl(url);
  if (fromFilesApi && fileId.isNotEmpty && api != null) {
    try {
      final bytes = await api.getFileBytes(fileId);
      if (bytes.isNotEmpty) {
        final data = Uint8List.fromList(bytes);
        _ensureBinaryLooksRight(data, safeName);
        await target.writeAsBytes(data, flush: true);
        return target;
      }
    } catch (_) {
      // 字节接口不可用（旧服务端等）时降级到下面的路径。
    }
  }

  // ② http(s) 直链。
  final uri = Uri.tryParse(url);
  if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
    final response = await Dio().get<List<int>>(
      url,
      options: Options(
        responseType: ResponseType.bytes,
        headers: headers ?? const <String, String>{},
      ),
    );
    final data = response.data;
    if (data == null || data.isEmpty) {
      throw const FormatException('空文件');
    }
    final bytes = Uint8List.fromList(data);
    _ensureBinaryLooksRight(bytes, safeName);
    await target.writeAsBytes(bytes, flush: true);
    return target;
  }

  // ③ 文本接口；data URL / 疑似 base64 按二进制解码。
  if (api == null) {
    throw const FormatException('文件服务不可用');
  }
  final content = await api.getFileContent(fileId.isEmpty ? url : fileId);
  if (content.isEmpty) {
    throw const FormatException('空文件');
  }
  if (content.startsWith('data:')) {
    final comma = content.indexOf(',');
    if (comma > 0 && content.substring(0, comma).contains(';base64')) {
      await target.writeAsBytes(
        base64Decode(content.substring(comma + 1).replaceAll('\n', '')),
        flush: true,
      );
      return target;
    }
  }
  if (_looksLikeBase64(content)) {
    final decoded = base64Decode(content.replaceAll('\n', ''));
    _ensureBinaryLooksRight(decoded, safeName);
    await target.writeAsBytes(decoded, flush: true);
  } else {
    if (_isBinaryArtifact(safeName)) {
      throw const FormatException('下载内容不是有效的二进制文件（可能鉴权失败）');
    }
    await target.writeAsString(content, flush: true);
  }
  return target;
}

/// 应用内全屏预览：复用终端的 [FullScreenFilePreviewPage]，
/// 不再首选 iOS QuickLook（对 .md/.mermaid 支持差）。
Future<void> openChatArtifactPreview(
  BuildContext context,
  ChatArtifactPreviewData data, {
  required String fileName,
  VoidCallback? onShare,
  VoidCallback? onDownload,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  await navigator.push<void>(
    PageRouteBuilder<void>(
      fullscreenDialog: true,
      opaque: true,
      transitionDuration: const Duration(milliseconds: 220),
      reverseTransitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (_, __, ___) => FullScreenFilePreviewPage(
        fileName: fileName,
        contentType: data.contentType,
        bytes: data.bytes,
        text: data.text,
        onShare: onShare,
        onDownload: onDownload,
      ),
      transitionsBuilder: (_, animation, __, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}

/// 严格清洗为最后一段裸文件 id：去 fragment/query、去 /content 后缀。
String _fileIdFromUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(trimmed);
  String path;
  if (uri != null && uri.hasScheme) {
    path = uri.path;
  } else {
    path = trimmed.split(RegExp(r'[?#]')).first;
  }
  if (path.endsWith('/content')) {
    path = path.substring(0, path.length - '/content'.length);
  }
  final match = RegExp(r'/(?:api/v1/)?files/([^/]+)').firstMatch(path);
  final segments = path.split('/').where((s) => s.isNotEmpty).toList();
  final segment = (match?.group(1) ?? (segments.isEmpty ? '' : segments.last))
      .trim();
  if (segment.isEmpty) return '';
  String decoded;
  try {
    decoded = Uri.decodeComponent(segment);
  } on FormatException {
    decoded = segment;
  }
  return Uri.encodeComponent(decoded);
}

bool _isFilesApiUrl(String raw) {
  final lower = raw.toLowerCase();
  return lower.contains('/api/v1/files/') || lower.contains('/files/');
}

bool _isBinaryArtifact(String fileName) {
  final lower = fileName.toLowerCase();
  return lower.endsWith('.pdf') ||
      lower.endsWith('.zip') ||
      lower.endsWith('.docx') ||
      lower.endsWith('.xlsx') ||
      lower.endsWith('.pptx');
}

void _ensureBinaryLooksRight(List<int> bytes, String fileName) {
  if (!_isBinaryArtifact(fileName)) return;
  if (bytes.isEmpty) {
    throw const FormatException('文件内容为空，无法预览');
  }
  final head = String.fromCharCodes(bytes.take(8));
  final isPdf = fileName.toLowerCase().endsWith('.pdf');
  final valid = isPdf ? head.startsWith('%PDF') : head.startsWith('PK');
  if (!valid) {
    throw FormatException(
      isPdf
          ? '下载内容不是有效的 PDF（可能鉴权失败）'
          : '下载内容不是有效的 Office/压缩包（可能鉴权失败）',
    );
  }
}

bool _looksLikeBase64(String content) {
  if (content.length <= 128) return false;
  final sanitized = content.replaceAll('\n', '');
  return RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(sanitized);
}

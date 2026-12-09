import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider;
import 'package:conduit_core/services/api_service.dart' show ApiService;

import '../services/native_image_viewer_bridge.dart'
    show NativeImageFile, NativeImageViewerBridge;

/// 任务B：回答底部的致学风格产物卡片。
///
/// 深色圆角卡片：左侧彩色格式标记 + 文件名 + 「<文档/文件/图片>产物 · <大小>」
/// 副标题 + 右侧 ↗。轻点卡片按原格式预览（iOS QuickLook），长按或下载按钮
/// 弹出保存/分享面板。QuickLook 不可用（平台不支持或失败）时降级到 share_plus。
class DownloadableLinkTile extends ConsumerStatefulWidget {
  const DownloadableLinkTile({
    super.key,
    required this.name,
    required this.url,
    this.headers,
    this.attachmentId,
    this.sizeBytes,
  });

  final String name;
  final String url;
  final Map<String, String>? headers;

  /// Open WebUI 文件 id：url 不是绝对地址时用它走 Files API 取内容。
  final String? attachmentId;

  /// 服务端报告的文件字节数，用于副标题的可读大小。
  final int? sizeBytes;

  @override
  ConsumerState<DownloadableLinkTile> createState() =>
      _DownloadableLinkTileState();
}

class _DownloadableLinkTileState extends ConsumerState<DownloadableLinkTile> {
  bool _busy = false;
  String? _error;
  String? _notice;

  static String _safeFileName(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_').trim();
    return cleaned.isEmpty ? 'download' : cleaned;
  }

  /// 17B / 215.3KB / 2.1MB，与致学产物副标题一致。
  static String _readableSize(int bytes) {
    if (bytes < 1024) return '${bytes}B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)}KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
  }

  static bool _looksLikeBase64(String content) {
    if (content.length <= 128) return false;
    final sanitized = content.replaceAll('\n', '');
    return RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(sanitized);
  }

  /// 依据扩展名给出区分明显的格式标记（文本 T / PDF / Word / Excel …）。
  _LinkFormat get _format {
    final lower = widget.name.toLowerCase();
    if (lower.endsWith('.pdf')) {
      return const _LinkFormat('文档', 'PDF', Color(0xFFFF5A5F));
    }
    if (lower.endsWith('.doc') || lower.endsWith('.docx')) {
      return const _LinkFormat('文档', 'W', Color(0xFF5B9DFF));
    }
    if (lower.endsWith('.xls') ||
        lower.endsWith('.xlsx') ||
        lower.endsWith('.csv')) {
      return const _LinkFormat('文档', 'X', Color(0xFF35C76A));
    }
    if (lower.endsWith('.ppt') || lower.endsWith('.pptx')) {
      return const _LinkFormat('文档', 'P', Color(0xFFFF9F43));
    }
    if (lower.endsWith('.txt') ||
        lower.endsWith('.md') ||
        lower.endsWith('.rtf')) {
      return const _LinkFormat('文档', 'T', Color(0xFF8FA3BF));
    }
    if (lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.heic')) {
      return const _LinkFormat('图片', 'IMG', Color(0xFFB07CFF));
    }
    if (lower.endsWith('.zip') ||
        lower.endsWith('.rar') ||
        lower.endsWith('.gz') ||
        lower.endsWith('.tar')) {
      return const _LinkFormat('文件', 'ZIP', Color(0xFFF5A623));
    }
    return const _LinkFormat('文件', '文件', Color(0xFF9A9AA0));
  }

  String get _subtitle {
    final format = _format;
    final bytes = widget.sizeBytes;
    if (bytes == null || bytes < 0) return '${format.kind}产物';
    return '${format.kind}产物 · ${_readableSize(bytes)}';
  }

  /// 模型给出的 URL 不可信，非法百分号转义时保留原值，不让下载流程抛错。
  static String _safeDecode(String value) {
    try {
      return Uri.decodeComponent(value);
    } on FormatException {
      return value;
    }
  }

  /// 严格清洗为最后一段裸文件 id：去 fragment/query、去 /content 后缀，兼容
  /// /api/v1/files/{id}、/files/{id}、Open WebUI 短 id 与裸 id。返回值已编码，
  /// 可直接拼进 getFileBytes 的 /api/v1/files/{id}/content，不会带斜杠或 query。
  static String _fileIdFromUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    String path;
    if (uri != null && uri.hasScheme) {
      path = uri.path;
    } else {
      path = trimmed.split(RegExp(r'[?#]')).first;
    }
    // 兼容以 /content 结尾的下载链接，避免把 "content" 当成文件 id。
    if (path.endsWith('/content')) {
      path = path.substring(0, path.length - '/content'.length);
    }
    final match = RegExp(r'/(?:api/v1/)?files/([^/]+)').firstMatch(path);
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    final segment = (match?.group(1) ??
            (segments.isEmpty ? '' : segments.last))
        .trim();
    if (segment.isEmpty) return '';
    return Uri.encodeComponent(_safeDecode(segment));
  }

  /// 需要按二进制魔数保真的产物类型（鉴权失败最常见返回 JSON/HTML）。
  static bool _isBinaryArtifact(String fileName) {
    final lower = fileName.toLowerCase();
    return lower.endsWith('.pdf') ||
        lower.endsWith('.zip') ||
        lower.endsWith('.docx') ||
        lower.endsWith('.xlsx') ||
        lower.endsWith('.pptx');
  }

  /// 写出前校验魔数，避免把鉴权错误体落盘导致 QuickLook 判不出 UTI、
  /// 用户感知为「点了没反应」。
  static void _ensureBinaryLooksRight(List<int> bytes, String fileName) {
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

  static bool _isFilesApiUrl(String raw) {
    final lower = raw.toLowerCase();
    return lower.contains('/api/v1/files/') || lower.contains('/files/');
  }

  /// 下载到临时目录，保留原始扩展名（QuickLook 靠扩展名/UTI 判断预览能力）。
  Future<File> _download() async {
    final fileName = _safeFileName(widget.name);
    final directory = await getTemporaryDirectory();
    final target = File(
      '${directory.path}/${DateTime.now().microsecondsSinceEpoch}_$fileName',
    );
    final url = widget.url;
    final api = ref.read(apiServiceProvider);
    String fileId = _fileIdFromUrl(
      widget.attachmentId != null && widget.attachmentId!.isNotEmpty
          ? widget.attachmentId!
          : url,
    );
    // 致学超脑AI：attachmentId 提取不出裸 id 时回退到 URL，避免拼错接口路径。
    if (fileId.isEmpty) fileId = _fileIdFromUrl(url);

    // 致学超脑AI：服务端文件优先走带鉴权的原始字节接口。PDF/Word/Excel
    // 不再经过文本或 base64 转换，避免写出损坏文件导致 QuickLook 判不出 UTI。
    final fromFilesApi =
        (widget.attachmentId != null && widget.attachmentId!.isNotEmpty) ||
        _isFilesApiUrl(url);
    if (fromFilesApi && fileId.isNotEmpty && api is ApiService) {
      try {
        final bytes = await api.getFileBytes(fileId);
        if (bytes.isNotEmpty) {
          _ensureBinaryLooksRight(bytes, fileName);
          await target.writeAsBytes(bytes, flush: true);
          return target;
        }
      } catch (_) {
        // 字节接口不可用（旧服务端等）时降级到下面的路径。
      }
    }

    final uri = Uri.tryParse(url);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      final response = await Dio().get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          headers: widget.headers ?? const <String, String>{},
        ),
      );
      final bytes = response.data;
      if (bytes == null || bytes.isEmpty) {
        throw const FormatException('空文件');
      }
      _ensureBinaryLooksRight(bytes, fileName);
      await target.writeAsBytes(bytes, flush: true);
      return target;
    }

    // 实在拿不到字节才降级到文本接口；data URL（图片）按 base64 解码。
    if (api is! ApiService) {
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
      _ensureBinaryLooksRight(decoded, fileName);
      await target.writeAsBytes(decoded, flush: true);
    } else {
      // 致学超脑AI：二进制附件绝不能写出纯文本错误体。
      if (_isBinaryArtifact(fileName)) {
        throw const FormatException('下载内容不是有效的二进制文件（可能鉴权失败）');
      }
      await target.writeAsString(content, flush: true);
    }
    return target;
  }

  Future<void> _run({required bool preview}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final file = await _download();
      if (!mounted) return;

      if (preview) {
        // 任务B：原格式预览走 iOS QuickLook，而不是分享面板。
        final shown = await NativeImageViewerBridge.instance.present(
          files: [
            NativeImageFile(path: file.path, title: _safeFileName(widget.name)),
          ],
          initialIndex: 0,
        );
        if (shown) {
          if (mounted) setState(() => _notice = '已按原格式打开');
          return;
        }
        // QuickLook 不可用/失败：降级到系统分享面板。
      }

      await SharePlus.instance.share(
        ShareParams(
          files: <XFile>[XFile(file.path, name: _safeFileName(widget.name))],
        ),
      );
      if (mounted) {
        setState(
          () => _notice = preview ? '已打开分享面板，可保存到文件' : '已下载并可保存',
        );
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = '下载失败：${error.toString().trim()}');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Widget _formatBadge(_LinkFormat format) {
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: format.color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Text(
        format.badge,
        style: TextStyle(
          color: format.color,
          fontSize: format.badge.length > 2 ? 9 : 14,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '预览 ${widget.name}',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(_run(preview: true)),
        onLongPress: () => unawaited(_run(preview: false)),
        child: Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF1F2023),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
          ),
          child: Row(
            children: <Widget>[
              _formatBadge(_format),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      widget.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFF5F5F7),
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFF9A9AA0),
                        fontSize: 12,
                      ),
                    ),
                    if (_error != null)
                      Text(
                        _error!,
                        maxLines: 2,
                        style: const TextStyle(
                          color: Color(0xFFFF8A80),
                          fontSize: 11,
                        ),
                      ),
                    if (_notice != null)
                      Text(
                        _notice!,
                        maxLines: 2,
                        style: const TextStyle(
                          color: Color(0xFF9A9AA0),
                          fontSize: 11,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (_busy)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => unawaited(_run(preview: false)),
                      child: const Padding(
                        padding: EdgeInsets.all(6),
                        child: Icon(
                          Icons.download_for_offline_outlined,
                          color: Color(0xFFB9B9BE),
                          size: 19,
                        ),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.all(6),
                      child: Icon(
                        Icons.open_in_new,
                        color: Color(0xFF7FB3FF),
                        size: 18,
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LinkFormat {
  const _LinkFormat(this.kind, this.badge, this.color);

  final String kind;
  final String badge;
  final Color color;
}

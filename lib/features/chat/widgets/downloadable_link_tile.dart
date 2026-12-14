import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider;
import 'package:conduit_core/services/api_service.dart' show ApiService;

import '../services/chat_artifact_preview.dart'
    show
        ChatArtifactPreviewData,
        downloadChatArtifactToTemp,
        inferContentType,
        openChatArtifactPreview,
        safeArtifactFileName;

/// 任务B：回答底部的致学风格产物卡片。
///
/// 深色圆角卡片：左侧彩色格式标记 + 文件名 + 「<文档/文件/图片>产物 · <大小>」
/// 副标题 + 右侧 ↗。轻点卡片或右上箭头按原格式**应用内全屏预览**；
/// 长按或下载按钮弹出保存/分享面板。
///
/// v4.4.13：右上箭头此前只是装饰（死区），现已绑定预览；下载三次回退与魔数
/// 校验下沉至 `chat_artifact_preview.dart`，预览统一走
/// `FullScreenFilePreviewPage`，不再首选 iOS QuickLook。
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

  /// 17B / 215.3KB / 2.1MB，与致学产物副标题一致。
  static String _readableSize(int bytes) {
    if (bytes < 1024) return '${bytes}B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)}KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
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
        lower.endsWith('.mermaid') ||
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

  /// 系统分享面板（下载图标 / 预览页底部按钮共用）。
  Future<void> _share(File file) async {
    await SharePlus.instance.share(
      ShareParams(
        files: <XFile>[
          XFile(file.path, name: safeArtifactFileName(widget.name)),
        ],
      ),
    );
  }

  Future<void> _run({required bool preview}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final candidate = ref.read(apiServiceProvider);
      final api = candidate is ApiService ? candidate : null;
      final file = await downloadChatArtifactToTemp(
        url: widget.url,
        fileName: widget.name,
        attachmentId: widget.attachmentId,
        headers: widget.headers,
        api: api,
      );
      if (!mounted) return;

      if (preview) {
        // v4.4.13：应用内全屏预览（.md/.html/.txt/.mermaid/.pdf/图片均可点开）。
        final contentType = inferContentType(widget.name);
        final bytes = await file.readAsBytes();
        if (!mounted) return;
        final text = contentType.startsWith('text/')
            ? utf8.decode(bytes, allowMalformed: true)
            : null;
        await openChatArtifactPreview(
          context,
          ChatArtifactPreviewData(
            file: file,
            bytes: bytes,
            contentType: contentType,
            text: text,
          ),
          fileName: safeArtifactFileName(widget.name),
          onShare: () => unawaited(_share(file)),
          onDownload: () => unawaited(_share(file)),
        );
        if (mounted) setState(() => _notice = '已打开应用内预览');
        return;
      }

      await _share(file);
      if (mounted) setState(() => _notice = '已下载并可保存');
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
                    // v4.4.13：右上箭头此前只是 Padding+Icon 装饰（死区），
                    // 现绑定与卡片本体一致的预览入口，保证「点箭头能打开」。
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => unawaited(_run(preview: true)),
                      child: const Padding(
                        padding: EdgeInsets.all(6),
                        child: Icon(
                          Icons.open_in_new,
                          color: Color(0xFF7FB3FF),
                          size: 18,
                        ),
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

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../shared/theme/theme_extensions.dart';

/// 任务3：正文末尾的可下载文件卡片。
///
/// 文件名 + 格式标签 + 两个独立操作：
///  - 「预览」：下载到临时目录后通过系统分享面板「用其他应用打开」；
///  - 「下载」：下载到临时目录并弹出系统保存/分享面板。
class DownloadableLinkTile extends StatefulWidget {
  const DownloadableLinkTile({
    super.key,
    required this.name,
    required this.url,
    this.headers,
  });

  final String name;
  final String url;
  final Map<String, String>? headers;

  @override
  State<DownloadableLinkTile> createState() => _DownloadableLinkTileState();
}

class _DownloadableLinkTileState extends State<DownloadableLinkTile> {
  bool _busy = false;
  String? _error;
  String? _notice;

  static String _safeFileName(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_').trim();
    return cleaned.isEmpty ? 'download' : cleaned;
  }

  /// 依据扩展名给出格式标签与图标，便于快速辨认 PDF / Word / Excel。
  _LinkFormat get _format {
    final lower = widget.name.toLowerCase();
    if (lower.endsWith('.pdf')) {
      return const _LinkFormat('PDF', Icons.picture_as_pdf_outlined);
    }
    if (lower.endsWith('.doc') || lower.endsWith('.docx')) {
      return const _LinkFormat('Word', Icons.description_outlined);
    }
    if (lower.endsWith('.xls') ||
        lower.endsWith('.xlsx') ||
        lower.endsWith('.csv')) {
      return const _LinkFormat('Excel', Icons.description_outlined);
    }
    if (lower.endsWith('.ppt') || lower.endsWith('.pptx')) {
      return const _LinkFormat('PPT', Icons.description_outlined);
    }
    if (lower.endsWith('.txt') || lower.endsWith('.md')) {
      return const _LinkFormat('文本', Icons.description_outlined);
    }
    if (lower.endsWith('.zip') ||
        lower.endsWith('.rar') ||
        lower.endsWith('.gz')) {
      return const _LinkFormat('压缩包', Icons.archive_outlined);
    }
    return const _LinkFormat('文件', Icons.insert_drive_file_outlined);
  }

  Future<File?> _download() async {
    final response = await Dio().get<List<int>>(
      widget.url,
      options: Options(
        responseType: ResponseType.bytes,
        headers: widget.headers ?? const <String, String>{},
      ),
    );
    final bytes = response.data;
    if (bytes == null || bytes.isEmpty) {
      throw FormatException('空文件');
    }
    final directory = await getTemporaryDirectory();
    final fileName = _safeFileName(widget.name);
    final file = File(
      '${directory.path}/${DateTime.now().millisecondsSinceEpoch}_$fileName',
    );
    await file.writeAsBytes(bytes, flush: true);
    return file;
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
      if (file == null || !mounted) return;
      final fileName = _safeFileName(widget.name);
      await SharePlus.instance.share(
        ShareParams(files: <XFile>[XFile(file.path, name: fileName)]),
      );
      if (mounted) {
        setState(
          () => _notice = preview ? '已打开分享面板，可保存到文件或用其他应用打开' : '已下载并可保存',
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

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final format = _format;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: theme.cardBackground,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.cardBorder),
      ),
      child: Row(
        children: <Widget>[
          Icon(format.icon, color: theme.buttonPrimary, size: 24),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  widget.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.labelStyle.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  format.label,
                  style: AppTypography.labelMediumStyle.copyWith(
                    color: theme.textSecondary,
                  ),
                ),
                if (_error != null)
                  Text(
                    _error!,
                    maxLines: 2,
                    style: AppTypography.labelMediumStyle.copyWith(
                      color: theme.error,
                    ),
                  ),
                if (_notice != null)
                  Text(
                    _notice!,
                    maxLines: 2,
                    style: AppTypography.labelMediumStyle.copyWith(
                      color: theme.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => unawaited(_run(preview: true)),
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(
                          Icons.visibility_outlined,
                          color: theme.buttonPrimary,
                          size: 21,
                        ),
                      ),
                    ),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => unawaited(_run(preview: false)),
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(
                          Icons.download_for_offline_outlined,
                          color: theme.buttonPrimary,
                          size: 21,
                        ),
                      ),
                    ),
                  ],
                ),
        ],
      ),
    );
  }
}

class _LinkFormat {
  const _LinkFormat(this.label, this.icon);

  final String label;
  final IconData icon;
}

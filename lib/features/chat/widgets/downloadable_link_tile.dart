import 'dart:io';

import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../shared/theme/theme_extensions.dart';

/// 问题4：正文里的可下载文件链接卡片。
///
/// 点击后把文件下载到临时目录，并通过 iOS 分享面板保存/转发到「文件」App。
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

  static String _safeFileName(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_').trim();
    return cleaned.isEmpty ? 'download' : cleaned;
  }

  Future<void> _downloadAndShare() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final response = await Dio().get<List<int>>(
        widget.url,
        options: Options(
          responseType: ResponseType.bytes,
          headers: widget.headers ?? const <String, String>{},
        ),
      );
      final bytes = response.data;
      if (bytes == null || bytes.isEmpty) {
        throw const FormatError('空文件');
      }
      final directory = await getTemporaryDirectory();
      final fileName = _safeFileName(widget.name);
      final file = File(
        '${directory.path}/${DateTime.now().millisecondsSinceEpoch}_$fileName',
      );
      await file.writeAsBytes(bytes, flush: true);
      await SharePlus.instance.share(
        ShareParams(files: <XFile>[XFile(file.path, name: fileName)]),
      );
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
    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _busy ? null : _downloadAndShare,
        child: Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: theme.cardBackground,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: theme.cardBorder),
          ),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.insert_drive_file_outlined,
                color: theme.buttonPrimary,
                size: 22,
              ),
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
                    if (_error != null)
                      Text(
                        _error!,
                        maxLines: 2,
                        style: AppTypography.labelMediumStyle.copyWith(
                          color: theme.error,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      Icons.download_for_offline_outlined,
                      color: theme.buttonPrimary,
                      size: 22,
                    ),
            ],
          ),
        ),
      ),
    );
  }
}

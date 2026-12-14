import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import 'file_preview_content.dart';

/// 致学超脑AI v4.4.12：资料库文件的全屏预览壳。
///
/// 风格对齐 iOS 照片/文件全屏预览：黑底、顶栏居中显示文件名 + 下拉箭头、
/// 右上蓝色“完成”、底部分享/下载图标。渲染完全复用 [FilePreviewContent]，
/// 本 widget 只负责外壳、退出与下载/分享动作，不引入第二套解析逻辑。
class FullScreenFilePreviewPage extends StatelessWidget {
  const FullScreenFilePreviewPage({
    super.key,
    required this.fileName,
    required this.contentType,
    this.bytes,
    this.text,
    this.initialPage,
    this.imagePages,
    this.unavailableText = '此文件类型暂不支持预览。',
    this.onShare,
    this.onDownload,
  });

  /// 展示在顶栏的文件名（已做 UTF-16 清洗）。
  final String fileName;

  /// MIME 类型，交给 [FilePreviewContent] 分流渲染器。
  final String contentType;

  /// 原始文件字节（HTML/MD/TXT/PDF/图片）。
  final Uint8List? bytes;

  /// 纯文本内容（无原始字节时的文本预览）。
  final String? text;

  /// PDF 初始页码；图片类作为画廊起始下标。
  final int? initialPage;

  /// 图片画廊字节列表；非空时左右滑动翻页。
  final List<Uint8List>? imagePages;

  /// 不支持预览时的占位文案。
  final String unavailableText;

  /// 底部分享回调；为空时不展示分享按钮。
  final VoidCallback? onShare;

  /// 底部下载回调；为空时不展示下载按钮。
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        surfaceTintColor: Colors.black,
        elevation: 0,
        centerTitle: true,
        leading: const SizedBox.shrink(),
        iconTheme: const IconThemeData(color: Colors.white),
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width * 0.62,
              ),
              child: Text(
                fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.keyboard_arrow_down, color: Colors.white, size: 20),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(
              l10n?.done ?? 'Done',
              style: const TextStyle(
                color: Color(0xFF0A84FF),
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: FilePreviewContent(
          fileName: fileName,
          contentType: contentType,
          bytes: bytes,
          text: text,
          initialPage: initialPage,
          imagePages: imagePages,
          fillScreen: true,
          unavailableText: unavailableText,
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              if (onShare != null)
                IconButton(
                  onPressed: onShare,
                  color: Colors.white,
                  icon: const Icon(Icons.ios_share),
                  tooltip: l10n?.shareSystemSheet ?? 'Share',
                ),
              if (onDownload != null)
                IconButton(
                  onPressed: onDownload,
                  color: Colors.white,
                  icon: const Icon(Icons.download),
                  tooltip: l10n?.download ?? 'Download',
                ),
            ],
          ),
        ),
      ),
    );
  }
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/services/raster_media_policy.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/markdown/renderer/conduit_markdown_widget.dart';

/// 统一文件预览渲染器。
///
/// 终端文件列表与聊天本地附件共用本 widget，避免 HTML/Markdown/文本/PDF/图片
/// 出现两套渲染逻辑。HTML 使用应用内 WebView 并允许加载沙盒相对资源；
/// Markdown 优先使用项目已有的 conduit_markdown 渲染管线。
class FilePreviewContent extends StatelessWidget {
  const FilePreviewContent({
    required this.fileName,
    required this.contentType,
    this.bytes,
    this.text,
    this.initialPage,
    this.unavailableText = '此文件类型暂不支持预览。',
    super.key,
  });

  final String fileName;
  final String contentType;
  final Uint8List? bytes;
  final String? text;
  final int? initialPage;
  final String unavailableText;

  String get _lowerName => fileName.toLowerCase();

  bool get _isHtml =>
      _lowerName.endsWith('.html') ||
      _lowerName.endsWith('.htm') ||
      contentType.toLowerCase().contains('html');

  bool get _isMarkdown =>
      _lowerName.endsWith('.md') ||
      _lowerName.endsWith('.markdown') ||
      contentType.toLowerCase().contains('markdown');

  bool get _isPdf =>
      _lowerName.endsWith('.pdf') || contentType.toLowerCase().contains('pdf');

  bool get _isImage =>
      _lowerName.endsWith('.png') ||
      _lowerName.endsWith('.jpg') ||
      _lowerName.endsWith('.jpeg') ||
      _lowerName.endsWith('.gif') ||
      _lowerName.endsWith('.webp') ||
      _lowerName.endsWith('.bmp') ||
      contentType.toLowerCase().startsWith('image/');

  bool get _isText {
    const textExtensions = <String>[
      '.txt',
      '.text',
      '.md',
      '.markdown',
      '.json',
      '.log',
      '.csv',
      '.yaml',
      '.yml',
      '.xml',
      '.ini',
      '.cfg',
      '.conf',
      '.toml',
      '.py',
      '.dart',
      '.js',
      '.jsx',
      '.ts',
      '.tsx',
      '.html',
      '.htm',
      '.css',
      '.scss',
      '.sh',
      '.bash',
      '.sql',
      '.properties',
      '.env',
      // v4.4.13：mermaid 默认文本降级渲染，保证产物卡片「点得开」。
      '.mermaid',
    ];
    if (textExtensions.any(_lowerName.endsWith)) return true;
    final mime = contentType.toLowerCase();
    return mime.startsWith('text/') ||
        mime.contains('json') ||
        mime.contains('xml');
  }

  /// 优先使用调用方提供的文本，其次从原始字节按 UTF-8 解码。
  String? get _decodedText {
    final source = text;
    if (source != null) return sanitizeUtf16(source);
    final raw = bytes;
    if (raw == null || raw.isEmpty) return null;
    return sanitizeUtf16(utf8.decode(raw, allowMalformed: true));
  }

  @override
  Widget build(BuildContext context) {
    if (_isPdf && bytes != null) {
      return _buildPdf(context);
    }
    if (_isMarkdown) {
      final markdown = _decodedText;
      if (markdown != null) return _buildMarkdown(context, markdown);
    }
    if (_isHtml) {
      final html = _decodedText;
      if (html != null && html.isNotEmpty) return _buildHtml(html);
    }
    if (_isText) {
      final plainText = _decodedText;
      if (plainText != null) return _buildText(context, plainText);
    }
    if (_isImage && bytes != null) {
      return _buildImage(context, bytes!);
    }
    return _buildUnavailable(context);
  }

  Widget _buildPdf(BuildContext context) {
    return SizedBox(
      width: 520,
      height: 360,
      child: PdfViewer(
        PdfDocumentRefData(
          bytes!,
          sourceName: fileName,
          key: PdfDocumentRefKey(fileName, [bytes!]),
        ),
        initialPageNumber:
            initialPage != null && initialPage! > 0 ? initialPage! : 1,
        params: const PdfViewerParams(
          buildContextMenu: AdaptiveDocumentSelectionMenu.pdf,
        ),
      ),
    );
  }

  Widget _buildMarkdown(BuildContext context, String markdown) {
    return SizedBox(
      width: 520,
      height: 360,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: context.conduitTheme.cardBackground,
          borderRadius: BorderRadius.circular(AppBorderRadius.standard),
          border: Border.all(color: context.conduitTheme.cardBorder),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Spacing.md),
          child: ConduitMarkdownWidget(data: markdown),
        ),
      ),
    );
  }

  Widget _buildHtml(String html) {
    // 以系统临时目录为 baseUrl，HTML 中的相对图片/CSS 可从同目录加载。
    final baseUrl = Uri.file(
      '${Directory.systemTemp.path}${Platform.pathSeparator}',
    ).toString();
    return SizedBox(
      width: 520,
      height: 360,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: const Color(0xFFFFFFFF),
          borderRadius: BorderRadius.circular(AppBorderRadius.standard),
          border: Border.all(color: const Color(0xFFD9D9D9)),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppBorderRadius.standard),
          child: InAppWebView(
            initialData: InAppWebViewInitialData(
              data: html,
              baseUrl: WebUri(baseUrl),
              mimeType: 'text/html',
              encoding: 'utf-8',
            ),
            initialSettings: InAppWebViewSettings(
              javaScriptEnabled: true,
              allowFileAccessFromFileURLs: true,
              allowUniversalAccessFromFileURLs: true,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildText(BuildContext context, String plainText) {
    return SizedBox(
      width: 520,
      height: 360,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: context.conduitTheme.codeBackground,
          borderRadius: BorderRadius.circular(AppBorderRadius.standard),
          border: Border.all(color: context.conduitTheme.codeBorder),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Spacing.md),
          child: SelectableText(
            plainText,
            magnifierConfiguration: nativeIosTextMagnifierConfiguration,
            style: AppTypography.codeStyle.copyWith(
              color: context.conduitTheme.codeText,
            ),
            contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
          ),
        ),
      ),
    );
  }

  Widget _buildImage(BuildContext context, Uint8List imageBytes) {
    final decodeTarget = RasterMediaPolicy.forBox(
      context,
      profile: RasterDecodeProfile.inline,
      logicalWidth: 520,
      logicalHeight: 360,
    );
    return SizedBox(
      width: 520,
      height: 360,
      child: InteractiveViewer(
        child: Image(
          image: RasterMediaPolicy.resizeProvider(
            MemoryImage(imageBytes),
            decodeTarget,
          ),
          fit: BoxFit.contain,
        ),
      ),
    );
  }

  Widget _buildUnavailable(BuildContext context) {
    return SizedBox(
      width: 420,
      child: Text(
        unavailableText,
        style: AppTypography.bodyMediumStyle.copyWith(
          color: context.conduitTheme.textSecondary,
        ),
      ),
    );
  }
}

/// 判断文件名是否属于统一预览渲染器支持的类型。
/// 聊天附件入口与终端列表共用该判定，避免出现两套扩展名规则。
bool canPreviewFileName(String fileName) {
  const previewableExtensions = <String>[
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.bmp',
    '.pdf',
    '.html',
    '.htm',
    '.md',
    '.markdown',
    '.txt',
    '.text',
    '.json',
    '.log',
    '.csv',
    '.yaml',
    '.yml',
    '.xml',
    '.ini',
    '.cfg',
    '.conf',
    '.toml',
    '.py',
    '.dart',
    '.js',
    '.jsx',
    '.ts',
    '.tsx',
    '.css',
    '.scss',
    '.sh',
    '.bash',
    '.sql',
    '.properties',
    '.env',
    // v4.4.13：mermaid 纳入可预览集合（文本降级，渲染列 P2）。
    '.mermaid',
  ];
  final lower = fileName.toLowerCase();
  return previewableExtensions.any(lower.endsWith);
}

/// 打开本地附件的统一预览入口，聊天附件与终端列表均可复用。
Future<void> showLocalFilePreview(
  BuildContext context, {
  required String filePath,
  String? displayName,
  int? initialPage,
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

  final l10n = AppLocalizations.of(context);
  final title = sanitizeUtf16(
    displayName?.isNotEmpty == true
        ? displayName!
        : file.path.split(Platform.pathSeparator).last,
  );
  await showDialog<void>(
    context: context,
    builder: (dialogContext) {
      return Dialog(
        child: SizedBox(
          width: 620,
          height: 520,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.md,
                  Spacing.md,
                  Spacing.md,
                  Spacing.xs,
                ),
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.titleMediumStyle,
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
                  child: FilePreviewContent(
                    fileName: title,
                    contentType: _contentTypeForFileName(title),
                    bytes: bytes,
                    initialPage: initialPage,
                    unavailableText:
                        l10n?.terminalPreviewUnavailable ?? '此文件类型暂不支持预览。',
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(Spacing.md),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: ConduitTextButton(
                    text: l10n?.close ?? '关闭',
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    isPrimary: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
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
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.bmp')) return 'image/bmp';
  return 'text/plain';
}

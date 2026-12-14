import 'dart:convert';
import 'dart:io' show Directory, Platform;
import 'dart:typed_data';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/services/raster_media_policy.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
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
    this.imagePages,
    this.fillScreen = false,
    this.unavailableText = '此文件类型暂不支持预览。',
    super.key,
  });

  final String fileName;
  final String contentType;
  final Uint8List? bytes;
  final String? text;

  /// PDF 初始页码；图片画廊的初始下标也复用该参数。
  final int? initialPage;

  /// 图片画廊的整组字节；非空时图片类左右滑动翻页。
  final List<Uint8List>? imagePages;

  /// 全壳预览（资料库/聊天全屏页）时铺满可用区域；旧弹框保持固定尺寸。
  final bool fillScreen;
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

  /// 统一的预览区域尺寸：弹框沿用旧尺寸，全屏页铺满。
  Widget _frame({required Widget child}) {
    if (fillScreen) return SizedBox.expand(child: child);
    return SizedBox(width: 520, height: 360, child: child);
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
    if (_isImage && imagePages != null && imagePages!.isNotEmpty) {
      return _ImageGallery(
        pages: imagePages!,
        initialPage: initialPage ?? 0,
      );
    }
    if (_isImage && bytes != null) {
      return _buildImage(context, bytes!);
    }
    return _buildUnavailable(context);
  }

  Widget _buildPdf(BuildContext context) {
    return _frame(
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
    return _frame(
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
    return _frame(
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
    return _frame(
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
    return _frame(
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
    final text = Text(
      unavailableText,
      textAlign: TextAlign.center,
      style: AppTypography.bodyMediumStyle.copyWith(
        color: context.conduitTheme.textSecondary,
      ),
    );
    if (!fillScreen) return SizedBox(width: 420, child: text);
    return Center(child: SizedBox(width: 420, child: text));
  }
}

/// 图片全屏画廊：保留 initialPage 指定的起始下标，支持左右滑动翻页。
class _ImageGallery extends StatefulWidget {
  const _ImageGallery({required this.pages, required this.initialPage});

  final List<Uint8List> pages;
  final int initialPage;

  @override
  State<_ImageGallery> createState() => _ImageGalleryState();
}

class _ImageGalleryState extends State<_ImageGallery> {
  late final PageController _controller;

  @override
  void initState() {
    super.initState();
    final index = widget.initialPage
        .clamp(0, widget.pages.length - 1)
        .toInt();
    _controller = PageController(initialPage: index);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PageView.builder(
      controller: _controller,
      itemCount: widget.pages.length,
      itemBuilder: (context, index) {
        final decodeTarget = RasterMediaPolicy.forBox(
          context,
          profile: RasterDecodeProfile.inline,
          logicalWidth: MediaQuery.sizeOf(context).width,
          logicalHeight: MediaQuery.sizeOf(context).height,
        );
        return InteractiveViewer(
          child: Image(
            image: RasterMediaPolicy.resizeProvider(
              MemoryImage(widget.pages[index]),
              decodeTarget,
            ),
            fit: BoxFit.contain,
          ),
        );
      },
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
    // 文档类附件：iOS 交给系统 QuickLook 保真预览，其它平台走全屏降级壳。
    '.doc',
    '.docx',
    '.xls',
    '.xlsx',
    '.ppt',
    '.pptx',
    '.rtf',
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

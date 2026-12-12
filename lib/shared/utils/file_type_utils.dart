import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

/// 致学超脑AI：文件类型徽章（彩色圆角方块 + 白色后缀标签）的规格。
class _FileBadgeSpec {
  const _FileBadgeSpec(this.label, this.color);

  /// 方块上的白色粗体标签，通常是三个大写字母（如 `PNG`、`DOC`、`PDF`）。
  final String label;

  /// 方块底色。
  final Color color;
}

/// Utilities for file type detection, icon selection, and formatting.
///
/// Provides platform-aware icon selection (Cupertino on iOS, Material
/// elsewhere), file type detection by extension, and human-readable
/// file size formatting.
class FileTypeUtils {
  FileTypeUtils._();

  /// Audio file extensions (lowercase, with leading dot).
  static const Set<String> _audioExtensions = {
    '.mp3',
    '.wav',
    '.flac',
    '.m4a',
    '.aac',
  };

  /// Image file extensions (lowercase, with leading dot).
  static const Set<String> _imageExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.gif',
    '.webp',
    '.bmp',
    '.heic',
    '.heif',
    '.dng',
    '.raw',
    '.cr2',
    '.nef',
    '.arw',
    '.orf',
    '.rw2',
  };

  /// Video file extensions (lowercase, with leading dot).
  static const Set<String> _videoExtensions = {'.mp4', '.avi', '.mov', '.mkv'};

  /// 致学超脑AI：资料库彩色文件图标分类（均为小写、带前导点）。
  static const Set<String> pdfExtensions = {'.pdf'};
  static const Set<String> wordExtensions = {'.doc', '.docx', '.odt', '.rtf'};
  static const Set<String> excelExtensions = {
    '.xls',
    '.xlsx',
    '.csv',
    '.ods',
  };
  static const Set<String> slideExtensions = {'.ppt', '.pptx', '.odp'};
  static const Set<String> htmlExtensions = {'.html', '.htm', '.xhtml'};
  static const Set<String> markdownExtensions = {'.md', '.markdown', '.mdx'};
  static const Set<String> textExtensions = {'.txt', '.text', '.log', '.json', '.xml', '.yaml', '.yml'};
  static const Set<String> archiveExtensions = {
    '.zip',
    '.rar',
    '.7z',
    '.tar',
    '.gz',
    '.tgz',
  };

  /// Whether the extension represents an audio file.
  ///
  /// The [extension] should be lowercase with a leading dot (e.g. `.mp3`).
  static bool isAudio(String extension) => _audioExtensions.contains(extension);

  /// Whether the extension represents an image file.
  ///
  /// The [extension] should be lowercase with a leading dot (e.g. `.png`).
  static bool isImage(String extension) => _imageExtensions.contains(extension);

  /// Whether the extension represents a video file.
  ///
  /// The [extension] should be lowercase with a leading dot (e.g. `.mp4`).
  static bool isVideo(String extension) => _videoExtensions.contains(extension);

  /// Returns a platform-aware icon for the given file [extension].
  ///
  /// Uses Cupertino icons on iOS and Material icons on other platforms.
  /// The [extension] should be lowercase with a leading dot.
  ///
  /// 致学超脑AI：扩展名覆盖 PDF/Word/Excel/PPT/HTML/MD 等资料库常见类型，
  /// 让不同文件在列表里一眼可辨。
  static IconData iconForExtension(String extension) {
    if (pdfExtensions.contains(extension)) {
      return Platform.isIOS ? CupertinoIcons.doc : Icons.picture_as_pdf_rounded;
    }
    if (wordExtensions.contains(extension)) {
      return Platform.isIOS
          ? CupertinoIcons.doc_text_fill
          : Icons.description_rounded;
    }
    if (excelExtensions.contains(extension)) {
      return Platform.isIOS ? CupertinoIcons.table_fill : Icons.table_chart_rounded;
    }
    if (slideExtensions.contains(extension)) {
      return Platform.isIOS
          ? CupertinoIcons.rectangle_on_rectangle_angled
          : Icons.slideshow_rounded;
    }
    if (htmlExtensions.contains(extension)) {
      return Platform.isIOS ? CupertinoIcons.globe : Icons.html_rounded;
    }
    if (markdownExtensions.contains(extension) ||
        textExtensions.contains(extension)) {
      return Platform.isIOS
          ? CupertinoIcons.doc_text
          : Icons.article_outlined;
    }
    if (archiveExtensions.contains(extension)) {
      return Platform.isIOS
          ? CupertinoIcons.archivebox_fill
          : Icons.folder_zip_rounded;
    }
    if (isAudio(extension)) {
      return Platform.isIOS
          ? CupertinoIcons.waveform
          : Icons.audio_file_rounded;
    }
    if (isImage(extension)) {
      return Platform.isIOS ? CupertinoIcons.photo : Icons.image_rounded;
    }
    if (isVideo(extension)) {
      return Platform.isIOS
          ? CupertinoIcons.videocam_fill
          : Icons.video_file_rounded;
    }
    return Platform.isIOS
        ? CupertinoIcons.doc_fill
        : Icons.insert_drive_file_rounded;
  }

  /// Returns a color representing the file type category.
  ///
  /// 致学超脑AI：PDF 红、Word 蓝、Excel 绿、图片青、HTML 橙、MD 紫……
  /// 与 WorkBuddy「我的资料」的彩色文件图标一致；未知类型用 [fallback]。
  static Color colorForExtension(String extension, {required Color fallback}) {
    if (pdfExtensions.contains(extension)) return Colors.red;
    if (wordExtensions.contains(extension)) return Colors.blue;
    if (excelExtensions.contains(extension)) return Colors.green;
    if (slideExtensions.contains(extension)) return Colors.deepOrange;
    if (htmlExtensions.contains(extension)) return Colors.orange;
    if (markdownExtensions.contains(extension)) return Colors.indigo;
    if (textExtensions.contains(extension)) return Colors.blueGrey;
    if (archiveExtensions.contains(extension)) return Colors.brown;
    if (isAudio(extension)) return Colors.orange;
    if (isImage(extension)) return Colors.teal;
    if (isVideo(extension)) return Colors.pink;
    return fallback;
  }

  /// 致学超脑AI：文件徽章的「标签 + 底色」映射表。
  ///
  /// 键为带前导点的小写后缀；取值集中管理，供文件列表的彩色方块徽章使用，
  /// 不影响现有的 [iconForExtension] / [colorForExtension] 调用方。
  static const Map<String, _FileBadgeSpec> _badgeSpecs = {
    // 图片：PNG 亮绿、JPG 橙、GIF 青绿、WEBP 浅蓝、SVG 紫。
    '.png': _FileBadgeSpec('PNG', Color(0xFF2FBF71)),
    '.jpg': _FileBadgeSpec('JPG', Color(0xFFFF9500)),
    '.jpeg': _FileBadgeSpec('JPG', Color(0xFFFF9500)),
    '.gif': _FileBadgeSpec('GIF', Color(0xFF00B8A9)),
    '.webp': _FileBadgeSpec('WEBP', Color(0xFF29B6F6)),
    '.svg': _FileBadgeSpec('SVG', Color(0xFF8E5CF7)),
    '.bmp': _FileBadgeSpec('BMP', Color(0xFF26A69A)),
    '.heic': _FileBadgeSpec('HEIC', Color(0xFF26A69A)),
    '.heif': _FileBadgeSpec('HEIC', Color(0xFF26A69A)),
    '.dng': _FileBadgeSpec('DNG', Color(0xFF26A69A)),
    '.raw': _FileBadgeSpec('RAW', Color(0xFF26A69A)),
    '.cr2': _FileBadgeSpec('CR2', Color(0xFF26A69A)),
    '.nef': _FileBadgeSpec('NEF', Color(0xFF26A69A)),
    '.arw': _FileBadgeSpec('ARW', Color(0xFF26A69A)),
    '.orf': _FileBadgeSpec('ORF', Color(0xFF26A69A)),
    '.rw2': _FileBadgeSpec('RW2', Color(0xFF26A69A)),
    // 文档：DOC 蓝、TXT 灰蓝、MD 靛蓝、RTF 深蓝。
    '.doc': _FileBadgeSpec('DOC', Color(0xFF4285F4)),
    '.docx': _FileBadgeSpec('DOC', Color(0xFF4285F4)),
    '.odt': _FileBadgeSpec('DOC', Color(0xFF4285F4)),
    '.rtf': _FileBadgeSpec('RTF', Color(0xFF4A7FD0)),
    '.txt': _FileBadgeSpec('TXT', Color(0xFF78909C)),
    '.text': _FileBadgeSpec('TXT', Color(0xFF78909C)),
    '.log': _FileBadgeSpec('TXT', Color(0xFF78909C)),
    '.md': _FileBadgeSpec('MD', Color(0xFF5C6BC0)),
    '.markdown': _FileBadgeSpec('MD', Color(0xFF5C6BC0)),
    '.mdx': _FileBadgeSpec('MD', Color(0xFF5C6BC0)),
    // PDF：红。
    '.pdf': _FileBadgeSpec('PDF', Color(0xFFEA4335)),
    // 表格：XLS 深绿、CSV 绿。
    '.xls': _FileBadgeSpec('XLS', Color(0xFF1E8E3E)),
    '.xlsx': _FileBadgeSpec('XLS', Color(0xFF1E8E3E)),
    '.ods': _FileBadgeSpec('XLS', Color(0xFF1E8E3E)),
    '.csv': _FileBadgeSpec('CSV', Color(0xFF0F9D58)),
    // 演示：PPT 橙红。
    '.ppt': _FileBadgeSpec('PPT', Color(0xFFFF6D00)),
    '.pptx': _FileBadgeSpec('PPT', Color(0xFFFF6D00)),
    '.odp': _FileBadgeSpec('PPT', Color(0xFFFF6D00)),
    // 压缩：ZIP 琥珀黄、RAR 紫、其它棕。
    '.zip': _FileBadgeSpec('ZIP', Color(0xFFF5A623)),
    '.rar': _FileBadgeSpec('RAR', Color(0xFF9C27B0)),
    '.7z': _FileBadgeSpec('7Z', Color(0xFF8D6E63)),
    '.tar': _FileBadgeSpec('TAR', Color(0xFF8D6E63)),
    '.gz': _FileBadgeSpec('GZ', Color(0xFF8D6E63)),
    '.tgz': _FileBadgeSpec('TGZ', Color(0xFF8D6E63)),
    // 音频：粉。
    '.mp3': _FileBadgeSpec('MP3', Color(0xFFEC407A)),
    '.wav': _FileBadgeSpec('WAV', Color(0xFFEC407A)),
    '.flac': _FileBadgeSpec('FLAC', Color(0xFFEC407A)),
    '.m4a': _FileBadgeSpec('M4A', Color(0xFFEC407A)),
    '.aac': _FileBadgeSpec('AAC', Color(0xFFEC407A)),
    // 视频：深紫。
    '.mp4': _FileBadgeSpec('MP4', Color(0xFF7E57C2)),
    '.mov': _FileBadgeSpec('MOV', Color(0xFF7E57C2)),
    '.avi': _FileBadgeSpec('AVI', Color(0xFF7E57C2)),
    '.mkv': _FileBadgeSpec('MKV', Color(0xFF7E57C2)),
    // 代码 / 其它：JSON 琥珀、PY Python 蓝、HTML 橙红。
    '.json': _FileBadgeSpec('JSON', Color(0xFFFB8C00)),
    '.xml': _FileBadgeSpec('XML', Color(0xFFFB8C00)),
    '.yaml': _FileBadgeSpec('YAML', Color(0xFFFB8C00)),
    '.yml': _FileBadgeSpec('YAML', Color(0xFFFB8C00)),
    '.py': _FileBadgeSpec('PY', Color(0xFF3776AB)),
    '.dart': _FileBadgeSpec('DART', Color(0xFF0175C2)),
    '.js': _FileBadgeSpec('JS', Color(0xFFE6A700)),
    '.ts': _FileBadgeSpec('TS', Color(0xFF3178C6)),
    '.html': _FileBadgeSpec('HTML', Color(0xFFE44D26)),
    '.htm': _FileBadgeSpec('HTML', Color(0xFFE44D26)),
    '.xhtml': _FileBadgeSpec('HTML', Color(0xFFE44D26)),
    '.css': _FileBadgeSpec('CSS', Color(0xFF2965F1)),
    '.sh': _FileBadgeSpec('SH', Color(0xFF4CAF50)),
    '.sql': _FileBadgeSpec('SQL', Color(0xFF009688)),
  };

  /// 返回文件徽章上的白色粗体标签。
  ///
  /// 已知类型返回归一化标签（`.docx` → `DOC`、`.jpeg` → `JPG`、
  /// `.xlsx` → `XLS`、`.pptx` → `PPT`）；未知但有后缀时返回实际后缀的大写
  /// 形式（最多 4 个字母）；无后缀返回 `FILE`。[extension] 为带前导点的
  /// 小写后缀。
  static String badgeLabelForExtension(String extension) {
    final ext = extension.toLowerCase();
    final spec = _badgeSpecs[ext];
    if (spec != null) return spec.label;
    if (ext.isEmpty || ext == '.') return 'FILE';
    final raw = ext.substring(1).toUpperCase();
    return raw.length > 4 ? raw.substring(0, 4) : raw;
  }

  /// 返回文件徽章的底色；未知类型使用 [fallback]（中性灰）。
  static Color badgeColorForExtension(
    String extension, {
    required Color fallback,
  }) {
    return _badgeSpecs[extension.toLowerCase()]?.color ?? fallback;
  }

  /// Extracts the file extension from a filename.
  ///
  /// Returns the lowercase extension with a leading dot, or an empty
  /// string if the filename has no extension.
  static String extensionFromName(String filename) {
    final dotIndex = filename.lastIndexOf('.');
    if (dotIndex < 0 || dotIndex == filename.length - 1) return '';
    return filename.substring(dotIndex).toLowerCase();
  }

  /// Returns an emoji icon representing the file type.
  ///
  /// The [extension] should be lowercase with a leading dot.
  /// Uses [imageExtensions] to check image formats when provided,
  /// otherwise falls back to the built-in [_imageExtensions] set.
  static String emojiForExtension(
    String extension, {
    Set<String>? imageExtensions,
  }) {
    // Documents
    if (const {'.pdf', '.doc', '.docx'}.contains(extension)) {
      return '\u{1F4C4}';
    }
    if (const {'.xls', '.xlsx', '.ppt', '.pptx'}.contains(extension)) {
      return '\u{1F4CA}';
    }

    // Images
    final images = imageExtensions ?? _imageExtensions;
    if (images.contains(extension)) return '\u{1F5BC}\uFE0F';

    // Code
    if (const {
      '.js',
      '.ts',
      '.py',
      '.dart',
      '.java',
      '.cpp',
    }.contains(extension)) {
      return '\u{1F4BB}';
    }
    if (const {'.html', '.css', '.json', '.xml'}.contains(extension)) {
      return '\u{1F310}';
    }

    // Archives
    if (const {'.zip', '.rar', '.7z', '.tar', '.gz'}.contains(extension)) {
      return '\u{1F4E6}';
    }

    // Media
    if (isAudio(extension)) return '\u{1F3B5}';
    if (isVideo(extension)) return '\u{1F3AC}';

    return '\u{1F4CE}';
  }
}

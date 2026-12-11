import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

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

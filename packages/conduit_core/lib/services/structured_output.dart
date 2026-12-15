import 'dart:convert';

import '../utils/unicode_prefix.dart';

/// Typed representation of Open WebUI structured `output` items.
///
/// These blocks keep protocol parsing separate from UI string rendering. Raw
/// `output` maps can still be stored on messages for round-trip compatibility.
sealed class StructuredOutputBlock {
  const StructuredOutputBlock();
}

final class StructuredOutputTextBlock extends StructuredOutputBlock {
  const StructuredOutputTextBlock({required this.text});

  final String text;
}

final class StructuredOutputReasoningBlock extends StructuredOutputBlock {
  const StructuredOutputReasoningBlock({
    required this.text,
    required this.done,
    this.duration,
  });

  final String text;
  final bool done;
  final String? duration;
}

final class StructuredOutputToolCallBlock extends StructuredOutputBlock {
  const StructuredOutputToolCallBlock({
    required this.id,
    required this.name,
    required this.arguments,
    required this.done,
    this.status,
    this.result,
    this.files,
    this.embeds,
    this.runningLabel,
    this.completedLabel,
    this.toolId,
    this.nameIsTitle = false,
  });

  final String id;
  final String name;
  final Object? arguments;
  final bool done;
  final String? status;
  final Object? result;
  final Object? files;
  final Object? embeds;

  /// What the call is doing, in the user's language, as the model described
  /// it for Open WebUI 0.13.1's tool call labels; null without one.
  final String? runningLabel;

  /// What the call did, likewise; null without one.
  final String? completedLabel;

  /// The server's id for one of its own tools (`builtin:execute_code`), as
  /// Open WebUI writes it for a call it marks `tool_type: builtin`; null for
  /// any other call, whose name a user's tool may share.
  final String? toolId;

  /// [name] is a title the model wrote (a sub-agent's task), to show as
  /// written, not a tool's id to read as words.
  final bool nameIsTitle;
}

/// An image the model made itself, as a Responses API `image_generation_call`
/// carries it: a `data:` URL.
final class StructuredOutputImageBlock extends StructuredOutputBlock {
  const StructuredOutputImageBlock({required this.url, this.description});

  final String url;

  /// The prompt the image was made from (`revised_prompt`), which describes
  /// it for screen readers; null when the call gave none.
  final String? description;
}

final class StructuredOutputCodeInterpreterBlock extends StructuredOutputBlock {
  const StructuredOutputCodeInterpreterBlock({
    required this.code,
    required this.language,
    required this.done,
    this.duration,
    this.output,
    this.files,
  });

  final String code;
  final String language;
  final bool done;
  final String? duration;
  final Object? output;

  /// v4.4.12：code interpreter 生成的产物文件（tool result 的 files 字段）。
  /// 保留原始形态，由 [generatedChatFiles] 统一归一化。
  final Object? files;
}

List<StructuredOutputBlock> parseOpenWebUIStructuredOutput(
  List<dynamic> output,
) {
  if (output.isEmpty) return const [];

  final toolOutputs = <String, Map<String, dynamic>>{};
  for (final item in output) {
    if (item is Map &&
        (item['type']?.toString() == 'function_call_output' ||
            item['type']?.toString() == 'custom_tool_call_output')) {
      final callId = item['call_id']?.toString() ?? item['id']?.toString();
      if (callId != null && callId.isNotEmpty) {
        toolOutputs[callId] = _coerceJsonMap(item);
      }
    }
  }

  final blocks = <StructuredOutputBlock>[];
  for (var index = 0; index < output.length; index++) {
    final rawItem = output[index];
    if (rawItem is! Map) continue;

    final item = _coerceJsonMap(rawItem);
    final itemType = item['type']?.toString() ?? '';
    switch (itemType) {
      case 'message':
        final text = _messageTextFromOutputItem(item);
        if (text.trim().isNotEmpty) {
          blocks.add(StructuredOutputTextBlock(text: text));
        }
      case 'reasoning':
        final text = _reasoningTextFromOutputItem(item);
        final done = _isReasoningDone(item, index, output.length);
        // Keep the same detail item through completion, even when a provider
        // only exposes the duration and never releases its reasoning text.
        blocks.add(
          StructuredOutputReasoningBlock(
            text: text,
            done: done,
            duration: item['duration']?.toString(),
          ),
        );
      case 'function_call':
      case 'custom_tool_call':
        if (itemType == 'function_call' &&
            item['name'] == 'ask_user' &&
            (item['status'] == 'pending' || item['status'] == 'in_progress')) {
          continue;
        }
        if (itemType == 'function_call' && _isHiddenToolCall(item)) continue;
        final callId =
            item['call_id']?.toString() ?? item['id']?.toString() ?? '';
        final resultItem = toolOutputs[callId];
        final labels = item['display_labels'];
        blocks.add(
          StructuredOutputToolCallBlock(
            id: callId,
            name: _toolName(item, itemType),
            nameIsTitle: _isSubAgentCall(item, itemType),
            arguments: _shownToolArguments(
              item['arguments'] ?? item['input'] ?? '',
            ),
            runningLabel: _label(labels is Map ? labels['running'] : null),
            completedLabel:
                _label(labels is Map ? labels['completed'] : null) ??
                _label(item['display_label']),
            status: itemType == 'function_call'
                ? item['status']?.toString() ?? ''
                : null,
            done:
                resultItem != null ||
                _isDoneStatus(item['status'], includeCompleted: false),
            result: resultItem?['output'] ?? resultItem?['content'],
            files: resultItem?['files'],
            embeds: resultItem?['embeds'],
            toolId: item['tool_type'] == 'builtin' && item['tool_id'] is String
                ? item['tool_id'] as String
                : null,
          ),
        );
      case 'function_call_output':
      case 'custom_tool_call_output':
        continue;
      case 'web_search_call':
      case 'file_search_call':
      case 'computer_call':
        blocks.add(
          StructuredOutputToolCallBlock(
            id: item['id']?.toString() ?? '',
            name: _openAiToolName(itemType),
            arguments: '',
            done: _isOpenAiToolDone(item, index, output.length),
            result: _openAiToolSummary(item),
          ),
        );
      case 'image_generation_call':
        final result = item['result'];
        if (result is String && result.isNotEmpty) {
          final format = item['output_format']?.toString();
          final revisedPrompt = item['revised_prompt'];
          blocks.add(
            StructuredOutputImageBlock(
              url: result.startsWith('data:')
                  ? result
                  : 'data:image/${format == null || format.isEmpty ? 'png' : format};base64,$result',
              description: revisedPrompt is String && revisedPrompt.isNotEmpty
                  ? revisedPrompt
                  : null,
            ),
          );
        }
      case 'code_interpreter':
      case 'open_webui:code_interpreter':
        // v4.4.12：Dart 的 switch case body 作用域独立，不能引用 function_call
        // 分支里的 resultItem；在这里按本条目的 callId 自行解析 tool result。
        final icCallId =
            item['call_id']?.toString() ?? item['id']?.toString();
        final icResult = icCallId != null ? toolOutputs[icCallId] : null;
        blocks.add(
          StructuredOutputCodeInterpreterBlock(
            code: item['code']?.toString() ?? '',
            language:
                (item['lang'] ?? item['language'])?.toString() ?? 'python',
            done: _isCodeInterpreterDone(item, index, output.length),
            duration: item['duration']?.toString(),
            output: item['output'],
            // v4.4.12：解析 code interpreter 的 files，兼容 result 的 files。
            files: item['files'] ?? icResult?['files'],
          ),
        );
      default:
        final text = _messageTextFromOutputItem(item);
        if (text.trim().isNotEmpty) {
          blocks.add(StructuredOutputTextBlock(text: text));
        }
    }
  }

  return List<StructuredOutputBlock>.unmodifiable(blocks);
}

/// Where a compaction Open WebUI's server ran for an answer stands.
enum OutputCompactionStage { running, failed, done }

/// A compaction in an answer's `output` (Open WebUI's
/// `open_webui:context_compaction` item): its place among the items, where
/// it stands, and the summary it made (empty without one).
typedef OutputCompaction = ({
  int index,
  OutputCompactionStage stage,
  String summary,
});

/// The compactions in [output], in order, read as the web client's
/// `buildOutputDisplayItems` reads them: `in_progress` and `failed` as they
/// are, any other status as done, a summary only when it is text.
List<OutputCompaction> outputCompactions(List<dynamic>? output) => [
  if (output != null)
    for (var index = 0; index < output.length; index++)
      if (output[index] case final Map item
          when item['type'] == 'open_webui:context_compaction')
        (
          index: index,
          stage: switch (item['status']) {
            'in_progress' => OutputCompactionStage.running,
            'failed' => OutputCompactionStage.failed,
            _ => OutputCompactionStage.done,
          },
          summary: item['summary'] is String ? item['summary'] as String : '',
        ),
];

/// 文件 id 可能出现在 /content 之后带 token 的 URL 里；锚点只约束到路径，
/// 忽略 query/fragment，否则带签名的下载链接会提取不出 id 而被丢掉。
final RegExp _openWebUiFilePath = RegExp(
  r'/api/v1/files/([^/?#]+)(?:/content)?/?(?:[?#].*)?$',
);

/// The files a model showed in the chat with Open WebUI's `display_file` tool
/// (0.12.5+), in [output] order, each once, as entries of a message's file
/// list. The tool tells the model the user already sees the file, so it must
/// be shown with the reply. A terminal's file opens in the terminal pane
/// instead and is not among them.
List<Map<String, dynamic>> displayedChatFiles(List<dynamic>? output) {
  if (output == null || output.isEmpty) return const [];
  final results = <String, Map<String, dynamic>>{};
  final resultItems = <Map<String, dynamic>>[];
  for (final item in output) {
    if (item is! Map) continue;
    final type = item['type']?.toString();
    if (type == 'function_call_output' ||
        type == 'custom_tool_call_output') {
      final result = _coerceJsonMap(item);
      resultItems.add(result);
      final callId = result['call_id']?.toString() ?? result['id']?.toString();
      if (callId != null && callId.isNotEmpty) results[callId] = result;
    }
  }

  final files = <Map<String, dynamic>>[];
  final seen = <String>{};

  void add(Map<String, dynamic>? file) {
    if (file == null) return;
    final key = _fileIdentity(file);
    if (key.isEmpty || !seen.add(key)) return;
    files.add(file);
  }

  for (final item in output) {
    if (item is! Map) continue;
    final type = item['type']?.toString();
    if (type != 'function_call' && type != 'custom_tool_call') continue;
    final call = _coerceJsonMap(item);
    final callId = call['call_id']?.toString() ?? call['id']?.toString();
    add(_displayedChatFile(call, callId != null ? results[callId] : null));
  }

  // 老版本/不同工具实现会省略调用条目，或把调用名写成带前缀的形式；
  // display_file 结果自带足够的身份信息，直接扫描结果可以避免整块丢失。
  for (final result in resultItems) {
    add(_displayedResultFile(result));
  }
  return files;
}

/// 直接把一条工具结果当作 display_file 的结果解析，不依赖调用条目。
Map<String, dynamic>? _displayedResultFile(Map<String, dynamic> result) {
  final parsed = _jsonValue(
    _toolResultText(result['output'] ?? result['content'] ?? result['result']),
  );
  if (parsed is! Map || !_isDisplayedFilePayload(parsed)) return null;
  return _displayedFileEntry(_coerceJsonMap(parsed));
}

bool _isDisplayedFilePayload(Map<dynamic, dynamic> parsed) {
  final type = parsed['type']?.toString();
  if (type != 'file' && type != 'image' && type != 'video') return false;
  if (parsed['exists'] == false) return false;
  final source = parsed['source']?.toString();
  if (source != null && source.isNotEmpty && source != 'open_webui') {
    return false;
  }
  return parsed['displayed'] == true ||
      parsed['full_path'] != null ||
      parsed['path'] != null ||
      parsed['url'] != null;
}

Map<String, dynamic>? _displayedFileEntry(Map<String, dynamic> parsed) {
  final path = (parsed['path'] ??
          parsed['full_path'] ??
          parsed['url'] ??
          parsed['file_path'])
      ?.toString()
      .trim();
  if (path == null || path.isEmpty) return null;
  final id = _openWebUiFilePath.firstMatch(path)?.group(1) ?? path;
  final rawType = parsed['content_type'] ?? parsed['mime_type'];
  final contentType = rawType is String ? rawType : null;
  final nested = parsed['file'];
  final name = (parsed['name'] ??
      parsed['filename'] ??
      (nested is Map ? nested['filename'] ?? nested['name'] : null));
  final declaredType = parsed['type']?.toString();
  return <String, dynamic>{
    'type': switch (declaredType) {
      'image' => 'image',
      'video' => 'video',
      _ => (contentType?.startsWith('image/') ?? false)
          ? 'image'
          : (contentType?.startsWith('video/') ?? false)
          ? 'video'
          : 'file',
    },
    'id': id,
    'name': name?.toString() ?? id.split('/').last,
    'filename': name?.toString() ?? id.split('/').last,
    'url': path,
    if (contentType != null && contentType.isNotEmpty)
      'content_type': contentType,
    if (parsed['size'] is num) 'size': parsed['size'],
  };
}

/// v4.4.12：扫描 [output] 中所有工具产物的 files，归一化为消息文件条目。
///
/// 覆盖两类来源：
/// 1. code_interpreter / function_call 等条目自身的 `files` 字段；
/// 2. function_call_output / custom_tool_call_output 结果里的 `files`，
///    包括嵌在 `output`/`content` JSON 文本中的 files。
///
/// 每条返回 `{id, name, filename, url, content_type?, size?}`，字段与
/// 工具条目里可能承载产物的容器字段名。Open WebUI 各版本与第三方工具
/// 写法不一，v4.4.15 补齐 0.14.x 常见别名，统一由 [generatedChatFiles] 扫描。
const List<String> _generatedFileContainerKeys = <String>[
  'files',
  'file',
  'output_files',
  'outputFiles',
  'generated_files',
  'generatedFiles',
  'created_files',
  'result_files',
  'saved_files',
  'artifacts',
  'images',
  'videos',
  'attachments',
];

/// 工具结果里可能嵌着 payload / 文件的字段名（含 0.14.x 的 response/message）。
const List<String> _generatedPayloadKeys = <String>[
  'output',
  'content',
  'result',
  'data',
  'payload',
  'metadata',
  'meta',
  'text',
  'response',
  'message',
  'tool_result',
  'toolResult',
];

/// [displayedChatFiles] 对齐，供 UI 与三来源统一去重。
List<Map<String, dynamic>> generatedChatFiles(List<dynamic>? output) {
  if (output == null || output.isEmpty) return const <Map<String, dynamic>>[];

  final files = <Map<String, dynamic>>[];
  final seen = <String>{};

  void addFile(Map<String, dynamic> entry) {
    final file = _generatedChatFile(entry);
    if (file == null) return;
    final identity = _fileIdentity(file);
    if (identity.isEmpty || !seen.add(identity)) return;
    files.add(file);
  }

  void collect(Object? raw, {int depth = 0}) {
    // v4.4.15：产物可能被多层 payload 包裹（message > metadata > tool_result
    // > output > input_text > JSON），深度上限从 8 提到 12 以覆盖真实链路。
    if (depth > 12) return;
    if (raw == null) return;
    if (raw is String) {
      final decoded = _jsonValue(raw);
      if (decoded != null && decoded != raw) collect(decoded, depth: depth + 1);
      return;
    }
    if (raw is List) {
      for (final item in raw) {
        collect(item, depth: depth + 1);
      }
      return;
    }
    if (raw is! Map) return;
    final map = _coerceJsonMap(raw);

    // 关键：任一 Map（不只工具结果）只要带 files 类字段，其文件都要收下。
    // v4.4.14 只从 output 顶层条目取固定字段，遗漏了嵌套 payload 里的
    // files（如消息 content 的 function_call_output 包着的产物）。
    for (final key in _generatedFileContainerKeys) {
      if (!map.containsKey(key)) continue;
      for (final entry in _generatedFileEntries(map[key])) {
        addFile(entry);
      }
    }

    // 单个文件描述符可能直接出现在数组里（code_interpreter 的 files 元素、
    // display_file 的返回项），而不是被某个 files 键包住；collect(List) 把
    // 它们逐个送进来时要能就地归一化，否则整块丢失。
    if (_looksLikeFileDescriptor(map)) addFile(map);

    // 工具结果常把 payload 嵌在 output/content/result 的文本里。
    // 工具结果的正文常是 [{type: input_text, text: '<json>'}]；漏掉 text
    // 会让真实产物整块丢失（AI 说“附件在下面”却没有卡片）。
    for (final key in _generatedPayloadKeys) {
      if (!map.containsKey(key)) continue;
      collect(map[key], depth: depth + 1);
    }
  }

  // 直接遍历整个 output：每个条目都交给 collect，由它递归任意层级后统一
  // 收文件。旧实现只扫 output 顶层的一串固定字段，任何一层包装（例如
  // function_call_output 的 output 数组里 [{type: input_text, text:<json>}]
  // 再嵌 files）只要字段名不在白名单里就整块漏掉。
  // 顶层每个条目都递归，配对调用/结果条目都在 output 内，无需按 call_id 配对。
  for (final item in output) {
    collect(item);
  }
  return files;
}

/// 判断一个 Map 是否本身就是一个文件描述符（而非带 files 的容器或工具条目）。
///
/// 以前 collect 只在遇到 files 容器字段时才归一化文件；当文件描述符作为
/// 裸元素出现在数组里（code_interpreter 的 files 元素、工具结果直接返回的
/// 文件项）时会被跳过。这里用「有文件名 + 有 id/url 之一」识别它们，
/// 并排除消息/工具条目本身，避免误收。
bool _looksLikeFileDescriptor(Map<String, dynamic> map) {
  final type = map['type']?.toString();
  if (type == 'message' ||
      type == 'reasoning' ||
      type == 'function_call' ||
      type == 'function_call_output' ||
      type == 'custom_tool_call' ||
      type == 'custom_tool_call_output' ||
      type == 'code_interpreter' ||
      type == 'open_webui:code_interpreter' ||
      type == 'web_search_call' ||
      type == 'file_search_call' ||
      type == 'computer_call' ||
      type == 'image_generation_call' ||
      type == 'open_webui:context_compaction' ||
      type == 'input_text' ||
      type == 'output_text' ||
      type == 'input_image' ||
      type == 'output_image') {
    return false;
  }
  // 工具条目的 arguments 是模型输入，不是文件；带此键的都不是描述符。
  if (map.containsKey('arguments')) return false;
  // 与 displayedChatFiles 语义一致：不存在的文件、terminal 的文件不是聊天产物。
  if (map['exists'] == false) return false;
  final source = map['source']?.toString();
  if (source != null && source.isNotEmpty && source != 'open_webui') {
    return false;
  }

  final hasName = map['filename'] != null ||
      map['file_name'] != null ||
      map['name'] != null;
  final hasLocator = map['id'] != null ||
      map['file_id'] != null ||
      map['fileId'] != null ||
      map['attachment_id'] != null ||
      map['output_file_id'] != null ||
      map['url'] != null ||
      map['path'] != null ||
      map['file_path'] != null ||
      map['full_path'] != null ||
      map['download_url'] != null ||
      map['href'] != null ||
      map['link'] != null ||
      map['file'] is Map;
  return hasName && hasLocator;
}

/// 产物去重的统一身份：优先文件 id，其次去掉 query/fragment 的 URL。
String _fileIdentity(Map<String, dynamic> file) {
  final rawId = file['id']?.toString().trim();
  if (rawId != null && rawId.isNotEmpty) {
    return _openWebUiFilePath.firstMatch(rawId)?.group(1) ?? rawId;
  }
  final rawUrl = file['url']?.toString().trim();
  if (rawUrl == null || rawUrl.isEmpty) return '';
  return _openWebUiFilePath.firstMatch(rawUrl)?.group(1) ??
      rawUrl.split(RegExp(r'[?#]')).first;
}

/// 把 files 字段的多种形态（Map / List / JSON 字符串）统一成 Map 列表。
List<Map<String, dynamic>> _generatedFileEntries(Object? raw) {
  if (raw == null) return const <Map<String, dynamic>>[];
  Object? value = raw;
  if (value is String) value = _jsonValue(value);
  if (value is Map) value = <dynamic>[value];
  if (value is! List) return const <Map<String, dynamic>>[];

  final entries = <Map<String, dynamic>>[];
  for (final item in value) {
    var current = item;
    if (current is String) current = _jsonValue(current);
    if (current is Map) entries.add(_coerceJsonMap(current));
  }
  return entries;
}

/// 把单个产物文件条目归一化成消息文件条目；无法定位 id/url 时返回 null。
Map<String, dynamic>? _generatedChatFile(Map<String, dynamic> raw) {
  // Open WebUI 的文件描述符常把真实记录嵌在 `file` 里，外层只留一个 type。
  final nested = raw['file'] is Map ? _coerceJsonMap(raw['file'] as Map) : null;
  final meta = raw['meta'] is Map ? _coerceJsonMap(raw['meta'] as Map) : null;

  String? id = (raw['id'] ??
          raw['file_id'] ??
          raw['fileId'] ??
          raw['attachment_id'] ??
          raw['output_file_id'] ??
          raw['uuid'] ??
          nested?['id'] ??
          nested?['file_id'] ??
          meta?['id'])
      ?.toString()
      .trim();
  if (id != null && id.isEmpty) id = null;

  String? name = (raw['filename'] ??
          raw['file_name'] ??
          raw['name'] ??
          nested?['filename'] ??
          nested?['name'] ??
          meta?['name'])
      ?.toString()
      .trim();
  if (name != null && name.isEmpty) name = null;

  String? url = (raw['url'] ??
          raw['path'] ??
          raw['file_path'] ??
          raw['full_path'] ??
          raw['download_url'] ??
          raw['href'] ??
          raw['link'] ??
          nested?['url'] ??
          nested?['path'] ??
          meta?['url'])
      ?.toString()
      .trim();
  if (url != null && url.isEmpty) url = null;
  // 有 id 时即便服务端没给 url，也能拼出可点击的内容地址。
  if (url == null && id != null) {
    url = _looksLikeUrl(id) ? id : '/api/v1/files/$id/content';
  }
  // 反向补齐：路径形如 /api/v1/files/{id}/content 时提取真实 id，
  // 便于与 message.files / attachmentIds 去重。
  if (id == null && url != null) {
    id = _openWebUiFilePath.firstMatch(url)?.group(1);
  }
  // 某些工具只给文件名、既不给 id 也不给路径；仍生成稳定 id 与相对 url，
  // 让产物卡片能出现（而不是整块被丢弃）。
  if (id == null && url == null) {
    if (name == null || name.isEmpty) return null;
    final synthetic = name.replaceAll(RegExp(r'[\\/]'), '_');
    id = 'generated:$synthetic';
    url = name;
  }
  final effectiveId = id ?? url!;

  final contentType = (raw['content_type'] ??
          raw['mime_type'] ??
          nested?['content_type'] ??
          meta?['content_type'])
      ?.toString();
  final size = raw['size'] ?? nested?['size'] ?? meta?['size'];
  final declaredType = raw['type']?.toString();
  return <String, dynamic>{
    'type': switch (declaredType) {
      'image' => 'image',
      'video' => 'video',
      _ => (contentType?.startsWith('image/') ?? false)
          ? 'image'
          : (contentType?.startsWith('video/') ?? false)
          ? 'video'
          : 'file',
    },
    'id': effectiveId,
    'name': name ?? effectiveId,
    'filename': name ?? effectiveId,
    'url': url,
    if (contentType != null && contentType.isNotEmpty)
      'content_type': contentType,
    if (size is num) 'size': size,
  };
}

bool _looksLikeUrl(String value) =>
    value.startsWith('/') || value.contains('://');

/// The file one `display_file` call showed, from its result: an Open WebUI
/// file that exists, as a message file entry. Null for any other call or
/// result.
Map<String, dynamic>? _displayedChatFile(
  Map<String, dynamic> call,
  Map<String, dynamic>? result,
) {
  if (result == null || call['name'] != 'display_file') return null;
  final parsed = _jsonValue(
    _toolResultText(result['output'] ?? result['content']),
  );
  if (parsed is! Map ||
      parsed['type'] != 'file' ||
      parsed['exists'] == false ||
      parsed['source'] != 'open_webui') {
    return null;
  }
  final path = parsed['path'];
  final match = path is String ? _openWebUiFilePath.firstMatch(path) : null;
  if (match == null) return null;
  final id = match.group(1)!;
  final name = parsed['name'];
  final rawType = parsed['content_type'] ?? parsed['mime_type'];
  final contentType = rawType is String ? rawType : null;
  return <String, dynamic>{
    'type': (contentType?.startsWith('image/') ?? false) ? 'image' : 'file',
    'id': id,
    'url': path,
    'name': name is String && name.isNotEmpty ? name : id,
    'content_type': ?contentType,
  };
}

String _toolResultText(Object? output) {
  if (output is String) return output;
  if (output is Map) {
    final map = _coerceJsonMap(output);
    return _toolResultText(
      map['output'] ?? map['content'] ?? map['result'] ?? map['text'],
    );
  }
  if (output is! List) return '';
  return [
    for (final part in output)
      if (part is Map) ...[
        if (part['text'] is String) part['text'] as String,
        if (part['content'] is String) part['content'] as String,
      ],
  ].join();
}

/// [text] decoded as JSON, twice when it holds an encoded string.
///
/// 工具结果经常用 ```json 代码块包裹，或在 JSON 前后带说明文字；先剥掉这些
/// 外壳再做 JSON 解码，避免真实产物因为格式包裹而整块丢失。
Object? _jsonValue(String text) {
  Object? value = text.trim();
  for (var i = 0; i < 2 && value is String; i++) {
    final candidate = _extractJsonText(value);
    if (candidate == null) return null;
    try {
      value = jsonDecode(candidate);
    } catch (_) {
      return null;
    }
  }
  return value;
}

/// 取字符串中最外层的 JSON 对象/数组片段；本身已是完整 JSON 时原样返回。
String? _extractJsonText(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
      (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
    return trimmed;
  }
  final start = trimmed.indexOf(RegExp(r'[\[{]'));
  if (start < 0) return null;
  final isObject = trimmed[start] == '{';
  final open = isObject ? '{' : '[';
  final close = isObject ? '}' : ']';
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (var i = start; i < trimmed.length; i++) {
    final char = trimmed[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (char == '\\') {
        escaped = true;
      } else if (char == '"') {
        inString = false;
      }
      continue;
    }
    if (char == '"') {
      inString = true;
    } else if (char == open) {
      depth++;
    } else if (char == close) {
      depth--;
      if (depth == 0) return trimmed.substring(start, i + 1);
    }
  }
  return null;
}

Map<String, dynamic> _coerceJsonMap(Map<dynamic, dynamic> value) {
  return value.map((key, value) => MapEntry(key.toString(), value));
}

String _messageTextFromOutputItem(Map<String, dynamic> item) {
  final content = item['content'];
  if (content is String) {
    return content;
  }
  if (content is! List) {
    return '';
  }

  return _textFromOutputParts(content);
}

String _reasoningTextFromOutputItem(Map<String, dynamic> item) {
  final summary = item['summary'];
  final content = item['content'];
  if (summary is List && summary.isNotEmpty) {
    return _textFromOutputParts(summary);
  }
  if (content is String) {
    return content;
  }
  return content is List ? _textFromOutputParts(content) : '';
}

String _textFromOutputParts(List<dynamic> sourceList) {
  final reasoningParts = <String>[];
  for (final part in sourceList) {
    if (part is! Map) continue;
    final text = part['text']?.toString();
    if (text != null && text.isNotEmpty) {
      reasoningParts.add(text);
    }
  }
  return reasoningParts.join();
}

/// Mirrors upstream `buildReasoningToken`: a reasoning item that is followed
/// by another item is finished even when its status still reads
/// `in_progress`. Per-token `response:completion` streams never send the
/// status flip, so the answer item appearing after it is the only signal.
bool _isReasoningDone(Map<String, dynamic> item, int index, int outputLength) {
  final status = item['status']?.toString();
  final hasDuration = item.containsKey('duration');
  final isLastItem = index == outputLength - 1;
  return _isDoneStatus(status) || hasDuration || !isLastItem;
}

bool _isCodeInterpreterDone(
  Map<String, dynamic> item,
  int index,
  int outputLength,
) {
  final status = item['status']?.toString();
  final hasDuration = item.containsKey('duration');
  final isLastItem = index == outputLength - 1;
  return _isDoneStatus(status) || hasDuration || !isLastItem;
}

bool _isDoneStatus(Object? status, {bool includeCompleted = true}) {
  final normalized = status?.toString();
  return (includeCompleted && normalized == 'completed') ||
      normalized == 'failed' ||
      normalized == 'incomplete';
}

/// Mirrors upstream `isHiddenToolCall`: Open WebUI 0.13.1 keeps internal
/// context (memory recall, the skills list, attached knowledge, skill
/// preloads, Tool Search's dispatchers) as tool calls marked `hidden`, which
/// the web client never shows, nor their results. One that still waits on
/// the user stays visible so it can be answered.
bool _isHiddenToolCall(Map<String, dynamic> item) =>
    item['hidden'] == true &&
    !const {'pending', 'queued', 'requires_approval'}.contains(item['status']);

/// Arguments Open WebUI 0.13.1 adds to every tool for itself when tool call
/// labels or Auto approval are on. The server takes them out of a call before
/// it runs, but they stream with the call until then.
const _serverToolArgumentKeys = {'__labels__', '__approval__'};

/// [arguments] without [_serverToolArgumentKeys], once they are complete
/// JSON. A fragment still streaming is left as it is.
Object? _shownToolArguments(Object? arguments) {
  if (arguments is Map) {
    if (!arguments.keys.any(_serverToolArgumentKeys.contains)) {
      return arguments;
    }
    return {
      for (final entry in arguments.entries)
        if (!_serverToolArgumentKeys.contains(entry.key))
          entry.key: entry.value,
    };
  }
  if (arguments is! String ||
      !_serverToolArgumentKeys.any(arguments.contains)) {
    return arguments;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(arguments);
  } catch (_) {
    return arguments;
  }
  if (decoded is! Map) return arguments;
  return jsonEncode(_shownToolArguments(decoded));
}

String? _label(Object? value) {
  if (value is! String) return null;
  final label = value.trim();
  return label.isEmpty ? null : label;
}

/// A call's name as Open WebUI 0.13.5's `buildToolCallToken` gives it: a
/// sub-agent's task goes by its title, else its task, else "Sub-agent" (the
/// web's own word, which hosts may say in theirs), cut at 60 characters,
/// never between the halves of one (the web cuts 60 code units).
const String kSubAgentToolName = 'Sub-agent';

/// Whether [item] is named as a sub-agent's task: any `delegate_task` call,
/// as Open WebUI's web client names one, whichever tool it is.
bool _isSubAgentCall(Map<String, dynamic> item, String itemType) =>
    itemType == 'function_call' && item['name'] == 'delegate_task';

String _toolName(Map<String, dynamic> item, String itemType) {
  final name =
      item['name']?.toString() ??
      (itemType == 'custom_tool_call' ? 'Custom Tool' : '');
  if (!_isSubAgentCall(item, itemType)) return name;
  final Object? arguments;
  try {
    final raw = item['arguments'];
    arguments = raw is String ? jsonDecode(raw.isEmpty ? '{}' : raw) : raw;
  } catch (_) {
    return kSubAgentToolName;
  }
  // JavaScript's `args.title || args.task || 'Sub-agent'`.
  String? truthy(Object? value) => switch (value) {
    null || false || '' => null,
    num() when value == 0 || value.isNaN => null,
    _ => value.toString(),
  };
  final named = arguments is Map
      ? truthy(arguments['title']) ?? truthy(arguments['task'])
      : null;
  return takeUnicodeScalarPrefix(named ?? kSubAgentToolName, 60);
}

String _openAiToolName(String itemType) {
  return switch (itemType) {
    'web_search_call' => 'Web Search',
    'file_search_call' => 'File Search',
    'computer_call' => 'Computer Use',
    _ => itemType,
  };
}

bool _isOpenAiToolDone(Map<String, dynamic> item, int index, int outputLength) {
  final status = item['status']?.toString();
  return _isDoneStatus(status) || index != outputLength - 1;
}

String _openAiToolSummary(Map<String, dynamic> item) {
  final itemType = item['type']?.toString();
  final action = item['action'];
  if (itemType == 'web_search_call' && action is Map) {
    final actionType = action['type']?.toString();
    if (actionType == 'search') {
      final queries = _stringList(action['queries']);
      final query = action['query']?.toString() ?? '';
      return queries.isNotEmpty
          ? 'Search: ${queries.join(', ')}'
          : query.isNotEmpty
          ? 'Search: $query'
          : '';
    }
    if (actionType == 'open_page') {
      final url = action['url']?.toString() ?? '';
      return url.isEmpty ? '' : 'Open page: $url';
    }
    if (actionType == 'find_in_page') {
      final pattern = action['pattern']?.toString() ?? '';
      return pattern.isEmpty ? '' : 'Find in page: $pattern';
    }
  }

  if (itemType == 'file_search_call') {
    final queries = _stringList(item['queries']);
    return queries.isEmpty ? '' : 'Queries: ${queries.join(', ')}';
  }

  if (itemType == 'computer_call') {
    if (action is Map && action['type'] != null) {
      return 'Action: ${action['type']}';
    }
    final actions = item['actions'];
    if (actions is List && actions.isNotEmpty) {
      final actionTypes = actions
          .map((action) {
            if (action is Map && action['type'] != null) {
              return action['type'].toString();
            }
            return '?';
          })
          .toList(growable: false);
      return 'Actions: ${actionTypes.join(', ')}';
    }
  }

  return '';
}

List<String> _stringList(Object? value) {
  if (value is! List) return const [];
  return [
    for (final item in value)
      if (item != null && item.toString().isNotEmpty) item.toString(),
  ];
}

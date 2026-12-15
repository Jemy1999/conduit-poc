import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'constants.dart';
import 'drm.dart';

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

/// Base class for TTS events emitted during synthesis.
sealed class TtsEvent {}

/// A [TtsEvent] containing a chunk of MP3 audio data.
///
/// These events are emitted by [Communicate.stream] as audio is synthesized.
/// Collect all chunks and concatenate them to get the complete MP3 file.
class AudioDataEvent extends TtsEvent {
  /// The raw MP3 audio bytes for this chunk.
  final Uint8List data;

  /// Creates an [AudioDataEvent] with the given MP3 audio [data].
  AudioDataEvent(this.data);
}

/// Word-level timing information.
class WordBoundaryEvent extends TtsEvent {
  /// Offset from the start of audio in 100-nanosecond intervals.
  final int offset;

  /// Duration in 100-nanosecond intervals.
  final int duration;

  /// The word text.
  final String text;

  WordBoundaryEvent({
    required this.offset,
    required this.duration,
    required this.text,
  });
}

/// Sentence-level timing information.
class SentenceBoundaryEvent extends TtsEvent {
  final int offset;
  final int duration;
  final String text;

  SentenceBoundaryEvent({
    required this.offset,
    required this.duration,
    required this.text,
  });
}

// ---------------------------------------------------------------------------
// Communicate
// ---------------------------------------------------------------------------

/// Synthesizes text to speech using Microsoft Edge's neural TTS service.
///
/// This is the main entry point for the package. Create an instance with the
/// text to synthesize and optional voice/prosody parameters, then call
/// [stream], [toBytes], or [save] to produce audio.
///
/// 致学超脑AI v4.4.13 相对上游的两处改动：
/// - 新增可选 [language]，默认由音色 locale 推断，SSML `xml:lang` 不再写死 en-US；
/// - [calibrateClock] 每次合成前执行且失败抛出，不再用一次性静态标志吞错。
class Communicate {
  /// The text to synthesize into speech.
  final String text;

  /// The voice to use for synthesis (e.g. `'en-US-EmmaMultilingualNeural'`).
  ///
  /// Defaults to [defaultVoice]. Use [VoicesManager] to discover available voices.
  final String voice;

  /// SSML 文档语言标记（如 `zh-CN` / `en-US`）。
  ///
  /// 未显式传入时从 [voice] 的 locale 前缀推断，避免中文音色配 en-US 造成失败。
  final String language;

  /// Speech rate adjustment, e.g. `'+0%'`, `'+50%'`, or `'-25%'`.
  final String rate;

  /// Pitch adjustment in Hertz, e.g. `'+0Hz'`, `'+10Hz'`, or `'-5Hz'`.
  final String pitch;

  /// Volume adjustment, e.g. `'+0%'`, `'+50%'`, or `'-25%'`.
  final String volume;

  /// Whether to emit [WordBoundaryEvent]s during synthesis.
  final bool wordBoundary;

  /// Whether to emit [SentenceBoundaryEvent]s during synthesis.
  final bool sentenceBoundary;

  /// Creates a [Communicate] instance for synthesizing [text] to speech.
  ///
  /// All prosody parameters ([rate], [pitch], [volume]) are validated on
  /// construction and will throw an [ArgumentError] if malformed.
  Communicate({
    required this.text,
    this.voice = defaultVoice,
    String? language,
    this.rate = '+0%',
    this.pitch = '+0Hz',
    this.volume = '+0%',
    this.wordBoundary = false,
    this.sentenceBoundary = false,
  })  : language = language ?? _inferLocaleFromVoice(voice) {
    _validateParam(rate, RegExp(r'^[+-]\d+%$'), 'rate');
    _validateParam(pitch, RegExp(r'^[+-]\d+Hz$'), 'pitch');
    _validateParam(volume, RegExp(r'^[+-]\d+%$'), 'volume');
  }

  static void _validateParam(String value, RegExp pattern, String name) {
    if (!pattern.hasMatch(value)) {
      throw ArgumentError('Invalid $name: "$value"');
    }
  }

  /// 从音色 shortName 推断 locale（如 `zh-CN-XiaoxiaoNeural` → `zh-CN`）。
  /// 无法识别时回退 en-US，与上游默认行为兼容。
  static String _inferLocaleFromVoice(String shortName) {
    final match = RegExp(r'^([a-z]{2,}-[A-Z]{2,})(?:-|$)').firstMatch(shortName);
    return match?.group(1) ?? 'en-US';
  }

  /// Streams [TtsEvent]s (audio data + optional boundary metadata).
  Stream<TtsEvent> stream() async* {
    final chunks = _splitText(text);
    int offsetComp = 0;

    for (final chunk in chunks) {
      int lastOffset = 0;
      int lastDuration = 0;

      await for (final event in _synthesizeChunk(chunk, offsetComp)) {
        if (event is WordBoundaryEvent) {
          lastOffset = event.offset;
          lastDuration = event.duration;
        } else if (event is SentenceBoundaryEvent) {
          lastOffset = event.offset;
          lastDuration = event.duration;
        }
        yield event;
      }

      offsetComp = lastOffset + lastDuration + offsetCompensationPadding;
    }
  }

  /// Collects all audio data and returns the complete MP3 as bytes.
  Future<Uint8List> toBytes() async {
    final builder = BytesBuilder(copy: false);
    await for (final event in stream()) {
      if (event is AudioDataEvent) {
        builder.add(event.data);
      }
    }
    return builder.toBytes();
  }

  /// Synthesizes and saves the audio to a file at [path].
  Future<void> save(String path) async {
    final bytes = await toBytes();
    await File(path).writeAsBytes(bytes);
  }

  // -------------------------------------------------------------------------
  // WebSocket synthesis for a single chunk
  // -------------------------------------------------------------------------

  Stream<TtsEvent> _synthesizeChunk(
    String chunk,
    int offsetComp, {
    int retryCount = 0,
  }) async* {
    // 致学超脑AI v4.4.13：每次合成前都确保时钟校准；校准失败会抛出，
    // 由 EmotionalServerSpeech 归一化为 clockSkew 并上报，不再静默吞错。
    if (retryCount == 0) {
      await _calibrateClock();
    }

    final connectionId = generateUuidHex();
    final requestId = generateUuidHex();
    final gec = generateSecMsGec();

    final wsUrlString = '$wssUrl?TrustedClientToken=$trustedClientToken'
        '&ConnectionId=$connectionId'
        '&Sec-MS-GEC=$gec'
        '&Sec-MS-GEC-Version=$secMsGecVersion';

    WebSocket ws;
    try {
      // Use a custom HttpClient with no default User-Agent to prevent
      // dart:io from adding "Dart/x.x (dart:io)" alongside our custom one.
      // 返工修正：edge-tts 7.4.2 的 headers_with_muid() 在合成握手时仍会
      // 发送 Cookie: muid=<值>;。上一版误以为 v2 鉴权不再需要该 Cookie 并
      // 将其移除，是错误方向，这里恢复，与 7.4.2 对齐。
      final httpClient = HttpClient()..userAgent = null;
      final muid = generateMuid();
      ws = await WebSocket.connect(
        wsUrlString,
        headers: {...wssHeaders, 'Cookie': 'muid=$muid;'},
        compression: CompressionOptions.compressionDefault,
        customClient: httpClient,
      );
    } catch (e) {
      // Possibly a 403 due to clock skew — correct and retry.
      if (retryCount < 3) {
        await _calibrateClock(force: true);
        yield* _synthesizeChunk(chunk, offsetComp, retryCount: retryCount + 1);
        return;
      }
      rethrow;
    }

    // -- Send speech.config --
    final timestamp = generateTimestamp();
    final configMsg = 'X-Timestamp:$timestamp\r\n'
        'Content-Type:application/json; charset=utf-8\r\n'
        'Path:speech.config\r\n'
        '\r\n'
        '{"context":{"synthesis":{"audio":{"metadataoptions":'
        '{"sentenceBoundaryEnabled":"$sentenceBoundary",'
        '"wordBoundaryEnabled":"$wordBoundary"}'
        ',"outputFormat":"$audioFormat"}}}}';
    ws.add(configMsg);

    // -- Send SSML --
    final ssml = _buildSsml(chunk, voice, language, rate, pitch, volume);
    final ssmlMsg = 'X-RequestId:$requestId\r\n'
        'Content-Type:application/ssml+xml\r\n'
        'X-Timestamp:${timestamp}Z\r\n'
        'Path:ssml\r\n'
        '\r\n'
        '$ssml';
    ws.add(ssmlMsg);

    // -- Receive responses --
    try {
      await for (final message in ws) {
        if (message is String) {
          final events = _handleTextMessage(message, offsetComp);
          if (events == null) break; // turn.end
          for (final event in events) {
            yield event;
          }
        } else if (message is List<int>) {
          final event = _handleBinaryMessage(Uint8List.fromList(message));
          if (event != null) yield event;
        }
      }
    } finally {
      await ws.close();
    }
  }

  /// Returns null to signal turn.end (stop listening).
  List<TtsEvent>? _handleTextMessage(String message, int offsetComp) {
    final sepIdx = message.indexOf('\r\n\r\n');
    if (sepIdx == -1) return const [];

    final headers = message.substring(0, sepIdx);
    final body = message.substring(sepIdx + 4);

    if (headers.contains('Path:turn.end')) return null;

    if (headers.contains('Path:audio.metadata')) {
      final metadata = json.decode(body) as Map<String, dynamic>;
      final items = metadata['Metadata'] as List<dynamic>;
      final events = <TtsEvent>[];

      for (final item in items) {
        final type = item['Type'] as String;
        final data = item['Data'] as Map<String, dynamic>;

        if (type == 'WordBoundary') {
          events.add(WordBoundaryEvent(
            offset: (data['Offset'] as int) + offsetComp,
            duration: data['Duration'] as int,
            text: (data['text'] as Map<String, dynamic>)['Text'] as String,
          ));
        } else if (type == 'SentenceBoundary') {
          events.add(SentenceBoundaryEvent(
            offset: (data['Offset'] as int) + offsetComp,
            duration: data['Duration'] as int,
            text: (data['text'] as Map<String, dynamic>)['Text'] as String,
          ));
        }
      }
      return events;
    }

    return const [];
  }

  AudioDataEvent? _handleBinaryMessage(Uint8List data) {
    if (data.length < 2) return null;

    final headerLength = (data[0] << 8) | data[1];
    final headerBytes = data.sublist(2, 2 + headerLength);
    final headerText = utf8.decode(headerBytes);

    // Termination signal: Path:audio present but no Content-Type
    if (!headerText.contains('Content-Type:audio/mpeg')) return null;

    final audioStart = 2 + headerLength;
    if (audioStart >= data.length) return null;

    return AudioDataEvent(data.sublist(audioStart));
  }

  /// 致学超脑AI v4.4.13：不再使用 `static bool _clockCalibrated` 只跑一次并
  /// `catch (_) {}` 吞错。每次合成前都向 voices/list 端点取服务器 Date 校准
  /// GEC，失败时抛出带 `[CLOCK_CALIBRATION_FAILED]` 标记的 [StateError]，
  /// 由业务层映射为 `clockSkew` 可见失败。
  ///
  /// [force] 仅用于在 403 重试时把「强制重校准」写进错误信息，便于观测。
  Future<void> _calibrateClock({bool force = false}) async {
    final client = HttpClient()..userAgent = null;
    const tag = '[CLOCK_CALIBRATION_FAILED]';
    try {
      final gec = generateSecMsGec();
      final url = Uri.parse(
        '$voiceListUrl?trustedclienttoken=$trustedClientToken'
        '&Sec-MS-GEC=$gec'
        '&Sec-MS-GEC-Version=$secMsGecVersion',
      );
      final request = await client.getUrl(url);
      voiceHeaders.forEach((key, value) {
        request.headers.set(key, value);
      });
      request.headers.set('Cookie', 'muid=${generateMuid()};');

      final response = await request.close();
      final serverDate = response.headers.value('date');
      if (serverDate == null) {
        await response.drain<void>();
        throw StateError(
          '$tag 服务端未返回 Date 头，无法校准时钟${force ? '（403 强制重试）' : ''}',
        );
      }
      if (!updateClockSkew(serverDate)) {
        await response.drain<void>();
        throw StateError(
          '$tag 服务端 Date 头无法解析，无法校准时钟'
          '${force ? '（403 强制重试）' : ''}',
        );
      }
      await response.drain<void>();
    } on StateError catch (e) {
      if (e.toString().contains(tag)) rethrow;
      throw StateError('$tag ${e.message}${force ? '（403 强制重试）' : ''}');
    } catch (e) {
      throw StateError('$tag $e${force ? '（403 强制重试）' : ''}');
    } finally {
      client.close();
    }
  }

  // -------------------------------------------------------------------------
  // Text processing
  // -------------------------------------------------------------------------

  /// Splits text into chunks of at most [maxChunkSize] bytes.
  static List<String> _splitText(String text) {
    // Remove incompatible control characters
    text = text.replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'), ' ');

    if (utf8.encode(text).length <= maxChunkSize) return [text];

    final chunks = <String>[];
    var remaining = text;

    while (remaining.isNotEmpty) {
      if (utf8.encode(remaining).length <= maxChunkSize) {
        chunks.add(remaining);
        break;
      }

      // Find the best split point within maxChunkSize bytes
      var splitAt = _findSplitPoint(remaining);
      chunks.add(remaining.substring(0, splitAt));
      remaining = remaining.substring(splitAt);
    }

    return chunks;
  }

  /// Finds the best split point in [text] such that the resulting byte length
  /// is ≤ [maxChunkSize]. Prefers newlines, then spaces.
  static int _findSplitPoint(String text) {
    // Binary search for the character index whose UTF-8 encoding fits
    int lo = 0, hi = text.length;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (utf8.encode(text.substring(0, mid)).length <= maxChunkSize) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    // lo is the max number of characters that fit

    final candidate = text.substring(0, lo);

    // Prefer splitting at newline
    final lastNewline = candidate.lastIndexOf('\n');
    if (lastNewline > 0) return lastNewline + 1;

    // Prefer splitting at space
    final lastSpace = candidate.lastIndexOf(' ');
    if (lastSpace > 0) return lastSpace + 1;

    // No good boundary — split at character limit
    return lo;
  }

  // -------------------------------------------------------------------------
  // SSML
  // -------------------------------------------------------------------------

  /// 按音色 locale 生成 `xml:lang`，不再写死 `en-US`。
  static String _buildSsml(
    String text,
    String voice,
    String language,
    String rate,
    String pitch,
    String volume,
  ) {
    final longName = _voiceShortToLong(voice);
    final escaped = _xmlEscape(text);
    return "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' "
        "xml:lang='$language'>"
        "<voice name='$longName'>"
        "<prosody pitch='$pitch' rate='$rate' volume='$volume'>"
        '$escaped'
        '</prosody></voice></speak>';
  }

  static String _voiceShortToLong(String shortName) {
    final match =
        RegExp(r'^([a-z]{2,})-([A-Z]{2,})-(.+Neural)$').firstMatch(shortName);
    if (match != null) {
      final locale = '${match.group(1)}-${match.group(2)}';
      final name = match.group(3);
      return 'Microsoft Server Speech Text to Speech Voice ($locale, $name)';
    }
    return shortName;
  }

  static String _xmlEscape(String text) {
    return text
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }
}

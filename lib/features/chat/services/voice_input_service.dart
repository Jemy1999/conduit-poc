import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:riverpod/riverpod.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:vad/vad.dart' show VadHandler;

import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';

import 'package:conduit_core/services/settings_service.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'native_stt_service.dart';
import 'voice_transcript_corrector.dart';

import 'package:conduit_core/features/chat/services/server_vad_recorder.dart';

export 'package:conduit_core/voice/voice_events.dart' show VoiceTranscriptEvent;

part 'voice_input_service.g.dart';

/// Lightweight locale representation used across the UI.
class LocaleName {
  final String localeId;
  final String name;
  const LocaleName(this.localeId, this.name);
}

/// Optional recovery for composer dictation. Voice calls never install this sink.
class VoiceInputRecording {
  const VoiceInputRecording({
    required this.add,
    required this.close,
    this.prepare,
    this.capturesAudio = true,
  });

  final void Function(Uint8List pcm) add;
  final Future<void> Function() close;
  final Future<void> Function()? prepare;
  final bool capturesAudio;
}

class VoiceInputService implements VoiceModeInput {
  // 致学超脑AI：所有识别链路都经过同一纠错器；本机 STT 是累积全文→覆盖，
  // 云端 VAD 分段是单段增量→去重后追加，投递给 UI 的始终是累积全文。
  static const VoiceTranscriptCorrector _transcriptCorrector =
      VoiceTranscriptCorrector();
  static const int _vadSampleRate = 16000;
  static const int _vadFrameSamples = 512;
  static const int _minVadRedemptionFrames = 4;
  static const int _maxVadRedemptionFrames =
      ((SettingsService.maxVoiceSilenceDurationMs * _vadSampleRate) +
          (_vadFrameSamples * 1000) -
          1) ~/
      (_vadFrameSamples * 1000);
  static const int _vadPreSpeechPadFrames = 16;
  static const int _vadMinSpeechFrames = 8;
  // About half a second of audio after the last frame scored as speech, so
  // words trailing off quietly stay in the recording.
  static const int _vadEndSpeechPadFrames = 16;
  static const double _vadPositiveSpeechThreshold = 0.6;
  static const double _vadNegativeSpeechThreshold = 0.35;
  static const Duration _localeFetchTimeout = Duration(seconds: 2);
  static const Duration _vadDisposeCooldown = Duration(milliseconds: 140);
  static const Duration _localRecognitionMaxDuration = Duration(minutes: 5);

  /// How long a server listen waits without hearing speech before it ends.
  static const Duration _defaultServerNoSpeechTimeout = Duration(seconds: 90);

  /// The longest server recording. It bounds the audio held in memory, and
  /// ten minutes of 16 kHz WAV still fits Open WebUI's 20 MiB upload. What
  /// was said by then is transcribed, not dropped.
  static const Duration _defaultServerRecordingMaxDuration = Duration(
    minutes: 10,
  );
  static const Duration _nativeDictationFinalSettleDelay = Duration(
    milliseconds: 900,
  );
  static const String _bundledVadAssetBasePath = 'assets/vad/';
  VadHandler? _vadHandler;
  ServerVadRecorderSession? _serverVadRecorderSession;
  final NativeSttService _nativeStt;
  VoiceInputRecording? _recording;
  final ServerSpeechProvider? Function() _serverSpeech;
  final Ref? _ref;
  final AudioCapturePort Function() _serverVadRecorderFactory;
  final VadHandler Function() _vadHandlerFactory;
  final Duration _serverNoSpeechTimeout;
  final Duration _serverRecordingMaxDuration;
  bool _isInitialized = false;
  bool _didAttemptLocalInitialization = false;
  bool _isListening = false;
  bool _localSttAvailable = false;
  bool _nativeLocalSttAvailable = false;
  bool _localSttActive = false;
  SttPreference _preference = SttPreference.deviceOnly;
  bool _usingServerStt = false;

  /// The server a listen chose to transcribe with, kept for all of it: a
  /// recording only ever goes to the chat it was made in.
  ServerSpeechProvider? _listeningSpeech;
  bool _usingNativeLocalStt = false;
  bool _nativeCaptureDetachedForResponseWait = false;
  bool _nativeAccumulateResultsForCurrentListen = true;
  bool _holdServerRecorderForResponseWait = false;
  /// 致学超脑AI：PTT「按住说话」一次性开关。开启后本次录音只累积不结算，
  /// VAD 停顿、本机 final、静音超时等自动 stop 全部禁用，只由松手停止。
  bool _holdUntilManualStopRequestedForNextListen = false;
  bool _holdUntilManualStopForCurrentListen = false;
  int _listenGeneration = 0;
  String? _configuredLocaleId;
  String? _selectedLocaleId;
  List<LocaleName> _locales = const [];
  bool _usingFallbackLocales = false;
  Future<void>? _startingLocalStt;
  Future<Stream<String>>? _startListeningInFlight;

  /// Counts stops asked for through [stopListening]. A start asked for
  /// before the latest of them is cancelled rather than opened.
  int _stopRequests = 0;

  /// [_stopRequests] when the start in flight was asked for.
  int _startListeningInFlightStopRequests = 0;

  /// Stops still ending a listen, server transcription included.
  final Set<Future<void>> _stopsInFlight = <Future<void>>{};
  StreamController<String>? _textStreamController;
  StreamController<VoiceTranscriptEvent>? _transcriptEventController;
  String _currentText = '';
  bool _receivedFinalResult = false;
  bool _completedTranscriptIsSendable = false;
  StreamController<int>? _intensityController;
  final StreamController<Object> _responseCaptureFailureController =
      StreamController<Object>.broadcast();
  @override
  Stream<Object> get responseCaptureFailures =>
      _responseCaptureFailureController.stream;
  @override
  Stream<int> get intensityStream =>
      _intensityController?.stream ?? const Stream<int>.empty();
  int _lastIntensity = 0;
  Timer? _intensityDecayTimer;
  List<double>? _vadPendingSamples;

  /// 致学超脑AI（v4.4.7 问题2）：按住说话期间在 service 层独立累积的**全部**
  /// 原始 PCM（16-bit mono @ [_vadSampleRate]，与采集端 AudioCaptureConfig
  /// 的 bitRate/channels/sampleRate 一致）。不再依赖 VAD 分段吐片的完整性：
  /// 每块到达即拷贝一份，松手时一次性拼 WAV 提交，任何停顿都不丢前段。
  final List<Uint8List> _capturedPcmChunks = <Uint8List>[];
  int _capturedPcmLength = 0;

  void _appendCapturedPcm(Uint8List pcm) {
    if (pcm.isEmpty) return;
    // 采集端可能复用同一 buffer，逐块拷贝以隔离；格式已是 16-bit mono 16 kHz。
    _capturedPcmChunks.add(Uint8List.fromList(pcm));
    _capturedPcmLength += pcm.length;
  }

  void _clearCapturedPcm() {
    _capturedPcmChunks.clear();
    _capturedPcmLength = 0;
  }

  /// 取走并清空全部累积 PCM（调用后缓冲归零，供下一次 listen 重新累积）。
  Uint8List _takeCapturedPcm() {
    if (_capturedPcmChunks.isEmpty) return Uint8List(0);
    final merged = Uint8List(_capturedPcmLength);
    var offset = 0;
    for (final chunk in _capturedPcmChunks) {
      merged.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
    _clearCapturedPcm();
    return merged;
  }

  Stream<String> get textStream =>
      _textStreamController?.stream ?? const Stream<String>.empty();
  Stream<VoiceTranscriptEvent> get transcriptEvents =>
      _transcriptEventController?.stream ??
      const Stream<VoiceTranscriptEvent>.empty();
  Timer? _autoStopTimer;

  /// Ends a server listen that has heard no speech for
  /// [_serverNoSpeechTimeout]; see [_armNoSpeechTimer].
  Timer? _noSpeechTimer;
  final Stopwatch _sinceServerSpeech = Stopwatch();
  StreamSubscription<List<double>>? _vadSpeechEndSub;
  StreamSubscription<({double isSpeech, double notSpeech, List<double> frame})>?
  _vadFrameSub;
  StreamSubscription<String>? _vadErrorSub;
  StreamSubscription<NativeSttEvent>? _nativeSttSub;
  Timer? _nativeDictationSettleTimer;

  bool get isSupportedPlatform => Platform.isAndroid || Platform.isIOS;
  @protected
  bool get usesAutomaticNativeLanguage => Platform.isAndroid;
  @protected
  bool get supportsNativeResponseWaitCapture => Platform.isIOS;
  @protected
  String get deviceLocaleTag =>
      WidgetsBinding.instance.platformDispatcher.locale.toLanguageTag();
  @override
  bool get hasServerStt => _serverSpeech()?.canTranscribe == true;
  bool get recordingRecoverySupported =>
      !_usingNativeLocalStt || _nativeStt.audioRecoverySupported;

  /// True while a finished server recording is being transcribed, whether the
  /// stop was manual or triggered by voice activity detection (issue #707).
  final ValueNotifier<bool> transcribing = ValueNotifier<bool>(false);
  final Set<Future<void>> _activeTranscriptions = <Future<void>>{};
  SttPreference get preference => _preference;

  /// Server only while the chat's server can transcribe; a chat whose
  /// backend has no transcription uses the device instead.
  @override
  bool get prefersServerOnly =>
      _preference == SttPreference.serverOnly && hasServerStt;
  bool get prefersDeviceOnly =>
      _preference == SttPreference.deviceOnly ||
      (_preference == SttPreference.serverOnly && !hasServerStt);
  bool get _isIosSimulator =>
      Platform.isIOS &&
      Platform.environment.containsKey('SIMULATOR_DEVICE_NAME');

  static ServerSpeechProvider? _noServerSpeech() => null;

  /// [serverSpeech] returns the selected chat's backend speech each time it
  /// is needed, so a change of model or backend applies to the next use.
  VoiceInputService({
    ServerSpeechProvider? Function()? serverSpeech,
    Ref? ref,
    NativeSttService? nativeStt,
    @visibleForTesting AudioCapturePort Function()? serverVadRecorderFactory,
    @visibleForTesting VadHandler Function()? vadHandlerFactory,
    @visibleForTesting
    Duration serverNoSpeechTimeout = _defaultServerNoSpeechTimeout,
    @visibleForTesting
    Duration serverRecordingMaxDuration = _defaultServerRecordingMaxDuration,
  }) : _serverSpeech = serverSpeech ?? _noServerSpeech,
       _ref = ref,
       _nativeStt = nativeStt ?? NativeSttService(),
       _serverVadRecorderFactory =
           serverVadRecorderFactory ?? AudioCapturePort.hostFactory,
       _vadHandlerFactory = vadHandlerFactory ?? VadHandler.create,
       _serverNoSpeechTimeout = serverNoSpeechTimeout,
       _serverRecordingMaxDuration = serverRecordingMaxDuration;

  void updatePreference(SttPreference preference) {
    _preference = preference;
  }

  @override
  Future<bool> initialize({bool forceLocalStt = false}) async {
    if (!isSupportedPlatform) return false;
    final deviceTag = deviceLocaleTag;
    _ensureFallbackLocale(deviceTag);
    _resolveSelectedLocale(deviceTag);

    if (_isIosSimulator) {
      _localSttAvailable = false;
      _didAttemptLocalInitialization = true;
      _isInitialized = true;
      return true;
    }

    final shouldPrepareLocalStt = forceLocalStt || !prefersServerOnly;
    if (shouldPrepareLocalStt && !_didAttemptLocalInitialization) {
      await _loadLocales(deviceTag);
      await _initializeNativeLocalStt();
      _localSttAvailable = _nativeLocalSttAvailable;
      _didAttemptLocalInitialization = true;
    }

    _isInitialized = true;
    return true;
  }

  Future<void> _initializeNativeLocalStt() async {
    if (!_nativeStt.isSupportedPlatform) {
      _nativeLocalSttAvailable = false;
      return;
    }

    try {
      final availability = await _nativeStt.checkAvailability(
        // Android treats null as an automatic-language request when the
        // installed recognizer can prove that switching is supported. Other
        // platforms use the closest supported system locale selected below.
        localeId: _selectedLocaleId,
        allowOnlineFallback: false,
      );
      _nativeLocalSttAvailable = availability.available;
      if (availability.available) {
        DebugLogger.info(
          'native-stt-available',
          scope: 'voice/stt',
          data: {'engine': availability.engine ?? 'unknown'},
        );
      } else if (availability.reason != null) {
        DebugLogger.info(
          'native-stt-unavailable',
          scope: 'voice/stt',
          data: {'reason': availability.reason},
        );
      }
    } catch (error) {
      DebugLogger.warning(
        'native-stt-availability-failed',
        scope: 'voice/stt',
        data: {'error': error},
      );
      _nativeLocalSttAvailable = false;
    }
  }

  @override
  Future<bool> checkPermissions() async {
    final micGranted = await _ensureMicrophonePermission();
    if (!micGranted) {
      return false;
    }
    return true;
  }

  @override
  bool get isListening => _isListening;
  bool get isAvailable =>
      _isInitialized && (_localSttAvailable || hasServerStt);
  @override
  bool get hasLocalStt => _localSttAvailable;
  @override
  bool get isUsingNativeLocalStt => _usingNativeLocalStt;
  @override
  bool get willUseNativeLocalStt =>
      supportsNativeResponseWaitCapture &&
      _nativeLocalSttAvailable &&
      !prefersServerOnly;
  @override
  bool get isHoldingServerRecorderForResponse =>
      _serverVadRecorderSession?.isHoldingForResponse == true;
  @override
  bool get lastCompletedTranscriptSendable => _completedTranscriptIsSendable;
  bool get localeMetadataIncomplete => _usingFallbackLocales;

  /// Checks if on-device STT is properly supported.
  Future<bool> checkOnDeviceSupport() async {
    if (!isSupportedPlatform) return false;
    if (!_isInitialized || !_didAttemptLocalInitialization) {
      final initialized = await initialize(forceLocalStt: true);
      if (!initialized) return false;
    }
    return _nativeLocalSttAvailable;
  }

  /// Test method to verify on-device STT functionality.
  Future<String> testOnDeviceStt() async {
    try {
      // First ensure we're initialized
      await initialize(forceLocalStt: true);

      if (!_localSttAvailable) {
        return 'Local STT not available. Available: $_localSttAvailable';
      }

      final hasMic = await checkPermissions();
      if (!hasMic) {
        return 'Microphone permission not granted';
      }

      final availability = await _nativeStt.checkAvailability(
        localeId: _selectedLocaleId,
        allowOnlineFallback: false,
      );
      if (!availability.available) {
        return 'Native on-device STT unavailable: '
            '${availability.reason ?? 'unknown reason'}';
      }

      await _nativeStt.startListening(
        localeId: _selectedLocaleId,
        emitPartialResults: false,
        accumulateResults: false,
        allowOnlineFallback: false,
      );
      await Future.delayed(const Duration(milliseconds: 100));
      await _nativeStt.stopListening();

      return 'On-device STT test completed successfully. '
          'Engine: ${availability.engine ?? 'unknown'}, '
          'Selected locale: $_selectedLocaleId';
    } catch (e) {
      return 'On-device STT test failed: $e';
    }
  }

  String? get selectedLocaleId => _selectedLocaleId;
  List<LocaleName> get locales => _locales;

  void setLocale(String? localeId) {
    final normalized = SettingsService.normalizeVoiceLocaleId(localeId);
    if (_configuredLocaleId == normalized) {
      return;
    }

    _configuredLocaleId = normalized;
    _resolveSelectedLocale(deviceLocaleTag);
    _didAttemptLocalInitialization = false;
    _isInitialized = false;
    _nativeLocalSttAvailable = false;
    _localSttAvailable = false;
  }

  void _resolveSelectedLocale(
    String deviceTag, {
    String? nativeSystemLocaleId,
  }) {
    if (_configuredLocaleId == SettingsService.voiceLocaleSystemDefault) {
      _selectedLocaleId =
          SettingsService.normalizeVoiceLocaleId(deviceTag) ??
          deviceTag.replaceAll('_', '-');
      return;
    }
    if (_configuredLocaleId != null || usesAutomaticNativeLanguage) {
      _selectedLocaleId = _configuredLocaleId;
      return;
    }

    final systemTag = nativeSystemLocaleId?.trim();
    _selectedLocaleId = _matchLocale(
      systemTag == null || systemTag.isEmpty ? deviceTag : systemTag,
    ).localeId;
  }

  Future<void> _loadLocales(String deviceTag) async {
    _ensureFallbackLocale(deviceTag);
    try {
      final nativeLocales = await _nativeStt
          .getLocales(deviceLocaleId: deviceTag)
          .timeout(
            _localeFetchTimeout,
            onTimeout: () =>
                const NativeSttLocales(locales: <NativeSttLocale>[]),
          );
      if (nativeLocales.locales.isEmpty) {
        return;
      }

      _locales = nativeLocales.locales
          .map((loc) => LocaleName(loc.localeId, loc.name))
          .toList();
      _usingFallbackLocales = false;
      _resolveSelectedLocale(
        deviceTag,
        nativeSystemLocaleId: nativeLocales.systemLocaleId,
      );

      DebugLogger.info(
        'native-stt-locales-loaded',
        scope: 'voice/stt',
        data: {
          'deviceLocale': deviceTag,
          'systemLocale': nativeLocales.systemLocaleId,
          'localeCount': _locales.length,
          'automaticLanguage': _selectedLocaleId == null,
        },
      );
    } catch (_) {
      // Some engines may not support locale listing
    }
  }

  void _ensureFallbackLocale(String deviceTag) {
    if (_locales.isNotEmpty) {
      return;
    }
    _usingFallbackLocales = true;
    if (deviceTag.isEmpty) {
      _locales = const [LocaleName('en_US', 'en_US')];
      return;
    }
    _locales = [LocaleName(deviceTag, deviceTag)];
  }

  LocaleName _matchLocale(String deviceTag) {
    if (_locales.isEmpty) {
      return const LocaleName('en_US', 'en_US');
    }
    final normalizedDevice = deviceTag.toLowerCase();
    for (final locale in _locales) {
      if (locale.localeId.toLowerCase() == normalizedDevice) {
        return locale;
      }
    }
    final parts = normalizedDevice.split(RegExp('[-_]'));
    final primary = parts.isNotEmpty ? parts.first : normalizedDevice;
    for (final locale in _locales) {
      final normalizedLocale = locale.localeId.toLowerCase();
      if (normalizedLocale == primary ||
          normalizedLocale.startsWith('$primary-') ||
          normalizedLocale.startsWith('${primary}_')) {
        return locale;
      }
    }
    return _locales.first;
  }

  void _handleLocalRecognizerError(Object? error) {
    if (!_isListening) {
      return;
    }
    // Don't permanently disable _localSttAvailable on transient errors
    // The next session should still try local STT
    final message = error?.toString().trim();
    final exception = Exception(
      (message == null || message.isEmpty)
          ? 'Speech recognition failed'
          : message,
    );
    _reportRecognitionError(error is NativeSttException ? error : exception);
    unawaited(_stopListening());
  }

  void _reportRecognitionError(Object error) {
    final textController = _textStreamController;
    if (textController != null && !textController.isClosed) {
      textController.addError(error);
    }
    final transcriptController = _transcriptEventController;
    if (transcriptController != null && !transcriptController.isClosed) {
      transcriptController.addError(error);
    }
  }

  Future<bool> _ensureMicrophonePermission() async {
    try {
      final status = await Permission.microphone.status;
      if (status.isGranted) {
        return true;
      }
      // On a fresh install iOS reports the "not determined" state as denied.
      // Actively request so the system permission dialog is surfaced instead
      // of silently failing the voice flow. A permanently denied permission
      // simply returns its current status without re-prompting.
      return await requestMicrophonePermission();
    } catch (_) {
      return false;
    }
  }

  /// Requests microphone permission if not already granted.
  /// Returns true if permission is granted, false otherwise.
  Future<bool> requestMicrophonePermission() async {
    try {
      final status = await Permission.microphone.request();
      return status.isGranted;
    } catch (_) {
      return false;
    }
  }

  Future<void> _startLocalRecognition({
    required bool allowOnlineFallback,
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
  }) async {
    if (_startingLocalStt != null) {
      await _startingLocalStt;
    }
    final completer = Completer<void>();
    _startingLocalStt = completer.future;
    _localSttActive = false;

    if (_usingNativeLocalStt || _localSttActive) {
      await _ensureLocalSttReset();
      await Future.delayed(const Duration(milliseconds: 100));
    }

    try {
      if (!_nativeLocalSttAvailable) {
        throw Exception('On-device speech recognition unavailable');
      }
      await _startNativeLocalRecognition(
        preserveAudioSession: iosAudioSessionManagedExternally,
        accumulateResults: nativeAccumulateResults,
        allowOnlineFallback: allowOnlineFallback,
      );
      _localSttActive = true;
    } catch (error) {
      _localSttActive = false;
      await _ensureLocalSttReset();
      rethrow;
    } finally {
      completer.complete();
      _startingLocalStt = null;
    }
  }

  Future<void> _startNativeLocalRecognition({
    required bool preserveAudioSession,
    required bool accumulateResults,
    required bool allowOnlineFallback,
  }) async {
    await _nativeSttSub?.cancel();
    _nativeSttSub = null;
    _usingNativeLocalStt = true;
    final stream = await _nativeStt.startListening(
      localeId: _selectedLocaleId,
      preserveAudioSession: preserveAudioSession,
      emitPartialResults: true,
      accumulateResults: accumulateResults,
      allowOnlineFallback: allowOnlineFallback,
      emitAudio: _recording?.capturesAudio ?? false,
    );
    _nativeCaptureDetachedForResponseWait = false;
    _nativeSttSub = stream.listen(
      _handleNativeSttEvent,
      onError: (Object error, StackTrace stackTrace) {
        if (!_isListening || !_usingNativeLocalStt) return;
        _handleLocalRecognizerError(error);
      },
      onDone: () {
        if (_isListening && _usingNativeLocalStt && !_usingServerStt) {
          unawaited(_stopListening());
        }
      },
    );
  }

  void _handleNativeSttEvent(NativeSttEvent event) {
    if (event.type == 'audio') {
      final pcm = event.pcm;
      if (pcm != null) _recording?.add(pcm);
      return;
    }
    if (event.type == 'error' &&
        event.code == 'AUDIO_PRESERVATION_FAILED' &&
        _recording != null) {
      _reportRecognitionError(NativeSttException(
        event.message ?? 'Unable to preserve dictation audio',
        code: event.code,
      ));
      if (_usingNativeLocalStt) unawaited(_stopListening());
      return;
    }
    if (!_isListening || !_usingNativeLocalStt) return;

    switch (event.type) {
      case 'status':
        if (event.message == 'listening') {
          _localSttActive = true;
        }
      case 'result':
        final text = event.text;
        if (text == null) return;
        _handleNativeSttResult(text, event.isFinal);
      case 'error':
        _handleLocalRecognizerError(
          NativeSttException(
            event.message ?? 'Native speech recognition failed',
            code: event.code,
          ),
        );
      case 'done':
        // 致学超脑AI：PTT 按住说话时忽略引擎的 done 自动收尾，松手才停。
        if (_isListening &&
            !_usingServerStt &&
            !_holdUntilManualStopForCurrentListen) {
          unawaited(_stopListening());
        }
    }
  }

  void _handleNativeSttResult(String text, bool isFinal) {
    // 契约（v4.4.13，不可破坏）：Swift 端 NativeSttBridge 的 `text` 必须是
    // 「跨段 baseline ⊕ 当前段去重全文」的累积全文（由
    // NativeSttTranscriptAccumulator.emittedText 产出），而非本段增量。
    // 本方法按此契约整段替换 _currentText；若上游误投增量，长按停顿丢前文
    // 的问题会在此复现且 Dart 侧无法补救。
    // 相同文本不重复投递，避免 UI 端出现重复乱码。
    final corrected = _transcriptCorrector.correct(text);
    if (corrected == _currentText) {
      if (isFinal) _receivedFinalResult = true;
      return;
    }
    final prevLen = _currentText.length;
    _currentText = corrected;
    if (_currentText.isNotEmpty) {
      _textStreamController?.add(_currentText);
      _transcriptEventController?.add(
        VoiceTranscriptEvent(text: _currentText, isFinal: isFinal),
      );
    }
    if (isFinal) {
      _receivedFinalResult = true;
      // 致学超脑AI：PTT 按住说话时绝不因 final 结果自动 settle/stop，
      // 累积全文照常投递给 textStream 做实时预览，唯一提交点是松手。
      if (!_holdUntilManualStopForCurrentListen &&
          _shouldSettleNativeDictation(
            isFinal: true,
            nativeAccumulateResults: _nativeAccumulateResultsForCurrentListen,
            usingServerStt: _usingServerStt,
          )) {
        _scheduleNativeDictationSettle();
      }
    } else {
      _cancelNativeDictationSettle();
    }
    final delta = (_currentText.length - prevLen).clamp(0, 50);
    final mapped = (delta / 5.0).ceil();
    _lastIntensity = mapped.clamp(0, 10);
    try {
      _intensityController?.add(_lastIntensity);
    } catch (_) {}
  }

  void _scheduleNativeDictationSettle() {
    _nativeDictationSettleTimer?.cancel();
    _nativeDictationSettleTimer = Timer(_nativeDictationFinalSettleDelay, () {
      // 致学超脑AI：PTT 按住说话时定时器也不得提前 stop（双保险）。
      if (_holdUntilManualStopForCurrentListen ||
          !_isListening ||
          !_usingNativeLocalStt ||
          !_nativeAccumulateResultsForCurrentListen ||
          _usingServerStt) {
        return;
      }
      unawaited(_stopListening());
    });
  }

  void _cancelNativeDictationSettle() {
    _nativeDictationSettleTimer?.cancel();
    _nativeDictationSettleTimer = null;
  }

  Future<Stream<String>> startListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    final stopRequests = _stopRequests;
    var inFlight = _startListeningInFlight;
    while (inFlight != null) {
      if (_startListeningInFlightStopRequests == stopRequests) {
        return inFlight;
      }
      // A stop has cancelled that start, so it will come back empty; start
      // afresh once it has.
      await inFlight;
      inFlight = _startListeningInFlight;
    }

    final startFuture = _startListeningInternal(
      iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
      nativeAccumulateResults: nativeAccumulateResults,
      holdServerRecorderForResponseWait: holdServerRecorderForResponseWait,
      stopRequests: stopRequests,
      recording: recording,
    );
    _startListeningInFlight = startFuture;
    _startListeningInFlightStopRequests = stopRequests;
    try {
      return await startFuture;
    } finally {
      if (identical(_startListeningInFlight, startFuture)) {
        _startListeningInFlight = null;
      }
    }
  }

  Future<Stream<String>> _startListeningInternal({
    required bool iosAudioSessionManagedExternally,
    required bool nativeAccumulateResults,
    required bool holdServerRecorderForResponseWait,
    required int stopRequests,
    required VoiceInputRecording? recording,
  }) async {
    // 致学超脑AI：在入口即消费「按住说话」请求，保证任何提前返回路径都不会
    // 把开关残留给下一次非 PTT 录音。
    _holdUntilManualStopForCurrentListen =
        _holdUntilManualStopRequestedForNextListen;
    _holdUntilManualStopRequestedForNextListen = false;

    if (!_isInitialized) {
      throw Exception('Voice input not initialized');
    }
    // The chat may now be one whose backend cannot transcribe, which needs
    // the device recognition a server-only start skipped.
    if (!prefersServerOnly && !_didAttemptLocalInitialization) {
      await initialize();
    }

    if (_startingLocalStt != null) {
      try {
        await _startingLocalStt;
      } catch (_) {}
    }

    final bool canUseLocal = _localSttAvailable;
    final bool serverAvailable = hasServerStt;
    final bool shouldUseLocal = canUseLocal && !prefersServerOnly;
    final bool shouldUseServer =
        serverAvailable &&
        (prefersServerOnly || (!shouldUseLocal && !prefersDeviceOnly));

    if (_isListening) {
      await _stopListening();
    }
    // A stop still waiting for the server writes its transcript to the
    // streams and then closes them; let it finish before this listen opens
    // new ones.
    if (_stopsInFlight.isNotEmpty) {
      await Future.wait(_stopsInFlight.toList());
    }
    final resumeHeldServerRecorder =
        shouldUseServer && isHoldingServerRecorderForResponse;
    if (!resumeHeldServerRecorder && isHoldingServerRecorderForResponse) {
      await _stopListening();
    }
    if (!shouldUseLocal && _nativeCaptureDetachedForResponseWait) {
      await _stopNativeLocalStt();
    }
    // A stop asked for while this start waited cancels it.
    if (stopRequests != _stopRequests) {
      return const Stream<String>.empty();
    }
    final listenGeneration = ++_listenGeneration;
    _recording = recording;

    _textStreamController = StreamController<String>.broadcast();
    _transcriptEventController =
        StreamController<VoiceTranscriptEvent>.broadcast();
    _currentText = '';
    _isListening = true;
    _receivedFinalResult = false;
    _completedTranscriptIsSendable = false;
    _cancelNativeDictationSettle();
    _intensityController = StreamController<int>.broadcast();
    _lastIntensity = 0;
    _usingServerStt = false;
    _nativeAccumulateResultsForCurrentListen = nativeAccumulateResults;
    _holdServerRecorderForResponseWait = holdServerRecorderForResponseWait;

    try {
      await recording?.prepare?.call();
    } catch (_) {
      await _stopListening();
      rethrow;
    }
    if (listenGeneration != _listenGeneration || !_isListening) {
      await recording?.close();
      return const Stream<String>.empty();
    }

    ConduitHaptics.heavyImpact();

    _startIntensityDecayTimer();

    if (shouldUseLocal) {
      _autoStopTimer?.cancel();
      _autoStopTimer = Timer(_localRecognitionMaxDuration, () {
        if (_isListening) {
          unawaited(_stopListening());
        }
      });
      try {
        debugPrint('Starting local recognition...');
        await _startLocalRecognition(
          allowOnlineFallback: !prefersDeviceOnly,
          iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
          nativeAccumulateResults: nativeAccumulateResults,
        );
        debugPrint('Local recognition started');
      } catch (error) {
        debugPrint('Failed to start local recognition: $error');
        if (!_isListening) {
          return _textStreamController!.stream;
        }
        _reportRecognitionError(error);
        await _stopListening();
      }
    } else if (shouldUseServer) {
      _usingServerStt = true;
      _listeningSpeech = _serverSpeech();
      _autoStopTimer?.cancel();
      // Speech still in progress at the cap is transcribed with the rest. A
      // call holds its recorder, as it does when a pause ends speech.
      _autoStopTimer = Timer(_serverRecordingMaxDuration, () {
        // 致学超脑AI（v4.4.7 问题2）：PTT「按住说话」的唯一停止点是松手，
        // 超时不得中途 stop 结算并清空累积音频，否则说很多话会丢前段。
        // 普通 listen 仍保留这条超时保护。
        if (_holdUntilManualStopForCurrentListen) return;
        if (_isListening) {
          unawaited(
            _stopListening(
              holdServerRecorderForResponseWait:
                  _holdServerRecorderForResponseWait,
            ),
          );
        }
      });
      Future(() async {
        try {
          final resumed =
              resumeHeldServerRecorder &&
              await _resumeHeldServerRecording(
                listenGeneration: listenGeneration,
              );
          if (!resumed) {
            await _startServerRecording(
              iosAudioSessionManagedExternally:
                  iosAudioSessionManagedExternally,
              listenGeneration: listenGeneration,
            );
          }
        } catch (error) {
          if (!_isListening || listenGeneration != _listenGeneration) return;
          _reportRecognitionError(error);
          await _stopListening();
        }
      });
    } else {
      final Exception error;
      if (prefersDeviceOnly) {
        error = Exception(
          'On-device speech recognition required but unavailable',
        );
      } else if (prefersServerOnly) {
        error = Exception('Server speech-to-text is not configured');
      } else {
        error = Exception('Speech recognition not available on this device');
      }
      Future.microtask(() {
        _reportRecognitionError(error);
        unawaited(_stopListening());
      });
    }

    return _textStreamController?.stream ?? const Stream<String>.empty();
  }

  /// 致学超脑AI：PTT「按住说话」专用开关。
  ///
  /// 开启后，紧接着的一次 listen 只把识别文本累积投递到 [textStream] 供实时
  /// 预览，绝不因 VAD 停顿、本机 STT final、静音超时或引擎 done 事件自动
  /// stop；唯一停止点是用户松手触发的 [stopListening]。
  /// 开关在下一次 listen 启动时自动消费并复位，不影响语音通话等其它链路。
  /// 此处刻意不改 [beginListening]/[startListening] 的方法签名，以免破坏
  /// 测试替身里已有的 @override，避免引入编译错误。
  void setHoldUntilManualStopForNextListen(bool enabled) {
    _holdUntilManualStopRequestedForNextListen = enabled;
  }

  /// Centralized entry point to begin voice recognition.
  /// Ensures initialization and microphone permission before starting.
  Future<Stream<String>> beginListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    await initialize();
    // For on-device STT we preflight the microphone permission so we can
    // fail fast with a clear error before starting any recognition.
    //
    // For server-only STT we skip the preflight check and let the VAD /
    // recording pipeline request or validate permissions as needed. This
    // avoids false negatives from the lightweight probe and prevents
    // blocking server STT when the platform would otherwise allow it.
    if (!prefersServerOnly) {
      final hasMic = await checkPermissions();
      if (!hasMic) {
        throw Exception('Microphone permission not granted');
      }
    }
    return await startListening(
      iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
      nativeAccumulateResults: nativeAccumulateResults,
      holdServerRecorderForResponseWait: holdServerRecorderForResponseWait,
      recording: recording,
    );
  }

  @override
  Future<Stream<VoiceTranscriptEvent>> beginListeningEvents({
    bool iosAudioSessionManagedExternally = false,
  }) async {
    await beginListening(
      iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
      nativeAccumulateResults: false,
      holdServerRecorderForResponseWait: true,
    );
    return transcriptEvents;
  }

  @override
  Future<void> stopListening() async {
    ++_stopRequests;
    await _stopListening();
  }

  /// Prepares the current recognizer for a response-wait handoff. Returns true
  /// when the live server recorder already owns discard-only capture.
  @override
  Future<bool> prepareResponseWaitHandoff() async {
    if (isHoldingServerRecorderForResponse) return true;
    if (_nativeCaptureDetachedForResponseWait) return false;

    if (supportsNativeResponseWaitCapture && _usingNativeLocalStt) {
      ++_listenGeneration;
      _autoStopTimer?.cancel();
      _autoStopTimer = null;
      _cancelNativeDictationSettle();
      _intensityDecayTimer?.cancel();
      _intensityDecayTimer = null;
      _isListening = false;
      _localSttActive = false;
      _usingNativeLocalStt = false;
      _completedTranscriptIsSendable =
          _currentText.trim().isNotEmpty && _receivedFinalResult;
      final nativeSubscription = _nativeSttSub;
      _nativeSttSub = null;
      await nativeSubscription?.cancel();
      await _nativeStt.detachListeningEvents();
      _nativeCaptureDetachedForResponseWait = true;
      await _closeControllers();
      return false;
    }

    await stopListening();
    return false;
  }

  Future<void> _stopListening({
    bool holdServerRecorderForResponseWait = false,
  }) async {
    final generation = ++_listenGeneration;
    if (!_isListening) {
      // Earlier stops may still be waiting for the server's transcript.
      // Closing the streams under them would lose the text (#822), so wait
      // for them while anything still listens for that text.
      if (_stopsInFlight.isNotEmpty && _hasTranscriptConsumer) {
        await Future.wait(_stopsInFlight.toList());
        // A listen started or stopped meanwhile is not this stop's to end.
        if (generation != _listenGeneration) return;
      }
      if (_nativeCaptureDetachedForResponseWait) {
        _nativeCaptureDetachedForResponseWait = false;
        await _nativeStt.stopListening();
      }
      if (_usingServerStt ||
          _serverVadRecorderSession?.isHoldingForResponse == true) {
        await _stopVadRecording();
        _usingServerStt = false;
        _holdServerRecorderForResponseWait = false;
        await _closeControllers();
      }
      return;
    }

    final stop = _stopActiveListening(
      holdServerRecorderForResponseWait: holdServerRecorderForResponseWait,
    );
    _stopsInFlight.add(stop);
    try {
      await stop;
    } finally {
      _stopsInFlight.remove(stop);
    }
  }

  Future<void> _stopActiveListening({
    required bool holdServerRecorderForResponseWait,
  }) async {
    _autoStopTimer?.cancel();
    _autoStopTimer = null;
    _cancelNativeDictationSettle();

    if (_usingServerStt) {
      _isListening = false;
      // 致学超脑AI（v4.4.7 问题2·根治）：先于停 VAD 取走按住期间累积的
      // 全部原始 PCM（取走即清空）；停录过程中的尾部回调不会落在这次
      // 提交之后——下一次 start 会重建缓冲。
      final capturedPcm = _takeCapturedPcm();
      await _stopVadRecording(
        holdRecorderForResponse: holdServerRecorderForResponseWait,
      );
      await _closeRecording();
      final samples = _vadPendingSamples;
      _vadPendingSamples = null;
      final shouldProcessSamples = _shouldProcessServerSamples(
        hasTextConsumer: _textStreamController?.hasListener ?? false,
        hasTranscriptEventConsumer:
            _transcriptEventController?.hasListener ?? false,
      );
      if (shouldProcessSamples) {
        if (capturedPcm.isNotEmpty) {
          // 优先用连续原始 PCM 一次性提交，彻底绕开 VAD 分段吐片的
          // 覆盖/丢段路径；这是「停顿前内容被截断」的根治。
          await _transcribePcmWithStatus(capturedPcm);
        } else if (samples != null && samples.isNotEmpty) {
          // 无原始 PCM（如测试替身只喂 VAD 片段）时沿用旧路径。
          await _transcribeWithStatus(samples);
        }
      }
    } else {
      final wasUsingNativeLocalStt = _usingNativeLocalStt;
      await _stopNativeLocalStt();
      await _closeRecording();
      _completedTranscriptIsSendable =
          _currentText.trim().isNotEmpty && _receivedFinalResult;
      _isListening = false;
      // 致学超脑AI：这里投递的是累积全文（云端分段已在 _processVadSamples
      // 拼接），订阅端整段替换，故不再做局部拼接。
      if (_currentText.isNotEmpty &&
          (!wasUsingNativeLocalStt || !_receivedFinalResult)) {
        _textStreamController?.add(_currentText);
      }
    }

    _intensityDecayTimer?.cancel();
    _intensityDecayTimer = null;
    _lastIntensity = 0;

    await _closeControllers();

    if (_serverVadRecorderSession?.isHoldingForResponse != true) {
      _usingServerStt = false;
      _holdServerRecorderForResponseWait = false;
    }
  }

  Future<void> _stopNativeLocalStt() async {
    final pendingStart = _startingLocalStt;
    if (pendingStart != null) {
      try {
        await pendingStart;
      } catch (_) {}
    }

    _localSttActive = false;
    _usingNativeLocalStt = false;
    _nativeCaptureDetachedForResponseWait = false;
    final subscription = _nativeSttSub;
    _nativeSttSub = null;
    if (_recording == null) await subscription?.cancel();
    try {
      await _nativeStt.stopListening();
    } catch (_) {
    } finally {
      await subscription?.cancel();
    }
  }

  Future<void> _closeRecording() async {
    final recording = _recording;
    _recording = null;
    try {
      await recording?.close();
    } catch (_) {
      // The draft writer retains failed chunks and reports its own save/retry
      // UI. A storage failure must not discard the recognition result.
    }
  }

  Future<void> _ensureLocalSttReset() async {
    _cancelNativeDictationSettle();
    _localSttActive = false;
    _usingNativeLocalStt = false;
    _nativeCaptureDetachedForResponseWait = false;
    final subscription = _nativeSttSub;
    _nativeSttSub = null;
    await subscription?.cancel();
    try {
      await _nativeStt.stopListening();
    } catch (_) {}
  }

  Future<bool> _resumeHeldServerRecording({
    required int listenGeneration,
  }) async {
    bool lostOwnership() =>
        listenGeneration != _listenGeneration ||
        !_isListening ||
        !_usingServerStt;

    final vad = _vadHandler;
    final recorderSession = _serverVadRecorderSession;
    if (lostOwnership() ||
        vad == null ||
        recorderSession == null ||
        !recorderSession.isHoldingForResponse) {
      return false;
    }

    _vadPendingSamples = null;
    _clearCapturedPcm(); // 续录开启新一轮累积，不混入上一轮的音频。
    await _setupVadStreams(vad);
    if (lostOwnership()) return false;
    final resumed = await recorderSession.resumeForwarding(
      connectVad: (audioStream) => _connectServerVad(vad, audioStream),
    );
    if (resumed && !lostOwnership()) _armNoSpeechTimer(listenGeneration);
    return resumed;
  }

  Future<void> _startServerRecording({
    required bool iosAudioSessionManagedExternally,
    required int listenGeneration,
  }) async {
    bool lostOwnership() =>
        listenGeneration != _listenGeneration ||
        !_isListening ||
        !_usingServerStt;

    // Make sure any previous recorder session is fully stopped before we
    // dispose/create handlers. This avoids Android VAD races where internal
    // frame callbacks outlive immediate dispose().
    if (lostOwnership()) return;
    await _stopVadRecording();
    if (lostOwnership()) return;
    await _disposeVadHandler();
    if (lostOwnership()) return;
    _vadPendingSamples = null;
    _clearCapturedPcm(); // 新录音从零开始累积全量 PCM。

    // Create fresh native resources for every session so audio-focus failures
    // cannot poison the next recording attempt.
    final vad = _vadHandlerFactory();
    final recorderSession = ServerVadRecorderSession(
      _serverVadRecorderFactory(),
    );
    _vadHandler = vad;
    _serverVadRecorderSession = recorderSession;
    await _setupVadStreams(vad);

    try {
      await recorderSession.start(
        iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
        // The platform routing that used to be spelled out here now follows
        // from the profile; see RecordAudioCapture.
        config: AudioCaptureConfig(
          profile: Platform.isAndroid && iosAudioSessionManagedExternally
              ? AudioCaptureProfile.voiceCall
              : AudioCaptureProfile.dictation,
          sampleRate: _vadSampleRate,
        ),
        connectVad: (audioStream) => _connectServerVad(vad, audioStream),
        // 致学超脑AI（v4.4.7 问题2·根治）：在喂波形之外，独立累积全部原始
        // PCM。采集端 config 为 16 kHz / 1 channel / 16 bit，与 WAV 转换
        // 头一致，无需重采样，直接拼 WAV 提交即可避免变速/变调。
        onAudioCaptured: (pcm) {
          if (_usingServerStt) _appendCapturedPcm(pcm);
          _recording?.add(pcm);
        },
        onRecorderError: (error, stackTrace) {
          if (!identical(_serverVadRecorderSession, recorderSession) ||
              !_usingServerStt) {
            return;
          }
          if (!_isListening && !_responseCaptureFailureController.isClosed) {
            _responseCaptureFailureController.add(error);
          }
          _reportRecognitionError(error);
          unawaited(_stopListening());
        },
      );
      if (!lostOwnership()) _armNoSpeechTimer(listenGeneration);
    } catch (error) {
      // If starting the audio stream fails (e.g. recorder disposed),
      // drop this handler so the next session gets a clean instance.
      if (identical(_vadHandler, vad)) {
        _vadHandler = null;
        if (identical(_serverVadRecorderSession, recorderSession)) {
          _serverVadRecorderSession = null;
        }
        try {
          await vad.dispose();
        } catch (_) {}
      }

      // Known Android issue: the underlying AudioRecorder can be in a bad
      // state after audio focus changes triggered by TTS playback. When
      // this happens and local STT is available, transparently fall back
      // to on-device STT instead of failing the entire voice turn.
      final canFallbackToLocal = _localSttAvailable && !prefersServerOnly;
      if (error is PlatformException &&
          error.code == 'record' &&
          (error.message ?? '').contains(
            'Recorder has not yet been created or has already been disposed.',
          ) &&
          canFallbackToLocal &&
          _isListening) {
        debugPrint(
          'VadHandler.startListening failed due to recorder error – '
          'falling back to local STT.',
        );
        _usingServerStt = false;
        try {
          await _stopVadRecording();
        } catch (_) {}
        await _startLocalRecognition(
          allowOnlineFallback: !prefersDeviceOnly,
          iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
          nativeAccumulateResults: _nativeAccumulateResultsForCurrentListen,
        );
        return;
      }

      rethrow;
    }
  }

  Future<void> _connectServerVad(
    VadHandler vad,
    Stream<Uint8List> audioStream,
  ) {
    final settings = _ref?.read(appSettingsProvider);
    final silenceMs =
        settings?.voiceSilenceDuration ??
        SettingsService.defaultVoiceSilenceDurationMs;
    final redemptionFrames = silenceDurationToVadFrames(
      silenceMs,
      frameSamples: _vadFrameSamples,
    );
    return vad.startListening(
      frameSamples: _vadFrameSamples,
      model: 'v5',
      baseAssetPath: _bundledVadAssetBasePath,
      minSpeechFrames: _vadMinSpeechFrames,
      preSpeechPadFrames: _vadPreSpeechPadFrames,
      redemptionFrames: redemptionFrames,
      endSpeechPadFrames: _vadEndSpeechPadFrames,
      positiveSpeechThreshold: _vadPositiveSpeechThreshold,
      negativeSpeechThreshold: _vadNegativeSpeechThreshold,
      // 致学超脑AI：vad 0.0.8 中该参数只约束显式 pauseListening() 的
      // forceEndSpeech，PTT 链路从不调用 pause；取反会关掉每次静音停顿
      // 吐出的 onSpeechEnd 片段，只剩 stop 时最后一段，长语音因此丢字。
      // 恒为 true：每段停顿照常吐片段，累积到 _vadPendingSamples，
      // 松手后由 _stopActiveListening 一次性提交完整音频。
      submitUserSpeechOnPause: true,
      audioStream: audioStream,
    );
  }

  Future<void> _setupVadStreams(VadHandler vad) async {
    await _vadSpeechEndSub?.cancel();
    _vadSpeechEndSub = vad.onSpeechEnd.listen((samples) {
      if (!_usingServerStt) return;
      if (samples.isEmpty) return;
      // Taken even once listening has stopped: stopping the VAD hands over
      // the speech still in progress (submitUserSpeechOnPause), and that
      // arrives after a stop has set _isListening to false (#752, #853).
      final pending = _vadPendingSamples;
      // 致学超脑AI（v4.4.7 问题2·根因①）：首段必须拷贝。若 VAD 复用/续写
      // 同一 List，直接引用 samples 会让下一次停顿覆盖前一段（停顿前内容
      // 被截断）；测试替身用独立 List 恰好测不出这个别名问题。
      _vadPendingSamples = pending == null
          ? Float64List.fromList(samples)
          : (Float64List(pending.length + samples.length)
              ..setAll(0, pending)
              ..setAll(pending.length, samples));
      // 致学超脑AI：PTT 按住说话期间，停顿不再自动 stop/结算；样本照常
      // 累积，等用户松手 _stopListening 时一并交给云端 STT，绝不丢前半段。
      if (_isListening && !_holdUntilManualStopForCurrentListen) {
        unawaited(
          _stopListening(
            holdServerRecorderForResponseWait:
                _holdServerRecorderForResponseWait,
          ),
        );
      }
    });

    await _vadFrameSub?.cancel();
    _vadFrameSub = vad.onFrameProcessed.listen((frameData) {
      if (!_isListening) return;
      // Measured against the threshold that keeps speech going, not the one
      // that starts it, so quiet speakers are not taken for silence.
      if (frameData.isSpeech >= _vadNegativeSpeechThreshold) {
        _sinceServerSpeech.reset();
      }
      final intensity = _intensityFromVadFrame(frameData.frame);
      _lastIntensity = intensity;
      try {
        _intensityController?.add(_lastIntensity);
      } catch (_) {}
    });

    await _vadErrorSub?.cancel();
    _vadErrorSub = vad.onError.listen((message) {
      _reportRecognitionError(Exception(message));
      if (_isListening) {
        unawaited(_stopListening());
      }
    });
  }

  /// Waits [_serverNoSpeechTimeout] from now, restarted by every frame scored
  /// as speech, and then ends the listen. It never cuts speech short: once
  /// speech has started, the VAD's silence window ends it first.
  void _armNoSpeechTimer(int listenGeneration) {
    _sinceServerSpeech
      ..reset()
      ..start();
    _scheduleNoSpeechCheck(_serverNoSpeechTimeout, listenGeneration);
  }

  void _scheduleNoSpeechCheck(Duration delay, int listenGeneration) {
    _noSpeechTimer?.cancel();
    _noSpeechTimer = Timer(delay, () {
      final remaining = _serverNoSpeechTimeout - _sinceServerSpeech.elapsed;
      if (remaining > Duration.zero) {
        _scheduleNoSpeechCheck(remaining, listenGeneration);
        return;
      }
      _noSpeechTimer = null;
      if (!_isListening ||
          !_usingServerStt ||
          listenGeneration != _listenGeneration) {
        return;
      }
      // 致学超脑AI：PTT 按住说话不因静音超时提前结算，松手才停。
      if (_holdUntilManualStopForCurrentListen) return;
      unawaited(_stopListening());
    });
  }

  void _cancelNoSpeechTimer() {
    _noSpeechTimer?.cancel();
    _noSpeechTimer = null;
    _sinceServerSpeech.stop();
  }

  Future<void> _stopVadRecording({bool holdRecorderForResponse = false}) async {
    _cancelNoSpeechTimer();
    final vad = _vadHandler;
    final recorderSession = _serverVadRecorderSession;
    var recorderHeld = false;
    if (holdRecorderForResponse) {
      try {
        recorderHeld = await recorderSession?.holdForResponse() ?? false;
      } catch (_) {}
    } else {
      try {
        await recorderSession?.stopForwarding();
      } catch (_) {}
    }
    if (vad != null) {
      // Let the VAD score the audio it was already handed, so the speech it
      // hands over on stop runs to where the recording ended.
      await Future<void>.delayed(Duration.zero);
      try {
        await vad.stopListening();
      } catch (_) {}
    }
    if (!recorderHeld) {
      try {
        await recorderSession?.stopRecorder();
      } catch (_) {}
    }
    await _vadSpeechEndSub?.cancel();
    _vadSpeechEndSub = null;
    await _vadFrameSub?.cancel();
    _vadFrameSub = null;
    await _vadErrorSub?.cancel();
    _vadErrorSub = null;
  }

  Future<void> _disposeVadHandler() async {
    final vad = _vadHandler;
    final recorderSession = _serverVadRecorderSession;
    _vadHandler = null;
    _serverVadRecorderSession = null;
    if (vad != null || recorderSession != null) {
      try {
        // Give the recorder callback loop a brief window to quiesce before
        // disposing internal stream controllers.
        await Future<void>.delayed(_vadDisposeCooldown);
        await vad?.dispose();
      } catch (_) {}
      try {
        await recorderSession?.dispose();
      } catch (_) {}
    }
  }

  /// Runs one transcription while keeping [transcribing] true for as long as
  /// any transcription is still in flight; VAD stops can overlap.
  Future<void> _transcribeWithStatus(List<double> samples) =>
      _runTranscriptionWithStatus(() => _processVadSamples(samples));

  /// 致学超脑AI（v4.4.7 问题2）：全量 PCM 路径与 VAD 片段路径共用同一套
  /// 进行中状态管理，识别期间 [transcribing] 一样保持 true（动态指示不丢）。
  Future<void> _transcribePcmWithStatus(Uint8List pcm) =>
      _runTranscriptionWithStatus(() => _processCapturedPcm(pcm));

  Future<void> _runTranscriptionWithStatus(Future<void> Function() operation) {
    late final Future<void> task;
    task = () async {
      try {
        await operation();
      } finally {
        _activeTranscriptions.remove(task);
        transcribing.value = _activeTranscriptions.isNotEmpty;
      }
    }();
    _activeTranscriptions.add(task);
    transcribing.value = true;
    return task;
  }

  /// 云端 VAD 每段返回的是单段增量：先去掉与已有文本末尾重叠的前缀，再追加。
  /// 投递给订阅端的始终是累积全文；本机 STT 走覆盖逻辑，不经过这里。
  static String _appendTranscriptSegment(String previous, String segment) {
    final next = segment.trim();
    if (next.isEmpty) return previous;
    final head = previous.trimRight();
    if (head.isEmpty) return next;

    // 最长前缀匹配：新段开头若与上一段末尾重合，去掉重合部分再接上，
    // 避免「帮帮我帮我今天…」这类重复。
    final maxOverlap = head.length < next.length ? head.length : next.length;
    for (var length = maxOverlap; length > 0; length--) {
      if (head.endsWith(next.substring(0, length))) {
        final tail = next.substring(length);
        if (tail.trim().isEmpty) return head;
        return '$head$tail';
      }
    }
    // 无重叠时用单个空格接续：连续口语应连成一句，不逐段断行。
    return '$head $next';
  }

  Future<void> _processVadSamples(List<double> samples) async {
    await _submitWavBytes(_samplesToWav(samples));
  }

  /// 致学超脑AI（v4.4.7 问题2）：按住期间累积的全部原始 PCM 一次性提交。
  /// 采集格式（16 kHz / mono / 16-bit）与 WAV 头一致，直接拼装不重采样。
  Future<void> _processCapturedPcm(Uint8List pcm) async {
    await _submitWavBytes(_pcmBytesToWav(pcm));
  }

  Future<void> _submitWavBytes(Uint8List wavBytes) async {
    final speech = _listeningSpeech;
    if (speech == null || !speech.canTranscribe) return;
    if (wavBytes.isEmpty) return;

    try {
      final fileName =
          'conduit_voice_${DateTime.now().millisecondsSinceEpoch}.wav';

      final transcript = await speech.transcribe(
        wavBytes,
        fileName: fileName,
        mimeType: 'audio/wav',
        language: _languageForServer(),
      );

      // 问题3：云端 VAD 每段是单段增量；只纠正本段，再追加成累积全文。
      final corrected = _transcriptCorrector.correct(transcript);
      if (corrected.isNotEmpty) {
        _currentText = _appendTranscriptSegment(_currentText, corrected);
        _completedTranscriptIsSendable = true;
        _textStreamController?.add(_currentText);
        _transcriptEventController?.add(
          VoiceTranscriptEvent(text: _currentText, isFinal: true),
        );
      } else {
        throw StateError('Empty transcription result');
      }
    } catch (error) {
      _reportRecognitionError(error);
    }
  }

  /// Converts a silence timeout into VAD frames without shortening the pause.
  @visibleForTesting
  static int silenceDurationToVadFrames(
    int milliseconds, {
    int frameSamples = _vadFrameSamples,
  }) {
    final frameDurationMs = (frameSamples / _vadSampleRate) * 1000;
    final frames = (milliseconds / frameDurationMs).ceil();
    return frames.clamp(_minVadRedemptionFrames, _maxVadRedemptionFrames);
  }

  bool get _hasTranscriptConsumer => _shouldProcessServerSamples(
    hasTextConsumer: _textStreamController?.hasListener ?? false,
    hasTranscriptEventConsumer:
        _transcriptEventController?.hasListener ?? false,
  );

  static bool _shouldProcessServerSamples({
    required bool hasTextConsumer,
    required bool hasTranscriptEventConsumer,
  }) => hasTextConsumer || hasTranscriptEventConsumer;

  @visibleForTesting
  static bool shouldProcessServerSamplesForTesting({
    required bool hasTextConsumer,
    required bool hasTranscriptEventConsumer,
  }) {
    return _shouldProcessServerSamples(
      hasTextConsumer: hasTextConsumer,
      hasTranscriptEventConsumer: hasTranscriptEventConsumer,
    );
  }

  @visibleForTesting
  static String? resolveServerLanguageHint({String? configuredLanguageCode}) {
    // Open WebUI auto-detects speech language only when the language form
    // field is omitted. A null setting must therefore stay null.
    return SettingsService.normalizeSttLanguageCode(configuredLanguageCode);
  }

  @visibleForTesting
  static bool shouldSettleNativeDictationForTesting({
    required bool isFinal,
    required bool nativeAccumulateResults,
    required bool usingServerStt,
  }) {
    return _shouldSettleNativeDictation(
      isFinal: isFinal,
      nativeAccumulateResults: nativeAccumulateResults,
      usingServerStt: usingServerStt,
    );
  }

  static bool _shouldSettleNativeDictation({
    required bool isFinal,
    required bool nativeAccumulateResults,
    required bool usingServerStt,
  }) {
    return isFinal && nativeAccumulateResults && !usingServerStt;
  }

  int _intensityFromVadFrame(List<double> frame) {
    if (frame.isEmpty) return 0;
    double peak = 0;
    for (final sample in frame) {
      final value = sample.abs();
      if (value > peak) {
        peak = value;
      }
    }
    final scaled = (peak * 12).round();
    return scaled.clamp(0, 10);
  }

  /// 44 字节 PCM WAV 头，16 kHz / mono / 16-bit —— VAD 浮点片段路径与
  /// 全量原始 PCM 路径共用，确保两者采样率/位深完全一致。
  void _writeWavHeader(Uint8List buffer, int dataLength) {
    const bytesPerSample = 2;
    const numChannels = 1;
    final byteRate = _vadSampleRate * numChannels * bytesPerSample;
    final blockAlign = numChannels * bytesPerSample;
    final view = ByteData.view(buffer.buffer);

    // RIFF chunk
    buffer.setRange(0, 4, ascii.encode('RIFF'));
    view.setUint32(4, 36 + dataLength, Endian.little);
    buffer.setRange(8, 12, ascii.encode('WAVE'));

    // fmt chunk
    buffer.setRange(12, 16, ascii.encode('fmt '));
    view.setUint32(16, 16, Endian.little); // PCM chunk size
    view.setUint16(20, 1, Endian.little); // AudioFormat (1 = PCM)
    view.setUint16(22, numChannels, Endian.little);
    view.setUint32(24, _vadSampleRate, Endian.little);
    view.setUint32(28, byteRate, Endian.little);
    view.setUint16(32, blockAlign, Endian.little);
    view.setUint16(34, 16, Endian.little); // BitsPerSample

    // data chunk
    buffer.setRange(36, 40, ascii.encode('data'));
    view.setUint32(40, dataLength, Endian.little);
  }

  Uint8List _samplesToWav(List<double> samples) {
    if (samples.isEmpty) {
      return Uint8List(0);
    }
    final dataLength = samples.length * 2; // 2 bytes per sample (16-bit)
    const headerSize = 44;
    final buffer = Uint8List(headerSize + dataLength);
    _writeWavHeader(buffer, dataLength);

    // Write samples
    final view = ByteData.view(buffer.buffer);
    var offset = headerSize;
    for (var i = 0; i < samples.length; i++) {
      final clamped = samples[i].clamp(-1.0, 1.0);
      // Convert float to 16-bit PCM
      final pcm = (clamped * 32767).round().clamp(-32768, 32767);
      view.setInt16(offset, pcm, Endian.little);
      offset += 2;
    }

    return buffer;
  }

  /// 致学超脑AI（v4.4.7 问题2）：把累积的原始 16-bit mono PCM 直接封装成
  /// 与 [_samplesToWav] 完全同格式的 WAV，不重采样、不改变位深。
  Uint8List _pcmBytesToWav(Uint8List pcm) {
    if (pcm.isEmpty) return Uint8List(0);
    const headerSize = 44;
    final buffer = Uint8List(headerSize + pcm.length);
    _writeWavHeader(buffer, pcm.length);
    buffer.setRange(headerSize, headerSize + pcm.length, pcm);
    return buffer;
  }

  String? _languageForServer() {
    final settings = _ref?.read(appSettingsProvider);
    return resolveServerLanguageHint(
      configuredLanguageCode: settings?.sttLanguageCode,
    );
  }

  Future<void> _closeControllers() async {
    if (_textStreamController != null) {
      try {
        await _textStreamController?.close();
      } catch (_) {}
      _textStreamController = null;
    }
    if (_transcriptEventController != null) {
      try {
        await _transcriptEventController?.close();
      } catch (_) {}
      _transcriptEventController = null;
    }
    if (_intensityController != null) {
      try {
        await _intensityController?.close();
      } catch (_) {}
      _intensityController = null;
    }
  }

  void _startIntensityDecayTimer() {
    _intensityDecayTimer?.cancel();
    _intensityDecayTimer = Timer.periodic(const Duration(milliseconds: 120), (
      _,
    ) {
      if (!_isListening) return;
      if (_lastIntensity <= 0) return;
      _lastIntensity = (_lastIntensity - 1).clamp(0, 10);
      try {
        _intensityController?.add(_lastIntensity);
      } catch (_) {}
    });
  }

  Future<void> dispose() async {
    await stopListening();
    _cancelNativeDictationSettle();
    _cancelNoSpeechTimer();
    await _disposeVadHandler();
    await _nativeSttSub?.cancel();
    _nativeSttSub = null;
    try {
      await _nativeStt.stopListening();
    } catch (_) {}
    if (!_responseCaptureFailureController.isClosed) {
      await _responseCaptureFailureController.close();
    }
    // A transcription started by an earlier stop may still be in flight; let
    // it clear the notifier before the notifier goes away.
    await Future.wait(_activeTranscriptions.toList());
    transcribing.dispose();
  }
}

final voiceInputServiceProvider = Provider<VoiceInputService>((ref) {
  final service = VoiceInputService(
    serverSpeech: () => ref.read(serverSpeechProviderProvider),
    ref: ref,
  );
  final currentSettings = ref.read(appSettingsProvider);
  service.updatePreference(currentSettings.sttPreference);
  service.setLocale(currentSettings.voiceLocaleId);
  ref.listen<AppSettings>(appSettingsProvider, (previous, next) {
    if (previous?.sttPreference != next.sttPreference) {
      service.updatePreference(next.sttPreference);
    }
    if (previous?.voiceLocaleId != next.voiceLocaleId) {
      service.setLocale(next.voiceLocaleId);
    }
  });
  ref.onDispose(service.dispose);
  return service;
});

@Riverpod(keepAlive: true)
Future<bool> voiceInputAvailable(Ref ref) async {
  final service = ref.watch(voiceInputServiceProvider);
  if (!service.isSupportedPlatform) return false;

  // IMPORTANT:
  // Do NOT initialize STT or request microphone/speech permissions here.
  // This provider is watched by the chat UI during app startup; calling
  // initialize() or checkPermissions() would trigger permission dialogs
  // before the user explicitly opts into voice features.
  //
  // Instead, treat voice input as "available" based on platform support
  // and configuration only. The actual initialization + permission flow
  // happens on-demand via VoiceInputService.beginListening().

  // Server-only STT uses the device in a chat whose backend cannot
  // transcribe, so it never hides voice input. Watched so the answer follows
  // the selected model.
  ref.watch(serverSpeechProviderProvider);

  // For device-only (or mixed) preferences, assume voice input is
  // potentially available on supported platforms. Any missing
  // permissions or lack of local STT support will be handled when
  // beginListening() is called.
  return true;
}

final voiceInputStreamProvider = StreamProvider<String>((ref) {
  final service = ref.watch(voiceInputServiceProvider);
  return service.textStream;
});

/// Stream of crude voice intensity for waveform visuals
final voiceIntensityStreamProvider = StreamProvider<int>((ref) {
  final service = ref.watch(voiceInputServiceProvider);
  return service.intensityStream;
});

final localVoiceRecognitionAvailableProvider = FutureProvider<bool>((
  ref,
) async {
  final localeId = ref.watch(
    appSettingsProvider.select((settings) => settings.voiceLocaleId),
  );
  final service = ref.watch(voiceInputServiceProvider);
  // Keep this probe keyed to the selected recognition language. The service
  // itself is stable and mutates in place, so watching it alone would leave a
  // cached result after the user changes locale in Audio Settings.
  service.setLocale(localeId);
  final initialized = await service.initialize(forceLocalStt: true);
  if (!initialized) return false;
  if (service.hasLocalStt) return true;
  return service.checkOnDeviceSupport();
});

final serverVoiceRecognitionAvailableProvider = Provider<bool>((ref) {
  return ref.watch(serverSpeechProviderProvider)?.canTranscribe == true;
});

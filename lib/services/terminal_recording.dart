import 'dart:async';

import 'package:flutter/foundation.dart';

import 'session_controller.dart';
import 'session_log.dart';

/// Output-only recording shared by SSH, Telnet and serial terminals.
mixin TerminalRecording implements TerminalSessionController {
  bool get recordByDefault;

  final recordingPath = ValueNotifier<String?>(null);
  final recordingError = ValueNotifier<String?>(null);

  String? logName;
  List<String> logFolders = const [];

  SessionLogRecorder? _recorder;
  Future<String>? _opening;
  Future<void>? _closing;
  bool _disposed = false;
  int _generation = 0;
  StringBuffer? _earlyOutput;
  static const _earlyOutputLimit = 4 * 1024 * 1024;

  Future<String> startRecording(
    String directory, {
    bool includeHistory = false,
  }) {
    if (_opening case final opening?) return opening;
    if (_recorder case final recorder?) return Future.value(recorder.path);
    if (_disposed || status != SessionStatus.running) {
      return Future.error(StateError('The terminal session is not running'));
    }
    return _opening = _open(directory, includeHistory, _generation);
  }

  Future<String> _open(
    String directory,
    bool includeHistory,
    int generation,
  ) async {
    try {
      late final SessionLogRecorder recorder;
      recorder = await SessionLogRecorder.start(
        root: directory,
        host: host,
        name: logName ?? tabTitle,
        folders: logFolders,
        columns: () => terminal.viewWidth,
        onError: (error) => _reportWriteError(recorder, error),
      );
      if (_disposed ||
          generation != _generation ||
          status != SessionStatus.running) {
        await recorder.close();
        throw StateError('The terminal session is no longer running');
      }
      recordingError.value = null;
      // Switch from buffering to recording with the history snapshot in the
      // same step so early output is neither missed nor written twice.
      final initial = includeHistory
          ? terminalHistoryText(terminal.buffer)
          : _earlyOutput?.toString();
      _earlyOutput = null;
      _recorder = recorder;
      if (initial != null) recorder.write(initial);
      recordingPath.value = recorder.path;
      return recorder.path;
    } finally {
      if (_generation == generation) _opening = null;
    }
  }

  void _reportWriteError(SessionLogRecorder recorder, Object error) {
    if (!identical(_recorder, recorder)) return;
    recordingError.value = error.toString();
    unawaited(_closeRecorder().catchError((Object _) {}));
  }

  Future<void> stopRecording() async {
    final generation = _generation;
    if (_opening case final opening?) {
      try {
        await opening;
      } catch (_) {
        return;
      }
    }
    if (generation == _generation) await _closeRecorder();
  }

  Future<void> _closeRecorder() {
    final recorder = _recorder;
    _recorder = null;
    if (!_disposed && recordingPath.value != null) recordingPath.value = null;
    final previous = _closing;
    if (recorder == null) return previous ?? Future<void>.value();
    final close = recorder.close();
    final closing = previous == null
        ? close
        : Future.wait([previous, close]).then<void>((_) {});
    _closing = closing;
    return closing.whenComplete(() {
      if (identical(_closing, closing)) _closing = null;
    });
  }

  void recordTerminalOutput(String text) {
    if (_earlyOutput case final buffer?) {
      if (buffer.length + text.length > _earlyOutputLimit) {
        _earlyOutput = null;
        recordingError.value =
            'Initial session output exceeded the recording buffer';
        recordingDisconnected();
      } else {
        buffer.write(text);
      }
    } else {
      _recorder?.write(text);
    }
  }

  void recordingConnected() {
    if (!recordByDefault ||
        _disposed ||
        _earlyOutput != null ||
        _recorder != null) {
      return;
    }
    _earlyOutput = StringBuffer();
    unawaited(_startDefaultRecording(_generation));
  }

  Future<void> _startDefaultRecording(int generation) async {
    try {
      final directory = await SessionLogSettings.directory();
      if (_generation != generation || _earlyOutput == null) return;
      await startRecording(directory);
    } catch (error) {
      if (_generation == generation && _earlyOutput != null) {
        _earlyOutput = null;
        recordingError.value = error.toString();
      }
    }
  }

  void recordingDisconnected() {
    // A file still opening for the old connection must not become the
    // recorder of a new connection that reuses the same tab.
    _generation++;
    _earlyOutput = null;
    _opening = null;
    final generation = _generation;
    unawaited(
      _closeRecorder().catchError((Object error) {
        if (!_disposed && generation == _generation) {
          recordingError.value = error.toString();
        }
      }),
    );
  }

  void disposeRecording() {
    _disposed = true;
    recordingDisconnected();
    recordingPath.dispose();
    recordingError.dispose();
  }
}

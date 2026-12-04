import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:xterm/xterm.dart';

import '../models/models.dart';
import '../app_version.dart';
import '../l10n/strings.dart';
import 'app_terminal.dart';
import 'device_detect.dart';
import 'enable_prompt_watcher.dart';
import 'host_keys.dart';
import 'login_watcher.dart';
import 'session_controller.dart';
import 'session_log.dart';
import 'ssh_options.dart';
import 'sudo_prompt_watcher.dart';
import 'sftp_client.dart';
import 'sftp_transfer.dart';

export 'session_controller.dart' show SessionStatus;

/// Thrown when a host/username would not survive being written into a
/// Windows batch wrapper safely.
class UnsafeTargetError implements Exception {
  UnsafeTargetError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// One SSH or Telnet session, run by a real client and rendered in xterm.
/// SSH uses a pseudo-terminal (ConPTY on Windows, forkpty elsewhere).
///
/// The client is OpenSSH: the system `ssh` on macOS/Linux, and the one
/// Windows ships (System32\OpenSSH) on Windows. Windows used to drive PuTTY's
/// plink instead, and plink in a pseudo-console turned out to be the cause of
/// three PuTTY differences: it reads the console as plain text, so the arrow
/// keys never reached the server (no command history); it always asks the
/// server for an 80x24 terminal; and it never sends a window-change, so a
/// session in a split pane or a resized window kept wrapping at 80 columns
/// and full-screen output (apt, top, less) came out shifted. OpenSSH does all
/// three the way PuTTY's own window does. plink remains the fallback on a
/// Windows without the OpenSSH client.
///
/// Network gear is why a real client is used rather than a pure-Dart one: a
/// Cisco switch here only offers keyboard-interactive, old firmware only old
/// algorithms, and a firewall may ask a yes/no question at login.
class PtySessionController implements TerminalSessionController {
  PtySessionController({
    required this.host,
    required this.port,
    this.protocol = ConnectionProtocol.ssh,
    String username = '',
    String password = '',
    String enablePassword = '',
    this.tabTitle,
    this.recordByDefault = false,
    @visibleForTesting bool startImmediately = true,
  // Callers pass credential parameters; named parameters cannot
  // initialise the private fields directly, as the lint would like.
  // ignore: prefer_initializing_formals
  }) : _username = username,
       _savedUsername = username,
       // ignore: prefer_initializing_formals
       _password = password,
       // ignore: prefer_initializing_formals
       _enablePassword = enablePassword {
    terminal = AppTerminal(maxLines: 10000);
    terminal.onOutput = _onKeyboard;
    terminal.onResize = (w, h, pw, ph) {
      _pty?.resize(h, w);
    };
    if (startImmediately) _start();
  }

  @override
  final String host;
  final int port;
  final ConnectionProtocol protocol;
  bool get isSsh => protocol == ConnectionProtocol.ssh;
  final bool recordByDefault;
  @override
  String? tabTitle;

  /// Typed at the `login as:` prompt when the connection has none saved, and
  /// then kept, so Reconnect does not ask again.
  String _username;
  String _savedUsername;
  String _password;
  final String _enablePassword;

  /// Used only in memory to identify a rejected set of saved credentials.
  Digest get sshLoginKey => _loginKey(host, port, _savedUsername, _password);

  static Digest savedSshLoginKey(SavedConnection resolved) => _loginKey(
    resolved.host, resolved.port, resolved.username,
    resolved.rememberPassword ? resolved.password : '',
  );

  static Digest _loginKey(String host, int port, String username, String password) =>
      sha256.convert(utf8.encode(jsonEncode([host, port, username, password])));

  /// Settings for a second, independent tab. The username may have been
  /// learned from `login as:` since this session was opened.
  SavedConnection connectionForDuplicate({String? id}) => SavedConnection(
    id: id,
    name: tabTitle ?? host,
    host: host,
    port: port,
    protocol: protocol,
    username: _username,
    rememberPassword: _password.isNotEmpty,
    password: _password,
    enablePassword: _enablePassword,
    recordSessionByDefault: recordByDefault,
  );

  @override
  late final Terminal terminal;
  Pty? _pty;
  Process? _telnetProcess;
  Directory? _scratchDir;

  /// Bumped on every start, so callbacks of a session that has been replaced
  /// (Reconnect) cannot report on the new one.
  int _generation = 0;

  /// While the `login as:` prompt is up, keystrokes go here, not to a process.
  void Function(String)? _lineInput;

  final _statusController = StreamController<SessionStatus>.broadcast();
  final _outputController = StreamController<String>.broadcast(sync: true);
  @override
  Stream<SessionStatus> get statusStream => _statusController.stream;
  /// The same decoded output shown in the terminal, for local integrations.
  Stream<String> get outputStream => _outputController.stream;
  @override
  SessionStatus status = SessionStatus.starting;

  String? lastError;
  static const sshLoginRejectedMessage = 'SSH sign-in was rejected. Edit the saved login or retry in CommandS.';
  final authenticationRejected = ValueNotifier<bool>(false);
  final authenticationRetryOffer = ValueNotifier<bool>(false);
  File? _passwordMarker;
  String _sshLoginTail = '';

  /// A yes/no question from the server that reached the terminal, shown as a
  /// bar above it. Null otherwise. Questions normally never get here: the
  /// askpass helper answers them when the session has a password.
  final loginQuestion = ValueNotifier<String?>(null);

  /// Offered only while a recognized sudo password prompt is visible.
  final sudoPrompt = ValueNotifier<String?>(null);

  /// Offered after this session's user runs `enable` and the switch asks.
  final enablePrompt = ValueNotifier<String?>(null);

  /// The device showed a different host key from the one remembered for it,
  /// and OpenSSH refused to connect. Shown as a bar that explains it and
  /// offers to forget the old key.
  final hostKeyChanged = ValueNotifier<bool>(false);

  /// The end of the previous output chunk, so the warning from OpenSSH is found even
  /// when it arrives split in two.
  String _hostKeyTail = '';

  void _watchHostKey(String text) {
    if (hostKeyChanged.value) return;
    final seen = _hostKeyTail + text;
    if (HostKeys.changedText.hasMatch(seen)) hostKeyChanged.value = true;
    _hostKeyTail = seen.length > 64 ? seen.substring(seen.length - 64) : seen;
  }

  /// Forgets the old host key and connects again, for when the user says the
  /// device was changed. Returns what went wrong, or null.
  Future<String?> forgetHostKeyAndReconnect() async {
    final error = await HostKeys.forget(host: host, port: port);
    if (error != null) return error;
    hostKeyChanged.value = false;
    reconnect();
    return null;
  }
  final _sudoWatcher = SudoPromptWatcher();
  Timer? _sudoExpiry;
  static const _sudoOfferLifetime = Duration(seconds: 90);
  final _enableWatcher = EnablePromptWatcher();
  Timer? _enableExpiry;

  /// Whether the SFTP file panel is open beside this session's terminal.
  final sftpOpen = ValueNotifier<bool>(false);

  /// The current output-only log. Null means recording is off.
  final recordingPath = ValueNotifier<String?>(null);
  final recordingError = ValueNotifier<String?>(null);
  SessionLogRecorder? _recorder;
  Future<String>? _startingRecording;
  bool _disposed = false;
  bool _autoRecordingPending = false;
  final _autoRecordingBuffer = StringBuffer();
  static const _autoRecordingBufferLimit = 4 * 1024 * 1024;

  /// Where this session's logs go, as the connection list keeps it: the
  /// connection's name, and its folder with the folders above it,
  /// outermost first. Without a name the host is used.
  String? logName;
  List<String> logFolders = const [];

  /// With [includeHistory], the log starts with what the terminal already
  /// shows (scrollback included) instead of only the output from now on.
  Future<String> startRecording(String directory, {bool includeHistory = false}) {
    final pending = _startingRecording;
    if (pending != null) return pending;
    final active = _recorder;
    if (active != null) return Future.value(active.path);
    if (_disposed || status != SessionStatus.running) {
      return Future.error(StateError('SSH session is not running'));
    }
    return _startingRecording = _startRecording(directory, includeHistory);
  }

  Future<String> _startRecording(String directory, bool includeHistory) async {
    try {
      late final SessionLogRecorder recorder;
      recorder = await SessionLogRecorder.start(
        root: directory,
        host: host,
        name: logName ?? tabTitle,
        folders: logFolders,
        columns: () => terminal.viewWidth,
        onError: (error) => _recordingFailed(recorder, error),
      );
      if (_disposed || status != SessionStatus.running) {
        await recorder.close();
        throw StateError('SSH session is no longer running');
      }
      recordingError.value = null;
      _recorder = recorder;
      if (includeHistory) {
        // Taken in the same step that turns the recorder on: output reaches
        // the terminal and the recorder together, so nothing is missed or
        // written twice. The history already holds any early output an
        // automatic start was keeping back.
        _autoRecordingPending = false;
        _autoRecordingBuffer.clear();
        recorder.write(terminalHistoryText(terminal.buffer));
      }
      recordingPath.value = recorder.path;
      return recorder.path;
    } finally {
      _startingRecording = null;
    }
  }

  void _recordingFailed(SessionLogRecorder recorder, Object error) {
    if (!identical(_recorder, recorder)) return;
    _recorder = null;
    if (!_disposed) {
      recordingPath.value = null;
      recordingError.value = error.toString();
    }
    unawaited(recorder.close().catchError((Object _) {}));
  }

  Future<void> stopRecording() async {
    final pending = _startingRecording;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {
        return;
      }
    }
    final recorder = _recorder;
    _recorder = null;
    if (!_disposed && recordingPath.value != null) recordingPath.value = null;
    await recorder?.close();
  }

  void _endRecording() {
    unawaited(stopRecording().catchError((Object error) {
      if (!_disposed) recordingError.value = error.toString();
    }));
  }

  /// Transfer entries belong to this SSH session, not to a panel rebuild.
  final sftpTransfers = <SftpTransfer>[];

  /// Whether a saved password will follow a yes.
  bool get hasSavedPassword => _password.isNotEmpty;

  void _watchSudo(String text) {
    if (_password.isEmpty) return;
    final prompt = _sudoWatcher.feed(text);
    if (prompt == sudoPrompt.value) return;
    _sudoExpiry?.cancel();
    sudoPrompt.value = prompt;
    if (prompt != null) {
      _sudoExpiry = Timer(_sudoOfferLifetime, dismissSudoPrompt);
    }
  }

  /// Sends one saved password only after the user accepts the live offer.
  bool fillSudoPassword() {
    if (sudoPrompt.value == null || _password.isEmpty || status != SessionStatus.running) return false;
    dismissSudoPrompt();
    _write('$_password\r');
    return true;
  }

  void dismissSudoPrompt() {
    _sudoWatcher.dismiss();
    _sudoExpiry?.cancel();
    _sudoExpiry = null;
    if (sudoPrompt.value != null) sudoPrompt.value = null;
  }

  void _watchEnable(String text) {
    if (_enablePassword.isEmpty) return;
    final prompt = _enableWatcher.feed(text);
    if (prompt == enablePrompt.value) return;
    _enableExpiry?.cancel();
    enablePrompt.value = prompt;
    if (prompt != null) {
      _enableExpiry = Timer(const Duration(seconds: 90), dismissEnablePrompt);
    }
  }

  /// Sends the separate enable password only after the user accepts its offer.
  bool fillEnablePassword() {
    if (enablePrompt.value == null || _enablePassword.isEmpty || status != SessionStatus.running) return false;
    dismissEnablePrompt();
    _write('$_enablePassword\r');
    return true;
  }

  void dismissEnablePrompt() {
    _enableWatcher.dismiss();
    _enableExpiry?.cancel();
    _enableExpiry = null;
    if (enablePrompt.value != null) enablePrompt.value = null;
  }

  /// Opens a separate SFTP channel with this tab's resolved login and SSH
  /// compatibility options. The terminal process remains independent.
  /// What another window needs to open SFTP to this session's device.
  Future<({String host, int port, String username, String password, List<String> sshOptions})> sftpConnection() async {
    final client = await createSftpClient();
    return (
      host: client.host,
      port: client.port,
      username: client.username,
      password: client.password,
      sshOptions: client.sshOptions,
    );
  }

  Future<OpenSshSftpClient> createSftpClient({String? password}) async {
    if (_username.isEmpty) {
      throw const SftpException('SSH login is not ready');
    }
    final ssh = Platform.isWindows ? findWindowsSsh() : _sshExecutable;
    if (ssh == null) {
      throw const SftpException('OpenSSH is required for SFTP');
    }
    final options = <String>[];
    for (final (query, wanted) in [
      ('kex', _legacyKex),
      ('key', _legacyHostKeys),
      ('cipher', _legacyCiphers),
      ('mac', _legacyMacs),
    ]) {
      final value = await _legacyOption(ssh, query, wanted);
      if (value == null) continue;
      switch (query) {
        case 'kex':
          options.addAll(['-o', 'KexAlgorithms=$value']);
        case 'key':
          options.addAll(['-o', 'HostKeyAlgorithms=$value',
            '-o', 'PubkeyAcceptedAlgorithms=$value']);
        case 'cipher':
          options.addAll(['-o', 'Ciphers=$value']);
        case 'mac':
          options.addAll(['-o', 'MACs=$value']);
      }
    }
    return OpenSshSftpClient(host: host, port: port, username: _username,
        password: password ?? _password, sshOptions: options);
  }

  LoginWatcher? _login;
  TelnetLoginWatcher? _telnetLogin;

  /// Takes the place of the process's input in tests.
  @visibleForTesting
  void Function(String)? writeOverride;

  void _write(String data) {
    final override = writeOverride;
    if (override != null) {
      override(data);
    } else if (_telnetProcess case final process?) {
      process.stdin.add(utf8.encode(data));
    } else {
      _pty?.write(Uint8List.fromList(utf8.encode(data)));
    }
  }

  /// The connection said yes to its login question before, with "Remember":
  /// the question is answered yes by itself, without the bar, and the saved
  /// password typed at the prompt after it as usual.
  bool answerLoginQuestionYes = false;

  /// Told when the user answers yes and keeps "Remember", so the connection
  /// is saved with [answerLoginQuestionYes]. Null for an unsaved connection.
  void Function()? onLoginAnswerRemembered;

  /// Whether the bar can offer to remember the answer.
  bool get canRememberLoginAnswer => onLoginAnswerRemembered != null;

  /// Answers [loginQuestion] from its bar. The password prompt that follows a
  /// yes is filled in from the saved password, if there is one. A yes with
  /// [remember] is answered by itself from then on.
  void answerLoginQuestion({required bool yes, bool remember = false}) {
    if (loginQuestion.value == null) return;
    loginQuestion.value = null;
    if (!yes) _login?.declined();
    _write(yes ? 'yes\r' : 'no\r');
    if (yes && remember && onLoginAnswerRemembered != null) {
      answerLoginQuestionYes = true;
      onLoginAnswerRemembered!();
    }
  }

  void _watchLogin(String text) {
    final event = _login?.feed(text);
    if (event is LoginQuestion && answerLoginQuestionYes) {
      // Remembered: as if yes were pressed on the bar.
      _write('yes\r');
    } else if (event is LoginQuestion) {
      loginQuestion.value = event.text;
    } else if (event is LoginPasswordPrompt) {
      loginQuestion.value = null;
      if (_password.isNotEmpty && _claimSavedPassword()) _write('$_password\r');
    }
  }

  bool _claimSavedPassword() {
    final marker = _passwordMarker;
    if (marker == null) return true;
    try {
      marker.createSync(exclusive: true);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Output as it comes from the process, for tests.
  @visibleForTesting
  void debugWatchLogin(String text, {required String user, required String host}) {
    _login ??= LoginWatcher(user: user, host: host);
    _watchLogin(text);
  }

  /// Told when the device kind can be read from its output. A provisional
  /// Linux result may be replaced by a later appliance banner.
  void Function(DeviceKind kind)? onDeviceDetected;

  @visibleForTesting
  void debugWatchDevice(String text, {bool start = false, bool settled = false}) {
    if (start) _sniffStart();
    if (text.isNotEmpty) _sniffAdd(text);
    if (settled) _detect(settled: true);
  }

  /// The server's identification line (`SSH-2.0-...`), read during the
  /// reachability check. Empty when there was none.
  String serverVersion = '';

  /// The start of the session's output, kept for [detectDevice] until it
  /// has an answer or enough has gone by.
  final _sniff = StringBuffer();
  bool _sniffing = false;
  DeviceKind? _reportedKind;
  Timer? _settleTimer;
  static const _sniffLimit = 32 * 1024;
  static const _settleAfter = Duration(seconds: 15);

  void _sniffStart() {
    _sniff.clear();
    _sniffing = true;
    _reportedKind = null;
    _settleTimer?.cancel();
    _settleTimer = null;
    _detect(settled: false);
  }

  void _sniffAdd(String text) {
    if (!_sniffing) return;
    _sniff.write(text);
    _settleTimer ??= Timer(_settleAfter, () => _detect(settled: true));
    _detect(settled: false);
    if (_sniffing && _sniff.length > _sniffLimit) _sniffStop();
  }

  void _detect({required bool settled}) {
    if (!_sniffing) return;
    final found = detectDeviceKind(serverVersion: serverVersion, output: _sniff.toString(), settled: settled);
    if (found != null) {
      if (found.kind != _reportedKind) {
        _reportedKind = found.kind;
        onDeviceDetected?.call(found.kind);
      }
      // A guess from shared signs keeps listening for the maker's own name.
      if (found.certain) _sniffStop();
    }
  }

  void _sniffStop() {
    _sniffing = false;
    _sniff.clear();
    _settleTimer?.cancel();
    _settleTimer = null;
  }

  void _setStatus(SessionStatus s) {
    if (s != SessionStatus.running) dismissSudoPrompt();
    status = s;
    if (s != SessionStatus.running) {
      _autoRecordingPending = false;
      _autoRecordingBuffer.clear();
      _endRecording();
    }
    if (s == SessionStatus.running && recordByDefault) {
      _autoRecordingBuffer.clear();
      _autoRecordingPending = true;
      unawaited(_startDefaultRecording(_generation));
    }
    if (!_statusController.isClosed) _statusController.add(s);
  }

  Future<void> _startDefaultRecording(int generation) async {
    try {
      final directory = await SessionLogSettings.directory();
      if (_disposed || generation != _generation || status != SessionStatus.running || !_autoRecordingPending) return;
      await startRecording(directory);
      if (_autoRecordingPending && generation == _generation) {
        final earlyOutput = _autoRecordingBuffer.toString();
        _autoRecordingBuffer.clear();
        _recorder?.write(earlyOutput);
        _autoRecordingPending = false;
      }
    } catch (error) {
      if (!_disposed && generation == _generation && status == SessionStatus.running && _autoRecordingPending) {
        _autoRecordingPending = false;
        _autoRecordingBuffer.clear();
        recordingError.value = error.toString();
      }
    }
  }

  @visibleForTesting
  void debugSetStatus(SessionStatus value) => _setStatus(value);

  void _onTerminalInput(String data) {
    if (data.isNotEmpty) _telnetLogin = null;
    final line = _lineInput;
    if (line != null) {
      line(data);
      return;
    }
    // Answered by hand in the terminal: the bar has nothing left to ask.
    if (loginQuestion.value != null && data.contains('\r')) loginQuestion.value = null;
    if (sudoPrompt.value != null && data.isNotEmpty) dismissSudoPrompt();
    if (enablePrompt.value != null && data.isNotEmpty) dismissEnablePrompt();
    if (_enablePassword.isNotEmpty) _enableWatcher.input(data);
    _write(data);
  }

  /// Sends input through the same login handling as the terminal keyboard.
  void sendInput(String data) => _onTerminalInput(data);

  /// Told what the user types or pastes into this terminal, and nothing
  /// else (not what an agent sends), for typing into several sessions at
  /// once (see AppState.toggleBroadcast).
  void Function(String data)? onTyped;

  void _onKeyboard(String data) {
    _onTerminalInput(data);
    onTyped?.call(data);
  }

  /// What another session's keyboard typed, while both are ticked for
  /// typing into several sessions.
  void receiveTyped(String data) => _onTerminalInput(data);

  /// Hosts and usernames end up inside a batch file, so anything that could
  /// start a second command there is rejected outright rather than escaped.
  /// Legitimate hostnames, IPv4/IPv6 literals and `DOMAIN\user` / `user@realm`
  /// forms all pass.
  static final _safeHost = RegExp(r'^[A-Za-z0-9._\-\[\]:]+$');
  static final _safeUser = RegExp(r'^[A-Za-z0-9._\-@\\$]+$');

  /// The OpenSSH client Windows ships, if it is installed (it is by default
  /// on Windows 10 1809 and later). Only that one: an `ssh` found on PATH
  /// may be Git's or Cygwin's, which do not work in a pseudo-console.
  static String? findWindowsSsh() {
    final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final path = '$root\\System32\\OpenSSH\\ssh.exe';
    return File(path).existsSync() ? path : null;
  }

  /// plink.exe, in order: next to our own executable (bundled), the standard
  /// PuTTY install locations, then anything on PATH.
  static String? findPlink() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[
      '$exeDir\\plink.exe',
      r'C:\Program Files\PuTTY\plink.exe',
      r'C:\Program Files (x86)\PuTTY\plink.exe',
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
    for (final dir in (Platform.environment['PATH'] ?? '').split(';')) {
      if (dir.trim().isEmpty) continue;
      final path = '${dir.trim()}\\plink.exe';
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  /// Starts the session again in the same tab and terminal: after the
  /// connection dropped, or to restart it (PuTTY's "Restart Session").
  @override
  void reconnect({SavedConnection? credentials}) {
    _stopProcess();
    _lineInput = null;
    authenticationRetryOffer.value = false;
    authenticationRejected.value = false;
    if (credentials != null && credentials.host == host && credentials.port == port && credentials.protocol == protocol) {
      if (_savedUsername != credentials.username) _username = credentials.username;
      _savedUsername = credentials.username;
      _password = credentials.rememberPassword ? credentials.password : '';
    }
    lastError = null;
    terminal.write('\r\n');
    _setStatus(SessionStatus.starting);
    _start();
  }

  Future<void> _start() async {
    final generation = ++_generation;
    serverVersion = '';
    _sniffStop();
    _login = null;
    loginQuestion.value = null;
    hostKeyChanged.value = false;
    _hostKeyTail = '';
    _sshLoginTail = '';
    _passwordMarker = null;
    try {
      if (!_safeHost.hasMatch(host)) {
        throw UnsafeTargetError('Refusing to connect: "$host" is not a valid host name or address.');
      }
      if (protocol == ConnectionProtocol.telnet) {
        await _startTelnet(generation);
        return;
      }
      final ssh = Platform.isWindows ? findWindowsSsh() : _sshExecutable;
      if (ssh != null) {
        // Reach the server first, as PuTTY does before it asks anything: an
        // address with nothing behind it used to get a "login as:" prompt and
        // a green tab, as if connected.
        final problem = checkReachability ? await _reach() : null;
        if (generation != _generation) return;
        if (problem != null) {
          _fail(problem);
          return;
        }
      }
      _sniffStart();
      if (_username.isEmpty && ssh != null) {
        // OpenSSH would log in as the local account; ask, as PuTTY does.
        final typed = await _readLine('login as: ');
        if (generation != _generation) return;
        if (typed == null || typed.trim().isEmpty) {
          terminal.write('\r\n[cancelled]\r\n');
          _setStatus(SessionStatus.closed);
          return;
        }
        _username = typed.trim();
      }
      if (_username.isNotEmpty && !_safeUser.hasMatch(_username)) {
        throw UnsafeTargetError('Refusing to connect: "$_username" is not a valid user name.');
      }
      if (ssh != null) {
        _login = LoginWatcher(user: _username, host: host);
        await _startOpenSsh(ssh, generation);
      } else {
        await _startPlink(generation);
      }
    } on UnsafeTargetError catch (e) {
      if (generation == _generation) _fail(e.message);
    } catch (e) {
      if (generation == _generation) _fail(e.toString());
    }
  }

  Future<void> _startTelnet(int generation) async {
    final address = host.startsWith('[') && host.endsWith(']')
        ? host.substring(1, host.length - 1)
        : host;
    // A target passed as an argument cannot contain an option or an invalid port.
    if (address.isEmpty || address.startsWith('-') || port < 1 || port > 65535) {
      _fail(tr('Enter a valid Telnet host and port.'));
      return;
    }
    final windows = Platform.isWindows;
    final executable = windows ? findPlink() : _findUnixTelnet();
    if (executable == null) {
      _fail(windows
          ? tr('Telnet client not found. Install PuTTY or use the packaged Windows build.')
          : tr('Telnet client not found. Install a telnet command-line client.'));
      return;
    }
    terminal.write('${tr('Telnet is not encrypted.')}\r\n');
    final hasUsername = _isTelnetLoginLine(_username);
    final hasPassword = _isTelnetLoginLine(_password);
    if (hasUsername || hasPassword) {
      _telnetLogin = TelnetLoginWatcher(
        hasUsername: hasUsername,
        hasPassword: hasPassword,
      );
    }
    if (windows) {
      // Plink reads console key events through ConPTY and drops navigation
      // keys. Pipes keep the terminal's escape sequences intact.
      final process = await Process.start(executable, ['-telnet', '-P', '$port', address]);
      if (generation != _generation) {
        process.kill();
        return;
      }
      _telnetProcess = process;
      // The exit status reports a broken connection. Handle a pending pipe
      // write becoming invalid before that status comes in.
      unawaited(process.stdin.done.then<void>((_) {}, onError: (Object _) {}));
      final stderrDone = process.stderr.transform(const Utf8Decoder(allowMalformed: true)).forEach((text) {
        if (generation == _generation) _queueOutput(text);
      });
      _sniffStart();
      _attachClient(
        generation,
        process.stdout,
        process.exitCode.then((code) async {
          await stderrDone;
          return code;
        }),
        cleanUpEarly: false,
        waitForOutput: true,
      );
      return;
    }
    _sniffStart();
    _pty = Pty.start(
      executable,
      arguments: [address, '$port'],
      environment: Map<String, String>.from(Platform.environment),
      columns: terminal.viewWidth,
      rows: terminal.viewHeight,
    );
    _attachPty(generation, cleanUpEarly: false);
  }

  static final _telnetControlChars = RegExp(r'[\x00-\x1f\x7f-\x9f]');

  static bool _isTelnetLoginLine(String value) =>
      value.isNotEmpty && !_telnetControlChars.hasMatch(value);

  static String? _findUnixTelnet() {
    // A GUI launched from Finder need not inherit the shell's PATH.
    final dirs = [
      '/usr/bin', '/opt/homebrew/bin', '/usr/local/bin',
      ...(Platform.environment['PATH'] ?? '').split(':'),
    ];
    for (final dir in dirs) {
      if (dir.isEmpty || !dir.startsWith('/')) continue;
      final path = '$dir/telnet';
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  static const _reachTimeout = Duration(seconds: 10);

  /// Tests that only exercise tabs and dialogs turn the network check off.
  @visibleForTesting
  static bool checkReachability = true;

  /// Opens and closes a TCP connection to the SSH port. Null when it
  /// answered, otherwise what went wrong, in plain words.
  Future<String?> _reach() async {
    terminal.write('Connecting to $host:$port...\r\n');
    final address = host.startsWith('[') && host.endsWith(']') ? host.substring(1, host.length - 1) : host;
    try {
      final socket = await Socket.connect(address, port, timeout: _reachTimeout);
      serverVersion = await readIdentification(socket);
      socket.destroy();
      return null;
    } on SocketException catch (e) {
      final code = e.osError?.errorCode;
      final why = switch (code) {
        10061 || 111 || 61 => 'connection refused (nothing is listening on port $port)',
        10060 || 110 || 60 => 'connection timed out',
        10065 || 113 || 65 || 10051 || 101 || 51 => 'no route to host',
        11001 || 11004 || 8 || -2 => 'host name not found',
        _ when e.message.toLowerCase().contains('timed out') => 'connection timed out',
        _ => (e.osError?.message ?? e.message).trim(),
      };
      return 'Could not connect to $host:$port: $why.';
    }
  }

  /// How long to wait for the identification line. Only a slow server waits
  /// this long, and a busy switch can take a few seconds to answer; giving up
  /// early left it without its logo.
  @visibleForTesting
  static const identificationTimeout = Duration(seconds: 6);

  /// The `SSH-...` line a server sends as soon as it accepts a connection
  /// (RFC 4253 allows other lines before it). Gives up after a moment or a
  /// kilobyte; nothing is sent.
  @visibleForTesting
  static Future<String> readIdentification(Socket socket) async {
    final done = Completer<String>();
    final seen = <int>[];
    String? pick() {
      final lines = latin1.decode(seen).split('\n');
      // The last piece has no newline yet: it may still be arriving.
      for (final line in lines.take(lines.length - 1)) {
        if (line.startsWith('SSH-')) return line.trim();
      }
      return null;
    }

    final sub = socket.listen(
      (data) {
        seen.addAll(data);
        final line = pick();
        if (line != null && !done.isCompleted) done.complete(line);
        if (seen.length > 1024 && !done.isCompleted) done.complete('');
      },
      onError: (_) {
        if (!done.isCompleted) done.complete('');
      },
      onDone: () {
        if (!done.isCompleted) done.complete(pick() ?? '');
      },
      cancelOnError: true,
    );
    final line = await done.future.timeout(identificationTimeout, onTimeout: () => pick() ?? '');
    await sub.cancel();
    return line;
  }

  void _fail(String message) {
    lastError = message;
    terminal.write('\r\n[error] $message\r\n');
    _setStatus(SessionStatus.error);
    _cleanUpScratch();
  }

  /// A one-line prompt drawn in the terminal itself (`login as:`), with
  /// echo, Backspace, and Ctrl+C to give up. Null when given up.
  Future<String?> _readLine(String prompt) {
    final done = Completer<String?>();
    final text = StringBuffer();
    terminal.write(prompt);
    _lineInput = (data) {
      // Arrow keys and the like arrive as escape sequences; a prompt has no
      // use for them.
      if (data.startsWith('\x1b')) return;
      for (final ch in data.runes.map(String.fromCharCode)) {
        if (ch == '\r' || ch == '\n') {
          terminal.write('\r\n');
          _lineInput = null;
          done.complete(text.toString());
          return;
        } else if (ch == '\x7f' || ch == '\b') {
          if (text.isEmpty) continue;
          final s = text.toString();
          text
            ..clear()
            ..write(s.substring(0, s.length - 1));
          terminal.write('\b \b');
        } else if (ch == '\x03' || ch == '\x04') {
          _lineInput = null;
          done.complete(null);
          return;
        } else if (ch.codeUnitAt(0) >= 0x20) {
          text.write(ch);
          terminal.write(ch);
        }
      }
    };
    return done.future;
  }

  // ---- OpenSSH ----

  /// Legacy algorithms we ask OpenSSH to *append* to its own preference
  /// lists (the `+` forms below), so a modern server still negotiates a
  /// modern algorithm and only old network gear falls back this far. Cisco
  /// IOS, Aruba and older ProCurve/Huawei firmware offer nothing newer than
  /// these, and OpenSSH has disabled every one of them by default -- without
  /// them those switches fail with "no matching key exchange method found".
  static const _legacyKex = [
    'diffie-hellman-group14-sha1',
    'diffie-hellman-group-exchange-sha1',
    'diffie-hellman-group1-sha1',
  ];
  static const _legacyHostKeys = ['ssh-rsa', 'ssh-dss'];
  static const _legacyCiphers = ['aes256-cbc', 'aes192-cbc', 'aes128-cbc', '3des-cbc'];
  static const _legacyMacs = ['hmac-sha1', 'hmac-sha1-96', 'hmac-md5'];

  /// The OpenSSH we are actually driving decides which of the above still
  /// exist -- 10.x dropped `ssh-dss` outright, and naming an algorithm it
  /// does not know is a fatal "Unsupported ... algorithms" before a packet
  /// is sent. `ssh -Q` reports what this build supports; anything missing is
  /// dropped from our list. Probed once per app run.
  static final Map<String, Set<String>> _supportedAlgos = {};

  static Future<Set<String>> _supported(String ssh, String query) async {
    final hit = _supportedAlgos[query];
    if (hit != null) return hit;
    var found = <String>{};
    try {
      final r = await Process.run(ssh, ['-Q', query]);
      if (r.exitCode == 0) {
        found = (r.stdout as String).split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
      }
    } catch (_) {
      // Leave it empty: no legacy options get added, which is the old
      // behavior rather than a broken command line.
    }
    _supportedAlgos[query] = found;
    return found;
  }

  /// `+list` option, or null when this OpenSSH supports none of [wanted].
  static Future<String?> _legacyOption(String ssh, String query, List<String> wanted) async {
    final have = await _supported(ssh, query);
    final usable = wanted.where(have.contains).toList();
    return usable.isEmpty ? null : '+${usable.join(',')}';
  }

  /// Full path first: an app bundle launched from Finder inherits a minimal
  /// PATH that does not always include /usr/bin.
  static final String _sshExecutable = File('/usr/bin/ssh').existsSync() ? '/usr/bin/ssh' : 'ssh';

  /// The arguments for one OpenSSH session, platform aside. [knownHosts] is
  /// where host keys are remembered.
  Future<List<String>> _sshArgs(String ssh, {required String knownHosts}) async {
    final args = <String>['-t', '-p', '$port'];
    for (final (query, wanted) in [
      ('kex', _legacyKex),
      ('key', _legacyHostKeys),
      ('cipher', _legacyCiphers),
      ('mac', _legacyMacs),
    ]) {
      final value = await _legacyOption(ssh, query, wanted);
      if (value == null) continue;
      switch (query) {
        case 'kex':
          args.addAll(['-o', 'KexAlgorithms=$value']);
        case 'key':
          args.addAll(['-o', 'HostKeyAlgorithms=$value', '-o', 'PubkeyAcceptedAlgorithms=$value']);
        case 'cipher':
          args.addAll(['-o', 'Ciphers=$value']);
        case 'mac':
          args.addAll(['-o', 'MACs=$value']);
      }
    }
    // A host seen for the first time is remembered without a question (as
    // PuTTY's "Accept" would); one whose key has changed is still refused.
    args.addAll(['-o', 'StrictHostKeyChecking=accept-new', '-o', 'UserKnownHostsFile=$knownHosts']);
    // Keeps idle sessions through NAT and firewall timeouts.
    args.addAll(['-o', 'ServerAliveInterval=30', '-o', 'ConnectTimeout=15']);
    if (_password.isNotEmpty) {
      // The saved password is what this connection is for: skip the
      // key/agent attempts that would each go through the helper first.
      // Network gear that only offers keyboard-interactive (the Cisco case)
      // is covered by listing it ahead of plain password auth.
      args.addAll(['-o', 'PreferredAuthentications=keyboard-interactive,password']);
      args.addAll(['-o', 'NumberOfPasswordPrompts=1']);
    }
    args.add('$_username@$host');
    return args;
  }

  Future<void> _startOpenSsh(String ssh, int generation) async {
    final dir = _scratchDir = await Directory.systemTemp.createTemp('commands_');
    final env = Map<String, String>.from(Platform.environment);
    env['TERM'] = 'xterm-256color';

    if (_password.isNotEmpty) {
      _passwordMarker = File.fromUri(dir.uri.resolve('password-sent'));
      // OpenSSH has no password flag, so it goes through its askpass hook,
      // forced even though we are on a real terminal. The helper reads the
      // password from an environment variable it inherits: nothing secret is
      // written to disk, and it never reaches a command line or process
      // listing. It is asked once per prompt, with the prompt as argument; a
      // "(yes/no)" question at login (a firewall's banner acknowledgement)
      // is answered yes -- answering it with the password failed the login.
      // Host-key questions never reach it: see StrictHostKeyChecking.
      String askpass;
      if (Platform.isWindows) {
        final ps1 = File('${dir.path}\\askpass.ps1');
        await ps1.writeAsString(windowsAskpassPs1);
        final cmd = File('${dir.path}\\askpass.cmd');
        await cmd.writeAsString(windowsAskpassCmd);
        askpass = cmd.path;
      } else {
        final sh = File('${dir.path}/askpass.sh');
        await sh.writeAsString(terminalAskpassSh);
        await Process.run('/bin/chmod', ['700', sh.path]);
        askpass = sh.path;
      }
      env['COMMANDS_SSH_PASSWORD'] = _password;
      env['COMMANDS_SSH_SINGLE_PASSWORD'] = '1';
      env['COMMANDS_SSH_CLIENT_PATH'] = ssh;
      env['SSH_ASKPASS'] = askpass;
      env['SSH_ASKPASS_REQUIRE'] = 'force';
      env['DISPLAY'] = env['DISPLAY'] ?? ':0';
    }

    if (Platform.isWindows) {
      // Our own known_hosts, so CommandS neither reads nor fills in the
      // user's ~/.ssh. %APPDATA% is expanded by the batch file at run time,
      // which keeps a non-ASCII profile path out of the file's own encoding.
      final hostsDir = Directory('${Platform.environment['APPDATA']}\\$appDataDirName');
      if (!hostsDir.existsSync()) hostsDir.createSync(recursive: true);
      final args = await _sshArgs(ssh, knownHosts: knownHostsOption(HostKeys.knownHostsFile()));
      if (generation != _generation) return;
      // flutter_pty's Windows backend concatenates argv without quoting *and*
      // repeats the executable as argv[1]; a batch wrapper sidesteps both,
      // with the real command line quoted by us. Every argument is a
      // constant, a number, or a host/user checked against _safeHost /
      // _safeUser above.
      final launcher = File('${dir.path}\\connect.cmd');
      await launcher.writeAsString(
        '@echo off\r\n'
        // UTF-8 console, or non-ASCII banners and prompts come out mangled.
        'chcp 65001 >nul\r\n'
        '"$ssh" ${args.map((a) => '"$a"').join(' ')}\r\n',
      );
      _pty = Pty.start(
        launcher.path,
        // flutter_pty only forwards a handful of POSIX-ish variables by
        // default. On Windows that drops SystemRoot, and without it ws2_32
        // cannot load its service providers -- every connection dies with
        // WSA error 10106 before a packet is sent.
        environment: env,
        columns: terminal.viewWidth,
        rows: terminal.viewHeight,
      );
    } else {
      final home = Platform.environment['HOME'] ?? '';
      final args = await _sshArgs(ssh, knownHosts: knownHostsOption('$home/.ssh/known_hosts'));
      if (generation != _generation) return;
      // flutter_pty forwards a short allowlist otherwise, and a bundle started
      // from Finder has almost no environment to begin with.
      env.putIfAbsent('LANG', () => 'en_US.UTF-8');
      env.putIfAbsent('PATH', () => '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin');
      _pty = Pty.start(
        ssh,
        arguments: args,
        environment: env,
        columns: terminal.viewWidth,
        rows: terminal.viewHeight,
      );
    }
    _attachPty(generation, cleanUpEarly: false);
  }

  // ---- plink (Windows without OpenSSH) ----

  Future<void> _startPlink(int generation) async {
    final plink = findPlink();
    if (plink == null) {
      terminal.write(
        '\r\n[error] No SSH client found.\r\n'
        'Turn on Windows\' "OpenSSH Client" (Settings > Apps > Optional features),\r\n'
        'or install PuTTY from https://www.putty.org/.\r\n',
      );
      lastError = 'No SSH client found';
      _setStatus(SessionStatus.error);
      return;
    }

    final dir = _scratchDir = await Directory.systemTemp.createTemp('commands_');

    // -pwfile keeps the password out of the command line, and out of every
    // process listing on the machine.
    String pwArg = '';
    if (_password.isNotEmpty) {
      final pwFile = File('${dir.path}\\pw.txt');
      await pwFile.writeAsString(_password);
      pwArg = ' -pwfile "${pwFile.path}"';
    }
    final userArg = _username.isEmpty ? '' : ' -l "$_username"';
    final sessionArg = await _ensureUtf8Session() ? ' -load "$_utf8SessionName"' : '';
    if (generation != _generation) return;

    final launcher = File('${dir.path}\\connect.cmd');
    await launcher.writeAsString(
      '@echo off\r\n'
      'chcp 65001 >nul\r\n'
      '"$plink"$sessionArg -ssh -t -P $port$userArg$pwArg "$host"\r\n',
    );
    _pty = Pty.start(
      launcher.path,
      environment: Map<String, String>.from(Platform.environment),
      columns: terminal.viewWidth,
      rows: terminal.viewHeight,
    );
    // plink reads the password file at startup; the file goes soon after.
    _attachPty(generation, cleanUpEarly: true);
  }

  static const _utf8SessionName = buildChannel == ReleaseChannel.beta ? 'CommandS-Beta-UTF8' : 'CommandS-UTF8';
  static bool? _utf8SessionReady;

  /// A PuTTY saved session pinned to UTF-8, so `-load` can pull it in;
  /// plink has no command-line flag for the remote character set.
  Future<bool> _ensureUtf8Session() async {
    if (_utf8SessionReady != null) return _utf8SessionReady!;
    try {
      final result = await Process.run('reg', [
        'add',
        'HKCU\\Software\\SimonTatham\\PuTTY\\Sessions\\$_utf8SessionName',
        '/v',
        'LineCodePage',
        '/t',
        'REG_SZ',
        '/d',
        'UTF-8',
        '/f',
      ]);
      await Process.run('reg', [
        'add',
        'HKCU\\Software\\SimonTatham\\PuTTY\\Sessions\\$_utf8SessionName',
        '/v',
        'Protocol',
        '/t',
        'REG_SZ',
        '/d',
        'ssh',
        '/f',
      ]);
      _utf8SessionReady = result.exitCode == 0;
    } catch (_) {
      _utf8SessionReady = false;
    }
    return _utf8SessionReady!;
  }

  // ---- Output ----

  /// Output waiting for the next flush. A busy session (a log being tailed,
  /// a long listing) delivers many small chunks; drawing each one on its own
  /// is what made the view stutter, so they are gathered and handed to the
  /// terminal at most once per frame.
  final _pending = StringBuffer();
  Timer? _flushTimer;
  static const _flushEvery = Duration(milliseconds: 16);

  void _flush() {
    _flushTimer = null;
    if (_pending.isEmpty) return;
    final text = _pending.toString();
    _pending.clear();
    terminal.write(text);
    if (_autoRecordingPending) {
      if (_autoRecordingBuffer.length + text.length > _autoRecordingBufferLimit) {
        _autoRecordingPending = false;
        _autoRecordingBuffer.clear();
        recordingError.value = 'Initial session output exceeded the recording buffer';
        _endRecording();
      } else {
        _autoRecordingBuffer.write(text);
      }
    } else {
      _recorder?.write(text);
    }
    if (!_outputController.isClosed) _outputController.add(text);
    _sniffAdd(text);
    if (!isSsh) {
      switch (_telnetLogin?.feed(text)) {
        case TelnetLoginPrompt.username:
          _write('$_username\r');
        case TelnetLoginPrompt.password:
          _write('$_password\r');
          _telnetLogin = null;
        case null:
          break;
      }
      return;
    }
    if (_password.isNotEmpty) {
      _sshLoginTail += text;
      if (_sshLoginTail.length > 1024) {
        _sshLoginTail = _sshLoginTail.substring(_sshLoginTail.length - 1024);
      }
    }
    _watchLogin(text);
    _watchSudo(text);
    _watchEnable(text);
    _watchHostKey(text);
  }

  @visibleForTesting
  void debugReceiveOutput(String text) {
    _pending.write(text);
    _flush();
  }

  void _queueOutput(String text) {
    _pending.write(text);
    _flushTimer ??= Timer(_flushEvery, _flush);
  }

  void _attachPty(int generation, {required bool cleanUpEarly}) =>
      _attachClient(generation, _pty!.output, _pty!.exitCode, cleanUpEarly: cleanUpEarly);

  void _attachClient(
    int generation,
    Stream<List<int>> output,
    Future<int> exitCode, {
    required bool cleanUpEarly,
    bool waitForOutput = false,
  }) {
    // Decoded as one stream: a UTF-8 character split across two reads (any
    // Turkish letter can be) used to come out as two replacement marks.
    final decoder = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(StringConversionSink.fromStringSink(_pending));
    final outputDone = waitForOutput ? Completer<void>() : null;
    output.listen(
      (data) {
        if (generation != _generation) return;
        decoder.add(data);
        _flushTimer ??= Timer(_flushEvery, _flush);
      },
      onDone: outputDone?.complete,
      onError: (Object e) {
        if (generation != _generation) return;
        _telnetLogin = null;
        lastError = e.toString();
        _flush();
        terminal.write('\r\n[error] $e\r\n');
        _setStatus(SessionStatus.error);
      },
    );

    unawaited(
      exitCode.then((code) async {
        if (outputDone != null) await outputDone.future;
        if (generation != _generation) return;
        _telnetLogin = null;
        _telnetProcess = null;
        decoder.close();
        _flushTimer?.cancel();
        _flush();
        _finishSession(code);
        _cleanUpScratch();
      }),
    );

    tabTitle ??= _username.isEmpty ? host : '$_username@$host';
    _setStatus(SessionStatus.running);

    if (cleanUpEarly) {
      Future.delayed(const Duration(seconds: 15), () {
        if (generation == _generation) _cleanUpScratch();
      });
    }
  }

  void _finishSession(int code) {
    final marker = _passwordMarker;
    final repeated = marker != null &&
        File.fromUri(marker.parent.uri.resolve('password-repeated')).existsSync();
    final rejected = isSsh && _password.isNotEmpty && (repeated ||
        code != 0 && sshLoginWasRejected(_sshLoginTail, user: _username, host: host));
    if (rejected) lastError = sshLoginRejectedMessage;
    terminal.write(
      '\r\n[session ended, exit code $code -- right-click the tab and choose Reconnect]\r\n',
    );
    _setStatus(code == 0 && !rejected ? SessionStatus.closed : SessionStatus.error);
    if (rejected) {
      authenticationRejected.value = true;
      authenticationRetryOffer.value = true;
    }
  }

  @visibleForTesting
  void debugFinishSession(int code) => _finishSession(code);

  void _stopProcess() {
    _generation++;
    _telnetLogin = null;
    _sniffStop();
    _flushTimer?.cancel();
    _flush();
    _autoRecordingPending = false;
    _autoRecordingBuffer.clear();
    _endRecording();
    dismissSudoPrompt();
    _sudoWatcher.reset();
    dismissEnablePrompt();
    try {
      _pty?.kill();
      _telnetProcess?.kill();
    } catch (_) {}
    _pty = null;
    _telnetProcess = null;
    _cleanUpScratch();
  }

  void _cleanUpScratch() {
    final dir = _scratchDir;
    if (dir == null) return;
    _scratchDir = null;
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (_) {
      // Best effort — a leftover temp file is not worth crashing a session for.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    loginQuestion.dispose();
    hostKeyChanged.dispose();
    authenticationRejected.dispose();
    authenticationRetryOffer.dispose();
    sftpOpen.dispose();
    _lineInput = null;
    _stopProcess();
    sudoPrompt.dispose();
    enablePrompt.dispose();
    recordingPath.dispose();
    recordingError.dispose();
    _statusController.close();
    _outputController.close();
  }
}

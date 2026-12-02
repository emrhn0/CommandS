import 'dart:io';

enum McpClient {
  codex('Codex', 'codex'),
  claudeCode('Claude Code', 'claude');

  const McpClient(this.displayName, this.executable);

  final String displayName;
  final String executable;

  static final _localUrl = RegExp(r'http://127\.0\.0\.1:[0-9]+/mcp/[a-f0-9]+');

  // Kept replaceable in widget tests so no real client configuration is changed.
  static Future<ProcessResult> Function(
    String executable,
    List<String> arguments, {
    bool runInShell,
  }) run = Process.run;

  List<String> _arguments(String url) => switch (this) {
    codex => ['mcp', 'add', 'commands', '--url', url],
    claudeCode => ['mcp', 'add', '--transport', 'http', '--scope', 'user', 'commands', url],
  };

  String command(String url) => [executable, ..._arguments(url)].join(' ');

  Future<bool> add(String url) async {
    // Windows also supports CLI installs with .cmd launchers. Only the
    // app's generated loopback URL can be passed to the shell.
    if (_localUrl.matchAsPrefix(url)?.end != url.length) return false;
    try {
      final result = await run(executable, _arguments(url), runInShell: Platform.isWindows);
      return result.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }
}

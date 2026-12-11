import 'dart:io';

/// The value for OpenSSH's `UserKnownHostsFile=`. OpenSSH reads that value
/// as a list of files separated by whitespace, so a profile path with a
/// space in it (C:\Users\user 1) would leave the keys unsaved and every connection
/// "new". Under the home folder the path is written as `~/...`: OpenSSH
/// expands the tilde after splitting, so the space no longer matters.
/// Elsewhere a path with a space is put in double quotes, which OpenSSH
/// accepts.
String knownHostsOption(String path, {String? home}) {
  final slashed = path.replaceAll('\\', '/');
  if (!RegExp(r'\s').hasMatch(slashed)) return slashed;
  final base = (home ?? _home())?.replaceAll('\\', '/');
  if (base != null && base.isNotEmpty) {
    final prefix = base.endsWith('/') ? base : '$base/';
    if (slashed.toLowerCase().startsWith(prefix.toLowerCase())) {
      return '~/${slashed.substring(prefix.length)}';
    }
  }
  return '"$slashed"';
}

String? _home() => Platform.isWindows
    ? Platform.environment['USERPROFILE']
    : Platform.environment['HOME'];

/// The Windows askpass helper. OpenSSH runs it with the prompt as its
/// argument, and that prompt comes from the server. A batch file that
/// forwarded it with %* would let cmd.exe read quotes and & in it as
/// syntax, so the batch file takes no arguments at all; the PowerShell
/// script reads the prompt from the command line of the cmd.exe that runs
/// the batch file, as plain text.
const windowsAskpassPs1 = r'''$prompt = ''
try {
  $parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
  $launcher = Get-CimInstance Win32_Process -Filter "ProcessId=$parent"
  $prompt = [string]$launcher.CommandLine
} catch {}
if ($prompt -match '\(yes/no\)') { [Console]::Out.Write('yes'); exit 0 }
if ($env:COMMANDS_SSH_SINGLE_PASSWORD) {
  $index = $prompt.LastIndexOf("askpass.cmd", [StringComparison]::OrdinalIgnoreCase)
  if ($index -lt 0) { exit 1 }
  $prompt = $prompt.Substring($index + 11).Trim(' ', '"')
  if ($prompt -notmatch 'password\s*:$' -or $prompt -match 'one.?time|otp|new password|retype|confirm') {
    try {
      [Console]::Error.Write(($prompt -replace '[\x00-\x1f\x7f]', ' ') + ' ')
      $answer = [Text.StringBuilder]::new()
      while ($true) {
        $key = [Console]::ReadKey($true)
        if ($key.Key -eq 'Enter') { break }
        if ($key.Key -eq 'Escape') { exit 1 }
        if ($key.Key -eq 'Backspace') { if ($answer.Length -gt 0) { $answer.Length-- }; continue }
        if (![char]::IsControl($key.KeyChar)) { [void]$answer.Append($key.KeyChar) }
      }
      [Console]::Error.WriteLine(); [Console]::Out.Write($answer.ToString()); exit 0
    } catch { exit 1 }
  }
  $marker = Join-Path $PSScriptRoot 'password-sent'
  try { [IO.File]::Open($marker, 'CreateNew').Dispose() } catch {
    if ([IO.File]::Exists($marker)) {
      [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'password-repeated'), '')
      $clientId = $launcher.ParentProcessId
      $client = Get-CimInstance Win32_Process -Filter "ProcessId=$clientId"
      if ($env:COMMANDS_SSH_CLIENT_PATH -and $client.ExecutablePath -eq $env:COMMANDS_SSH_CLIENT_PATH) {
        Stop-Process -Id $clientId -Force
      }
    }
    exit 1
  }
}
[Console]::Out.Write($env:COMMANDS_SSH_PASSWORD)
''';

const windowsAskpassCmd =
    '@powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass '
    '-File "%~dp0askpass.ps1"\r\n';

Future<String> writeSshAskpass(
  Directory dir, {
  required String unixScript,
  String windowsScript = windowsAskpassPs1,
}) async {
  if (Platform.isWindows) {
    await File.fromUri(dir.uri.resolve('askpass.ps1')).writeAsString(windowsScript);
    final cmd = File.fromUri(dir.uri.resolve('askpass.cmd'));
    await cmd.writeAsString(windowsAskpassCmd);
    return cmd.path;
  }
  final sh = File.fromUri(dir.uri.resolve('askpass.sh'));
  await sh.writeAsString(unixScript);
  final chmod = await Process.run('/bin/chmod', ['700', sh.path]);
  if (chmod.exitCode != 0) throw const FileSystemException('Could not configure SSH askpass.');
  return sh.path;
}

/// With an explicit key, offer it before falling back to keyboard-interactive
/// and password authentication. Existing password-only connections skip keys.
List<String> sshAuthenticationOptions({
  String? identityFile,
  bool? forwardAgent,
  required bool hasPassword,
  int passwordPrompts = 1,
}) => [
  if (identityFile != null) ...['-i', identityFile, '-o', 'IdentitiesOnly=yes'],
  if (forwardAgent != null) forwardAgent ? '-A' : '-a',
  if (hasPassword) ...[
    '-o',
    'PreferredAuthentications=${identityFile == null ? '' : 'publickey,'}keyboard-interactive,password',
    '-o',
    'NumberOfPasswordPrompts=$passwordPrompts',
  ],
];

/// Terminal-only helper. The marker contains no password and lasts for one
/// client process, including a fallback to another authentication method.
const terminalAskpassSh = r'''#!/bin/sh
case "$1" in
  *"(yes/no)"*) printf yes; exit 0 ;;
esac
prompt=$(printf %s "$1" | tr -d '[:cntrl:]')
if printf '%s\n' "$prompt" | grep -Eiq 'password[[:space:]]*:[[:space:]]*$' &&
   ! printf '%s\n' "$prompt" | grep -Eiq 'one.?time|otp|new password|retype|confirm'; then
  dir=$(dirname "$0")
  if ! (set -C; : > "$dir/password-sent") 2>/dev/null; then
    if [ -f "$dir/password-sent" ]; then
      : > "$dir/password-repeated"
      # A failed askpass alone becomes an empty password in OpenSSH.
      # End this SSH client before it can submit another response.
      case "$(ps -p "$PPID" -o comm=)" in
        ssh|*/ssh) kill -KILL "$PPID" ;;
      esac
    fi
    exit 1
  fi
  printf %s "$COMMANDS_SSH_PASSWORD"
  exit 0
fi
# Leave a separate challenge, such as an OTP, to the keyboard.
exec 3<>/dev/tty || exit 1
mode=$(stty -g <&3) || exit 1
trap 'stty "$mode" <&3' EXIT
trap 'exit 1' HUP INT TERM
stty -echo <&3 || exit 1
printf '%s ' "$prompt" >&3
IFS= read -r answer <&3 || exit 1
printf '\n' >&3
printf %s "$answer"
''';

/// Matches the SSH client's final rejection, not a shell command's output.
bool sshLoginWasRejected(
  String tail, {
  required String user,
  required String host,
}) {
  final clean = tail
      .replaceAll(RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]'), '')
      .trimRight();
  final lastLine = clean.split(RegExp(r'[\r\n]+')).last.trim();
  final target = RegExp.escape('$user@$host');
  return RegExp(
        '^$target'
        r': Permission denied \([a-z0-9@._,-]+\)\.$',
        caseSensitive: false,
      ).hasMatch(lastLine) ||
      lastLine == 'FATAL ERROR: Access denied' ||
      lastLine == 'FATAL ERROR: No supported authentication methods available';
}

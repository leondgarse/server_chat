import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'monitored_socket.dart';

/// Optional bastion / jump host (like OpenSSH `ProxyJump`). The app connects
/// to this host first, then opens a direct-tcpip channel to the target and
/// runs the target SSH session over it — so inner servers that are only
/// reachable from the bastion can be used directly.
class SSHJumpHost {
  final String host;
  final int port;
  final String username;
  final String? password;
  final String? privateKey;

  const SSHJumpHost({
    required this.host,
    this.port = 22,
    required this.username,
    this.password,
    this.privateKey,
  });
}

/// One directory entry from [SSHService.listDirEntries].
class RemoteEntry {
  final String name;
  final String path;
  final bool isDir;
  final bool isLink;
  final int? size;
  const RemoteEntry(this.name, this.path, {required this.isDir, this.isLink = false, this.size});
}

/// Without these a wrong host/port (e.g. a private IP that's only reachable
/// from a bastion) leaves the app stuck on "CONNECTING" forever.
const Duration _tcpTimeout = Duration(seconds: 15);
const Duration _authTimeout = Duration(seconds: 25);

/// Plain (non-login) `bash` over SSH only gets sshd's minimal PATH, which
/// misses Homebrew (macOS: /opt/homebrew/bin, /usr/local/bin) and per-user
/// installs (~/.local/bin). tmux there → every fast/persistent tmux command
/// fails silently (zoom, copy sheet, scroll) while login-shell calls work.
/// Appended, so servers whose PATH already finds tmux are unaffected.
const String _pathFix =
    r'export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/bin"; ';

class SSHService {
  SSHClient? _client;
  SSHClient? _jumpClient;
  String? _homeDir;
  Timer? _keepAliveTimer;
  SSHSession? _activeCommand;
  final List<ServerSocket> _localForwardServers = [];

  // ---- Persistent shell (low-latency multi-command channel) -----------------
  // A single long-lived `bash` channel reused for many small commands. Each
  // command is sandwiched between START/END markers so we can split outputs.
  // Commands run sequentially (one shell, one stdout). Falls back to a fresh
  // channel via executeCommandFast() if the persistent channel is unavailable.
  SSHSession? _persistentShell;
  StreamSubscription<Uint8List>? _persistentStdoutSub;
  Future<void>? _persistentReady;
  final List<int> _persistentBuf = [];
  Completer<String>? _persistentPending;
  String? _persistentEndPattern;
  Future<void> _persistentLock = Future.value();
  int _persistentSeq = 0;

  // One shared SFTP session per connection. Each `_client.sftp()` opens a new
  // channel and dartssh2's SftpClient.close() never closes it, so opening one
  // per call (tree browsing, multi-file upload…) leaks channels until the
  // server's MaxSessions limit makes every new channel fail.
  SftpClient? _sftp;
  Future<SftpClient>? _sftpOpening;

  Future<SftpClient> _getSftp() async {
    final cached = _sftp;
    if (cached != null) return cached;
    final client = _client;
    if (client == null) throw Exception('Not connected to SSH server');
    final opening = _sftpOpening ??= _orLost(client.sftp());
    try {
      final sftp = await opening;
      if (identical(_client, client)) _sftp = sftp;
      return sftp;
    } finally {
      if (identical(_sftpOpening, opening)) _sftpOpening = null;
    }
  }

  /// Called when the connection drops unexpectedly (not from a deliberate disconnect()).
  void Function()? onDisconnected;

  bool get isConnected => _client != null && !_client!.isClosed;

  /// `user@host:port[ via jump]` of the current connection (set on connect).
  String? get serverKey => _serverKey;
  String? _serverKey;
  bool isSameServerAs(String? key) => key != null && key == _serverKey;
  String get homeDir => _homeDir ?? '/';

  Future<void> connect({
    required String host,
    required int port,
    required String username,
    String? password,
    String? privateKey,
    String? tunnels,
    SSHJumpHost? jump,
  }) async {
    // Switching servers: tear the old connection down first. Otherwise its
    // client, jump client, persistent shell and tunnel ports stay alive, and
    // its late `done` would later wipe out the new connection.
    if (_client != null || _jumpClient != null) disconnect();
    _serverKey = '$username@$host:$port${jump == null ? '' : ' via ${jump.username}@${jump.host}:${jump.port}'}';
    try {
      final SSHSocket socket;
      if (jump != null) {
        socket = await _openViaJump(jump, host, port);
      } else {
        try {
          socket = await SSHSocket.connect(host, port, timeout: _tcpTimeout);
        } catch (e) {
          throw Exception('Cannot reach $host:$port — $e');
        }
      }

      final monitored = MonitoredSocket(socket);
      _socket = monitored;
      _client = SSHClient(
        monitored,
        username: username,
        onPasswordRequest: password != null ? () => password : null,
        identities: privateKey != null ? [...SSHKeyPair.fromPem(privateKey)] : null,
        // Sends SSH_MSG_GLOBAL_REQUEST every 20s. dartssh2 never checks for a
        // missing reply; checkAlive() does.
        keepAliveInterval: const Duration(seconds: 20),
      );

      await _client!.authenticated.timeout(_authTimeout,
          onTimeout: () => throw TimeoutException(
              'No SSH login response from $host:$port after ${_authTimeout.inSeconds}s'));

      // Detect unexpected drops (network loss, server restart, keepalive timeout).
      // Only react if this client is still the current one (not replaced).
      final client = _client!;
      final connectedAt = DateTime.now();
      void onDone([Object? err]) {
        debugPrint('SSHService: client done at ${DateTime.now().toIso8601String()} '
            'after ${DateTime.now().difference(connectedAt).inSeconds}s '
            'current=${identical(_client, client)} err=$err');
        if (identical(_client, client)) _handleUnexpectedDisconnect();
      }
      client.done.then((_) => onDone()).catchError((Object e) => onDone(e));

      // Notices connections that died silently (network change, phone asleep):
      // without this every request would wait for the OS to give up on TCP.
      // Uses pings, so no SSH channel is opened.
      _keepAliveTimer?.cancel();
      _keepAliveTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (!isConnected) {
          debugPrint('SSHService: 30s check found client closed at ${DateTime.now().toIso8601String()}');
          _handleUnexpectedDisconnect();
        } else {
          checkAlive();
        }
      });

      // Set up local port forwards, if any.
      if (tunnels != null && tunnels.trim().isNotEmpty) {
        await _setupLocalForwards(tunnels);
      }

      // Cache home directory using executeCommandFast (avoids run() channel leak).
      _homeDir = (await executeCommandFast('echo \$HOME')).trim();
      if (_homeDir!.isEmpty) _homeDir = '/home/$username';
    } catch (e) {
      debugPrint('SSH Connection Error: $e');
      _client?.close();
      _client = null;
      _jumpClient?.close();
      _jumpClient = null;
      rethrow;
    }
  }

  /// Hop 1: authenticate to the bastion. Hop 2: open a direct-tcpip channel
  /// from it to the target's SSH port and return it as the transport socket.
  Future<SSHSocket> _openViaJump(SSHJumpHost jump, String host, int port) async {
    final pass = jump.password;
    final key  = jump.privateKey;
    final SSHSocket raw;
    try {
      raw = await SSHSocket.connect(jump.host, jump.port, timeout: _tcpTimeout);
    } catch (e) {
      throw Exception('Cannot reach jump host ${jump.host}:${jump.port} — $e');
    }
    final jc = SSHClient(
      raw,
      username: jump.username,
      onPasswordRequest: pass != null ? () => pass : null,
      identities: key != null ? [...SSHKeyPair.fromPem(key)] : null,
      keepAliveInterval: const Duration(seconds: 20),
    );
    _jumpClient = jc;
    try {
      await jc.authenticated.timeout(_authTimeout,
          onTimeout: () => throw TimeoutException('no login response'));
    } catch (e) {
      throw Exception('Jump host ${jump.host}: $e');
    }
    try {
      return await jc.forwardLocal(host, port).timeout(_tcpTimeout,
          onTimeout: () => throw TimeoutException('timed out'));
    } catch (e) {
      throw Exception('Jump host could not reach $host:$port: $e');
    }
  }

  /// Called whenever the connection closes without an explicit disconnect() call.
  /// Drops the connection (which starts the auto-reconnect) when the server
  /// sends nothing at all for [timeout] after a ping. Any data counts, so a
  /// slow transfer that holds the ping's reply back is not mistaken for a loss.
  void checkAlive({Duration timeout = const Duration(seconds: 20)}) {
    final client = _client;
    final socket = _socket;
    if (client == null || socket == null || client.isClosed) return;
    client.ping().ignore();
    final waited = Stopwatch()..start();
    Timer(timeout, () {
      if (!identical(_client, client) || socket.sinceReceived.elapsed < waited.elapsed) return;
      if (waited.elapsed > timeout * 1.5) {
        // The phone froze the app meanwhile: a reply may be waiting unread.
        checkAlive(timeout: timeout);
        return;
      }
      debugPrint('SSHService: no answer for ${timeout.inSeconds}s, dropping the connection');
      _handleUnexpectedDisconnect();
      client.close();
    });
  }

  MonitoredSocket? _socket;

  // Requests waiting for the server. dartssh2 leaves a channel that was still
  // being opened pending forever when the connection closes, so they are failed
  // here; otherwise the caller (e.g. the Chat poll) stays stuck after a reconnect.
  final Set<void Function()> _waiting = {};

  Future<T> _orLost<T>(Future<T> work) {
    final result = Completer<T>();
    void lost() {
      if (!result.isCompleted) result.completeError(Exception('Connection lost'));
    }

    _waiting.add(lost);
    work.then((v) {
      if (!result.isCompleted) result.complete(v);
    }, onError: (Object e, StackTrace st) {
      if (!result.isCompleted) result.completeError(e, st);
    }).whenComplete(() => _waiting.remove(lost));
    return result.future;
  }

  void _failWaiting() {
    final waiting = _waiting.toList();
    _waiting.clear();
    for (final lost in waiting) {
      lost();
    }
  }

  Future<SSHSession> _execute(String command) => _orLost(_client!.execute(command));

  Future<SSHSession> _shell({required SSHPtyConfig pty}) => _orLost(_client!.shell(pty: pty));

  void _handleUnexpectedDisconnect() {
    if (_client == null) return; // already handled
    debugPrint('SSHService: unexpected disconnect');
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    _client = null;
    _resetPersistent();
    _sftp = null;
    _sftpOpening = null;
    _jumpClient?.close();
    _jumpClient = null;
    _closeLocalForwards();
    _failWaiting();
    onDisconnected?.call();
  }

  /// Parses "localPort:remoteHost:remotePort" lines and starts a local
  /// ServerSocket for each, tunneling accepted connections over SSH.
  Future<void> _setupLocalForwards(String tunnels) async {
    for (final line in tunnels.split('\n')) {
      final spec = line.trim();
      if (spec.isEmpty || spec.startsWith('#')) continue;
      final parts = spec.split(':');
      if (parts.length < 3) continue;
      final localPort  = int.tryParse(parts[0]);
      final remotePort = int.tryParse(parts.last);
      final remoteHost = parts.sublist(1, parts.length - 1).join(':');
      if (localPort == null || remotePort == null || remoteHost.isEmpty) continue;
      try {
        final server = await ServerSocket.bind('127.0.0.1', localPort);
        _localForwardServers.add(server);
        debugPrint('SSH tunnel: 127.0.0.1:$localPort → $remoteHost:$remotePort');
        server.listen((socket) async {
          try {
            final channel = await _client!.forwardLocal(remoteHost, remotePort);
            socket.listen(
              (data) => channel.sink.add(data),
              onDone: () => channel.sink.close(),
              onError: (_) => channel.sink.close(),
              cancelOnError: true,
            );
            channel.stream.listen(
              (data) => socket.add(data),
              onDone: () => socket.destroy(),
              onError: (_) => socket.destroy(),
              cancelOnError: true,
            );
          } catch (_) {
            socket.destroy();
          }
        });
      } catch (e) {
        debugPrint('Failed to bind tunnel 127.0.0.1:$localPort: $e');
      }
    }
  }

  void _closeLocalForwards() {
    for (final s in _localForwardServers) {
      s.close();
    }
    _localForwardServers.clear();
  }

  /// Cancel the currently running executeCommand session, if any.
  void cancelCommand() {
    _activeCommand?.close();
    _activeCommand = null;
  }

  void disconnect() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    final c = _client;
    _client = null; // clear first so _handleUnexpectedDisconnect is a no-op
    _homeDir = null;
    _resetPersistent();
    _sftp = null;
    _sftpOpening = null;
    _closeLocalForwards();
    _failWaiting();
    c?.close();
    _jumpClient?.close();
    _jumpClient = null;
  }

  /// Resolve ~ to actual home directory
  String resolvePath(String path) {
    if (path == '~' || path == '~/') return homeDir;
    if (path.startsWith('~/')) return '$homeDir/${path.substring(2)}';
    return path;
  }

  /// bash startup warnings produced by -i without a real TTY.
  static bool _isBashStartupWarning(String text) =>
      text.contains('cannot set terminal process group') ||
      text.contains('no job control in this shell');

  /// Execute a command using an interactive login shell so both
  /// .bash_profile and .bashrc (virtualenvs, conda, etc.) are sourced.
  /// Uses -i so .bashrc's interactive guard (case $- in *i*) passes.
  /// stdout/stderr are captured separately; bash startup warnings are filtered.
  Future<String> executeCommand(String command) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    try {
      final session = await _execute('bash -l -i -c ${_shellEscape(command)}');
      _activeCommand = session;
      final out = StringBuffer();
      final err = StringBuffer();
      final done = Completer<void>();
      session.stdout.listen(
        (d) => out.write(utf8.decode(d, allowMalformed: true)),
        onDone: () { if (!done.isCompleted) done.complete(); },
        onError: (e) { if (!done.isCompleted) done.completeError(e); },
      );
      session.stderr.listen((d) {
        final text = utf8.decode(d, allowMalformed: true);
        if (!_isBashStartupWarning(text)) err.write(text);
      });
      await done.future;
      final errStr = err.toString().trim();
      return errStr.isEmpty ? out.toString() : '$out$errStr\n';
    } catch (e) {
      debugPrint('Execute Command Error: $e');
      rethrow;
    } finally {
      _activeCommand = null;
    }
  }

  /// Like [executeCommand] but uses plain `bash -c` (no login/interactive flags).
  /// Much faster — suitable for simple commands like tmux control that don't
  /// need the user's PATH or shell startup files.
  Future<String> executeCommandFast(String command) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final session = await _execute('bash -c ${_shellEscape(_pathFix + command)}');
    // Decode once at the end: a chunk can end in the middle of a character.
    final out = BytesBuilder(copy: false);
    final done = Completer<void>();
    session.stdout.listen(
      out.add,
      onDone: () { if (!done.isCompleted) done.complete(); },
      onError: (e) { if (!done.isCompleted) done.completeError(e); },
    );
    session.stderr.listen((_) {});
    await _orLost(done.future);
    return utf8.decode(out.takeBytes(), allowMalformed: true);
  }

  /// Shell-escape a command string for use with bash -c
  String _shellEscape(String cmd) {
    final escaped = cmd.replaceAll("'", "'\\''");
    return "'$escaped'";
  }

  /// Lazily open a long-lived bash channel. Only called from
  /// executeCommandPersistent so we never pay this cost if it's unused.
  Future<void> _ensurePersistentShell() async {
    if (_persistentShell != null) return;
    if (_persistentReady != null) return _persistentReady;
    _persistentReady = (() async {
      if (!isConnected) throw Exception('Not connected to SSH server');
      final s = await _execute('bash');
      _persistentShell = s;
      _persistentBuf.clear();
      _persistentStdoutSub = s.stdout.listen(
        (chunk) {
          _persistentBuf.addAll(chunk);
          _tryCompletePersistent();
        },
        onDone: _resetPersistent,
        onError: (_) => _resetPersistent(),
      );
      s.stderr.listen((_) {}); // discard interactive bash noise
      s.stdin.add(Uint8List.fromList(utf8.encode('$_pathFix\n')));
      // Fail any in-flight command if the channel closes.
      s.done.then((_) => _resetPersistent()).catchError((_) => _resetPersistent());
    })();
    try {
      await _persistentReady;
    } catch (e) {
      _persistentReady = null;
      rethrow;
    }
  }

  /// Walks the buffered bytes looking for the active END pattern. When found,
  /// completes the pending request with the bytes BEFORE the marker (decoded).
  void _tryCompletePersistent() {
    final pattern = _persistentEndPattern;
    final pending = _persistentPending;
    if (pattern == null || pending == null) return;
    // Search for the marker byte sequence in _persistentBuf.
    final patternBytes = utf8.encode(pattern);
    final n = _persistentBuf.length;
    final m = patternBytes.length;
    if (n < m) return;
    outer: for (var i = 0; i <= n - m; i++) {
      for (var j = 0; j < m; j++) {
        if (_persistentBuf[i + j] != patternBytes[j]) continue outer;
      }
      // Found at index i. Output is bytes[0..i].
      final outBytes = _persistentBuf.sublist(0, i);
      _persistentBuf.removeRange(0, i + m);
      _persistentPending = null;
      _persistentEndPattern = null;
      pending.complete(utf8.decode(outBytes, allowMalformed: true));
      return;
    }
  }

  void _resetPersistent() {
    _persistentStdoutSub?.cancel();
    _persistentStdoutSub = null;
    final p = _persistentPending;
    _persistentPending = null;
    _persistentEndPattern = null;
    _persistentBuf.clear();
    final s = _persistentShell;
    _persistentShell = null;
    _persistentReady = null;
    s?.close();
    if (p != null && !p.isCompleted) {
      p.completeError(Exception('Persistent shell closed'));
    }
  }

  /// Run [command] on a long-lived shared bash channel. Returns the command's
  /// stdout. Up to 5–10× faster than [executeCommandFast] for short commands
  /// because it skips SSH channel open/close overhead.
  ///
  /// Commands are serialised — concurrent calls queue automatically. If the
  /// persistent shell errors out, falls back to [executeCommandFast] for that
  /// single call (and resets the persistent channel for next time).
  Future<String> executeCommandPersistent(String command) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    // Serialise via the lock chain so concurrent callers FIFO their commands.
    final completer = Completer<String>();
    final prev = _persistentLock;
    _persistentLock = completer.future.then((_) {}, onError: (_) {});
    try {
      await prev;
    } catch (_) {}
    try {
      final result = await _runOnPersistent(command);
      completer.complete(result);
      return result;
    } catch (e) {
      // Fallback: the persistent shell is broken — use a fresh channel.
      _resetPersistent();
      try {
        final result = await executeCommandFast(command);
        completer.complete(result);
        return result;
      } catch (e2) {
        completer.completeError(e2);
        rethrow;
      }
    }
  }

  Future<String> _runOnPersistent(String command) async {
    await _ensurePersistentShell();
    final s = _persistentShell;
    if (s == null) throw Exception('Persistent shell not ready');
    final id = (++_persistentSeq).toRadixString(36);
    // Markers: \x01 is rare in normal output (SOH control char). Pair with id
    // so a stale tail of one command can't be mistaken for another's marker.
    final endMarker = 'E$id';
    final pending = Completer<String>();
    // Discard anything still buffered from a previous command (late-arriving
    // output after a timeout, or bytes that landed between commands). Without
    // this, that residue is prepended to THIS command's output — e.g. a tmux
    // scroll command's stray output showing up at the head of a capture-pane
    // result, which reads as "content from another pane".
    _persistentBuf.clear();
    _persistentPending = pending;
    _persistentEndPattern = endMarker;
    // Wrap: run the user's command, then echo the END marker. We use a
    // here-string-free single line to avoid escaping headaches: the command
    // is fed verbatim, then a literal printf with the marker text follows.
    // Using printf %b lets us embed the \001 byte directly.
    final wrapped =
        '{ $command\n} 2>/dev/null; printf \'\\001E$id\\001\'\n';
    s.stdin.add(Uint8List.fromList(utf8.encode(wrapped)));
    // Sanity timeout: a stuck command shouldn't hang the whole queue forever.
    return pending.future.timeout(const Duration(seconds: 30), onTimeout: () {
      _resetPersistent();
      throw TimeoutException('Persistent shell command timed out: $command');
    });
  }

  Future<SSHSession?> startSession() async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    return await _execute('bash');
  }

  /// Start a non-PTY login bash session for claude --output-format stream-json.
  Future<SSHSession> startCommandSession() async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    return await _execute('bash -l');
  }

  /// Execute [command] and stream stdout+stderr to [onData].
  Future<void> executeCommandStreaming(
    String command,
    void Function(String chunk) onData,
  ) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final session = await _execute('bash -l -i -c ${_shellEscape(command)}');

    final done = Completer<void>();
    session.stdout.listen(
      (d) => onData(utf8.decode(d, allowMalformed: true)),
      onDone: () { if (!done.isCompleted) done.complete(); },
      onError: (e) { if (!done.isCompleted) done.completeError(e); },
    );
    session.stderr.listen((d) {
      final text = utf8.decode(d, allowMalformed: true);
      if (!_isBashStartupWarning(text)) onData(text);
    });
    await done.future;
  }

  /// Start a login bash session, pipe [command] to stdin, then return the
  /// session so the caller can listen to stdout/stderr.
  Future<SSHSession> startRawSession(String command) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    // Use bash -l (login, no -i) so .bash_profile is sourced for PATH without
    // the interactive mode that prints PS1 prompts and echoes commands to stdout.
    // Use bash -i (interactive) so .bashrc is sourced automatically including
    // alias/function definitions. Without -i, bash skips .bashrc because of the
    // "case $- in *i*)" guard present in most distributions.
    // The "no job control" / "cannot set terminal" messages that -i emits on a
    // non-TTY are already filtered in the caller's stderr listener.
    final session = await _execute('bash -i -l -s');
    // Export the resolved PATH so subprocesses (e.g. claude → python3) find
    // conda/virtualenv binaries even though this session has no TTY.
    const pathFix =
        r'shopt -s expand_aliases; '
        r'_P="$(bash -l -i -c "echo \$PATH" 2>/dev/null)"; [ -n "$_P" ] && export PATH="$_P"; unset _P';
    session.stdin.add(utf8.encode('$pathFix\n$command\n'));
    await session.stdin.close();
    return session;
  }

  /// Interactive PTY shell.
  Future<SSHSession> startInteractiveShell({
    String termType = 'xterm-256color',
    int width = 80,
    int height = 25,
  }) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    return await _shell(
      pty: SSHPtyConfig(type: termType, width: width, height: height),
    );
  }

  Future<String> readFile(String path) async {
    final resolved = resolvePath(path);
    return await executeCommand('cat "$resolved"');
  }

  /// Read a remote file as raw bytes via SFTP. Unlike [readFile] (which pipes
  /// through `cat` and UTF-8 decodes) this preserves binary content, so it is
  /// safe for images. Throws if the file exceeds [maxBytes].
  Future<Uint8List> readFileBytes(String path, {int maxBytes = 20 * 1024 * 1024}) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final resolved = resolvePath(path);
    final sftp = await _getSftp();
    final remote = await sftp.open(resolved, mode: SftpFileOpenMode.read);
    try {
      final stat = await remote.stat();
      final size = stat.size ?? 0;
      if (size > maxBytes) {
        throw Exception(
            'File is ${(size / 1024 / 1024).toStringAsFixed(1)} MB — too large to preview');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in remote.read()) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    } finally {
      await remote.close();
    }
  }

  Future<void> writeFile(String path, String content) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final resolved = resolvePath(path);
    // Stream content directly via SSH stdin — no shell escaping, no size limit.
    final session = await _execute('cat > "$resolved"');
    session.stdin.add(utf8.encode(content));
    await session.stdin.close();
    await session.done;
  }

  /// Upload a local file to a remote path via SFTP with optional progress.
  Future<void> uploadFile(
    String localPath,
    String remotePath, {
    void Function(int sent, int total)? onProgress,
  }) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final sftp = await _getSftp();
    final localFile = File(localPath);
    final total = await localFile.length();
    final remote = await sftp.open(
      remotePath,
      mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.truncate,
    );
    int sent = 0;
    await remote.write(
      localFile.openRead().map((chunk) {
        final bytes = Uint8List.fromList(chunk);
        sent += bytes.length;
        onProgress?.call(sent, total);
        return bytes;
      }),
    );
    await remote.close();
  }

  /// Download a remote file to a local path via SFTP with optional progress.
  Future<void> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final sftp = await _getSftp();
    final remote = await sftp.open(remotePath, mode: SftpFileOpenMode.read);
    final stat = await remote.stat();
    final total = stat.size ?? 0;
    final localFile = File(localPath);
    await localFile.parent.create(recursive: true);
    final sink = localFile.openWrite();
    int received = 0;
    await for (final chunk in remote.read()) {
      received += chunk.length;
      onProgress?.call(received, total);
      sink.add(chunk);
    }
    await sink.flush();
    await sink.close();
    await remote.close();
  }

  /// Check whether a remote path is a directory (via SFTP stat).
  Future<bool> isRemoteDirectory(String remotePath) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final sftp = await _getSftp();
    try {
      final stat = await sftp.stat(remotePath);
      return stat.isDirectory;
    } catch (_) {
      return false;
    }
  }

  /// Check whether a remote path exists as a file (via SFTP stat).
  Future<bool> isRemoteFile(String remotePath) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final sftp = await _getSftp();
    try {
      final stat = await sftp.stat(remotePath);
      return !stat.isDirectory;
    } catch (_) {
      return false;
    }
  }

  /// List a remote directory via SFTP.
  /// List Claude Code sessions stored on the server for [cwd].
  ///
  /// Transcripts live at `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`.
  /// The directory encoding is an internal Claude Code detail, so rather than
  /// reproducing it we glob every project dir and match on the `cwd` field
  /// recorded inside each transcript — that stays correct if the encoding
  /// changes. Returns newest-first.
  Future<List<ClaudeSessionInfo>> listClaudeSessions(String cwd) async {
    final resolved = resolvePath(cwd);
    // For each transcript: print mtime, size, path, and the first line that
    // carries a cwd + a real user prompt, tab-separated. head -c bounds the
    // work done per file so a huge transcript can't stall the listing.
    final script = """
shopt -s nullglob
for f in "\$HOME"/.claude/projects/*/*.jsonl; do
  meta=\$(head -c 200000 "\$f" | grep -m1 -F '"cwd":"CWD_PLACEHOLDER"' || true)
  [ -z "\$meta" ] && continue
  printf '%s\t%s\t%s\t%s\n' "\$(stat -c %Y "\$f")" "\$(stat -c %s "\$f")" "\$f" "\$meta"
done
"""
        .replaceAll('CWD_PLACEHOLDER', resolved);
    final out = await executeCommandFast(script);

    final sessions = <ClaudeSessionInfo>[];
    for (final line in out.split('\n')) {
      if (line.trim().isEmpty) continue;
      final parts = line.split('\t');
      if (parts.length < 4) continue;
      final mtime = int.tryParse(parts[0].trim()) ?? 0;
      final size = int.tryParse(parts[1].trim()) ?? 0;
      final path = parts[2].trim();
      final id = path.split('/').last.replaceAll('.jsonl', '');
      // Pull the opening prompt out of the matched JSON line for a label.
      String preview = '';
      try {
        final j = jsonDecode(parts.sublist(3).join('\t')) as Map<String, dynamic>;
        final content = j['message']?['content'];
        if (content is String) {
          preview = content;
        } else if (content is List) {
          for (final b in content) {
            if (b is Map && b['type'] == 'text') {
              preview = b['text'] as String? ?? '';
              break;
            }
          }
        }
      } catch (_) {}
      preview = preview.replaceAll(RegExp(r'\s+'), ' ').trim();
      sessions.add(ClaudeSessionInfo(
        id: id,
        path: path,
        preview: preview,
        sizeBytes: size,
        modified: DateTime.fromMillisecondsSinceEpoch(mtime * 1000),
      ));
    }
    sessions.sort((a, b) => b.modified.compareTo(a.modified));
    return sessions;
  }

  /// Entries of [remotePath] (no `.`/`..`), symlinks resolved so a link to a
  /// directory is reported as a directory. Directories first, then by name.
  Future<List<RemoteEntry>> listDirEntries(String remotePath) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final dir = resolvePath(remotePath);
    final sftp = await _getSftp();
    final out = <RemoteEntry>[];
    await for (final batch in sftp.readdir(dir)) {
      for (final n in batch) {
        if (n.filename == '.' || n.filename == '..') continue;
        final path = dir == '/' ? '/${n.filename}' : '$dir/${n.filename}';
        var isDir = n.attr.isDirectory;
        var size = n.attr.size;
        final isLink = n.attr.isSymbolicLink;
        if (isLink) {
          try {
            final st = await sftp.stat(path);
            isDir = st.isDirectory;
            size = st.size;
          } catch (_) {} // dangling link → leave as a file
        }
        out.add(RemoteEntry(n.filename, path, isDir: isDir, isLink: isLink, size: size));
      }
    }
    out.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return out;
  }

  /// Upload several local files into [remoteDir] over one SFTP session.
  /// [onProgress] gets bytes sent/total across all files and the current name.
  /// Returns the names that failed (with their errors); others succeeded.
  Future<Map<String, String>> uploadFiles(
    List<({String localPath, String name})> files,
    String remoteDir, {
    void Function(int sent, int total, String name)? onProgress,
  }) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final dir = resolvePath(remoteDir);
    final sftp = await _getSftp();
    var total = 0;
    for (final f in files) {
      try { total += await File(f.localPath).length(); } catch (_) {}
    }
    var sent = 0;
    final failed = <String, String>{};
    for (final f in files) {
      final remotePath = dir == '/' ? '/${f.name}' : '$dir/${f.name}';
      final before = sent;
      try {
        final remote = await sftp.open(
          remotePath,
          mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.truncate,
        );
        try {
          await remote.write(File(f.localPath).openRead().map((chunk) {
            final bytes = Uint8List.fromList(chunk);
            sent += bytes.length;
            onProgress?.call(sent, total, f.name);
            return bytes;
          }));
        } finally {
          await remote.close();
        }
      } catch (e) {
        failed[f.name] = '$e';
        // Count the rest of this file as done so the bar keeps moving.
        try { sent = before + await File(f.localPath).length(); } catch (_) {}
        onProgress?.call(sent, total, f.name);
      }
    }
    return failed;
  }

  Future<List<SftpName>> sftpListDir(String remotePath) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final sftp = await _getSftp();
    final items = <SftpName>[];
    await for (final batch in sftp.readdir(remotePath)) {
      items.addAll(batch);
    }
    return items;
  }

  /// Upload a local directory recursively to [remoteBasePath] via SFTP.
  Future<void> uploadDirectory(
    String localDirPath,
    String remoteBasePath, {
    void Function(String file, double progress)? onProgress,
  }) async {
    if (!isConnected) throw Exception('Not connected to SSH server');
    final sftp = await _getSftp();

    Future<void> doUpload(String localPath, String remotePath) async {
      try { await sftp.mkdir(remotePath); } catch (_) {}
      final dir = Directory(localPath);
      for (final entity in dir.listSync()) {
        final name = entity.path.split('/').last;
        final childRemote = '$remotePath/$name';
        if (entity is Directory) {
          await doUpload(entity.path, childRemote);
        } else if (entity is File) {
          onProgress?.call(entity.path, 0);
          await uploadFile(entity.path, childRemote, onProgress: (received, total) {
            if (total > 0) {
              onProgress?.call(entity.path, received / total);
            }
          });
        }
      }
    }

    final dirName = localDirPath.split('/').last;
    await doUpload(localDirPath, '$remoteBasePath/$dirName');
  }

  /// Download a remote directory recursively to [localBasePath] via SFTP.
  Future<void> downloadDirectory(
    String remoteDirPath,
    String localBasePath, {
    void Function(String file)? onProgress,
  }) async {
    if (!isConnected) throw Exception('Not connected to SSH server');

    Future<void> doDownload(String remotePath, String localPath) async {
      await Directory(localPath).create(recursive: true);
      final items = await sftpListDir(remotePath);
      for (final item in items) {
        if (item.filename == '.' || item.filename == '..') continue;
        final childRemote = '$remotePath/${item.filename}';
        final childLocal = '$localPath/${item.filename}';
        final isDir = item.attr.isDirectory;
        if (isDir) {
          await doDownload(childRemote, childLocal);
        } else {
          onProgress?.call(childRemote);
          await downloadFile(childRemote, childLocal);
        }
      }
    }

    final dirName = remoteDirPath.split('/').last;
    await doDownload(remoteDirPath, '$localBasePath/$dirName');
  }
}

/// Metadata for one Claude Code session transcript found on the server.
class ClaudeSessionInfo {
  final String id;
  final String path;
  final String preview;
  final int sizeBytes;
  final DateTime modified;

  ClaudeSessionInfo({
    required this.id,
    required this.path,
    required this.preview,
    required this.sizeBytes,
    required this.modified,
  });

  String get shortId => id.length > 8 ? id.substring(0, 8) : id;
}

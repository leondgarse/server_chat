import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:provider/provider.dart';
import '../models/agent_prompt.dart';
import '../models/agent_transcript.dart';
import '../models/app_state.dart';
import '../services/agent_chat_service.dart';
import '../services/agent_launcher.dart';
import '../utils/theme.dart';
import '../widgets/connection_button.dart';
import '../widgets/link_sheet.dart';
import '../widgets/theme_switch_button.dart';
import 'tmux_tab.dart';

/// Chat view of a Claude Code, Codex or Antigravity session. Reads the session file on
/// the server and types messages into the tmux pane the agent runs in, so the
/// terminal, Remote Control and this tab all share one conversation.
class ChatTab extends StatefulWidget {
  const ChatTab({super.key});

  @override
  State<ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<ChatTab>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  /// A prompt that just replaced another ignores taps meant for the old one.
  static const _promptLock = Duration(milliseconds: 700);
  static const _initialTail = 512 * 1024;

  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  late final AppState _state;
  late final AgentChatService _service;
  Timer? _timer;
  bool _foreground = true;
  bool _polling = false;
  int? _connId;
  int _seenRequest = 0;

  // Session list.
  List<LiveAgent> _live = [];
  bool _listLoaded = false;
  DateTime _lastList = DateTime(0);

  // Open session.
  String? _sessionId;
  String _title = '';
  String _provider = 'claude';
  LiveAgent? _agent;

  /// Folder of the open session, '' when unknown.
  String _path = '';
  bool _resuming = false;

  /// tmux window the session was resumed in, until it shows up as running.
  AgentWindow? _started;
  DateTime _startedAt = DateTime(0);
  AgentTranscript _transcript = AgentTranscript();
  int? _offset;
  int _start = 0;
  int _tail = _initialTail;
  bool _loadingEarlier = false;
  bool _noTranscript = false;

  /// Bumped when another session is opened, so late replies are dropped.
  int _generation = 0;
  final List<String> _pending = [];
  bool _sending = false;
  bool _stopping = false;
  AgentPrompt? _prompt;
  DateTime _promptSince = DateTime(0);
  bool _answering = false;
  String? _error;

  /// Item count when the user scrolled up. Newer items stay hidden until they
  /// return to the bottom, so the text being read doesn't move.
  int? _frozenAt;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _state = Provider.of<AppState>(context, listen: false);
    // Fast channel, not the shared persistent shell: sending waits on purpose
    // and transcripts can be large, both would stall tmux scrolling.
    _service = AgentChatService(_state.sshService.executeCommandFast);
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(_onScroll);
    _schedule(Duration.zero);
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    if (_foreground) _schedule(Duration.zero);
  }

  void _onScroll() {
    final up = _scroll.hasClients && _scroll.position.pixels > 80;
    if (up == (_frozenAt != null)) return;
    setState(() => _frozenAt = up ? _transcript.items.length : null);
  }

  void _jumpToBottom() {
    setState(() => _frozenAt = null);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  // ─── Polling ───────────────────────────────────────────────────────────────

  bool get _visible => _foreground && _state.isConnected && _state.homeTab == AppState.chatTabIndex;

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay, _tick);
  }

  Future<void> _tick() async {
    if (!mounted || _polling) return;
    // While hidden nothing is scheduled; build() restarts the loop.
    if (!_visible) return;
    _polling = true;
    try {
      if (_sessionId == null) {
        await _refreshList();
      } else {
        await _refreshSession();
      }
      if (mounted && _error != null) setState(() => _error = null);
    } catch (e) {
      if (mounted && _state.isConnected) setState(() => _error = '$e');
    } finally {
      _polling = false;
      if (mounted) {
        final fast = _started != null || (_agent != null && (_agent!.status == 'busy' || _pending.isNotEmpty));
        _schedule(Duration(milliseconds: _sessionId == null ? 5000 : fast ? 1000 : 2500));
      }
    }
  }

  Future<void> _refreshList() async {
    final conn = _state.connectionId;
    final live = await _service.listLive();
    if (!mounted || conn != _state.connectionId) return;
    _lastList = DateTime.now();
    setState(() {
      _live = live..sort((a, b) => _displayName(a).compareTo(_displayName(b)));
      _listLoaded = true;
      if (_sessionId != null) _agent ??= _agentFor(_sessionId!);
      if (_agent != null) _started = null;
    });
  }

  LiveAgent? _agentFor(String id) {
    final matches = _live.where((a) => a.sessionId == id);
    // Two copies of a session: prefer the one that can be typed into.
    return matches.where((a) => a.paneId != null).firstOrNull ?? matches.firstOrNull;
  }

  Future<void> _refreshSession() async {
    // Not running (yet): look for it now and then, it may be started in AGENT.
    if (_agent == null && (_started != null || DateTime.now().difference(_lastList).inSeconds > 6)) {
      await _refreshList();
    }
    final id = _sessionId;
    if (id == null) return;
    final generation = _generation;
    final update = await _service.poll(id, provider: _provider, pid: _agent?.pid, offset: _offset, tailBytes: _tail);
    if (!mounted || generation != _generation) return;

    final agent = update.agent;
    if (agent != null && agent.sessionId != id) {
      // /clear or /resume in the terminal: same process, new session file.
      _open(agent.sessionId, agent.name, provider: agent.provider, path: agent.cwd, agent: agent);
      return;
    }
    setState(() {
      _agent = agent;
      _showPrompt(update.prompt);
      if (agent != null && agent.name.isNotEmpty) _title = agent.name;
      final chunk = update.chunk;
      _noTranscript = chunk == null && _offset == null;
      if (chunk == null) return;
      if (_offset == null || chunk.start != _offset) {
        _transcript = AgentTranscript();
        _start = chunk.start;
        _frozenAt = null;
      }
      _offset = chunk.end;
      _loadingEarlier = false;
      for (final m in _transcript.add(chunk.lines)) {
        final i = _pending.indexWhere((p) => _squash(m.text).contains(_squash(p)));
        if (i >= 0) _pending.removeAt(i);
      }
    });
  }

  void _showPrompt(AgentPrompt? prompt) {
    if (prompt?.block.join('\n') != _prompt?.block.join('\n')) {
      _promptSince = DateTime.now();
      // Rebuild once the buttons unlock.
      if (prompt != null) {
        Timer(_promptLock, () {
          if (mounted) setState(() {});
        });
      }
    }
    _prompt = prompt;
  }

  static String _squash(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // ─── Actions ───────────────────────────────────────────────────────────────

  void _open(String id, String title, {required String provider, String path = '', LiveAgent? agent}) {
    setState(() {
      _generation++;
      _sessionId = id;
      _title = title;
      _provider = provider;
      _path = path;
      _started = null;
      _resuming = false;
      _noTranscript = false;
      _prompt = null;
      _agent = agent ?? _agentFor(id);
      _transcript = AgentTranscript();
      _offset = null;
      _start = 0;
      _tail = _initialTail;
      _loadingEarlier = false;
      _pending.clear();
      _frozenAt = null;
      _lastList = DateTime(0);
    });
    _schedule(Duration.zero);
  }

  void _close() {
    setState(() {
      _generation++;
      _sessionId = null;
      _agent = null;
      _pending.clear();
    });
    _schedule(Duration.zero);
  }

  void _loadEarlier() {
    setState(() {
      _generation++;
      _tail *= 4;
      _offset = null;
      _loadingEarlier = true;
    });
    _schedule(Duration.zero);
  }

  /// Starts the open session again in tmux, unless it is running after all.
  Future<void> _resume() async {
    final id = _sessionId;
    if (id == null || _resuming) return;
    final provider = _provider;
    setState(() => _resuming = true);
    AgentWindow? started;
    String? error;
    try {
      // A second copy would write to the same conversation.
      final running = (await _service.listLive()).any((a) => a.sessionId == id);
      if (!running) {
        final folder = provider == 'claude' ? await _service.claudeFolder(id) : null;
        final path = folder ?? _path;
        if (path.isEmpty) throw Exception('its folder is unknown, start it in the AGENT tab');
        final commands = await AgentCommands.load();
        started = await startAgentWindow(
          _state.sshService.executeCommandFast,
          cliCommand: commands.build(provider, resumeId: id, remoteControl: false),
          label: provider,
          window: agentWindowName(provider, id, remoteControl: false),
          path: path,
          otherNames: [if (provider != 'codex') agentWindowName(provider, id)],
        );
      }
    } catch (e) {
      error = '$e'.replaceFirst('Exception: ', '');
    }
    if (!mounted) return;
    if (error != null) _snack('Not resumed: $error');
    if (_sessionId != id) return;
    setState(() {
      _resuming = false;
      _lastList = DateTime(0);
      if (started != null) {
        _started = started;
        _startedAt = DateTime.now();
      }
    });
    _schedule(const Duration(milliseconds: 500));
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    final agent = _agent;
    if (text.isEmpty || agent == null || _sending) return;
    final generation = _generation;
    setState(() => _sending = true);
    String? error;
    try {
      error = await _service.send(agent, text);
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() {
      _sending = false;
      // On failure the text stays in the box so nothing is lost.
      if (error != null) return;
      if (_input.text.trim() == text) _input.clear();
      // Slash commands don't come back as a normal message.
      if (generation == _generation && !text.startsWith('/')) _pending.add(text);
    });
    if (error != null) {
      _snack('Not sent: $error');
    } else {
      _jumpToBottom();
      _schedule(const Duration(milliseconds: 300));
    }
  }

  Future<void> _answer(AgentPrompt prompt, PromptOption option) async {
    final agent = _agent;
    if (agent == null || _answering) return;
    final generation = _generation;
    setState(() => _answering = true);
    String? error;
    try {
      error = await _service.answer(agent, prompt, option.number);
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() {
      _answering = false;
      if (error == null && generation == _generation) _prompt = null;
    });
    if (error != null) _snack('Not answered: $error');
    _schedule(const Duration(milliseconds: 400));
  }

  Future<void> _stop() async {
    final agent = _agent;
    if (agent == null || _stopping) return;
    setState(() => _stopping = true);
    String? error;
    try {
      error = await _service.stop(agent);
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() {
      _stopping = false;
      if (error == null) _pending.clear();
    });
    if (error != null) _snack(error);
    _schedule(Duration.zero);
  }

  void _openTmux() {
    final a = _agent;
    final started = _started;
    if (a?.tmuxSession == null && started == null) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TmuxSessionPage(
        sessionName: a?.tmuxSession ?? agentTmuxSession,
        state: _state,
        initialWindowIndex: a?.tmuxSession == null ? started?.index : a!.windowIndex,
        initialPaneIdToFocus: a?.paneId,
      ),
    ));
  }

  void _snack(String msg) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

  void _copy(String text, [String label = 'Copied']) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(label), duration: const Duration(seconds: 1)));
  }

  // ─── UI ────────────────────────────────────────────────────────────────────

  static String _displayName(LiveAgent a) =>
      a.name.isNotEmpty ? a.name : '${a.provider} ${a.sessionId.split('-').first}';

  static String _agentLabel(String provider) => switch (provider) {
    'agy' => 'Antigravity',
    'codex' => 'Codex',
    _ => 'Claude',
  };

  static (String, Color) _statusOf(LiveAgent? a) => switch (a?.status) {
        null => ('Not running', Colors.grey),
        'busy' => ('Working…', Colors.orange),
        'waiting' => ('Needs an answer', Colors.red),
        'idle' => ('Ready', Colors.green),
        _ => ('Running', Colors.teal),
      };

  Widget _startPanel({required bool connected}) {
    final colors = Theme.of(context).colorScheme;
    final connecting = !connected && (_state.isConnecting || _state.isReconnecting);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        CircleAvatar(
          radius: 32,
          backgroundColor: colors.onSurface.withValues(alpha: 0.06),
          child: Icon(connected ? Icons.forum_outlined : Icons.dns_outlined,
              size: 30, color: colors.onSurface),
        ),
        const SizedBox(height: 20),
        Text(connected ? 'No running sessions' : connecting ? 'Connecting…' : 'Connect to a server',
            textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        Text(connected
            ? 'Start a new agent or open a conversation from your history.'
            : 'Use SSH to chat with Claude, Codex or Antigravity on your server.',
            textAlign: TextAlign.center, style: TextStyle(height: 1.5, color: colors.onSurfaceVariant)),
        const SizedBox(height: 20),
        if (connecting)
          const CircularProgressIndicator()
        else
          FilledButton.icon(
            onPressed: connected
                ? () => _state.setHomeTab(AppState.agentTabIndex)
                : () => ConnectionButton.open(context),
            icon: Icon(connected ? Icons.smart_toy_outlined : Icons.link),
            label: Text(connected ? 'Open agents' : 'Connect'),
          ),
      ]),
    );
  }

  Widget _buildList() {
    if (!_listLoaded) return const Center(child: CircularProgressIndicator());
    final colors = Theme.of(context).colorScheme;
    return RefreshIndicator(
      onRefresh: _refreshList,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          if (_live.isEmpty)
            _startPanel(connected: true)
          else ...[
            Row(children: [
              Expanded(child: Text('Running sessions (${_live.length})',
                  style: const TextStyle(fontWeight: FontWeight.w600))),
              TextButton.icon(
                onPressed: () => _state.setHomeTab(AppState.agentTabIndex),
                icon: const Icon(Icons.history, size: 18),
                label: const Text('History'),
                style: TextButton.styleFrom(foregroundColor: colors.onSurface),
              ),
            ]),
            for (final a in _live) _sessionCard(a),
          ],
        ],
      ),
    );
  }

  Widget _sessionCard(LiveAgent a) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (status, color) = _statusOf(a);
    final detail = TextStyle(fontSize: 12, color: colors.onSurfaceVariant);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: theme.brightness == Brightness.dark ? AppTheme.surfaceDark : Colors.white,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
          side: BorderSide(color: theme.brightness == Brightness.dark ? AppTheme.borderDark : AppTheme.borderLight),
          borderRadius: BorderRadius.circular(16)),
      child: InkWell(
        onTap: () => _open(a.sessionId, _displayName(a), provider: a.provider, path: a.cwd, agent: a),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(_agentLabel(a.provider), overflow: TextOverflow.ellipsis,
                  style: detail.copyWith(fontWeight: FontWeight.w600))),
              Icon(Icons.circle, size: 9, color: color),
              const SizedBox(width: 6),
              ConstrainedBox(constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.45),
                  child: Text(status, style: detail, maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
            const SizedBox(height: 8),
            Text(_displayName(a), maxLines: 2, overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Row(children: [
              Icon(Icons.folder_outlined, size: 15, color: colors.onSurfaceVariant),
              const SizedBox(width: 5),
              Expanded(child: Text(a.cwd, maxLines: 1, overflow: TextOverflow.ellipsis, style: detail)),
              const SizedBox(width: 8),
              Icon(a.paneId == null ? Icons.lock_outline : Icons.terminal, size: 15, color: colors.onSurfaceVariant),
              const SizedBox(width: 5),
              ConstrainedBox(constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.26),
                  child: Text(a.paneId == null ? 'Read-only' : a.tmuxSession ?? 'tmux',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: detail)),
            ]),
          ]),
        ),
      ),
    );
  }

  Widget _buildChat() {
    final all = _transcript.items;
    final shown = _frozenAt == null || _frozenAt! > all.length ? all.length : _frozenAt!;
    final pending = _frozenAt == null ? _pending : const <String>[];
    final hidden = all.length - shown;
    // Reversed list: index 0 is the newest entry at the bottom.
    final count = pending.length + shown + 1;
    return Stack(children: [
      ListView.builder(
        controller: _scroll,
        reverse: true,
        padding: const EdgeInsets.symmetric(vertical: 12),
        itemCount: count,
        itemBuilder: (context, i) {
          if (i < pending.length) return _userBubble(pending[pending.length - 1 - i], pending: true);
          final index = shown - 1 - (i - pending.length);
          if (index >= 0) {
            final item = all[index];
            return KeyedSubtree(key: ObjectKey(item), child: _buildItem(item));
          }
          return _buildTop();
        },
      ),
      if (_frozenAt != null)
        Positioned(
          right: 12,
          bottom: 12,
          child: FloatingActionButton.extended(
            heroTag: null,
            backgroundColor: AppTheme.primaryBlue,
            foregroundColor: Colors.white,
            onPressed: _jumpToBottom,
            icon: const Icon(Icons.arrow_downward, size: 18),
            label: Text(hidden > 0 ? '$hidden new' : 'Latest'),
          ),
        ),
    ]);
  }

  Widget _buildTop() {
    if (_noTranscript) {
      return const Padding(
        padding: EdgeInsets.all(32),
        child: Text('No conversation file found on the server yet',
            textAlign: TextAlign.center, style: TextStyle(color: Colors.grey)),
      );
    }
    if (_offset == null || _loadingEarlier) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_start > 0) {
      return Center(child: TextButton(onPressed: _loadEarlier, child: const Text('Load earlier messages')));
    }
    if (_transcript.items.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(32),
        child: Text('No messages yet', textAlign: TextAlign.center, style: TextStyle(color: Colors.grey)),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildItem(ChatItem item) => switch (item) {
        UserMessage m => _userBubble(m.text),
        AssistantMessage m => _assistantText(m.text),
        ToolCall t => _ToolCard(tool: t, onCopy: _copy),
        ChatNote n => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 6),
            child: Text(n.text,
                maxLines: 12,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: Colors.grey)),
          ),
      };

  Widget _userBubble(String text, {bool pending = false}) => Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.fromLTRB(48, 6, 16, 6),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppTheme.primaryBlue.withValues(alpha: pending ? 0.6 : 1),
            borderRadius: BorderRadius.circular(12).copyWith(topRight: Radius.zero),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            SelectableText(text, style: const TextStyle(color: Colors.white)),
            if (pending)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text('Queued', style: TextStyle(color: Colors.white70, fontSize: 11)),
              ),
          ]),
        ),
      );

  Widget _assistantText(String text) {
    final theme = Theme.of(context);
    final codeBackground =
        theme.brightness == Brightness.dark ? AppTheme.surfaceDark : AppTheme.borderLight;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        MarkdownBody(
          data: text,
          selectable: true,
          onTapLink: (_, href, _) {
            if (href != null) showLinkSheet(context, href);
          },
          // Never fetch images named in a reply.
          imageBuilder: (uri, title, alt) => Text('[image: ${alt ?? uri}]'),
          styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
            code: TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              color: theme.colorScheme.onSurface,
              backgroundColor: codeBackground,
            ),
            codeblockDecoration:
                BoxDecoration(color: codeBackground, borderRadius: BorderRadius.circular(8)),
            tableColumnWidth: const IntrinsicColumnWidth(),
          ),
        ),
        InkWell(
          onTap: () => _copy(text),
          child: const Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: Icon(Icons.copy, size: 14, color: Colors.grey),
          ),
        ),
      ]),
    );
  }

  Widget _buildBanner() {
    final a = _agent;
    final starting = a == null && (_resuming || _started != null);
    final slow = _started != null && DateTime.now().difference(_startedAt).inSeconds > 15;
    final String text;
    if (_error != null) {
      text = _error!;
    } else if (starting) {
      text = slow
          ? 'Not ready yet. It may be asking something in the terminal, such as whether to trust the folder.'
          : 'Starting ${_agentLabel(_provider)}…';
    } else if (a == null) {
      // Unknown until the running sessions were listed once.
      if (_lastList.year < 1000) return const SizedBox.shrink();
      text = 'Not running. Resume it to continue the conversation.';
    } else if (a.paneId == null) {
      text = _provider == 'codex' ? 'No matching Codex pane found. This chat is read-only.' : 'Running outside tmux, so messages can\'t be sent from here.';
    } else if (a.status == 'waiting') {
      text = '${_agentLabel(_provider)} needs an answer${a.waitingFor.isEmpty ? '' : ' (${a.waitingFor})'}.';
    } else {
      return const SizedBox.shrink();
    }
    return Container(
      width: double.infinity,
      color: Colors.orange.withValues(alpha: 0.15),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(text, maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
          ),
        ),
        if (a?.paneId != null || (starting && _started != null))
          TextButton(onPressed: _openTmux, child: const Text('Open in tmux')),
        if (a == null && _sessionId != null && !_resuming && (!starting || slow))
          TextButton(onPressed: _resume, child: Text(slow ? 'Retry' : 'Resume')),
      ]),
    );
  }

  Widget _buildPrompt(AgentPrompt prompt) {
    final locked = _answering || DateTime.now().difference(_promptSince) < _promptLock;
    return Container(
      width: double.infinity,
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      decoration: BoxDecoration(
        color: Colors.orange.withValues(alpha: 0.12),
        border: const Border(top: BorderSide(color: Colors.orange)),
      ),
      child: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SelectableText(prompt.text, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
          const SizedBox(height: 8),
          for (final o in prompt.options)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  alignment: Alignment.centerLeft,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                onPressed: locked ? null : () => _answer(prompt, o),
                // Never shortened: "always allow…" must be readable in full.
                child: Text(o.description.isEmpty ? o.label : '${o.label}\n${o.description}'),
              ),
            ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _openTmux,
              child: Text(prompt.hasOtherAnswers ? 'Other answer in tmux' : 'Open in tmux'),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _buildInput() {
    final a = _agent;
    final canSend =
        a?.paneId != null && (a!.status == 'idle' || a.status == 'busy') && !_sending && !_stopping;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: Theme.of(context).dividerColor))),
      child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Expanded(
          child: TextField(
            controller: _input,
            minLines: 1,
            maxLines: 6,
            keyboardType: TextInputType.multiline,
            decoration: InputDecoration(
              hintText: a?.status == 'busy' ? 'Queue a message' : 'Message ${_agentLabel(_provider)}',
              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(24),
                borderSide: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(24),
                borderSide: BorderSide(color: Theme.of(context).colorScheme.primary, width: 2),
              ),
            ),
          ),
        ),
        if (a?.paneId != null && a!.status == 'busy') ...[
          const SizedBox(width: 8),
          IconButton.filled(
            style: IconButton.styleFrom(backgroundColor: Colors.red),
            onPressed: _stopping ? null : _stop,
            icon: const Icon(Icons.stop, color: Colors.white),
            tooltip: 'Stop',
          ),
        ],
        const SizedBox(width: 8),
        IconButton.filled(
          onPressed: canSend ? _send : null,
          icon: const Icon(Icons.send),
          tooltip: 'Send',
        ),
      ]),
    );
  }

  void _sync(AppState state) {
    if (state.isConnected && _connId != state.connectionId) {
      final server = state.sshService.serverKey;
      // Plain reconnect keeps the open chat; another server closes it.
      if (_connId != null && server != _server) {
        _generation++;
        _sessionId = null;
        _pending.clear();
      }
      _connId = state.connectionId;
      _server = server;
      _agent = null;
      _live = [];
      _listLoaded = false;
      _lastList = DateTime(0);
    }
    final request = state.chatRequest;
    if (request != null && request.serial != _seenRequest) {
      _seenRequest = request.serial;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _open(request.sessionId, request.title, provider: request.provider, path: request.path);
        if (request.resume) _resume();
      });
    }
    if (_visible && !_polling && !(_timer?.isActive ?? false)) _schedule(Duration.zero);
  }

  String? _server;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final state = Provider.of<AppState>(context);
    _sync(state);
    final open = state.isConnected && _sessionId != null;
    final status = _statusOf(_agent);
    return Scaffold(
      appBar: AppBar(
        leading: open
            ? IconButton(icon: const Icon(Icons.arrow_back), onPressed: _close, tooltip: 'Running sessions')
            : null,
        titleSpacing: open ? 0 : null,
        title: open
            ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_title.isEmpty ? _agentLabel(_provider) : _title,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16)),
                Text('${_agentLabel(_provider)} · ${status.$1}', maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ])
            : const Text('Chat'),
        actions: [
          if (open && _agent?.paneId != null)
            IconButton(
              icon: const Icon(Icons.terminal, size: 20),
              onPressed: _openTmux,
              tooltip: 'Open in tmux',
            ),
          const ThemeSwitchButton(),
          const ConnectionButton(),
        ],
      ),
      body: !state.isConnected
          ? Center(child: SingleChildScrollView(child: _startPanel(connected: false)))
          : !open
              ? Column(children: [
                  if (_error != null) _buildBanner(),
                  Expanded(child: _buildList()),
                ])
              : Column(children: [
                  Expanded(child: _buildChat()),
                  if (_prompt != null && _error == null && _agent?.status == 'waiting')
                    _buildPrompt(_prompt!)
                  else
                    _buildBanner(),
                  _buildInput(),
                ]),
    );
  }
}

class _ToolCard extends StatefulWidget {
  final ToolCall tool;
  final void Function(String text) onCopy;
  const _ToolCard({required this.tool, required this.onCopy});

  @override
  State<_ToolCard> createState() => _ToolCardState();
}

class _ToolCardState extends State<_ToolCard> with AutomaticKeepAliveClientMixin {
  static const _maxChars = 6000;
  bool _open = false;

  @override
  bool get wantKeepAlive => _open;

  Widget _block(String text) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cut = text.length > _maxChars
        ? '${text.substring(0, _maxChars)}\n… ${text.length - _maxChars} more characters (copy to get all)'
        : text;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: isDark ? AppTheme.backgroundDark : Colors.white,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Stack(children: [
        SelectableText(cut, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
        Positioned(
          top: 0,
          right: 0,
          child: InkWell(
            onTap: () => widget.onCopy(text),
            child: const Icon(Icons.copy, size: 14, color: Colors.grey),
          ),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final t = widget.tool;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
      decoration: BoxDecoration(
        color: isDark ? AppTheme.surfaceDark : AppTheme.surfaceLight,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: isDark ? AppTheme.borderDark : AppTheme.borderLight),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        InkWell(
          onTap: () {
            setState(() => _open = !_open);
            updateKeepAlive();
          },
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(children: [
              Icon(
                t.isRunning ? Icons.more_horiz : t.isError ? Icons.error_outline : Icons.check,
                size: 16,
                color: t.isRunning ? Colors.orange : t.isError ? Colors.red : Colors.green,
              ),
              const SizedBox(width: 8),
              Text(t.name, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(t.summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: Colors.grey)),
              ),
              Icon(_open ? Icons.expand_less : Icons.expand_more, size: 18, color: Colors.grey),
            ]),
          ),
        ),
        if (_open)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
            child: Column(children: [
              _block(t.detail),
              if (t.result != null) _block(t.result!.isEmpty ? '(no output)' : t.result!),
            ]),
          ),
      ]),
    );
  }
}

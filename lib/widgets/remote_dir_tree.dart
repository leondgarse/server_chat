import 'package:flutter/material.dart';
import '../services/ssh_service.dart';

/// Lazily-expanding remote directory tree (SFTP) used by the Files tab.
///
/// Tap a folder: expand/collapse it and make it the upload target.
/// Tap a file: [onFileTap]. The header has go-up, hidden-files, refresh and
/// close buttons. Call [RemoteDirTreeState.refresh] after changing a folder
/// (e.g. an upload) to reload it.
class RemoteDirTree extends StatefulWidget {
  final SSHService ssh;
  final String rootPath;
  /// Highlighted folder (upload target).
  final String? targetDir;
  /// Highlighted file (the one open in the editor).
  final String? openFile;
  final ValueChanged<String> onFileTap;
  final ValueChanged<String> onDirSelected;
  /// The user moved the root (go up).
  final ValueChanged<String> onRootChanged;
  final VoidCallback onClose;

  const RemoteDirTree({
    super.key,
    required this.ssh,
    required this.rootPath,
    required this.onFileTap,
    required this.onDirSelected,
    required this.onRootChanged,
    required this.onClose,
    this.targetDir,
    this.openFile,
  });

  @override
  State<RemoteDirTree> createState() => RemoteDirTreeState();
}

class _Row {
  final RemoteEntry entry;
  final int depth;
  const _Row(this.entry, this.depth);
}

class RemoteDirTreeState extends State<RemoteDirTree> {
  /// Loaded children per directory path (null entry = not loaded yet).
  final Map<String, List<RemoteEntry>> _children = {};
  final Map<String, String> _errors = {};
  final Set<String> _expanded = {};
  final Set<String> _loading = {};
  bool _showHidden = false;

  @override
  void initState() {
    super.initState();
    // setState isn't allowed until the first build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load(widget.rootPath);
    });
  }

  @override
  void didUpdateWidget(RemoteDirTree oldWidget) {
    super.didUpdateWidget(oldWidget);
    final root = widget.rootPath;
    if (oldWidget.rootPath != root && !_children.containsKey(root)) {
      // Keep what's loaded (going up re-uses the subtree); list the new root.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.rootPath == root) _load(root);
      });
    }
  }

  /// Reload [dir] (or the root when null) if it's loaded/visible.
  Future<void> refresh([String? dir]) async {
    final d = dir ?? widget.rootPath;
    if (d == widget.rootPath || _expanded.contains(d)) await _load(d);
  }

  Future<void> _load(String dir) async {
    if (_loading.contains(dir)) return;
    setState(() {
      _loading.add(dir);
      _errors.remove(dir);
    });
    try {
      final entries = await widget.ssh.listDirEntries(dir);
      if (!mounted) return;
      setState(() => _children[dir] = entries);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errors[dir] = _shortError(e));
    } finally {
      if (mounted) setState(() => _loading.remove(dir));
    }
  }

  static String _shortError(Object e) {
    final s = e.toString();
    if (s.contains('Permission denied') || s.contains('permission')) return 'Permission denied';
    if (s.contains('No such file')) return 'Not found';
    return s.length > 80 ? '${s.substring(0, 80)}…' : s;
  }

  void _toggleDir(String path) {
    widget.onDirSelected(path);
    setState(() {
      if (_expanded.remove(path)) return;
      _expanded.add(path);
    });
    if (!_children.containsKey(path)) _load(path);
  }

  void _goUp() {
    final root = widget.rootPath;
    if (root == '/' || root.isEmpty) return;
    final i = root.lastIndexOf('/');
    final parent = i <= 0 ? '/' : root.substring(0, i);
    // The old root shows up expanded inside the new one.
    _expanded.add(root);
    widget.onRootChanged(parent);
  }

  List<_Row> _visibleRows() {
    final rows = <_Row>[];
    void walk(String dir, int depth) {
      for (final e in _children[dir] ?? const <RemoteEntry>[]) {
        if (!_showHidden && e.name.startsWith('.')) continue;
        rows.add(_Row(e, depth));
        if (e.isDir && _expanded.contains(e.path)) walk(e.path, depth + 1);
      }
    }
    walk(widget.rootPath, 0);
    return rows;
  }

  static String _fmtSize(int? b) {
    if (b == null) return '';
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} K';
    if (b < 1024 * 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(1)} M';
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(1)} G';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    final root = widget.rootPath;
    final rootName = root == '/' ? '/' : root.split('/').last;
    final rows = _visibleRows();
    final rootIsTarget = widget.targetDir == root;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Header: up · root name · hidden · refresh · close
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          height: 44,
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: theme.dividerColor.withValues(alpha: 0.3))),
          ),
          child: Row(children: [
            IconButton(
              icon: const Icon(Icons.arrow_upward, size: 18),
              tooltip: 'Parent folder',
              visualDensity: VisualDensity.compact,
              onPressed: root == '/' ? null : _goUp,
            ),
            Expanded(
              child: InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => widget.onDirSelected(root),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  decoration: rootIsTarget
                      ? BoxDecoration(
                          color: primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(6),
                        )
                      : null,
                  child: Tooltip(
                    message: root,
                    child: Text(
                      rootName,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              icon: Icon(_showHidden ? Icons.visibility : Icons.visibility_off, size: 18,
                  color: _showHidden ? primary : null),
              tooltip: _showHidden ? 'Hide hidden files' : 'Show hidden files',
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _showHidden = !_showHidden),
            ),
            IconButton(
              icon: const Icon(Icons.refresh, size: 18),
              tooltip: 'Refresh',
              visualDensity: VisualDensity.compact,
              onPressed: () {
                _load(root);
                for (final d in _expanded.toList()) {
                  if (d.startsWith(root == '/' ? '/' : '$root/')) _load(d);
                }
              },
            ),
            IconButton(
              icon: const Icon(Icons.chevron_left, size: 20),
              tooltip: 'Hide tree',
              visualDensity: VisualDensity.compact,
              onPressed: widget.onClose,
            ),
          ]),
        ),
        if (_loading.contains(root) && !_children.containsKey(root))
          const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: _errors[root] != null && !_children.containsKey(root)
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(_errors[root]!, style: const TextStyle(color: Colors.red, fontSize: 12)),
                  ),
                )
              : rows.isEmpty && _children.containsKey(root)
                  ? const Center(child: Text('Empty folder', style: TextStyle(color: Colors.grey, fontSize: 12)))
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      itemCount: rows.length,
                      itemBuilder: (ctx, i) => _buildRow(rows[i], primary),
                    ),
        ),
      ],
    );
  }

  Widget _buildRow(_Row row, Color primary) {
    final e = row.entry;
    final expanded = _expanded.contains(e.path);
    final loading = _loading.contains(e.path);
    final err = _errors[e.path];
    final highlighted = e.isDir ? widget.targetDir == e.path : widget.openFile == e.path;
    final hidden = e.name.startsWith('.');

    final row0 = InkWell(
      onTap: () => e.isDir ? _toggleDir(e.path) : widget.onFileTap(e.path),
      child: Container(
        height: 34,
        color: highlighted ? primary.withValues(alpha: 0.12) : null,
        padding: EdgeInsets.only(left: 4.0 + row.depth * 14.0, right: 8),
        child: Row(children: [
          SizedBox(
            width: 20,
            child: e.isDir
                ? (loading
                    ? const Padding(
                        padding: EdgeInsets.all(4),
                        child: CircularProgressIndicator(strokeWidth: 1.5),
                      )
                    : Icon(expanded ? Icons.expand_more : Icons.chevron_right, size: 18))
                : null,
          ),
          Icon(
            e.isDir
                ? (expanded ? Icons.folder_open : Icons.folder)
                : _fileIcon(e.name),
            size: 17,
            color: e.isDir ? Colors.blue : Colors.grey,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              e.name,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontStyle: e.isLink ? FontStyle.italic : null,
                color: hidden ? Colors.grey : null,
                fontWeight: highlighted ? FontWeight.w600 : null,
              ),
            ),
          ),
          if (!e.isDir)
            Text(_fmtSize(e.size), style: const TextStyle(fontSize: 10, color: Colors.grey)),
        ]),
      ),
    );
    if (err == null || !expanded) return row0;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      row0,
      Padding(
        padding: EdgeInsets.only(left: 38.0 + row.depth * 14.0, bottom: 4),
        child: Text(err, style: const TextStyle(color: Colors.red, fontSize: 11)),
      ),
    ]);
  }

  static IconData _fileIcon(String name) {
    final n = name.toLowerCase();
    if (RegExp(r'\.(png|jpe?g|gif|webp|bmp|svg)$').hasMatch(n)) return Icons.image_outlined;
    if (RegExp(r'\.(zip|tar|gz|tgz|xz|bz2|7z|rar)$').hasMatch(n)) return Icons.archive_outlined;
    if (RegExp(r'\.(py|dart|js|ts|c|cc|cpp|h|go|rs|java|kt|sh|rb|lua)$').hasMatch(n)) {
      return Icons.code;
    }
    return Icons.insert_drive_file_outlined;
  }
}

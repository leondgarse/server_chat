import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import '../models/app_state.dart';
import '../utils/text_truncator.dart';
import '../utils/theme.dart';
import '../widgets/remote_path_picker.dart';
import '../widgets/remote_dir_tree.dart';
import '../widgets/connection_button.dart';
import '../widgets/theme_switch_button.dart';

class FileEditTab extends StatefulWidget {
  const FileEditTab({super.key});

  @override
  State<FileEditTab> createState() => _FileEditTabState();
}

class _FileEditTabState extends State<FileEditTab> {
  final TextEditingController _pathController = TextEditingController();
  final TextEditingController _contentController = TextEditingController();
  final FocusNode _pathFocus = FocusNode();
  bool _pathFocused = false;
  bool _isLoading = false;
  bool _isSaving = false;
  bool _isUploading = false;
  bool _isDownloading = false;
  double _uploadProgress = 0.0;
  String _lastKnownPath = '';
  int? _seenConnId;
  String? _seenServer;

  // ── Directory tree (left panel) ──
  /// Root of the tree; null until a folder is opened (or the toggle is used).
  String? _treeRoot;
  bool _treeVisible = false;
  /// Folder selected in the tree — where uploads go.
  String? _targetDir;
  /// File currently open in the editor/preview (highlighted in the tree).
  String? _openFile;
  final GlobalKey<RemoteDirTreeState> _treeKey = GlobalKey<RemoteDirTreeState>();

  /// Decoded image bytes when the loaded file is an image; null for text files.
  Uint8List? _imageBytes;
  /// Path the current _imageBytes came from (shown in the preview header).
  String _imagePath = '';

  static const _imageExtensions = {
    '.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp',
  };

  static bool _isImagePath(String path) {
    final name = path.split('/').last.toLowerCase();
    final dot = name.lastIndexOf('.');
    if (dot < 0) return false;
    return _imageExtensions.contains(name.substring(dot));
  }

  @override
  void initState() {
    super.initState();
    _contentController.addListener(() => setState(() {}));
    _pathFocus.addListener(() => setState(() => _pathFocused = _pathFocus.hasFocus));
    _pathController.addListener(() => setState(() {}));
  }

  void _setPath(String path) {
    _pathController.text = path;
  }

  @override
  void dispose() {
    _pathController.dispose();
    _pathFocus.dispose();
    _contentController.dispose();
    super.dispose();
  }

  /// Image preview: pinch/pan zoomable, with a header showing the file name
  /// and a close button that returns to the text editor.
  Widget _buildImageView() {
    final bytes = _imageBytes!;
    return Column(children: [
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        color: Theme.of(context).dividerColor.withValues(alpha: 0.15),
        child: Row(children: [
          const Icon(Icons.image_outlined, size: 16),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _imagePath.split('/').last,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(_formatBytes(bytes.length),
              style: const TextStyle(fontSize: 11, color: Colors.grey)),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            tooltip: 'Close image',
            visualDensity: VisualDensity.compact,
            onPressed: () => setState(() {
              _imageBytes = null;
              _imagePath = '';
            }),
          ),
        ]),
      ),
      Expanded(
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 8.0,
          child: Center(
            child: Image.memory(
              bytes,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const Padding(
                padding: EdgeInsets.all(24),
                child: Text('Could not decode this image',
                    style: TextStyle(color: Colors.grey)),
              ),
            ),
          ),
        ),
      ),
    ]);
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  Future<void> _loadFile() async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not connected to SSH.')));
      return;
    }

    final path = _pathController.text.trim();
    if (path.isEmpty) return;

    setState(() => _isLoading = true);

    try {
      if (_isImagePath(path)) {
        // Images must be read as raw bytes over SFTP — readFile() pipes through
        // `cat` and UTF-8 decodes, which corrupts binary data.
        final bytes = await state.sshService.readFileBytes(path);
        if (!mounted) return;
        setState(() {
          _imageBytes = bytes;
          _imagePath = path;
          _openFile = state.sshService.resolvePath(path);
          _contentController.text = '';
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Loaded image $path (${_formatBytes(bytes.length)})')));
        return;
      }
      final content = await state.sshService.readFile(path);
      if (!mounted) return;
      setState(() {
        _imageBytes = null;
        _imagePath = '';
        _openFile = state.sshService.resolvePath(path);
      });
      _contentController.text = content;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Loaded $path')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error loading file: $e')));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  static String _parentOf(String path) {
    final i = path.lastIndexOf('/');
    if (i < 0) return '';
    return i == 0 ? '/' : path.substring(0, i);
  }

  /// Open whatever the path field (or [p]) points at: a folder opens in the
  /// tree, a file opens in the editor.
  Future<void> _openPath([String? p]) async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not connected to SSH.')));
      return;
    }
    final raw = (p ?? _pathController.text).trim();
    if (raw.isEmpty) return;
    final resolved = state.sshService.resolvePath(raw);
    var isDir = false;
    try {
      isDir = await state.sshService.isRemoteDirectory(resolved);
    } catch (_) {}
    if (!mounted) return;
    if (isDir) {
      _openDir(resolved);
      return;
    }
    _setPath(raw);
    final parent = _parentOf(resolved);
    if (parent.isNotEmpty) state.setCurrentPath(parent);
    _treeRoot ??= parent.isNotEmpty ? parent : null;
    await _loadFile();
  }

  void _openDir(String dir) {
    final state = Provider.of<AppState>(context, listen: false);
    setState(() {
      _treeRoot = dir;
      _targetDir = dir;
      _treeVisible = true;
    });
    // Show the folder in the path field unless a file is open there.
    if (_contentController.text.isEmpty && _imageBytes == null) _setPath(dir);
    state.setCurrentPath(dir);
  }

  /// Tree → file tapped: open it and get the tree out of the way.
  void _openFromTree(String path) {
    final state = Provider.of<AppState>(context, listen: false);
    _setPath(path);
    final parent = _parentOf(path);
    if (parent.isNotEmpty) state.setCurrentPath(parent);
    setState(() => _treeVisible = false);
    _loadFile();
  }

  void _toggleTree() {
    final state = Provider.of<AppState>(context, listen: false);
    if (_treeRoot == null) {
      final base = _openFile != null ? _parentOf(_openFile!) : state.currentPath;
      _treeRoot = base.isNotEmpty ? base : state.sshService.homeDir;
      _targetDir ??= _treeRoot;
    }
    setState(() => _treeVisible = !_treeVisible);
  }

  /// Where uploads go: the folder selected in the tree, else the tree root,
  /// else the shared current directory.
  String _uploadDir(AppState state) =>
      _targetDir ?? _treeRoot ??
      (state.currentPath.isNotEmpty ? state.currentPath : state.sshService.homeDir);

  Future<void> _saveFile() async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not connected')));
      return;
    }

    final path = _pathController.text.trim();
    if (path.isEmpty) return;

    setState(() => _isSaving = true);

    try {
      await state.sshService.writeFile(path, _contentController.text);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Saved to $path')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error saving: $e')));
      }
    } finally {
      setState(() => _isSaving = false);
    }
  }

  void _syncCurrentPath(AppState state) {
    if (!state.isConnected) return;
    if (_seenConnId != null && _seenConnId != state.connectionId &&
        !state.sshService.isSameServerAs(_seenServer)) {
      // Another server: a file opened on the old one must not be saved
      // (to the same path) on this one.
      final hadFile = _contentController.text.isNotEmpty || _imageBytes != null;
      _contentController.clear();
      _imageBytes = null;
      _imagePath = '';
      _lastKnownPath = '';
      _openFile = null;
      _treeRoot = null;
      _targetDir = null;
      _treeVisible = false;
      if (hadFile) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('Closed the open file — it was from the previous server')));
          }
        });
      }
    }
    _seenConnId = state.connectionId;
    _seenServer = state.sshService.serverKey;
    if (state.currentPath == _lastKnownPath) return;
    _lastKnownPath = state.currentPath;
    // Treat an open image like an open file — don't retarget the path field
    // out from under a preview just because another tab changed directory.
    if (_contentController.text.isEmpty && _imageBytes == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _setPath(state.currentPath);
      });
    }
  }

  // ───────── Upload ─────────

  void _showUploadSheet() {
    final state = Provider.of<AppState>(context, listen: false);
    final dir = _uploadDir(state);
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Row(children: [
                const Icon(Icons.drive_folder_upload, size: 18, color: Colors.grey),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('Upload to $dir',
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                      overflow: TextOverflow.ellipsis, maxLines: 2),
                ),
              ]),
            ),
            ListTile(
              leading: const Icon(Icons.file_copy_outlined),
              title: const Text('Upload Files'),
              subtitle: const Text('Pick one or more files'),
              onTap: () { Navigator.pop(ctx); _uploadFiles(); },
            ),
            ListTile(
              leading: const Icon(Icons.folder_zip),
              title: const Text('Upload Folder'),
              onTap: () { Navigator.pop(ctx); _uploadFolder(); },
            ),
            if (_treeRoot == null || !_treeVisible)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text('Tip: open a folder and tap a sub-folder in the tree to upload there.',
                    style: TextStyle(fontSize: 11, color: Colors.grey)),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _uploadFiles() async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not connected')));
      return;
    }

    final result = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (result == null || result.files.isEmpty || !mounted) return;

    final remoteDir = _uploadDir(state);
    var files = [
      for (final f in result.files)
        if (f.path != null) (localPath: f.path!, name: f.name),
    ];
    if (files.isEmpty) return;

    // One listing instead of a stat per file.
    var existing = <String>{};
    try {
      existing = (await state.sshService.listDirEntries(remoteDir)).map((e) => e.name).toSet();
    } catch (_) {}
    if (!mounted) return;
    final clashes = files.where((f) => existing.contains(f.name)).map((f) => f.name).toList();
    if (clashes.isNotEmpty) {
      final shown = clashes.take(6).join('\n');
      final more = clashes.length > 6 ? '\n… and ${clashes.length - 6} more' : '';
      final choice = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(clashes.length == 1 ? 'File exists' : '${clashes.length} files exist'),
          content: Text('Already in $remoteDir:\n\n$shown$more'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
            if (clashes.length < files.length)
              TextButton(onPressed: () => Navigator.pop(c, 'skip'), child: const Text('Skip existing')),
            FilledButton(onPressed: () => Navigator.pop(c, 'overwrite'), child: const Text('Overwrite')),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      if (choice == 'skip') files = files.where((f) => !existing.contains(f.name)).toList();
    }

    setState(() {
      _isUploading = true;
      _uploadProgress = 0.0;
    });
    Map<String, String> failed;
    try {
      failed = await state.sshService.uploadFiles(files, remoteDir,
          onProgress: (sent, total, _) {
        if (mounted && total > 0) setState(() => _uploadProgress = sent / total);
      });
    } catch (e) {
      failed = {for (final f in files) f.name: '$e'};
    } finally {
      if (mounted) setState(() => _isUploading = false);
    }
    _treeKey.currentState?.refresh(remoteDir);
    if (!mounted) return;
    final ok = files.length - failed.length;
    final msg = failed.isEmpty
        ? (files.length == 1 ? 'Uploaded ${files.first.name} to $remoteDir' : 'Uploaded $ok files to $remoteDir')
        : 'Uploaded $ok, failed ${failed.length}: ${failed.keys.take(3).join(', ')}${failed.length > 3 ? '…' : ''}';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _uploadFolder() async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not connected')));
      return;
    }

    final dirPath = await FilePicker.platform.getDirectoryPath();
    if (dirPath == null || !mounted) return;

    final dirName = dirPath.split('/').last;
    final remoteDir = _uploadDir(state);

    setState(() {
      _isUploading = true;
      _uploadProgress = 0.0;
    });
    String? error;
    try {
      await state.sshService.uploadDirectory(dirPath, remoteDir, onProgress: (file, progress) {
        if (mounted) setState(() => _uploadProgress = progress);
      });
    } catch (e) {
      error = '$e';
    } finally {
      if (mounted) setState(() => _isUploading = false);
    }
    _treeKey.currentState?.refresh(remoteDir);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(error == null ? 'Uploaded $dirName/ to $remoteDir' : 'Upload failed: $error')));
    }
  }

  // ───────── Download ─────────

  Future<void> _showDownloadPicker() async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not connected')));
      return;
    }

    final remotePath = await showDialog<String>(
      context: context,
      builder: (c) => RemotePathPickerDialog(
        initialPath: _pathController.text.isNotEmpty ? _pathController.text : '~',
        foldersOnly: false,
        showSelectDir: true,
      ),
    );
    if (remotePath == null || !mounted) return;

    final isDir = await state.sshService.isRemoteDirectory(remotePath);
    if (!mounted) return;

    // Use the public Downloads folder.
    // On Android the public Downloads folder is /storage/emulated/0/Download.
    // getDownloadsDirectory() returns the app-private path on Android, so we
    // hardcode the well-known path when it exists.
    Directory? downloadsDir;
    const androidDownloads = '/storage/emulated/0/Download';
    if (Directory(androidDownloads).existsSync()) {
      downloadsDir = Directory(androidDownloads);
    } else {
      try {
        downloadsDir = await getDownloadsDirectory();
      } catch (_) {}
      downloadsDir ??= await getApplicationDocumentsDirectory();
    }

    final name = remotePath.split('/').last;
    final localPath = '${downloadsDir.path.endsWith('/') ? downloadsDir.path.substring(0, downloadsDir.path.length - 1) : downloadsDir.path}/$name';
    final localExists = isDir ? Directory(localPath).existsSync() : File(localPath).existsSync();

    if (localExists && mounted) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Overwrite?'),
          content: Text('"$name" already exists locally.\nOverwrite it?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Overwrite')),
          ],
        ),
      );
      if (confirm != true || !mounted) return;
    }

    setState(() => _isDownloading = true);
    try {
      if (isDir) {
        await state.sshService.downloadDirectory(remotePath, downloadsDir.path, onProgress: (file) {});
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Saved to $localPath')));
      } else {
        await state.sshService.downloadFile(remotePath, localPath, onProgress: (received, total) {});
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Saved to $localPath')));
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error: $e')));
    } finally {
      if (mounted) setState(() => _isDownloading = false);
    }
  }

  // ───────── Build ─────────

  @override
  Widget build(BuildContext context) {
    final state = Provider.of<AppState>(context);
    _syncCurrentPath(state);
    return Scaffold(
      appBar: AppBar(
        title: const Text('File Editor'),
        actions: [
          Stack(
            alignment: Alignment.center,
            children: [
              if (_isUploading)
                Container(
                  width: 24,
                  height: 24,
                  decoration: BoxDecoration(
                    color: Colors.blue.withOpacity(0.1),
                    shape: BoxShape.circle,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(2.0),
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      value: _uploadProgress,
                      color: AppTheme.primaryBlue,
                      backgroundColor: Colors.transparent,
                    ),
                  ),
                ),
              IconButton(
                icon: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 200),
                  child: _isUploading
                      ? const SizedBox(
                          key: ValueKey('uploading'),
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(
                          key: ValueKey('upload_icon'),
                          Icons.upload_file,
                        ),
                ),
                onPressed: state.isConnected ? _showUploadSheet : null,
                tooltip: _isUploading ? 'Uploading...' : 'Upload file or folder',
              ),
            ],
          ),
          _isDownloading
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
                )
              : IconButton(
                  icon: const Icon(Icons.download),
                  onPressed: state.isConnected ? _showDownloadPicker : null,
                  tooltip: 'Download file or folder',
                ),
          _isSaving
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
                )
              : IconButton(
                  icon: const Icon(Icons.save),
                  onPressed: _contentController.text.isNotEmpty ? _saveFile : null,
                  tooltip: 'Save File',
                ),
          const ThemeSwitchButton(),
          const ConnectionButton(),
        ],
      ),
      body: LayoutBuilder(builder: (context, box) => _withTree(state, box, Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  icon: Icon(_treeVisible ? Icons.menu_open : Icons.account_tree_outlined),
                  tooltip: _treeVisible ? 'Hide folder tree' : 'Show folder tree',
                  color: _treeVisible ? AppTheme.primaryBlue : null,
                  onPressed: state.isConnected ? _toggleTree : null,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final style = Theme.of(context).textTheme.bodyMedium!.copyWith(fontSize: 14);
                      // prefixIcon=48, internal content padding≈12 each side
                      const textStart = 60.0;
                      const textEnd = 12.0;
                      final availableWidth = constraints.maxWidth - textStart - textEnd;
                      final truncated = !_pathFocused
                          ? truncateLeft(_pathController.text, availableWidth, style)
                          : _pathController.text;
                      return Stack(
                        children: [
                          TextField(
                            controller: _pathController,
                            focusNode: _pathFocus,
                            textAlign: TextAlign.left,
                            textAlignVertical: TextAlignVertical.top,
                            maxLines: 1,
                            style: _pathFocused ? style : style.copyWith(color: Colors.transparent),
                            decoration: InputDecoration(
                              labelText: 'File or folder (e.g. ~/config.json)',
                              prefixIcon: IconButton(
                                icon: const Icon(Icons.folder_open),
                                onPressed: () async {
                                  // Pick a file (opens it) or "Select Folder"
                                  // (opens it in the tree — e.g. to upload there).
                                  final path = await showDialog<String>(
                                    context: context,
                                    builder: (c) => RemotePathPickerDialog(
                                      initialPath: _treeRoot ?? _pathController.text,
                                      foldersOnly: false,
                                      showSelectDir: true,
                                    ),
                                  );
                                  if (path != null) _openPath(path);
                                },
                              ),
                            ),
                          ),
                          if (!_pathFocused && _pathController.text.isNotEmpty)
                            Positioned(
                              left: textStart,
                              top: 0,
                              bottom: 0,
                              right: textEnd,
                              child: IgnorePointer(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: Text(
                                    truncated,
                                    maxLines: 1,
                                    overflow: TextOverflow.clip,
                                    style: style,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(width: 16),
                ElevatedButton.icon(
                  onPressed: _isLoading ? null : () => _openPath(),
                  icon: _isLoading
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.download_for_offline),
                  label: const Text('Open'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppTheme.borderLight),
                ),
                clipBehavior: Clip.antiAlias,
                child: _imageBytes != null
                    ? _buildImageView()
                    : TextField(
                        controller: _contentController,
                        maxLines: null,
                        expands: true,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                        decoration: const InputDecoration(
                          hintText: 'File content will appear here…',
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          fillColor: Colors.transparent,
                          contentPadding: EdgeInsets.all(16),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ))),
    );
  }

  /// Wide (≥700px): tree beside the editor. Narrow: tree slides over the
  /// left of the editor with a scrim; tapping the scrim hides it. The tree
  /// stays mounted while hidden so expanded folders are kept.
  Widget _withTree(AppState state, BoxConstraints box, Widget main) {
    final root = _treeRoot;
    if (root == null || !state.isConnected) return main;
    final wide = box.maxWidth >= 700;
    final treeW = wide ? 300.0 : (box.maxWidth * 0.82).clamp(220.0, 340.0);
    final tree = Offstage(
      offstage: !_treeVisible,
      child: Material(
        elevation: wide ? 0 : 8,
        color: Theme.of(context).scaffoldBackgroundColor,
        child: SizedBox(
          width: treeW,
          child: RemoteDirTree(
            key: _treeKey,
            ssh: state.sshService,
            rootPath: root,
            targetDir: _targetDir,
            openFile: _openFile,
            onFileTap: _openFromTree,
            onDirSelected: (d) => setState(() => _targetDir = d),
            onRootChanged: (d) {
              setState(() {
                _treeRoot = d;
                _targetDir = d;
              });
              if (_contentController.text.isEmpty && _imageBytes == null) _setPath(d);
              state.setCurrentPath(d);
            },
            onClose: () => setState(() => _treeVisible = false),
          ),
        ),
      ),
    );
    if (wide) {
      return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        tree,
        if (_treeVisible) const VerticalDivider(width: 1),
        Expanded(child: main),
      ]);
    }
    return Stack(children: [
      main,
      if (_treeVisible)
        Positioned.fill(
          child: GestureDetector(
            onTap: () => setState(() => _treeVisible = false),
            child: Container(color: Colors.black.withValues(alpha: 0.25)),
          ),
        ),
      Positioned(left: 0, top: 0, bottom: 0, child: tree),
    ]);
  }
}

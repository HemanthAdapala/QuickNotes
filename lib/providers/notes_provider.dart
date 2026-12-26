import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/android_reminder_scheduler.dart';
import '../services/backup/backup_operation_lock.dart';
import '../services/note_notification_id_store.dart';
import '../services/note_reminder_reconciler.dart';
import '../services/widget_data_adapter.dart';
import '../models/note.dart';
import '../models/folder.dart';
import '../models/note_summary.dart';
import '../services/session_manager.dart';
import '../services/storage_service.dart';
import '../services/vault_service.dart';
import '../repositories/notes_repository.dart';
import '../repositories/folders_repository.dart';

enum SortOption { newest, oldest, alphabetical }

enum NotesViewType { feed, archive, favorites, trash }

class NotesProvider with ChangeNotifier {
  List<Note> _notes = [];
  List<Note> _trashNotes = [];
  List<Folder> _folders = [];
  bool _isLoading = false;
  bool _isDisposed = false;

  int _currentPage = 0;
  bool _hasMoreNotes = true;
  bool _isPageLoading = false;
  final Map<int, List<NoteSummary>> _pageCache = {};
  List<NoteSummary> _notesSummary = [];

  bool get hasMoreNotes => _hasMoreNotes;
  bool get isPageLoading => _isPageLoading;
  List<NoteSummary> get notesSummary => _notesSummary;

  /// Cancels all OS-scheduled note reminders belonging to the currently active
  /// user using persistent mappings and pending payloads before clearing state
  /// during an account switch or sign-out.
  Future<void> cancelAllScheduledReminders() async {
    final userId = SessionManager().activeUserId ?? '';
    if (userId.isEmpty) return;
    await _noteReconciler.cancelAllForUser(userId);
  }

  /// Reconciles active user's OS note reminders against SQLite.
  Future<bool> reconcileReminders() {
    return _noteReconciler.reconcileForActiveUser();
  }

  /// Clears all user-scoped in-memory notes, folders, caches, filters,
  /// search debouncers, vault unlock state, and native widget snapshots.
  Future<void> clearLocalState() async {
    _searchDebouncer?.cancel();
    _searchDebouncer = null;
    _notes.clear();
    _trashNotes.clear();
    _folders.clear();
    _pageCache.clear();
    _notesSummary.clear();
    _currentPage = 0;
    _hasMoreNotes = true;
    _isPageLoading = false;
    _isLoading = false;
    _selectedFolderId = null;
    _searchQuery = "";
    _currentSort = SortOption.newest;
    _currentView = NotesViewType.feed;
    _selectedCategory = "All";
    _selectedTag = "";
    _isVaultUnlocked = false;
    _isZenModeEnabled = false;
    _selectedBgIndex = 0;
    await WidgetDataAdapter.instance
        .clearSnapshot()
        .timeout(const Duration(milliseconds: 500), onTimeout: () => false);
    notifyListeners();
  }

  VaultException? _lastVaultError;
  VaultException? get lastVaultError => _lastVaultError;

  String _searchQuery = "";
  Timer? _searchDebouncer;
  SortOption _currentSort = SortOption.newest;
  NotesViewType _currentView = NotesViewType.feed;
  String _selectedCategory = "All";
  String _selectedTag = ""; // Tag filter
  String? _selectedFolderId; // Selected folder filter

  // Vault state
  bool _isVaultUnlocked = false;

  // Theme and Zen settings state
  bool _isDarkMode = false;
  bool _isZenModeEnabled = false;
  int _selectedBgIndex = 0;

  // Predefined default categories
  static const List<String> categories = [
    'Personal',
    'Work',
    'Ideas',
    'Study',
    'Uncategorized'
  ];

  // Getters
  bool get isLoading => _isLoading;
  String get searchQuery => _searchQuery;
  SortOption get currentSort => _currentSort;
  NotesViewType get currentView => _currentView;
  String get selectedCategory => _selectedCategory;
  String get selectedTag => _selectedTag;
  String? get selectedFolderId => _selectedFolderId;
  bool get isVaultUnlocked => _isVaultUnlocked;
  bool get isDarkMode => _isDarkMode;
  bool get isZenModeEnabled => _isZenModeEnabled;
  int get selectedBgIndex => _selectedBgIndex;
  List<Folder> get folders => _folders;
  List<Note> get trashNotes => List.unmodifiable(_trashNotes);
  List<Note> get allActiveNotes => _notes.where((n) => !n.isDeleted).toList();

  void setNotesForTesting(List<Note> testNotes) {
    _notes = testNotes.where((n) => !n.isDeleted).toList();
    _trashNotes = testNotes.where((n) => n.isDeleted).toList();
    notifyListeners();
  }

  // Filter notes in-memory dynamically based on view type, folder, category, and active tags
  List<Note> get notes {
    // 1. Filter by View Type
    List<Note> list = [];
    if (_currentView == NotesViewType.feed) {
      list = _notes.where((n) => !n.isArchived && !n.isDeleted).toList();
    } else if (_currentView == NotesViewType.archive) {
      list = _notes.where((n) => n.isArchived && !n.isDeleted).toList();
    } else if (_currentView == NotesViewType.favorites) {
      list = _notes
          .where((n) => n.isFavorite && !n.isArchived && !n.isDeleted)
          .toList();
    } else if (_currentView == NotesViewType.trash) {
      list = _trashNotes;
    }

    // 2. Filter by Folder
    if (_selectedFolderId != null) {
      list = list.where((n) => n.folderId == _selectedFolderId).toList();
    } else if (_currentView == NotesViewType.feed &&
        _selectedCategory != "All") {
      // 3. Filter by Category (only if no specific folder is selected to prevent conflicts)
      list = list.where((n) => n.category == _selectedCategory).toList();
    }

    // 4. Filter by Tag
    if (_currentView == NotesViewType.feed && _selectedTag.isNotEmpty) {
      list = list.where((n) => n.tags.contains(_selectedTag)).toList();
    }

    // 5. Sort list (preserving pin logic)
    final pinned = list.where((n) => n.isPinned).toList();
    final unpinned = list.where((n) => !n.isPinned).toList();

    void sortList(List<Note> listToSort) {
      switch (_currentSort) {
        case SortOption.newest:
          listToSort.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
          break;
        case SortOption.oldest:
          listToSort.sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
          break;
        case SortOption.alphabetical:
          listToSort.sort(
              (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
          break;
      }
    }

    sortList(pinned);
    sortList(unpinned);

    return [...pinned, ...unpinned];
  }

  // Retrieve list of all unique tags across all notes
  List<String> get allTags {
    final Set<String> uniqueTags = {};
    for (var note in _notes) {
      uniqueTags.addAll(note.tags);
    }
    return uniqueTags.toList();
  }

  final _uuid = const Uuid();
  final NotesRepository _notesRepository;
  final FoldersRepository _foldersRepository;
  final AndroidReminderScheduler _scheduler;
  final NoteNotificationIdStore _noteIdStore;
  final NoteReminderReconciler _noteReconciler;
  final BackupOperationLock _backupLock;
  String? _lastError;

  String? get lastError => _lastError;
  void clearError() {
    _lastError = null;
    notifyListeners();
  }

  NotesProvider({
    NotesRepository? notesRepository,
    FoldersRepository? foldersRepository,
    AndroidReminderScheduler? scheduler,
    NoteNotificationIdStore? noteIdStore,
    NoteReminderReconciler? noteReconciler,
    BackupOperationLock? backupLock,
  })  : _notesRepository = notesRepository ?? SqliteNotesRepository(),
        _foldersRepository = foldersRepository ?? SqliteFoldersRepository(),
        _scheduler = scheduler ?? AndroidReminderScheduler(),
        _noteIdStore = noteIdStore ?? NoteNotificationIdStore(),
        _backupLock = backupLock ?? BackupOperationLock(),
        _noteReconciler = noteReconciler ??
            NoteReminderReconciler(
              notesRepository: notesRepository,
              scheduler: scheduler,
              noteIdStore: noteIdStore,
              backupLock: backupLock,
            ) {
    _isDarkMode = false;
    _initAndLoadData();
  }

  Future<T> _runWithBackupLock<T>({
    required Future<T> Function() action,
    required T Function() onLocked,
  }) async {
    if (_backupLock.isInRestoreCompletionCallback) {
      _lastError = null;
      return await action();
    }
    final userId = SessionManager().activeUserId ?? 'unknown_user';
    final inTest = () {
      try {
        return Platform.environment.containsKey('FLUTTER_TEST');
      } catch (_) {
        return false;
      }
    }();
    final acquired = await _backupLock.acquire(
      operation: BackupOperationLock.noteMutationOperation,
      userId: userId,
      allowInMemoryFallbackInTest: inTest,
    );
    if (!acquired) {
      _lastError =
          'Another backup or restore operation is currently in progress. Please wait.';
      notifyListeners();
      return onLocked();
    }
    _lastError = null;
    try {
      return await action();
    } finally {
      await _backupLock.release();
    }
  }

  Future<void> _initAndLoadData() async {
    await SessionManager().init();
    await loadFolders();
    await loadNotes();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _searchDebouncer?.cancel();
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (_isDisposed) return;
    super.notifyListeners();
  }

  void toggleTheme() {
    _isDarkMode = !_isDarkMode;
    notifyListeners();
  }

  void setDarkMode(bool value) {
    _isDarkMode = value;
    notifyListeners();
  }

  void setZenMode(bool value) {
    _isZenModeEnabled = value;
    notifyListeners();
  }

  void setSelectedBgIndex(int index) {
    _selectedBgIndex = index;
    notifyListeners();
  }

  // --- Vault Master operations ---
  Future<bool> unlockVault(String pin) async {
    try {
      final success = await VaultService.instance.verifyPin(pin);
      _lastVaultError = null;
      if (success) {
        _isVaultUnlocked = true;
        await loadNotes();
      }
      return success;
    } on VaultException catch (e) {
      _lastVaultError = e;
      _isVaultUnlocked = false;
      notifyListeners();
      return false;
    }
  }

  Future<bool> unlockVaultBiometrically() async {
    final success = await VaultService.instance.authenticateBiometrically();
    if (success) {
      _isVaultUnlocked = true;
      await loadNotes();
    }
    return success;
  }

  void lockVault() {
    _isVaultUnlocked = false;
    loadNotes();
  }

  // Static list of premium color options (represented as indices 0-7)
  static const List<String> colorNames = [
    'Default',
    'Coral',
    'Peach',
    'Lemon',
    'Sage',
    'Sky',
    'Lavender',
    'Blush'
  ];

  // Resolve color index to light mode background color (Playful Pop pastels)
  static Color getLightColor(int index, BuildContext context) {
    switch (index) {
      case 1:
        return const Color(0xFFFFAAA6); // Coral
      case 2:
        return const Color(0xFFFFDAB6); // Peach
      case 3:
        return const Color(0xFFFFF3A6); // Lemon
      case 4:
        return const Color(0xFFD4ECDD); // Sage
      case 5:
        return const Color(0xFFA8DADC); // Sky
      case 6:
        return const Color(0xFFD6C8FF); // Lavender
      case 7:
        return const Color(0xFFFFC6FF); // Blush
      case 0:
      default:
        return Theme.of(context).cardColor;
    }
  }

  // Resolve color index to dark mode background color (High-contrast saturated dark pastels)
  static Color getDarkColor(int index, BuildContext context) {
    switch (index) {
      case 1:
        return const Color(0xFF8C3232); // Coral
      case 2:
        return const Color(0xFF965228); // Peach
      case 3:
        return const Color(0xFF7D7D28); // Lemon
      case 4:
        return const Color(0xFF23443B); // Sage
      case 5:
        return const Color(0xFF162E4A); // Sky
      case 6:
        return const Color(0xFF4C2791); // Lavender
      case 7:
        return const Color(0xFF6A073D); // Blush
      case 0:
      default:
        return Theme.of(context).cardColor;
    }
  }

  // Fetch colors dynamically based on dark/light theme
  static Color getNoteColor(int index, BuildContext context) {
    final brightness = Theme.of(context).brightness;
    if (brightness == Brightness.dark) {
      return getDarkColor(index, context);
    }
    return getLightColor(index, context);
  }

  // Fetch appropriate text color for the note contents
  static Color getNoteTextColor(int index, BuildContext context) {
    final brightness = Theme.of(context).brightness;
    if (index == 0) {
      return Theme.of(context).textTheme.bodyMedium?.color ?? Color(0xFF333333);
    }
    if (brightness == Brightness.dark) {
      return Colors.white70;
    }
    return Colors.black87;
  }

  // Fetch appropriate title color for the note contents
  static Color getNoteTitleColor(int index, BuildContext context) {
    final brightness = Theme.of(context).brightness;
    if (index == 0) {
      return Theme.of(context).textTheme.titleMedium?.color ??
          Color(0xFF333333);
    }
    if (brightness == Brightness.dark) {
      return Colors.white;
    }
    return Colors.black87;
  }

  // Fetch category badge tag color
  static Color getCategoryTagColor(int noteColorIndex, BuildContext context) {
    final brightness = Theme.of(context).brightness;
    if (noteColorIndex == 0) {
      return Theme.of(context).colorScheme.primaryContainer.withAlpha(80);
    }
    if (brightness == Brightness.dark) {
      return Colors.white.withAlpha(25);
    }
    return Color(0xFF333333).withAlpha(15);
  }

  // Cache folder mappings for folder names
  Map<String, String> get _folderNameMap {
    final map = <String, String>{};
    for (final f in _folders) {
      map[f.id] = f.name;
    }
    return map;
  }

  // Clear cache and reset pagination
  void clearPageCache() {
    _pageCache.clear();
    _currentPage = 0;
    _hasMoreNotes = true;
    _notesSummary = [];
  }

  // Load next page
  Future<void> loadNextPage() async {
    if (_isPageLoading || !_hasMoreNotes) return;
    _currentPage++;
    await loadNotesPage();
  }

  Future<void> loadNotesPage({bool refresh = false}) async {
    if (refresh) {
      clearPageCache();
    }

    _isPageLoading = true;
    notifyListeners();

    try {
      if (_pageCache.containsKey(_currentPage)) {
        final cached = _pageCache[_currentPage]!;
        _notesSummary.addAll(cached);
        _hasMoreNotes = cached.length == 20; // kPageSize
      } else {
        final folderMap = _folderNameMap;
        const limit = 20;
        final offset = _currentPage * limit;

        final isDeleted = _currentView == NotesViewType.trash;
        final isArchived = _currentView == NotesViewType.archive;
        final isFavorite = _currentView == NotesViewType.favorites;

        final maps = await _notesRepository.queryNotesSummaryPaged(
          folderId: _selectedFolderId,
          category: (_selectedFolderId == null &&
                  _selectedCategory != "All" &&
                  _currentView == NotesViewType.feed)
              ? _selectedCategory
              : null,
          isFavorite: isFavorite ? true : null,
          isArchived: isArchived
              ? true
              : (_currentView == NotesViewType.feed ? false : null),
          isDeleted: isDeleted,
          limit: limit,
          offset: offset,
        );

        final List<NoteSummary> summaries = [];
        for (final map in maps) {
          final isLocked = (map['isLocked'] as int? ?? 0) == 1;
          Map<String, dynamic> processedMap = Map.from(map);
          if (isLocked) {
            if (_isVaultUnlocked) {
              try {
                final titleDec = await VaultService.instance
                    .decryptText(map['title'] as String);
                final contentDec = await VaultService.instance
                    .decryptText(map['content'] as String? ?? '');
                processedMap['title'] = titleDec;
                processedMap['content'] = contentDec;
              } on VaultException catch (e) {
                _lastVaultError = e;
                processedMap['title'] = "🔐 Locked Note";
                processedMap['content'] = "[Unlocked with authentication]";
              }
            } else {
              processedMap['title'] = "🔐 Locked Note";
              processedMap['content'] = "[Unlocked with authentication]";
            }
          }
          final fId = map['folderId'] as String?;
          final fName = fId != null ? folderMap[fId] : null;
          final cat = map['category'] as String? ?? 'Uncategorized';
          final catColor = _getCategoryColorValue(cat);
          summaries.add(NoteSummary.fromMap(processedMap,
              folderName: fName, categoryColor: catColor));
        }

        _pageCache[_currentPage] = summaries;
        _notesSummary.addAll(summaries);
        _hasMoreNotes = summaries.length == limit;
      }
    } catch (e) {
      debugPrint("Error loading notes page: $e");
    } finally {
      _isPageLoading = false;
      notifyListeners();
    }
  }

  int? _getCategoryColorValue(String category) {
    switch (category.toLowerCase()) {
      case 'personal':
        return const Color(0xFF78C291).value;
      case 'work':
        return const Color(0xFF4A90E2).value;
      case 'study':
        return const Color(0xFFA388E8).value;
      case 'ideas':
        return const Color(0xFFF5D44A).value;
      case 'important':
        return const Color(0xFFE57373).value;
      case 'unimportant':
        return const Color(0xFFFF7043).value;
      case 'uncategorized':
      default:
        return null;
    }
  }

  Future<Note?> getNoteById(String id) async {
    try {
      final note = await _notesRepository.getNoteById(id);
      if (note == null) return null;
      if (note.isLocked) {
        if (_isVaultUnlocked) {
          try {
            final titleDec =
                await VaultService.instance.decryptText(note.title);
            final contentDec =
                await VaultService.instance.decryptText(note.content);
            return note.copyWith(title: titleDec, content: contentDec);
          } on VaultException catch (e) {
            _lastVaultError = e;
            return note.copyWith(
                title: "🔐 Locked Note",
                content: "[Unlocked with authentication]");
          }
        } else {
          return note.copyWith(
              title: "🔐 Locked Note",
              content: "[Unlocked with authentication]");
        }
      }
      return note;
    } catch (e) {
      debugPrint("Error getting note by id: $e");
      return null;
    }
  }

  // Load notes from Database
  Future<void> loadNotes() {
    return _runWithBackupLock(
      action: _loadNotesUnlocked,
      onLocked: () {},
    );
  }

  Future<void> _loadNotesUnlocked() async {
    final sessionManager = SessionManager();
    if (sessionManager.activeUserId == null ||
        sessionManager.activeUserId!.isEmpty) {
      await sessionManager.init();
    }
    if (sessionManager.activeUserId == null ||
        sessionManager.activeUserId!.isEmpty) {
      debugPrint("loadNotes skipped: No active canonical user session exists.");
      _isLoading = false;
      notifyListeners();
      return;
    }

    _isLoading = true;
    notifyListeners();

    try {
      // Run habits completion resets
      await _checkAndResetHabits();

      // Refresh paginated summaries
      await loadNotesPage(refresh: true);

      List<Note> rawNotes = [];
      List<Note> rawTrashNotes = [];
      if (_searchQuery.trim().isEmpty) {
        rawNotes = await _notesRepository.getNotes();
        rawTrashNotes = await _notesRepository.getTrashNotes();
      } else {
        if (_isVaultUnlocked) {
          rawNotes = await _notesRepository.getNotes();
          rawTrashNotes = await _notesRepository.getTrashNotes();
        } else {
          rawNotes = await _notesRepository.searchNotes(_searchQuery);
          rawTrashNotes = await _notesRepository.getTrashNotes();
        }
      }

      // Decrypt notes in memory concurrently if vault is unlocked, else scrub sensitive text
      Future<List<Note>> decryptNotes(List<Note> inputList) async {
        final List<Future<Note>> futures = inputList.map((note) async {
          if (note.isLocked) {
            if (_isVaultUnlocked) {
              try {
                final titleDec =
                    await VaultService.instance.decryptText(note.title);
                final contentDec =
                    await VaultService.instance.decryptText(note.content);
                return note.copyWith(title: titleDec, content: contentDec);
              } on VaultException catch (e) {
                _lastVaultError = e;
                return note.copyWith(
                    title: "🔐 Locked Note",
                    content: "[Unlocked with authentication]");
              }
            } else {
              return note.copyWith(
                  title: "🔐 Locked Note",
                  content: "[Unlocked with authentication]");
            }
          } else {
            return note;
          }
        }).toList();
        return await Future.wait(futures);
      }

      _notes = await decryptNotes(rawNotes);
      _trashNotes = await decryptNotes(rawTrashNotes);

      // Apply in-memory search filter if search was conducted while vault is unlocked
      if (_searchQuery.trim().isNotEmpty && _isVaultUnlocked) {
        final query = _searchQuery.toLowerCase();
        _notes = _notes.where((n) {
          final titleMatch = n.title.toLowerCase().contains(query);
          final contentMatch = n.content.toLowerCase().contains(query);
          final tagMatch = n.tags.any((t) => t.toLowerCase().contains(query));
          return titleMatch || contentMatch || tagMatch;
        }).toList();
      }

      // Send pinned note stats to HomeWidget
      await _updateWidgetData();
    } catch (e) {
      debugPrint("Error loading notes: $e");
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  // Add a new note
  Future<void> addNote({
    required String title,
    required String content,
    required int colorIndex,
    String category = 'Uncategorized',
    String noteType = 'text',
    required List<String> tags,
    required List<Map<String, dynamic>> attachments,
    bool isPinned = false,
    bool isFavorite = false,
    bool isArchived = false,
    bool isLocked = false,
    DateTime? reminderTime,
    String? folderId,
    bool isHabit = false,
    String habitRecurrence = 'none',
    String paperGuideType = 'lines_extra_tight',
    bool paperGuideVisible = false,
    double paperGuideHeight = 1.05,
    double paperGuideOpacity = 0.15,
    int paperGuideColor = 0,
  }) async {
    String finalTitle = title;
    String finalContent = content;

    if (isLocked) {
      try {
        finalTitle = await VaultService.instance.encryptText(title);
        finalContent = await VaultService.instance.encryptText(content);
      } on VaultException catch (e) {
        _lastVaultError = e;
        notifyListeners();
        return;
      }
    }

    final newNote = Note(
      id: _uuid.v4(),
      title: finalTitle,
      content: finalContent,
      isPinned: isPinned,
      isFavorite: isFavorite,
      isArchived: isArchived,
      category: category,
      noteType: noteType,
      tags: tags,
      attachments: attachments,
      isLocked: isLocked,
      reminderTime: reminderTime,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
      colorValue: colorIndex,
      folderId: folderId,
      isHabit: isHabit,
      habitRecurrence: habitRecurrence,
      habitStreak: 0,
      paperGuideType: paperGuideType,
      paperGuideVisible: paperGuideVisible,
      paperGuideHeight: paperGuideHeight,
      paperGuideOpacity: paperGuideOpacity,
      paperGuideColor: paperGuideColor,
    );

    return _runWithBackupLock(
      action: () async {
        try {
          await _notesRepository.insertNote(newNote);
          if (reminderTime != null) {
            await _scheduleReminder(newNote);
          }
          await _loadNotesUnlocked();
        } catch (e) {
          debugPrint("Error adding note: $e");
        }
      },
      onLocked: () {},
    );
  }

  // Import a note directly into the database
  Future<void> importNote(Note note) {
    return _runWithBackupLock(
      action: () async {
        try {
          await _notesRepository.insertNote(note);
          if (note.reminderTime != null && !note.isDeleted) {
            await _scheduleReminder(note);
          }
          await _loadNotesUnlocked();
        } catch (e) {
          debugPrint("Error importing note: $e");
        }
      },
      onLocked: () {},
    );
  }

  // Restore a deleted note (Undo action)
  Future<void> restoreNote(Note note) async {
    try {
      await _notesRepository.insertNote(note);
      if (note.reminderTime != null) {
        await _scheduleReminder(note);
      }
      await loadNotes();
    } catch (e) {
      debugPrint("Error restoring note: $e");
    }
  }

  /// Seeds a comprehensive 10,000+ character test note with all features (H1-H3, checklists, images, quotes, paragraphs, dividers) for QA testing.
  Future<Note> seedLongTestNote() async {
    final StringBuffer buffer = StringBuffer();

    buffer.writeln(
        "# 🚀 QuickNotes Ultimate QA Performance Test Note (10,000+ Chars)");
    buffer.writeln();
    buffer.writeln(
        "> \"Performance is not an afterthought; it is a fundamental property of high-quality software engineering.\" — QuickNotes Engineering Principles");
    buffer.writeln();
    buffer.writeln("---");
    buffer.writeln();
    buffer.writeln("## 1. Feature Matrix & Content Hierarchy");
    buffer.writeln();
    buffer.writeln(
        "This test document is specifically generated to benchmark SingleDocumentDragOverlay gesture recognition, selection handle dragging, optical magnifier tracking, and viewport canvas painting on high-volume notes.");
    buffer.writeln();
    buffer.writeln("### Key Metrics & Targets");
    buffer.writeln(
        "* Target Frame Time: **< 16.6ms** (60fps) / **< 8.3ms** (120fps)");
    buffer.writeln("* Character Offset Resolution: **< 2ms** per frame");
    buffer.writeln(
        "* Viewport Paint Execution: **< 3ms** (0 offscreen getBoxes calls)");
    buffer.writeln("* 'Select All' Execution: **< 30ms**");
    buffer.writeln();
    buffer.writeln("---");
    buffer.writeln();
    buffer.writeln("## 2. Interactive QA Task Checklists");
    buffer.writeln();
    buffer.writeln(
        "- [x] Verify word boundary expansion on long-press (Phase 1)");
    buffer.writeln(
        "- [x] Verify 60fps handle drag responsiveness across 500+ text lines (Phase 2)");
    buffer.writeln(
        "- [ ] Verify optical magnifier focal point tracking without main thread stutter (Phase 3)");
    buffer.writeln(
        "- [ ] Verify spatial segment lookup offset resolution O(log N) (Phase 4)");
    buffer.writeln(
        "- [ ] Verify visible viewport paint clipping optimization (Phase 5)");
    buffer.writeln(
        "- [ ] Verify dual focus gating and soft keyboard suppression (Phase 6)");
    buffer.writeln(
        "- [ ] Verify auto-scroll velocity scaling near top/bottom screen boundaries (Phase 7)");
    buffer.writeln(
        "- [ ] Benchmark 'Select All' operation across 10,000+ characters (Phase 8)");
    buffer.writeln(
        "- [ ] Test continuous selection drag spanning across inline image widgets (Phase 9)");
    buffer.writeln(
        "- [ ] Confirm instant selection clear on tap outside bounds (Phase 10)");
    buffer.writeln();
    buffer.writeln("---");
    buffer.writeln();
    buffer.writeln("## 3. Inline Image Attachments & Spanning Test");
    buffer.writeln();
    buffer.writeln(
        "Below is a sample inline image segment used to verify selection drag handle spanning across mixed text and media blocks:");
    buffer.writeln();
    buffer.writeln(
        "![QuickNotes Architecture Diagram](https://picsum.photos/800/400)");
    buffer.writeln();
    buffer.writeln("---");
    buffer.writeln();
    buffer.writeln("## 4. Deep Architecture Technical Specifications");
    buffer.writeln();

    final List<String> technicalParagraphs = [
      "The SingleDocumentDragOverlay architecture provides a decoupled, high-performance gesture recognition overlay that sits directly on top of the document editor stack. By isolating touch event handling from the inner RenderEditable subtree, touch events can be processed without forcing global widget rebuilds on every touch movement.",
      "Gesture disambiguation is managed by _LongPressDragGestureRecognizer, which intercepts PointerDownEvents and evaluates touch displacement over a strict 200ms window. If pointer movement exceeds 12.0 logical pixels before timer expiration, the recognizer yields gesture ownership immediately to the underlying Scrollable, allowing fluid 60fps and 120fps scrolling.",
      "Character offset resolution is performed via _getGlobalOffsetFromPosition. On high-volume documents containing 100+ paragraphs and over 500 lines of rendered text, traversing every RenderEditable sequentially introduces linear O(N) performance overhead. To maintain a 16.6ms frame budget, spatial Y-coordinate clipping filters out off-screen RenderBox instances before performing hit testing.",
      "Custom selection highlight painting is driven by _SDESelectionHighlightPainter, which paints rounded rectangular highlights over selected text blocks using semi-transparent primary blue (Color(0x503B82F6)). To prevent frame drops during rapid drag operations, the painter clips its canvas operations strictly to the visible viewport bounds.",
      "The optical magnifier overlay utilizes Flutter's RawMagnifier widget, positioned 85 logical pixels above the active touch target. During handle dragging, local touch coordinates are transformed through the overlay key's RenderBox matrix to ensure smooth follower animation without visual tearing.",
      "Focus gating is governed by _setFocusGated, which dynamically toggles focus node request permissions. When initiating a long-press selection in unfocused mode (Mode 2), focus gating suppresses soft keyboard invocation, preventing IME attach/detach thrashing and layout shifts.",
      "Edge auto-scrolling triggers when selection drag handles enter the top 140px or bottom 150px viewport margin. An auto-scroll periodic timer operates at 16ms intervals, updating the scroll controller position with quadratic velocity scaling based on proximity to the screen boundary.",
      "The RichTextEditingController serves as the single source of truth for inline text formatting, headings, bullet points, checklists, and dividers. Internal selection state mutations emit controller notifications that immediately sync with the drag overlay painter.",
      "Memory leak prevention is guaranteed by explicit timer disposal in State.dispose. Both _pressTimer in the gesture recognizer and _autoScrollTimer in the overlay state are cancelled upon widget unmounting, eliminating dangling callbacks.",
      "Real device verification requires testing on flagship physical hardware (such as Samsung Galaxy S23 Ultra / SM S918B) with DevTools Performance Overlay active to verify zero raster thread frame spikes during continuous 10-second handle drags."
    ];

    int sectionCounter = 5;
    for (int i = 0; i < 3; i++) {
      buffer.writeln(
          "## $sectionCounter. Extended Technical Analysis (Iteration ${i + 1})");
      buffer.writeln();
      for (final p in technicalParagraphs) {
        buffer.writeln(p);
        buffer.writeln();
      }
      sectionCounter++;
    }

    buffer.writeln("---");
    buffer.writeln();
    buffer.writeln("## End of Test Document");
    buffer.writeln("Total Character Count: \${buffer.length} characters.");

    final note = Note(
      id: _uuid.v4(),
      title: "🚀 Long Note QA Seed (10,000+ Chars)",
      content: buffer.toString(),
      isPinned: true,
      isFavorite: true,
      category: "Work",
      tags: ["QA-Sprint", "LongNote", "Performance", "TestSeed"],
      attachments: [
        {
          "type": "image",
          "url": "https://picsum.photos/800/400",
          "caption": "QuickNotes Architecture Diagram"
        }
      ],
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
      colorValue: 1,
    );

    await _notesRepository.insertNote(note);
    await loadNotes();
    return note;
  }

  // Update an existing note
  Future<void> updateNote(Note updatedNote) async {
    String finalTitle = updatedNote.title;
    String finalContent = updatedNote.content;

    if (updatedNote.isLocked) {
      try {
        finalTitle = await VaultService.instance.encryptText(updatedNote.title);
        finalContent =
            await VaultService.instance.encryptText(updatedNote.content);
      } on VaultException catch (e) {
        _lastVaultError = e;
        notifyListeners();
        return;
      }
    }

    final noteToSave = updatedNote.copyWith(
      title: finalTitle,
      content: finalContent,
      previewText: updatedNote.isLocked ? '' : null,
      updatedAt: DateTime.now(),
    );

    return _runWithBackupLock(
      action: () async {
        try {
          await _notesRepository.updateNote(noteToSave);

          // Update reminder notification
          await _cancelReminder(updatedNote.id);
          if (noteToSave.reminderTime != null) {
            await _scheduleReminder(noteToSave);
          }

          await _loadNotesUnlocked();
        } catch (e) {
          debugPrint("Error updating note: $e");
        }
      },
      onLocked: () {},
    );
  }

  // Soft delete a note (Move to Trash)
  Future<void> trashNote(String id) {
    return _runWithBackupLock(
      action: () async {
        try {
          await _notesRepository.trashNote(id);
          await _cancelReminder(id);
          await _loadNotesUnlocked();
        } catch (e) {
          debugPrint("Error trashing note: $e");
        }
      },
      onLocked: () {},
    );
  }

  // Restore a note from Trash
  Future<void> restoreFromTrash(String id) {
    return _runWithBackupLock(
      action: () async {
        try {
          await _notesRepository.restoreNote(id);
          final rawNote = await getNoteById(id);
          if (rawNote != null && rawNote.reminderTime != null) {
            await _scheduleReminder(rawNote);
          }
          await _loadNotesUnlocked();
        } catch (e) {
          debugPrint("Error restoring note from trash: $e");
        }
      },
      onLocked: () {},
    );
  }

  // Restore note alias for trash screen compatibility
  Future<void> restoreNoteFromTrash(String id) async {
    await restoreFromTrash(id);
  }

  // Permanently delete a note (Hard delete)
  Future<void> deleteNote(String id) {
    return _runWithBackupLock(
      action: () async {
        try {
          List<String> candidateAudioPaths = const [];
          try {
            final target = await _notesRepository.getNoteById(id);
            if (target != null && target.attachments.isNotEmpty) {
              candidateAudioPaths =
                  StorageService.extractAudioAttachmentPaths(target.attachments);
            }
          } catch (_) {
            candidateAudioPaths = const [];
          }

          await _cancelReminder(id, removeMapping: true);
          await _notesRepository.deleteNote(id);

          if (candidateAudioPaths.isNotEmpty) {
            try {
              final survivingActive = await _notesRepository.getNotes();
              final survivingTrashed = await _notesRepository.getTrashNotes();
              final survivingAudioPaths = <String>[
                for (final n in survivingActive)
                  ...StorageService.extractAudioAttachmentPaths(n.attachments),
                for (final n in survivingTrashed)
                  ...StorageService.extractAudioAttachmentPaths(n.attachments),
              ];
              await StorageService.cleanupUnreferencedAudioFiles(
                candidatePaths: candidateAudioPaths,
                survivingReferencedPaths: survivingAudioPaths,
              );
            } catch (cleanupError) {
              // Preserve audio files if reference inspection fails.
              debugPrint(
                  "Skipping audio cleanup after delete due to inspection error: $cleanupError");
            }
          }

          await _loadNotesUnlocked();
        } catch (e) {
          debugPrint("Error deleting note: $e");
        }
      },
      onLocked: () {},
    );
  }

  // Empty all notes in the Trash
  Future<void> emptyTrash() {
    return _runWithBackupLock(
      action: () async {
        try {
          final trashed = await _notesRepository.getTrashNotes();
          final candidateAudioPaths = <String>[
            for (final note in trashed)
              ...StorageService.extractAudioAttachmentPaths(note.attachments),
          ];
          for (final note in trashed) {
            await _cancelReminder(note.id, removeMapping: true);
          }
          await _notesRepository.emptyTrash();

          if (candidateAudioPaths.isNotEmpty) {
            try {
              final survivingActive = await _notesRepository.getNotes();
              final survivingTrashed = await _notesRepository.getTrashNotes();
              final survivingAudioPaths = <String>[
                for (final n in survivingActive)
                  ...StorageService.extractAudioAttachmentPaths(n.attachments),
                for (final n in survivingTrashed)
                  ...StorageService.extractAudioAttachmentPaths(n.attachments),
              ];
              await StorageService.cleanupUnreferencedAudioFiles(
                candidatePaths: candidateAudioPaths,
                survivingReferencedPaths: survivingAudioPaths,
              );
            } catch (cleanupError) {
              // Preserve audio files if reference inspection fails.
              debugPrint(
                  "Skipping audio cleanup after emptyTrash due to inspection error: $cleanupError");
            }
          }

          await _loadNotesUnlocked();
        } catch (e) {
          debugPrint("Error emptying trash: $e");
        }
      },
      onLocked: () {},
    );
  }

  // Toggle Pinned Status
  Future<void> togglePin(String id) async {
    try {
      await _notesRepository.togglePin(id);
      await loadNotes();
    } catch (e) {
      debugPrint("Error toggling pin: $e");
    }
  }

  // Toggle Favorite Status
  Future<void> toggleFavorite(String id) async {
    try {
      await _notesRepository.toggleFavorite(id);
      await loadNotes();
    } catch (e) {
      debugPrint("Error toggling favorite: $e");
    }
  }

  // Toggle Archive Status
  Future<void> toggleArchive(String id) async {
    try {
      await _notesRepository.toggleArchive(id);
      await loadNotes();
    } catch (e) {
      debugPrint("Error toggling archive: $e");
    }
  }

  // Set Navigation View Type
  void setViewType(NotesViewType view) {
    _currentView = view;
    _selectedTag = "";
    _selectedFolderId = null; // Clear folder when moving to tabs
    loadNotes();
  }

  // Set Active Category Filter
  void setSelectedCategory(String category) {
    _selectedCategory = category;
    _selectedFolderId = null; // Clear folder filter if selecting category
    loadNotes();
  }

  // Set Tag Filter
  void setSelectedTag(String tag) {
    _selectedTag = tag;
    loadNotes();
  }

  // Set Search Query
  void setSearchQuery(String query) {
    _searchQuery = query;
    if (_searchDebouncer?.isActive ?? false) {
      _searchDebouncer!.cancel();
    }
    _searchDebouncer = Timer(const Duration(milliseconds: 300), () {
      loadNotes();
    });
  }

  // Set Sorting Option
  void setSortOption(SortOption option) {
    _currentSort = option;
    loadNotes();
  }

  // --- Folder Operations ---
  void setSelectedFolder(String? folderId) {
    _selectedFolderId = folderId;
    _selectedCategory = "All"; // Reset category to avoid overlapping filters
    loadNotes();
  }

  Future<void> loadFolders() async {
    final sessionManager = SessionManager();
    if (sessionManager.activeUserId == null ||
        sessionManager.activeUserId!.isEmpty) {
      await sessionManager.init();
    }
    if (sessionManager.activeUserId == null ||
        sessionManager.activeUserId!.isEmpty) {
      debugPrint(
          "loadFolders skipped: No active canonical user session exists.");
      return;
    }

    try {
      _folders = await _foldersRepository.getFolders();
      notifyListeners();
    } catch (e) {
      debugPrint("Error loading folders: $e");
    }
  }

  Future<void> createFolder(String name, {String? parentId}) async {
    final folder = Folder(
      id: _uuid.v4(),
      name: name,
      parentId: parentId,
      createdAt: DateTime.now(),
    );
    try {
      await _foldersRepository.insertFolder(folder);
      await loadFolders();
    } catch (e) {
      debugPrint("Error creating folder: $e");
    }
  }

  Future<void> updateFolder(Folder folder) async {
    try {
      await _foldersRepository.updateFolder(folder);
      await loadFolders();
    } catch (e) {
      debugPrint("Error updating folder: $e");
    }
  }

  Future<bool> deleteFolder(String id) {
    return _runWithBackupLock(
      action: () async {
        try {
          final activeInFolder = (await _notesRepository.getNotes())
              .where((n) => n.folderId == id)
              .toList();
          final trashedInFolder = (await _notesRepository.getTrashNotes())
              .where((n) => n.folderId == id)
              .toList();
          for (final note in [...activeInFolder, ...trashedInFolder]) {
            await _cancelReminder(note.id, removeMapping: true);
          }
          await _foldersRepository.deleteFolder(id);
          if (_selectedFolderId == id) {
            _selectedFolderId = null;
          }
          await loadFolders();
          await _loadNotesUnlocked();
          return true;
        } catch (e, stackTrace) {
          debugPrint("Error deleting folder: $e\n$stackTrace");
          return false;
        }
      },
      onLocked: () => false,
    );
  }

  // --- Habit Checklists Reset Engine ---
  /// Safely resets habit checklist completion state while preserving all items,
  /// ordering, and structure. Supports both current SDE Markdown and legacy JSON formats.
  /// Guarantees that valid content is never overwritten with empty data.
  ({String content, bool allCompleted})? _resetChecklistContent(
      String content) {
    final trimmed = content.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    // 1. Check for legacy JSON format
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      try {
        final decoded = jsonDecode(content);
        if (decoded is List) {
          if (decoded.isEmpty) {
            return null; // Do not overwrite if empty
          }
          final allCompleted = decoded.every((item) =>
              item is Map && (item['checked'] == true || item['done'] == true));
          final resetItems = decoded.map((item) {
            if (item is Map) {
              final copy = Map<String, dynamic>.from(item);
              if (copy.containsKey('checked')) copy['checked'] = false;
              if (copy.containsKey('done')) copy['done'] = false;
              if (!copy.containsKey('checked') && !copy.containsKey('done')) {
                copy['done'] = false;
              }
              return copy;
            }
            return item;
          }).toList();
          return (content: jsonEncode(resetItems), allCompleted: allCompleted);
        }
      } catch (_) {
        // Not valid JSON, fall through to Markdown checklist parser
      }
    }

    // 2. Parse as Markdown checklist
    final lines = content.split('\n');
    final checklistRegex = RegExp(r'^(\s*-\s*\[)([ xX])(\]\s*.*)$');
    int totalChecklistItems = 0;
    int completedChecklistItems = 0;
    final updatedLines = <String>[];

    for (final line in lines) {
      final match = checklistRegex.firstMatch(line);
      if (match != null) {
        totalChecklistItems++;
        final checkChar = match.group(2);
        if (checkChar == 'x' || checkChar == 'X') {
          completedChecklistItems++;
        }
        // Uncheck item while preserving indentation, bracket syntax, and text
        updatedLines.add('${match.group(1)} ${match.group(3)}');
      } else {
        // Non-checklist line (header, blank line, text): preserve verbatim
        updatedLines.add(line);
      }
    }

    if (totalChecklistItems > 0) {
      final allCompleted = completedChecklistItems == totalChecklistItems;
      return (content: updatedLines.join('\n'), allCompleted: allCompleted);
    }

    // If no checklist items were recognized, do not overwrite content
    return null;
  }

  Future<void> _checkAndResetHabits() async {
    final rawNotes = await _notesRepository.queryHabits();
    for (int i = 0; i < rawNotes.length; i++) {
      final note = rawNotes[i];
      if (note.isHabit &&
          note.noteType == 'checklist' &&
          note.habitRecurrence != 'none') {
        final lastCompleted = note.habitLastCompleted;
        final now = DateTime.now();

        bool shouldReset = false;
        if (lastCompleted == null) {
          shouldReset = true;
        } else {
          if (note.habitRecurrence == 'daily') {
            final lastDay = DateTime(
                lastCompleted.year, lastCompleted.month, lastCompleted.day);
            final today = DateTime(now.year, now.month, now.day);
            if (today.isAfter(lastDay)) {
              shouldReset = true;
            }
          } else if (note.habitRecurrence == 'weekly') {
            final difference = now.difference(lastCompleted).inDays;
            if (difference >= 7 || now.weekday < lastCompleted.weekday) {
              shouldReset = true;
            }
          }
        }

        if (shouldReset) {
          // Decrypt content programmatically if locked to prevent data corruption
          String decryptedContent = note.content;
          if (note.isLocked) {
            try {
              decryptedContent =
                  await VaultService.instance.decryptText(note.content);
            } catch (e) {
              debugPrint(
                  "Error decrypting habit note content during reset: $e");
              continue; // Do not attempt reset on content that failed decryption
            }
          }

          final resetResult = _resetChecklistContent(decryptedContent);
          if (resetResult == null) {
            // Safety guard: if content cannot be parsed as a checklist,
            // preserve existing content untouched to prevent catastrophic data loss.
            continue;
          }

          int newStreak = note.habitStreak;
          if (resetResult.allCompleted) {
            newStreak += 1;
          } else {
            newStreak = 0; // Reset streak on miss
          }

          String finalContent = resetResult.content;
          if (note.isLocked) {
            try {
              finalContent =
                  await VaultService.instance.encryptText(finalContent);
            } catch (e) {
              debugPrint(
                  "Error encrypting habit note content during reset: $e");
              continue; // Do not overwrite if re-encryption fails
            }
          }

          final updatedNote = note.copyWith(
            content: finalContent,
            habitStreak: newStreak,
            habitLastCompleted: now,
            updatedAt: now,
          );

          await _notesRepository.updateNote(updatedNote);
        }
      }
    }
  }

  // --- Home Screen Widget Synchronization ---
  Future<void> _updateWidgetData() async {
    try {
      await WidgetDataAdapter.instance.sync(notes: _notes);
    } catch (e) {
      debugPrint("Error updating home widget data: $e");
    }
  }

  // --- Local Alarms Scheduled Notification Helpers ---
  Future<void> _scheduleReminder(Note note) async {
    if (note.reminderTime == null) return;
    if (note.reminderTime!.isBefore(DateTime.now())) return;
    if (kIsWeb || Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      if (!Platform.environment.containsKey('FLUTTER_TEST')) return;
    }

    if (await Permission.notification.isDenied) {
      await Permission.notification.request();
    }

    final userId = (note.userId != null && note.userId!.isNotEmpty)
        ? note.userId!
        : (SessionManager().activeUserId ?? '');
    if (userId.isEmpty) return;

    try {
      final notificationId = await _noteIdStore.getOrAllocateId(
        userId: userId,
        noteId: note.id,
      );
      await _scheduler.scheduleNoteReminder(
        notificationId: notificationId,
        noteId: note.id,
        userId: userId,
        title: note.isLocked ? 'Locked Note' : note.title,
        body: note.isLocked ? 'Locked note reminder' : note.content,
        scheduledDate: note.reminderTime!,
        isLocked: note.isLocked,
      );
    } catch (e) {
      debugPrint("Error scheduling note reminder: $e");
    }
  }

  Future<void> _cancelReminder(
    String noteId, {
    bool removeMapping = false,
  }) async {
    if (kIsWeb || Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      if (!Platform.environment.containsKey('FLUTTER_TEST')) return;
    }
    final userId = SessionManager().activeUserId ?? '';
    if (userId.isEmpty) return;

    try {
      final existingId = await _noteIdStore.getExistingId(
        userId: userId,
        noteId: noteId,
      );
      if (existingId != null) {
        await _scheduler.cancelNoteReminder(existingId);
      }
      if (removeMapping) {
        await _noteIdStore.removeNoteId(userId: userId, noteId: noteId);
      }
    } catch (e) {
      debugPrint("Error cancelling note reminder: $e");
    }
  }
}

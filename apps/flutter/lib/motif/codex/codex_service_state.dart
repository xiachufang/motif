import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_observation/flutter_observation.dart';

import 'codex_connection_controller.dart';
import 'codex_catalog_page.dart';
import 'codex_composer_models.dart';
import 'codex_observation_view_models.dart';
import 'codex_thread_catalog.dart';
import 'protocol/generated/codex_app_server_protocol.dart';

bool _sameIdentities<T>(List<T> current, List<T> next) {
  if (current.length != next.length) return false;
  for (var index = 0; index < current.length; index++) {
    if (!identical(current[index], next[index])) return false;
  }
  return true;
}

// Protocol models are freshly decoded on every poll and use identity equality.
const _sameData = DeepCollectionEquality();

bool _sameQueue(
  List<CodexQueuedMessage> current,
  List<CodexQueuedMessage> next,
) {
  if (current.length != next.length) return false;
  for (var i = 0; i < current.length; i++) {
    final a = current[i];
    final b = next[i];
    if (a.id != b.id ||
        a.text != b.text ||
        !_sameData.equals(
          CodexJson.encode(a.serverInput),
          CodexJson.encode(b.serverInput),
        )) {
      return false;
    }
  }
  return true;
}

enum CodexCatalogPhase { idle, loading, ready, failed }

enum CodexConversationFeature { goals }

enum CodexSendFailureKind { activeWriter }

typedef CodexForkThreadDelegate = Future<bool> Function(String lastTurnId);
typedef CodexForkThreadForSendDelegate =
    Future<bool> Function(CodexQueuedMessage message);
typedef CodexResumeThreadForSendDelegate =
    Future<CodexThread> Function(String threadId);

CodexSendFailureKind? _codexSendFailureKind(Object error) {
  if (error is! CodexRpcException) return null;
  final message = error.error.message.toLowerCase();
  return message.contains('already has an active writer')
      ? CodexSendFailureKind.activeWriter
      : null;
}

const codexThreadTurnsPageSize = 10;
const codexCatalogThreadPageSize = 50;
const codexProjectThreadPageSize = 10;
const codexProjectPageSize = 20;
const codexThreadTurnItemsPageSize = 25;
const codexThreadTurnsItemsView = CodexTurnItemsView('summary');

// A separate app-server projects an externally running turn as interrupted
// until terminal timing is persisted. Both display and item loading must use
// this same shape rather than relying on inProgress alone.
bool _isExternalActiveTurnCandidate(CodexTurn turn) =>
    turn.status == CodexTurnStatus.interrupted &&
    turn.startedAt != null &&
    turn.completedAt == null &&
    turn.durationMs == null;

/// One bounded slice of persisted conversation turns.
final class CodexHistoryPage {
  const CodexHistoryPage({required this.turns, this.itemPages = const {}});

  final CodexThreadTurnsListResponse turns;
  final Map<String, CodexThreadItemsListResponse> itemPages;
}

enum CodexTurnItemsPhase { notLoaded, loading, partial, complete, failed }

final class CodexTurnItemsState {
  const CodexTurnItemsState({
    required this.phase,
    this.error,
    this.hasMore = false,
  });

  final CodexTurnItemsPhase phase;
  final String? error;
  final bool hasMore;
}

/// History is paged by turn summaries. Running turns also load their newest
/// item page; older tool output is fetched on demand through `thread/items/list`.
Future<CodexHistoryPage> loadCodexHistoryPage({
  required CodexAppServerClient connection,
  required String threadId,
  String? cursor,
  Set<String> refreshTurnIds = const {},
}) async {
  final turns = await connection.listThreadTurns(
    CodexThreadTurnsListParams(
      cursor: cursor,
      itemsView: codexThreadTurnsItemsView,
      limit: codexThreadTurnsPageSize,
      sortDirection: CodexSortDirection.desc,
      threadId: threadId,
    ),
  );
  // Summary projections omit intermediate activity even while a turn runs.
  // Read its newest bounded item page, including the final poll after it ends.
  final itemPages = await Future.wait([
    for (final turn in turns.data)
      if (turn.status == CodexTurnStatus.inProgress ||
          (cursor == null &&
              identical(turn, turns.data.firstOrNull) &&
              _isExternalActiveTurnCandidate(turn)) ||
          refreshTurnIds.contains(turn.id))
        connection
            .listThreadItems(
              CodexThreadItemsListParams(
                limit: codexThreadTurnItemsPageSize,
                sortDirection: CodexSortDirection.desc,
                threadId: threadId,
                turnId: turn.id,
              ),
            )
            .then((page) => MapEntry(turn.id, page)),
  ]);
  return CodexHistoryPage(turns: turns, itemPages: Map.fromEntries(itemPages));
}

abstract interface class CodexConnectionLease {
  const CodexConnectionLease();

  Future<void> release(CodexAppServerClient connection);
}

final class CodexOwnedConnectionLease implements CodexConnectionLease {
  const CodexOwnedConnectionLease();

  @override
  Future<void> release(CodexAppServerClient connection) async {
    await connection.close();
    connection.dispose();
  }
}

/// A lease for a connection owned by a parent collection. Disposing a
/// conversation removes its subscriptions without closing the shared socket.
final class CodexSharedConnectionLease implements CodexConnectionLease {
  const CodexSharedConnectionLease();

  @override
  Future<void> release(CodexAppServerClient connection) async {}
}

/// State for one active Codex conversation.
///
/// The normal Codex service subclasses this state with its persisted catalog.
/// Ephemeral conversations can use it directly while sharing one connection.
class CodexConversationState extends ChangeNotifier {
  CodexConversationState({
    required this.serverId,
    required this.connection,
    this.connectionLease = const CodexOwnedConnectionLease(),
    this.listenToConnectionMessages = true,
    this.recoverOnReconnect = true,
    this.externalActiveLeaseDuration = const Duration(minutes: 5),
    this.shouldLoadTimelineOnConnect,
    Set<CodexConversationFeature> features = const {
      CodexConversationFeature.goals,
    },
  }) : features = Set.unmodifiable(features),
       viewModel = CodexConversationViewModel(
         connectionState: connection.state,
         turns: ObservableList<CodexTurnViewModel>(),
       ) {
    connection.addListener(_onConnectionChanged);
    if (listenToConnectionMessages) {
      _typedSubscription = connection.typedMessages.listen(
        applyTypedMessage,
        onError: (_) {},
      );
    }
  }

  final String serverId;
  final CodexAppServerClient connection;
  final CodexConnectionLease connectionLease;
  final bool listenToConnectionMessages;
  final bool recoverOnReconnect;
  final Duration externalActiveLeaseDuration;
  final bool Function()? shouldLoadTimelineOnConnect;
  final Set<CodexConversationFeature> features;
  final CodexConversationViewModel viewModel;

  CodexCatalogPhase catalogPhase = CodexCatalogPhase.idle;
  String? catalogError;
  CodexCatalogSnapshot catalog = const CodexCatalogSnapshot.empty();
  CodexCatalogPage timelinePage = CodexCatalogPage();
  CodexCatalogPage projectsPage = CodexCatalogPage();
  CodexCatalogPage projectlessPage = CodexCatalogPage();
  final Map<String, CodexCatalogPage> _projectThreadPages = {};
  final Map<String, CodexCatalogPage> _legacyProjectThreadPages = {};
  int _catalogPageRevision = 0;
  int _projectsGeneration = 0;
  bool _catalogUseStateDbOnly = false;
  final Set<String> _removedCatalogThreadIds = {};
  bool get catalogPaginationEnabled => _catalogLoadedOnce;

  CodexCatalogPage projectThreadsPage(String projectId) =>
      _projectThreadPages.putIfAbsent(projectId, CodexCatalogPage.new);

  CodexCatalogPage legacyProjectThreadsPage(String projectId) =>
      _legacyProjectThreadPages.putIfAbsent(projectId, CodexCatalogPage.new);

  List<CodexThread> get timelineThreads => !timelinePage.started
      ? catalog.allThreads
      : catalog.allThreads
            .where(
              (thread) =>
                  timelinePage.threadIds.contains(thread.id) ||
                  thread.id == selectedThread?.id ||
                  codexThreadIsActive(thread),
            )
            .toList(growable: false);
  CodexThread? selectedThread;
  String? readingThreadId;
  String? readError;
  bool loadingOlderTurns = false;
  String? olderTurnsError;
  String? forkingTurnId;
  String? forkError;
  String? creatingProjectId;
  bool creatingProjectlessThread = false;
  String? createThreadError;
  List<CodexTurn> _turns = const [];
  List<CodexTurn> get turns => _turns;
  set turns(List<CodexTurn> value) {
    _turns = List.unmodifiable(value);
    _updateExternalActiveLease();
    if (!_applyingDeltas) _syncTurnsViewModel();
  }

  List<CodexModel> models = const [];
  List<CodexPermissionProfileSummary> permissionProfiles = const [];
  List<CodexCollaborationModeMask> collaborationModes = const [];
  List<CodexSkillMetadata> skills = const [];
  List<CodexPluginSummary> plugins = const [];
  String? selectedModelId;
  String? selectedReasoningEffort;
  String? selectedPermissionId;
  bool goalModeEnabled = false;
  bool planModeEnabled = false;
  String? awaitingPlanDecisionItemId;
  String? configurationError;
  CodexThreadGoal? goal;
  bool goalLoading = false;
  String? goalError;
  bool sending = false;
  String? sendError;
  CodexSendFailureKind? sendFailureKind;
  CodexTurnPlanUpdatedNotification? activePlan;
  String? activeDiff;
  bool queueMessagesWhileActive = false;
  List<CodexQueuedMessage> queuedMessages = const [];
  List<CodexServerRequest> pendingServerRequests = const [];

  final Map<String, CodexThread> _threads = {};
  final Map<String, CodexThread> _resumedThreads = {};
  final Map<String, Future<CodexThread>> _pendingThreadResumes = {};
  final Map<String, CodexServerRequest> _serverRequests = {};
  final Map<String, Future<Uint8List>> _remoteFileCache = {};
  final Map<String, String?> _insertBeforeByThreadId = {};
  final Set<String> _summaryTurnIds = {};
  final Map<String, _CodexTurnItemPageState> _turnItemPages = {};
  final Map<_CodexDeltaKey, StringBuffer> _pendingDeltas = {};
  final Set<String> _streamingItemIds = {};
  final Map<String, CodexItemViewModel> _itemViewModelsById = {};
  StreamSubscription<CodexJsonEncodable>? _typedSubscription;
  List<CodexProject> _projects = const [];
  List<String> _pinnedThreadIds = const [];
  CodexInitializeResponse? _loadedInitializeResponse;
  Timer? _deltaFlushTimer;
  Timer? _externalActiveLeaseTimer;
  String? _externalActiveFingerprint;
  String? _externalActiveLeaseTurnId;
  int _refreshGeneration = 0;
  int _readGeneration = 0;
  int _connectionGeneration = 0;
  int _queueSequence = 0;
  int _clientUserMessageSequence = 0;
  int _attachmentSequence = 0;
  bool _closed = false;
  bool _attachmentDirectoryReady = false;
  int _queueLoadGeneration = 0;
  bool queueLoading = false;
  bool queueBusy = false;
  String? queueError;

  bool get supportsMessageQueue =>
      selectedThread != null && !selectedThread!.ephemeral;
  bool _modelSelectionTouched = false;
  bool _effortSelectionTouched = false;
  bool _permissionSelectionTouched = false;
  bool _applyingDeltas = false;
  bool _catalogLoadedOnce = false;
  bool _recoverSelectedThreadOnConnect = false;
  String? _preferredModelId;
  ValueChanged<String?>? _onModelSelected;
  String? _preferredReasoningEffort;
  ValueChanged<String?>? _onReasoningEffortSelected;
  VoidCallback? _onReasoningEffortPreferenceInvalidated;
  bool _hasPermissionPreference = false;
  String? _preferredPermissionId;
  ValueChanged<String?>? _onPermissionSelected;
  VoidCallback? _onPermissionPreferenceInvalidated;
  String? _failedReadThreadId;
  String? _turnPaginationThreadId;
  String? _olderTurnsCursor;
  String? _viewModelThreadId;
  Object? _catalogFingerprint;
  CodexForkThreadDelegate? _forkThreadDelegate;
  CodexForkThreadForSendDelegate? _forkThreadForSendDelegate;
  CodexResumeThreadForSendDelegate? _resumeThreadForSendDelegate;

  static const Duration deltaFlushInterval = Duration(milliseconds: 33);

  CodexConnectionState get connectionState => connection.state;

  /// Synchronizes direct setup mutations into the observable presentation
  /// model. Production mutations already call this through [notifyListeners];
  /// feature hosts use it once when adopting an injected service instance.
  void synchronizeViewModel() {
    _syncTurnsViewModel();
    _syncViewModel();
  }

  bool supports(CodexConversationFeature feature) => features.contains(feature);

  CodexTurn? get activeTurn {
    for (final turn in turns.reversed) {
      if (turn.status == CodexTurnStatus.inProgress) return turn;
    }
    return null;
  }

  /// The persisted projection used by a separate app-server reports an
  /// externally running turn as `interrupted` until it has terminal timing.
  /// Keep this separate from [activeTurn] so Motif never tries to steer or
  /// interrupt a turn owned by another Codex session.
  CodexTurn? get projectedExternalActiveTurn {
    final candidate = _externalActiveCandidate;
    if (candidate == null) return null;
    if (selectedThread?.status is CodexActiveThreadStatus) return candidate;
    return _externalActiveLeaseTurnId == candidate.id ? candidate : null;
  }

  CodexTurn? get _externalActiveCandidate {
    if (activeTurn != null) return null;
    final latest = turns.lastOrNull;
    if (latest == null || !_isExternalActiveTurnCandidate(latest)) {
      return null;
    }
    return latest;
  }

  void _updateExternalActiveLease() {
    final candidate = _externalActiveCandidate;
    if (candidate == null) {
      _externalActiveFingerprint = null;
      _externalActiveLeaseTurnId = null;
      _externalActiveLeaseTimer?.cancel();
      _externalActiveLeaseTimer = null;
      return;
    }

    final fingerprint = jsonEncode(candidate.toJson());
    if (_externalActiveFingerprint == fingerprint) return;
    _externalActiveFingerprint = fingerprint;
    _externalActiveLeaseTurnId = candidate.id;
    _externalActiveLeaseTimer?.cancel();
    _externalActiveLeaseTimer = Timer(externalActiveLeaseDuration, () {
      _externalActiveLeaseTimer = null;
      if (_closed || _externalActiveLeaseTurnId != candidate.id) return;
      _externalActiveLeaseTurnId = null;
      _notify();
    });
  }

  CodexModel? get selectedModel {
    final id = selectedModelId;
    if (id == null) return null;
    for (final model in models) {
      if (model.id == id) return model;
    }
    return null;
  }

  List<CodexReasoningEffortOption> get supportedReasoningEfforts =>
      selectedModel?.supportedReasoningEfforts ?? const [];

  bool get hasOlderTurns =>
      _turnPaginationThreadId == selectedThread?.id &&
      _olderTurnsCursor != null;

  CodexTurnItemsState turnItemsState(String turnId) {
    final page = _turnItemPages[turnId];
    if (page == null) {
      return CodexTurnItemsState(
        phase: _summaryTurnIds.contains(turnId)
            ? CodexTurnItemsPhase.notLoaded
            : CodexTurnItemsPhase.complete,
      );
    }
    if (page.loading) {
      return CodexTurnItemsState(
        phase: CodexTurnItemsPhase.loading,
        hasMore: page.nextCursor != null,
      );
    }
    if (page.error != null) {
      return CodexTurnItemsState(
        phase: CodexTurnItemsPhase.failed,
        error: page.error,
        hasMore: page.nextCursor != null,
      );
    }
    final hasMore = page.nextCursor != null;
    return CodexTurnItemsState(
      phase: hasMore
          ? CodexTurnItemsPhase.partial
          : CodexTurnItemsPhase.complete,
      hasMore: hasMore,
    );
  }

  bool isThreadResumed(String threadId) =>
      _resumedThreads.containsKey(threadId);

  Future<void> start() => connection.start();

  Future<void> retryConnection() async {
    catalogError = null;
    catalogPhase = CodexCatalogPhase.idle;
    _loadedInitializeResponse = null;
    _notify();
    await connection.retry();
  }

  Future<void> retryCatalog() => refreshCatalog(showLoading: true);

  /// Lists active or archived threads through the app-server catalog API.
  ///
  /// This is intentionally separate from [catalog]: archived threads and
  /// transient search results should not affect project grouping or the
  /// currently selected conversation.
  Future<CodexThreadQueryPage> listThreadsForManagement({
    required bool archived,
    String? searchTerm,
    String? cursor,
  }) async {
    final search = searchTerm?.trim();
    if (search != null && search.isNotEmpty) {
      try {
        final response = await connection.searchThreads(
          CodexThreadSearchParams(
            archived: archived,
            cursor: cursor,
            limit: codexCatalogThreadPageSize,
            searchTerm: search,
            sortDirection: CodexSortDirection.desc,
            sortKey: CodexThreadSearchSortKey.recencyAt,
          ),
        );
        return CodexThreadQueryPage(
          threads: response.data.map((result) => result.thread).toList(),
          nextCursor: response.nextCursor,
          snippets: {
            for (final result in response.data)
              result.thread.id: result.snippet,
          },
        );
      } on CodexRpcException catch (error) {
        if (error.error.code != -32601) rethrow;
        // Older app-servers only expose title filtering through thread/list.
      }
    }
    final response = await connection.listThreads(
      CodexThreadListParams(
        archived: archived,
        cursor: cursor,
        limit: codexCatalogThreadPageSize,
        searchTerm: search == null || search.isEmpty ? null : search,
        sortDirection: CodexSortDirection.desc,
        sortKey: CodexThreadSortKey.recencyAt,
      ),
    );
    return CodexThreadQueryPage(
      threads: response.data,
      nextCursor: response.nextCursor,
    );
  }

  Future<void> renameThread(String threadId, String name) async {
    final normalized = name.trim();
    if (normalized.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Thread name cannot be empty');
    }
    await connection.setThreadName(threadId, normalized);
    if (_closed) return;
    final current = _threads[threadId];
    if (current != null) {
      _threads[threadId] = codexThreadWithName(current, normalized);
      if (selectedThread?.id == threadId) {
        selectedThread = _threads[threadId];
      }
      _rebuildCatalog();
      _notify();
    }
  }

  Future<void> archiveThread(String threadId) async {
    await connection.archiveThread(threadId);
    if (_closed) return;
    _removeThread(threadId);
    _rebuildCatalog();
    _notify();
  }

  Future<void> unarchiveThread(String threadId) async {
    final response = await connection.unarchiveThread(threadId);
    if (_closed) return;
    final thread = response.thread;
    _removedCatalogThreadIds.remove(thread.id);
    timelinePage.threadIds.add(thread.id);
    if (!thread.ephemeral) _threads[thread.id] = thread;
    _rebuildCatalog();
    _notify();
  }

  Future<void> deleteThread(String threadId) async {
    await connection.deleteThread(threadId);
    if (_closed) return;
    _removeThread(threadId);
    _rebuildCatalog();
    _notify();
  }

  Future<void> refreshCatalog({
    bool showLoading = true,
    bool useStateDbOnly = false,
    bool loadTimeline = true,
  }) async {
    final response = connection.state.response;
    if (_closed ||
        connection.state.phase != CodexConnectionPhase.connected ||
        response == null) {
      return;
    }
    ++_refreshGeneration;
    _catalogUseStateDbOnly = useStateDbOnly;
    _catalogLoadedOnce = true;
    _projectThreadPages.clear();
    _legacyProjectThreadPages.clear();
    projectlessPage = CodexCatalogPage();
    timelinePage = CodexCatalogPage();
    if (showLoading || _threads.isEmpty) {
      catalogPhase = loadTimeline
          ? CodexCatalogPhase.loading
          : CodexCatalogPhase.ready;
      catalogError = null;
      _notify();
    }

    await Future.wait([
      if (loadTimeline) loadMoreTimelineThreads(),
      refreshProjects(),
      _refreshPinnedThreads(response.codexHome.value),
    ]);
  }

  void _catalogPageChanged() {
    _catalogPageRevision++;
    _notify();
  }

  Future<void> refreshProjects() async {
    final generation = ++_projectsGeneration;
    projectsPage = CodexCatalogPage();
    await _loadProjectsPage(projectsPage, generation, replace: true);
  }

  Future<void> loadMoreProjects() => _loadProjectsPage(
    projectsPage,
    _projectsGeneration,
    replace: !projectsPage.started,
  );

  Future<void> _loadProjectsPage(
    CodexCatalogPage page,
    int generation, {
    bool replace = false,
  }) async {
    if (_closed ||
        page.loading ||
        !page.hasMore ||
        connection.state.phase != CodexConnectionPhase.connected) {
      return;
    }
    page.loading = true;
    page.error = null;
    _catalogPageChanged();
    try {
      final response = await connection.listProjects(
        CodexProjectListParams(
          cursor: page.nextCursor,
          limit: codexProjectPageSize,
          sortKey: CodexProjectSortKey.position,
        ),
      );
      if (_closed || generation != _projectsGeneration) return;
      _projects = {
        if (!replace)
          for (final project in _projects) project.id: project,
        for (final project in response.data) project.id: project,
      }.values.toList();
      page.accept(response.nextCursor);
      _rebuildCatalog();
    } catch (error) {
      if (_closed || generation != _projectsGeneration) return;
      page.error = '$error';
    } finally {
      if (!_closed && generation == _projectsGeneration) {
        page.loading = false;
        _catalogPageChanged();
      }
    }
  }

  Future<void> loadMoreTimelineThreads() =>
      _loadCatalogThreadPage(timelinePage, timeline: true);

  Future<void> loadMoreProjectlessThreads() =>
      _loadCatalogThreadPage(projectlessPage, projectIdSpecified: true);

  Future<void> loadMoreProjectThreads(CodexProject project) async {
    await Future.wait([
      _loadCatalogThreadPage(
        projectThreadsPage(project.id),
        projectId: project.id,
      ),
      if (project.roots.isNotEmpty)
        _loadCatalogThreadPage(
          legacyProjectThreadsPage(project.id),
          projectIdSpecified: true,
          cwd: CodexThreadListCwdFilter(
            project.roots.map((root) => root.path.value).toList(),
          ),
        ),
    ]);
  }

  Future<void> _loadCatalogThreadPage(
    CodexCatalogPage page, {
    bool timeline = false,
    String? projectId,
    bool projectIdSpecified = false,
    CodexThreadListCwdFilter? cwd,
  }) async {
    if (_closed ||
        page.loading ||
        !page.hasMore ||
        connection.state.phase != CodexConnectionPhase.connected) {
      return;
    }
    final generation = _refreshGeneration;
    final firstPage = !page.started;
    final knownThreadIds = _threads.keys.toSet();
    final knownThreads = Map<String, CodexThread>.of(_threads);
    final insertBeforeThreadId = selectedThread?.id;
    page.loading = true;
    page.error = null;
    _catalogPageChanged();
    try {
      CodexThreadListParams params({bool? databaseOnly}) =>
          CodexThreadListParams(
            archived: false,
            cursor: page.nextCursor,
            limit: timeline
                ? codexCatalogThreadPageSize
                : codexProjectThreadPageSize,
            projectId: projectId,
            projectIdSpecified: projectIdSpecified,
            cwd: cwd,
            sortDirection: CodexSortDirection.desc,
            sortKey: CodexThreadSortKey.recencyAt,
            useStateDbOnly: databaseOnly,
          );
      var response = await connection.listThreads(
        params(databaseOnly: _catalogUseStateDbOnly ? true : null),
      );
      if (_closed || generation != _refreshGeneration) return;
      if (timeline &&
          firstPage &&
          _catalogUseStateDbOnly &&
          response.data.isEmpty) {
        // An empty/uninitialized index needs one normal scan before paging.
        _catalogUseStateDbOnly = false;
        response = await connection.listThreads(params());
      }
      if (_closed || generation != _refreshGeneration) return;
      page.accept(response.nextCursor);
      if (firstPage) {
        // Keep other query caches and the selected conversation intact.
        final retainedIds = {
          ..._pinnedThreadIds,
          if (selectedThread != null) selectedThread!.id,
          for (final other in [
            timelinePage,
            ..._projectThreadPages.values,
            ..._legacyProjectThreadPages.values,
            projectlessPage,
          ])
            ...other.threadIds,
          for (final thread in response.data) thread.id,
          for (final entry in _threads.entries)
            if (!identical(entry.value, knownThreads[entry.key])) entry.key,
        };
        final cwdFilter = cwd?.value;
        _threads.removeWhere((id, thread) {
          if (retainedIds.contains(id)) return false;
          if (timeline) return true;
          if (projectId != null) return thread.projectId == projectId;
          return projectIdSpecified &&
              thread.projectId == null &&
              (cwdFilter == null ||
                  cwdFilter == thread.cwd.value ||
                  cwdFilter is List && cwdFilter.contains(thread.cwd.value));
        });
      }
      for (final thread in response.data) {
        if (thread.ephemeral || _removedCatalogThreadIds.contains(thread.id)) {
          continue;
        }
        if (timeline &&
            firstPage &&
            knownThreadIds.isNotEmpty &&
            !knownThreadIds.contains(thread.id)) {
          _recordThreadPlacement(thread.id, insertBeforeThreadId);
        }
        // A page can overlap a thread updated by a live event or another query.
        final current = _threads[thread.id];
        if (identical(current, knownThreads[thread.id]) &&
            (current == null ||
                codexThreadTimestamp(thread) >=
                    codexThreadTimestamp(current))) {
          _threads[thread.id] = thread;
        }
        page.threadIds.add(thread.id);
      }
      _rebuildCatalog();
      _syncSelectedThread();
      if (timeline) {
        catalogPhase = CodexCatalogPhase.ready;
        catalogError = null;
      }
    } catch (error) {
      if (_closed || generation != _refreshGeneration) return;
      page.error = '$error';
      if (timeline && firstPage) {
        catalogPhase = CodexCatalogPhase.failed;
        catalogError = '$error';
      }
    } finally {
      if (!_closed && generation == _refreshGeneration) {
        page.loading = false;
        _catalogPageChanged();
      }
    }
  }

  Future<void> _refreshPinnedThreads(String codexHome) async {
    final generation = _refreshGeneration;
    final ids = (await _readPinnedThreadIds(
      codexHome,
    )).where((id) => !_removedCatalogThreadIds.contains(id)).toList();
    if (_closed || generation != _refreshGeneration) return;
    _pinnedThreadIds = ids;
    _rebuildCatalog();
    _catalogPageChanged();
    // Bounded concurrency; old pins need not occur in the recent first page.
    for (var index = 0; index < ids.length; index += 4) {
      if (_closed || generation != _refreshGeneration) return;
      await Future.wait([
        for (final id in ids.skip(index).take(4))
          if (!_threads.containsKey(id))
            () async {
              try {
                final response = await connection.readThread(id);
                if (_closed ||
                    generation != _refreshGeneration ||
                    !_pinnedThreadIds.contains(id)) {
                  return;
                }
                final pathParts =
                    response.thread.path?.replaceAll('\\', '/').split('/') ??
                    const <String>[];
                if (!response.thread.ephemeral &&
                    !pathParts.contains('archived_sessions')) {
                  _threads.putIfAbsent(id, () => response.thread);
                }
              } catch (_) {
                // Deleted or unavailable pins must not block the catalog.
              }
            }(),
      ]);
      if (_closed || generation != _refreshGeneration) return;
      _rebuildCatalog();
      _catalogPageChanged();
    }
  }

  /// Reads persisted history for display without loading or subscribing to it.
  Future<void> readThread(String threadId) async {
    if (_closed || readingThreadId == threadId) return;
    final generation = ++_readGeneration;
    final changingSelection = selectedThread?.id != threadId;
    _resetTurnPagination();
    final preview = _threads[threadId];
    if (preview != null) {
      // Selection is a UI action, so move the highlight immediately instead
      // of waiting for the history request. A later click supersedes this
      // request; stale responses are ignored below.
      selectedThread = preview;
      if (changingSelection) {
        turns = preview.turns;
        goal = null;
        goalError = null;
        activePlan = null;
        awaitingPlanDecisionItemId = null;
        activeDiff = null;
        sendError = null;
        queuedMessages = const [];
        _serverRequests.clear();
        pendingServerRequests = const [];
      }
    }
    readingThreadId = threadId;
    _failedReadThreadId = null;
    readError = null;
    _notify();
    try {
      final response = await connection.readThread(threadId);
      final history = await loadCodexHistoryPage(
        connection: connection,
        threadId: threadId,
      );
      if (_closed || generation != _readGeneration) return;
      final loadedTurns = _restoreHistoryTurns(history);
      final thread = codexThreadWithTurns(response.thread, loadedTurns);
      _threads[thread.id] = thread;
      selectedThread = thread;
      turns = loadedTurns;
      _setTurnPagination(thread.id, history.turns.nextCursor);
      activePlan = null;
      awaitingPlanDecisionItemId = null;
      activeDiff = null;
      sendError = null;
      if (changingSelection) queuedMessages = const [];
      _serverRequests.clear();
      pendingServerRequests = const [];
      _rebuildCatalog();
      _notify();
      unawaited(_loadThreadConfiguration(thread));
    } catch (error) {
      if (_closed || generation != _readGeneration) return;
      _failedReadThreadId = threadId;
      readError = '$error';
    } finally {
      if (!_closed && generation == _readGeneration) {
        readingThreadId = null;
        _notify();
      }
    }
  }

  Future<void> retryRead() async {
    final threadId = _failedReadThreadId;
    if (threadId != null) await readThread(threadId);
  }

  Future<bool> loadOlderTurns() async {
    final thread = selectedThread;
    final cursor = _olderTurnsCursor;
    final generation = _readGeneration;
    if (_closed ||
        loadingOlderTurns ||
        thread == null ||
        _turnPaginationThreadId != thread.id ||
        cursor == null) {
      return false;
    }

    loadingOlderTurns = true;
    olderTurnsError = null;
    _notify();
    try {
      final history = await loadCodexHistoryPage(
        connection: connection,
        threadId: thread.id,
        cursor: cursor,
      );
      if (_closed ||
          generation != _readGeneration ||
          selectedThread?.id != thread.id) {
        return false;
      }

      final seenTurnIds = turns.map((turn) => turn.id).toSet();
      final older = history.turns.data.reversed
          .where((turn) => seenTurnIds.add(turn.id))
          .toList(growable: false);
      _markSummaryTurns(older);
      if (older.isNotEmpty) {
        turns = [...older, ...turns];
        final updatedThread = codexThreadWithTurns(selectedThread!, turns);
        selectedThread = updatedThread;
        _threads[thread.id] = updatedThread;
        _rebuildCatalog();
      }
      _setTurnPagination(
        thread.id,
        history.turns.nextCursor == cursor ? null : history.turns.nextCursor,
      );
      return older.isNotEmpty;
    } catch (error) {
      if (_closed ||
          generation != _readGeneration ||
          selectedThread?.id != thread.id) {
        return false;
      }
      olderTurnsError = '$error';
      return false;
    } finally {
      if (!_closed &&
          generation == _readGeneration &&
          selectedThread?.id == thread.id) {
        loadingOlderTurns = false;
        _notify();
      }
    }
  }

  void _resetTurnPagination() {
    _turnPaginationThreadId = null;
    _olderTurnsCursor = null;
    _summaryTurnIds.clear();
    _turnItemPages.clear();
    loadingOlderTurns = false;
    olderTurnsError = null;
  }

  void _setTurnPagination(String threadId, String? cursor) {
    final normalized = cursor?.trim();
    _turnPaginationThreadId = threadId;
    _olderTurnsCursor = normalized == null || normalized.isEmpty
        ? null
        : normalized;
    olderTurnsError = null;
  }

  void _markSummaryTurns(Iterable<CodexTurn> values) {
    _summaryTurnIds.addAll(values.map((turn) => turn.id));
  }

  List<CodexTurn> _restoreHistoryTurns(CodexHistoryPage history) {
    _markSummaryTurns(history.turns.data);
    _mergeHistoryItemPages(history);
    return history.turns.data.reversed
        .map((turn) {
          final page = _turnItemPages[turn.id];
          return page == null
              ? turn
              : _turnWith(
                  turn,
                  items: _composeTurnItems(turn.items, page.items),
                );
        })
        .toList(growable: false);
  }

  bool _mergeHistoryItemPages(CodexHistoryPage history) {
    var changed = false;
    for (final turn in history.turns.data) {
      final response = history.itemPages[turn.id];
      if (response == null || !_summaryTurnIds.contains(turn.id)) continue;
      final page = _turnItemPages.putIfAbsent(
        turn.id,
        () => _CodexTurnItemPageState(summaryItems: turn.items),
      );
      final previous = (page.started, page.nextCursor, page.error);
      final incoming = response.data
          .where((entry) => entry.turnId == turn.id)
          .map((entry) => entry.item)
          .toList(growable: false)
          .reversed
          .toList(growable: false);
      final existingIds = page.items.map(_threadItemId).toSet();
      final overlaps = incoming.any(
        (item) => existingIds.contains(_threadItemId(item)),
      );
      // Preserve the older-page cursor when the refreshed tail overlaps. If
      // a background gap exceeds one page, let pagination fill that gap too.
      if (!page.started || !overlaps) {
        page.nextCursor = _normalizedNextCursor(response.nextCursor, null);
        page.prependBeforeItemId = incoming.isEmpty
            ? null
            : _threadItemId(incoming.first);
      }
      page
        ..summaryItems = turn.items
        ..items = _mergeThreadItems(page.items, incoming, prepend: false)
        ..started = true
        ..error = null;
      if (previous != (page.started, page.nextCursor, page.error)) {
        changed = true;
      }
    }
    return changed;
  }

  /// Loads one user-requested page of full items for a single persisted turn.
  /// Pages are independent from the scroll-driven turn summary cursor.
  Future<bool> loadTurnItems(String turnId) async {
    final thread = selectedThread;
    final turnIndex = turns.indexWhere((turn) => turn.id == turnId);
    if (_closed || thread == null || turnIndex < 0) return false;
    if (!_summaryTurnIds.contains(turnId)) return false;

    final page = _turnItemPages.putIfAbsent(
      turnId,
      () => _CodexTurnItemPageState(summaryItems: turns[turnIndex].items),
    );
    if (page.loading || (page.started && page.nextCursor == null)) return false;

    final cursor = page.started ? page.nextCursor : null;
    final generation = _readGeneration;
    page
      ..loading = true
      ..error = null;
    _notify();
    try {
      final response = await connection.listThreadItems(
        CodexThreadItemsListParams(
          cursor: cursor == null ? null : CodexThreadItemsListCursor(cursor),
          limit: codexThreadTurnItemsPageSize,
          sortDirection: CodexSortDirection.desc,
          threadId: thread.id,
          turnId: turnId,
        ),
      );
      if (_closed ||
          generation != _readGeneration ||
          selectedThread?.id != thread.id ||
          !identical(_turnItemPages[turnId], page)) {
        return false;
      }

      final incoming = response.data
          .where((entry) => entry.turnId == turnId)
          .map((entry) => entry.item)
          .toList(growable: false)
          .reversed
          .toList(growable: false);
      final anchor = page.items.indexWhere(
        (item) => _threadItemId(item) == page.prependBeforeItemId,
      );
      final insertionIndex = anchor < 0 ? 0 : anchor;
      page
        ..items = _mergeThreadItems(
          _mergeThreadItems(
            page.items.take(insertionIndex).toList(growable: false),
            incoming,
            prepend: false,
          ),
          page.items.skip(insertionIndex).toList(growable: false),
          prepend: false,
        )
        ..started = true
        ..nextCursor = _normalizedNextCursor(response.nextCursor, cursor)
        ..error = null;
      if (incoming.isNotEmpty) {
        page.prependBeforeItemId = _threadItemId(incoming.first);
      }

      final currentIndex = turns.indexWhere((turn) => turn.id == turnId);
      if (currentIndex < 0) return false;
      final current = turns[currentIndex];
      final updated = _turnWith(
        current,
        items: _composeTurnItems(page.summaryItems, page.items),
      );
      turns = [
        ...turns.take(currentIndex),
        updated,
        ...turns.skip(currentIndex + 1),
      ];
      final updatedThread = codexThreadWithTurns(selectedThread!, turns);
      selectedThread = updatedThread;
      _threads[thread.id] = updatedThread;
      _rebuildCatalog();
      return incoming.isNotEmpty;
    } catch (error) {
      if (_closed ||
          generation != _readGeneration ||
          selectedThread?.id != thread.id ||
          !identical(_turnItemPages[turnId], page)) {
        return false;
      }
      page.error = '$error';
      return false;
    } finally {
      if (!_closed && identical(_turnItemPages[turnId], page)) {
        page.loading = false;
        _notify();
      }
    }
  }

  /// Opens a thread that is already subscribed on this app-server connection.
  /// This is used by ephemeral forks, whose `thread/fork` response is the
  /// authoritative initial state and must not be followed by `thread/read` or
  /// `thread/resume`.
  void openSubscribedConversation(CodexThreadForkResponse response) {
    _openSubscribedConversation(
      thread: response.thread,
      model: response.model,
      reasoningEffort: response.reasoningEffort,
      activePermissionProfile: response.activePermissionProfile,
    );
  }

  /// Opens a thread restored and subscribed by `thread/resume`.
  void openResumedConversation(
    CodexThreadResumeResponse response, {
    CodexHistoryPage? history,
  }) {
    _openSubscribedConversation(
      thread: response.thread,
      history: history,
      model: response.model,
      reasoningEffort: response.reasoningEffort,
      activePermissionProfile: response.activePermissionProfile,
    );
  }

  /// Opens a new thread that is already subscribed by `thread/start`.
  void openStartedConversation(CodexThreadStartResponse response) {
    _openSubscribedConversation(
      thread: response.thread,
      model: response.model,
      reasoningEffort: response.reasoningEffort,
      activePermissionProfile: response.activePermissionProfile,
    );
  }

  /// Rebuilds an evicted local session from a bounded snapshot while keeping
  /// the app-server subscription owned by the registry unchanged.
  void openHydratedConversation(CodexThread thread, CodexHistoryPage history) {
    _openConversation(thread: thread, history: history, resumed: false);
  }

  /// Applies a newer persisted snapshot without resetting transient composer,
  /// approval, or queue state.
  ///
  /// A visible persisted thread can be changed by another Codex client. Those
  /// changes arrive through a file watch rather than this connection's normal
  /// turn notifications, so the newest bounded page is merged into any older
  /// pages the user has already loaded.
  void refreshPersistedSnapshot(CodexThread thread, CodexHistoryPage history) {
    if (_closed || selectedThread?.id != thread.id) return;
    _flushPendingDeltas();

    final recent = history.turns.data.reversed.toList(growable: false);
    final previouslySummaryTurnIds = Set<String>.of(_summaryTurnIds);
    final recentIds = recent.map((turn) => turn.id).toSet();
    final currentById = {for (final turn in turns) turn.id: turn};
    _summaryTurnIds.addAll(
      recent
          .where(
            (turn) =>
                currentById[turn.id] == null ||
                previouslySummaryTurnIds.contains(turn.id),
          )
          .map((turn) => turn.id),
    );
    final pagesChanged = _mergeHistoryItemPages(history);
    final firstOverlap = turns.indexWhere(
      (turn) => recentIds.contains(turn.id),
    );
    final merged = <CodexTurn>[
      if (firstOverlap < 0) ...turns else ...turns.take(firstOverlap),
      for (final persisted in recent)
        _preferPersistedTurn(
          currentById[persisted.id],
          persisted,
          wasSummary: previouslySummaryTurnIds.contains(persisted.id),
        ),
      if (firstOverlap >= 0)
        ...turns
            .skip(firstOverlap)
            .where((turn) => !recentIds.contains(turn.id)),
    ];
    final seen = <String>{};
    final deduplicated = merged
        .where((turn) => seen.add(turn.id))
        .toList(growable: false);
    final pagination = (
      _turnPaginationThreadId,
      _olderTurnsCursor,
      olderTurnsError,
    );
    if (firstOverlap <= 0) {
      _setTurnPagination(thread.id, history.turns.nextCursor);
    }
    // Compare the merged history, not the incoming page: local streaming items
    // and previously loaded pages can differ from the server's summary.
    final sameTurns =
        turns.length == deduplicated.length &&
        turns.asMap().entries.every((entry) {
          final next = deduplicated[entry.key];
          return identical(entry.value, next) ||
              _sameData.equals(entry.value.toJson(), next.toJson());
        });
    final sameThread =
        sameTurns &&
        _sameData.equals(
          selectedThread!.toJson()..remove('turns'),
          thread.toJson()..remove('turns'),
        );
    if (!sameThread) {
      if (!sameTurns) turns = deduplicated;
      final refreshed = codexThreadWithTurns(thread, turns);
      _threads[thread.id] = refreshed;
      selectedThread = refreshed;
    } else if (!pagesChanged &&
        pagination ==
            (_turnPaginationThreadId, _olderTurnsCursor, olderTurnsError)) {
      return;
    }
    _notify();
  }

  CodexTurn _preferPersistedTurn(
    CodexTurn? current,
    CodexTurn persisted, {
    required bool wasSummary,
  }) {
    if (current != null) {
      if (current.status != CodexTurnStatus.inProgress &&
          persisted.status == CodexTurnStatus.inProgress) {
        return current;
      }
      // A resumed conversation receives authoritative live item events.
      // Its rollout snapshot can lag behind those events during a turn.
      if (current.status == CodexTurnStatus.inProgress &&
          isThreadResumed(selectedThread!.id)) {
        return _turnWith(persisted, items: current.items);
      }
    }
    final page = _turnItemPages[persisted.id];
    if (page != null) {
      page.summaryItems = persisted.items;
      return _turnWith(
        persisted,
        items: _composeTurnItems(page.summaryItems, page.items),
      );
    }
    if (current == null) return persisted;
    if (!wasSummary) {
      // A turn created by this live subscription already has its complete
      // streamed items. Refresh its persisted metadata without replacing that
      // richer content with the summary projection.
      return _turnWith(persisted, items: current.items);
    }
    if (persisted.status != CodexTurnStatus.inProgress) return persisted;

    // A local delta notification may race slightly ahead of the rollout file.
    // Keep the richer in-progress representation until the persisted snapshot
    // catches up, preventing streamed text from briefly moving backwards.
    return jsonEncode(current.toJson()).length >
            jsonEncode(persisted.toJson()).length
        ? current
        : persisted;
  }

  void _openSubscribedConversation({
    required CodexThread thread,
    CodexHistoryPage? history,
    required String model,
    required CodexReasoningEffort? reasoningEffort,
    required CodexActivePermissionProfile? activePermissionProfile,
  }) {
    _openConversation(
      thread: thread,
      history: history,
      resumed: true,
      model: model,
      reasoningEffort: reasoningEffort,
      activePermissionProfile: activePermissionProfile,
    );
  }

  void _openConversation({
    required CodexThread thread,
    required bool resumed,
    CodexHistoryPage? history,
    String? model,
    CodexReasoningEffort? reasoningEffort,
    CodexActivePermissionProfile? activePermissionProfile,
  }) {
    if (_closed) return;
    _resetTurnPagination();
    final loadedTurns = history == null
        ? thread.turns
        : _restoreHistoryTurns(history);
    final openedThread = history == null
        ? thread
        : codexThreadWithTurns(thread, loadedTurns);
    _threads[openedThread.id] = openedThread;
    if (resumed) _resumedThreads[openedThread.id] = openedThread;
    selectedThread = openedThread;
    turns = loadedTurns;
    if (history != null) {
      _setTurnPagination(openedThread.id, history.turns.nextCursor);
    }
    readingThreadId = null;
    readError = null;
    _failedReadThreadId = null;
    goal = null;
    goalError = null;
    activePlan = null;
    awaitingPlanDecisionItemId = null;
    activeDiff = null;
    sendError = null;
    queuedMessages = const [];
    _serverRequests.clear();
    pendingServerRequests = const [];
    if (model != null) selectedModelId = model;
    if (reasoningEffort != null) {
      selectedReasoningEffort = reasoningEffort.value;
    }
    if (activePermissionProfile != null) {
      selectedPermissionId = activePermissionProfile.id;
    }
    _notify();
    unawaited(_loadModels());
    unawaited(_loadCollaborationModes());
    unawaited(_loadThreadConfiguration(openedThread));
  }

  /// Starts and opens a new thread rooted in [project].
  Future<bool> createThreadForProject(CodexProject project) async {
    if (_closed || creatingProjectId != null || creatingProjectlessThread) {
      return false;
    }
    final insertBeforeThreadId = selectedThread?.id;
    creatingProjectId = project.id;
    createThreadError = null;
    _notify();
    try {
      final response = await connection.startThread(
        CodexThreadStartParams(
          cwd: project.roots.firstOrNull?.path.value,
          projectId: project.id,
          model: selectedModel?.model,
          permissions: selectedPermissionId,
        ),
      );
      if (_closed) return false;
      final thread = response.thread;
      _threads[thread.id] = thread;
      _resumedThreads[thread.id] = thread;
      _recordThreadPlacement(thread.id, insertBeforeThreadId, replace: true);
      selectedThread = thread;
      turns = thread.turns;
      readingThreadId = null;
      readError = null;
      _failedReadThreadId = null;
      goal = null;
      goalError = null;
      activePlan = null;
      awaitingPlanDecisionItemId = null;
      activeDiff = null;
      sendError = null;
      queuedMessages = const [];
      _serverRequests.clear();
      pendingServerRequests = const [];
      if (!_modelSelectionTouched) {
        selectedModelId = models
            .where(
              (candidate) =>
                  candidate.model == response.model ||
                  candidate.id == response.model,
            )
            .firstOrNull
            ?.id;
      }
      if (!_effortSelectionTouched) {
        selectedReasoningEffort = response.reasoningEffort?.value;
      }
      if (!_permissionSelectionTouched) {
        selectedPermissionId = response.activePermissionProfile?.id;
      }
      _rebuildCatalog();
      _notify();
      unawaited(_loadThreadConfiguration(thread));
      didOpenStartedThread(response);
      return true;
    } catch (error) {
      if (!_closed) createThreadError = '$error';
      return false;
    } finally {
      if (!_closed && creatingProjectId == project.id) {
        creatingProjectId = null;
        _notify();
      }
    }
  }

  /// Starts and opens a new thread without assigning it to a project.
  Future<bool> createProjectlessThread() async {
    if (_closed || creatingProjectId != null || creatingProjectlessThread) {
      return false;
    }
    final insertBeforeThreadId = selectedThread?.id;
    creatingProjectlessThread = true;
    createThreadError = null;
    _notify();
    try {
      final response = await connection.startThread(
        CodexThreadStartParams(
          model: selectedModel?.model,
          permissions: selectedPermissionId,
        ),
      );
      if (_closed) return false;
      final thread = response.thread;
      _threads[thread.id] = thread;
      _resumedThreads[thread.id] = thread;
      _recordThreadPlacement(thread.id, insertBeforeThreadId, replace: true);
      selectedThread = thread;
      turns = thread.turns;
      readingThreadId = null;
      readError = null;
      _failedReadThreadId = null;
      goal = null;
      goalError = null;
      activePlan = null;
      awaitingPlanDecisionItemId = null;
      activeDiff = null;
      sendError = null;
      queuedMessages = const [];
      _serverRequests.clear();
      pendingServerRequests = const [];
      if (!_modelSelectionTouched) {
        selectedModelId = models
            .where(
              (candidate) =>
                  candidate.model == response.model ||
                  candidate.id == response.model,
            )
            .firstOrNull
            ?.id;
      }
      if (!_effortSelectionTouched) {
        selectedReasoningEffort = response.reasoningEffort?.value;
      }
      if (!_permissionSelectionTouched) {
        selectedPermissionId = response.activePermissionProfile?.id;
      }
      _rebuildCatalog();
      _notify();
      unawaited(_loadThreadConfiguration(thread));
      didOpenStartedThread(response);
      return true;
    } catch (error) {
      if (!_closed) createThreadError = '$error';
      return false;
    } finally {
      if (!_closed) {
        creatingProjectlessThread = false;
        _notify();
      }
    }
  }

  void clearCreateThreadError() {
    if (createThreadError == null) return;
    createThreadError = null;
    _notify();
  }

  /// Forks the selected thread through [lastTurnId], then opens the new
  /// in-memory thread returned by app-server.
  Future<bool> forkThreadAtTurn(String lastTurnId) async {
    final delegate = _forkThreadDelegate;
    if (delegate != null) {
      if (_closed || forkingTurnId != null) return false;
      forkingTurnId = lastTurnId;
      forkError = null;
      _notify();
      try {
        return await delegate(lastTurnId);
      } catch (error) {
        if (!_closed) forkError = '$error';
        return false;
      } finally {
        if (!_closed && forkingTurnId == lastTurnId) {
          forkingTurnId = null;
          _notify();
        }
      }
    }
    final source = selectedThread;
    if (_closed || source == null || forkingTurnId != null) return false;
    final turn = turns
        .where((candidate) => candidate.id == lastTurnId)
        .firstOrNull;
    if (turn?.status == CodexTurnStatus.inProgress) {
      forkError = 'Wait for this turn to finish before forking it.';
      _notify();
      return false;
    }

    forkingTurnId = lastTurnId;
    forkError = null;
    _notify();
    try {
      final response = await connection.forkThread(
        CodexThreadForkParams(
          threadId: source.id,
          lastTurnId: lastTurnId,
          excludeTurns: true,
        ),
      );
      if (_closed) return false;
      await _openForkedThread(response, source: source);
      return true;
    } catch (error) {
      if (!_closed) forkError = '$error';
      return false;
    } finally {
      if (!_closed && forkingTurnId == lastTurnId) {
        forkingTurnId = null;
        _notify();
      }
    }
  }

  /// Forks the whole selected thread after a writer conflict and resends the
  /// original composer message in the new thread.
  Future<bool> forkThreadAndSubmitMessage(
    String text,
    List<CodexPendingAttachment> attachments, [
    List<CodexComposerReference> references = const [],
  ]) async {
    if (text.trim().isEmpty && attachments.isEmpty && references.isEmpty) {
      return false;
    }
    final message = CodexQueuedMessage(
      id: 'queued-${++_queueSequence}',
      text: text,
      attachments: List.unmodifiable(attachments),
      references: List.unmodifiable(references),
    );
    final delegate = _forkThreadForSendDelegate;
    if (delegate != null) {
      if (_closed || sending) return false;
      sending = true;
      sendError = null;
      sendFailureKind = null;
      _notify();
      try {
        return await delegate(message);
      } catch (error) {
        if (!_closed) sendError = 'Could not continue in a new thread: $error';
        return false;
      } finally {
        if (!_closed) {
          sending = false;
          _notify();
        }
      }
    }
    return _forkThreadAndSubmitMessage(message);
  }

  Future<bool> _forkThreadAndSubmitMessage(CodexQueuedMessage message) async {
    final source = selectedThread;
    if (_closed || source == null || sending || forkingTurnId != null) {
      return false;
    }
    final forkName = nextCodexForkThreadName(
      source,
      _threads.values.followedBy(catalog.allThreads),
    );
    sending = true;
    sendError = null;
    sendFailureKind = null;
    _notify();
    try {
      final response = await connection.forkThread(
        CodexThreadForkParams(threadId: source.id, excludeTurns: true),
      );
      if (_closed) return false;

      var openedResponse = response;
      try {
        await connection.setThreadName(response.thread.id, forkName);
        openedResponse = CodexThreadForkResponse.fromJson({
          ...response.toJson(),
          'thread': codexThreadWithName(response.thread, forkName).toJson(),
        });
      } catch (_) {
        // The fork is still usable if the optional display-name update fails.
      }
      if (_closed) return false;
      final target = await _openForkedThread(openedResponse, source: source);
      if (target._closed || target.selectedThread?.id != response.thread.id) {
        return false;
      }
      sending = false;
      _notify();
      return await target._sendMessageNow(message, steer: false);
    } catch (error) {
      if (!_closed) sendError = 'Could not continue in a new thread: $error';
      return false;
    } finally {
      if (!_closed && sending) {
        sending = false;
        _notify();
      }
    }
  }

  Future<CodexConversationState> _openForkedThread(
    CodexThreadForkResponse response, {
    required CodexThread source,
  }) async {
    final thread = response.thread;
    _threads[thread.id] = thread;
    _resumedThreads[thread.id] = thread;
    _recordThreadPlacement(thread.id, source.id, replace: true);
    selectedThread = thread;
    turns = thread.turns;
    readingThreadId = null;
    readError = null;
    _failedReadThreadId = null;
    goal = null;
    goalError = null;
    activePlan = null;
    awaitingPlanDecisionItemId = null;
    activeDiff = null;
    sendError = null;
    sendFailureKind = null;
    queuedMessages = const [];
    _serverRequests.clear();
    pendingServerRequests = const [];
    if (!_modelSelectionTouched) {
      selectedModelId = models
          .where(
            (candidate) =>
                candidate.model == response.model ||
                candidate.id == response.model,
          )
          .firstOrNull
          ?.id;
    }
    if (!_effortSelectionTouched) {
      selectedReasoningEffort = response.reasoningEffort?.value;
    }
    if (!_permissionSelectionTouched) {
      selectedPermissionId = response.activePermissionProfile?.id;
    }
    _rebuildCatalog();
    _notify();
    unawaited(_loadThreadConfiguration(thread));
    final target = didOpenForkedThread(response);
    // Fork establishes the subscription, but omits the potentially huge history.
    // Reuse the bounded initial page, cursor, and retry handling used on open.
    await target.readThread(thread.id);
    return target;
  }

  /// Hook for a catalog-owning subclass to adopt a newly started session.
  @protected
  void didOpenStartedThread(CodexThreadStartResponse response) {}

  /// Hook for a catalog-owning subclass to adopt a newly forked session.
  @protected
  CodexConversationState didOpenForkedThread(
    CodexThreadForkResponse response,
  ) => this;

  void configureForkThreadDelegate(CodexForkThreadDelegate? delegate) {
    _forkThreadDelegate = delegate;
  }

  void configureForkThreadForSendDelegate(
    CodexForkThreadForSendDelegate? delegate,
  ) {
    _forkThreadForSendDelegate = delegate;
  }

  void configureResumeThreadForSendDelegate(
    CodexResumeThreadForSendDelegate? delegate,
  ) {
    _resumeThreadForSendDelegate = delegate;
  }

  void selectModel(String modelId) {
    _modelSelectionTouched = true;
    _effortSelectionTouched = true;
    _preferredModelId = modelId;
    _onModelSelected?.call(modelId);
    if (selectedModelId == modelId) return;
    selectedModelId = modelId;
    final model = selectedModel;
    selectedReasoningEffort = model?.defaultReasoningEffort.value;
    _preferredReasoningEffort = selectedReasoningEffort;
    _onReasoningEffortSelected?.call(selectedReasoningEffort);
    _notify();
  }

  void configureModelPreference({
    String? preferredModelId,
    ValueChanged<String?>? onSelected,
  }) {
    _preferredModelId = preferredModelId?.trim().isEmpty == true
        ? null
        : preferredModelId;
    _onModelSelected = onSelected;
    if (models.isNotEmpty) _applyPreferredModel(models);
  }

  void selectReasoningEffort(String effort) {
    final normalized = effort.trim();
    if (normalized.isEmpty) return;
    _effortSelectionTouched = true;
    _preferredReasoningEffort = normalized;
    _onReasoningEffortSelected?.call(normalized);
    if (selectedReasoningEffort == normalized) return;
    selectedReasoningEffort = normalized;
    _notify();
  }

  void configureReasoningEffortPreference({
    String? preferredReasoningEffort,
    ValueChanged<String?>? onSelected,
    VoidCallback? onInvalidated,
  }) {
    final normalized = preferredReasoningEffort?.trim();
    _preferredReasoningEffort = normalized == null || normalized.isEmpty
        ? null
        : normalized;
    _onReasoningEffortSelected = onSelected;
    _onReasoningEffortPreferenceInvalidated = onInvalidated;
    if (models.isNotEmpty) _applyPreferredReasoningEffort();
  }

  void selectPermissionProfile(String? profileId) {
    final normalized = profileId?.trim();
    final value = normalized == null || normalized.isEmpty ? null : normalized;
    _permissionSelectionTouched = true;
    _hasPermissionPreference = true;
    _preferredPermissionId = value;
    _onPermissionSelected?.call(value);
    if (selectedPermissionId == value) return;
    selectedPermissionId = value;
    _notify();
  }

  void configurePermissionPreference({
    required bool hasPreference,
    String? preferredPermissionId,
    ValueChanged<String?>? onSelected,
    VoidCallback? onInvalidated,
  }) {
    final normalized = preferredPermissionId?.trim();
    _hasPermissionPreference = hasPreference;
    _preferredPermissionId = normalized == null || normalized.isEmpty
        ? null
        : normalized;
    _onPermissionSelected = onSelected;
    _onPermissionPreferenceInvalidated = onInvalidated;
    if (hasPreference) {
      // Apply the persisted id optimistically so a project can create its
      // first thread before a cwd-scoped permission list has been loaded.
      _permissionSelectionTouched = true;
      selectedPermissionId = _preferredPermissionId;
    }
    if (hasPreference && permissionProfiles.isNotEmpty) {
      _applyPreferredPermission(permissionProfiles);
    }
  }

  void setGoalMode(bool enabled) {
    if (!supports(CodexConversationFeature.goals)) return;
    if (goalModeEnabled == enabled) return;
    goalModeEnabled = enabled;
    _notify();
  }

  void setPlanMode(bool enabled) {
    if (planModeEnabled == enabled &&
        (enabled || awaitingPlanDecisionItemId == null)) {
      return;
    }
    planModeEnabled = enabled;
    if (!enabled) awaitingPlanDecisionItemId = null;
    _notify();
  }

  Future<bool> implementCurrentPlan() async {
    final wasEnabled = planModeEnabled;
    final pendingItemId = awaitingPlanDecisionItemId;
    setPlanMode(false);
    final accepted = await submitMessage(
      'Implement this plan.',
      const <CodexPendingAttachment>[],
    );
    if (!accepted && wasEnabled) {
      planModeEnabled = true;
      awaitingPlanDecisionItemId = pendingItemId;
      _notify();
    }
    return accepted;
  }

  Future<bool> reviseCurrentPlan(String instructions) async {
    if (instructions.trim().isEmpty) return false;
    final pendingItemId = awaitingPlanDecisionItemId;
    setPlanMode(true);
    awaitingPlanDecisionItemId = null;
    _notify();
    final accepted = await submitMessage(
      instructions,
      const <CodexPendingAttachment>[],
    );
    if (!accepted) {
      awaitingPlanDecisionItemId = pendingItemId;
      _notify();
    }
    return accepted;
  }

  void skipCurrentPlan() => setPlanMode(false);

  void setQueueing(bool enabled) {
    if (queueMessagesWhileActive == enabled) return;
    if (enabled && !supportsMessageQueue) return;
    queueMessagesWhileActive = enabled;
    _notify();
  }

  Future<void> _loadThreadConfiguration(CodexThread thread) async {
    await Future.wait([
      _loadPermissionProfiles(thread),
      if (supports(CodexConversationFeature.goals)) _loadGoal(thread.id),
      _loadSkills(thread),
      _loadPlugins(thread),
      refreshQueue(),
    ]);
  }

  Future<void> _loadCollaborationModes() async {
    try {
      final response = await connection.listCollaborationModes();
      if (_closed) return;
      collaborationModes = List.unmodifiable(response.data);
      _notify();
    } catch (_) {
      if (_closed) return;
      collaborationModes = const [];
      _notify();
    }
  }

  Future<void> _loadSkills(CodexThread thread) async {
    final cwd = thread.cwd.value.trim();
    try {
      final response = await connection.listSkills(
        CodexSkillsListParams(cwds: cwd.isEmpty ? null : [cwd]),
      );
      if (_closed || selectedThread?.id != thread.id) return;
      final entries = cwd.isEmpty
          ? response.data
          : response.data.where((entry) => entry.cwd == cwd);
      skills = List.unmodifiable(
        entries
            .expand((entry) => entry.skills)
            .where((skill) => skill.enabled)
            .fold(<String, CodexSkillMetadata>{}, (values, skill) {
              values[skill.path.value] = skill;
              return values;
            })
            .values,
      );
      _notify();
    } catch (_) {
      if (_closed || selectedThread?.id != thread.id) return;
      skills = const [];
      _notify();
    }
  }

  Future<void> _loadPlugins(CodexThread thread) async {
    final cwd = thread.cwd.value.trim();
    try {
      final response = await connection.listPlugins(
        CodexPluginListParams(
          cwds: cwd.isEmpty ? null : [CodexV2AbsolutePathBuf(cwd)],
        ),
      );
      if (_closed || selectedThread?.id != thread.id) return;
      plugins = List.unmodifiable(
        response.marketplaces
            .expand((marketplace) => marketplace.plugins)
            .where((plugin) => plugin.enabled && plugin.installed)
            .fold(<String, CodexPluginSummary>{}, (values, plugin) {
              values[plugin.id] = plugin;
              return values;
            })
            .values,
      );
      _notify();
    } catch (_) {
      if (_closed || selectedThread?.id != thread.id) return;
      plugins = const [];
      _notify();
    }
  }

  Future<void> _loadModels() async {
    final loaded = <CodexModel>[];
    final cursors = <String>{};
    String? cursor;
    try {
      while (true) {
        final response = await connection.listModels(
          CodexModelListParams(
            cursor: cursor,
            includeHidden: false,
            limit: 100,
          ),
        );
        loaded.addAll(response.data.where((model) => !model.hidden));
        final next = response.nextCursor;
        if (next == null || next.isEmpty || !cursors.add(next)) break;
        cursor = next;
      }
      if (_closed) return;
      models = List.unmodifiable(loaded);
      if (loaded.isNotEmpty) _applyPreferredModel(loaded);
      if (selectedModelId == null || selectedModel == null) {
        final preferred = loaded.where((model) => model.isDefault).firstOrNull;
        final model = preferred ?? loaded.firstOrNull;
        selectedModelId = model?.id;
        selectedReasoningEffort = model?.defaultReasoningEffort.value;
      }
      _applyPreferredReasoningEffort();
      configurationError = null;
      _notify();
    } catch (error) {
      if (_closed) return;
      configurationError = 'Could not load models: $error';
      _notify();
    }
  }

  void _applyPreferredModel(List<CodexModel> loaded) {
    final preferredId = _preferredModelId;
    if (preferredId == null) return;
    final preferred = loaded
        .where((model) => model.id == preferredId || model.model == preferredId)
        .firstOrNull;
    if (preferred == null) {
      _preferredModelId = null;
      _onModelSelected?.call(null);
      return;
    }
    _modelSelectionTouched = true;
    _effortSelectionTouched = true;
    selectedModelId = preferred.id;
    selectedReasoningEffort = preferred.defaultReasoningEffort.value;
  }

  void _applyPreferredReasoningEffort() {
    final preferred = _preferredReasoningEffort;
    final model = selectedModel;
    if (preferred == null || model == null) return;
    if (model.supportedReasoningEfforts.any(
      (option) => option.reasoningEffort.value == preferred,
    )) {
      _effortSelectionTouched = true;
      selectedReasoningEffort = preferred;
      return;
    }
    _preferredReasoningEffort = null;
    selectedReasoningEffort = model.defaultReasoningEffort.value;
    _onReasoningEffortPreferenceInvalidated?.call();
  }

  Future<void> _loadPermissionProfiles(CodexThread thread) async {
    final loaded = <CodexPermissionProfileSummary>[];
    final cursors = <String>{};
    String? cursor;
    try {
      while (true) {
        final cwd = thread.cwd.value.trim();
        final response = await connection.listPermissionProfiles(
          CodexPermissionProfileListParams(
            cursor: cursor,
            cwd: cwd.isEmpty ? null : cwd,
            limit: 100,
          ),
        );
        loaded.addAll(response.data);
        final next = response.nextCursor;
        if (next == null || next.isEmpty || !cursors.add(next)) break;
        cursor = next;
      }
      if (_closed || selectedThread?.id != thread.id) return;
      permissionProfiles = List.unmodifiable(loaded);
      if (_hasPermissionPreference) {
        _applyPreferredPermission(loaded);
      } else if (selectedPermissionId != null &&
          !loaded.any(
            (profile) => profile.id == selectedPermissionId && profile.allowed,
          )) {
        selectedPermissionId = null;
      }
      _notify();
    } catch (error) {
      if (_closed || selectedThread?.id != thread.id) return;
      permissionProfiles = const [];
      configurationError = 'Could not load permission profiles: $error';
      _notify();
    }
  }

  void _applyPreferredPermission(List<CodexPermissionProfileSummary> loaded) {
    if (!_hasPermissionPreference) return;
    final preferredId = _preferredPermissionId;
    if (preferredId == null) {
      _permissionSelectionTouched = true;
      selectedPermissionId = null;
      return;
    }
    if (loaded.any((profile) => profile.id == preferredId && profile.allowed)) {
      _permissionSelectionTouched = true;
      selectedPermissionId = preferredId;
      return;
    }
    _hasPermissionPreference = false;
    _preferredPermissionId = null;
    _permissionSelectionTouched = false;
    selectedPermissionId = null;
    _onPermissionPreferenceInvalidated?.call();
  }

  Future<void> _loadGoal(String threadId) async {
    goalLoading = true;
    goalError = null;
    _notify();
    try {
      final response = await connection.getThreadGoal(threadId);
      if (_closed || selectedThread?.id != threadId) return;
      goal = response.goal;
    } catch (error) {
      if (_closed || selectedThread?.id != threadId) return;
      goalError = '$error';
    } finally {
      if (!_closed && selectedThread?.id == threadId) {
        goalLoading = false;
        _notify();
      }
    }
  }

  Future<bool> saveGoal({
    required String objective,
    int? tokenBudget,
    CodexThreadGoalStatus status = CodexThreadGoalStatus.active,
  }) async {
    final threadId = selectedThread?.id;
    if (!supports(CodexConversationFeature.goals) ||
        threadId == null ||
        goalLoading ||
        objective.trim().isEmpty) {
      return false;
    }
    goalLoading = true;
    goalError = null;
    _notify();
    try {
      final response = await connection.setThreadGoal(
        CodexThreadGoalSetParams(
          threadId: threadId,
          objective: objective.trim(),
          status: status,
          tokenBudget: tokenBudget,
        ),
      );
      if (!_closed && selectedThread?.id == threadId) goal = response.goal;
      return true;
    } catch (error) {
      if (!_closed && selectedThread?.id == threadId) goalError = '$error';
      return false;
    } finally {
      if (!_closed && selectedThread?.id == threadId) {
        goalLoading = false;
        _notify();
      }
    }
  }

  Future<void> clearGoal() async {
    final threadId = selectedThread?.id;
    if (!supports(CodexConversationFeature.goals) ||
        threadId == null ||
        goalLoading) {
      return;
    }
    goalLoading = true;
    goalError = null;
    _notify();
    try {
      await connection.clearThreadGoal(threadId);
      if (!_closed && selectedThread?.id == threadId) goal = null;
    } catch (error) {
      if (!_closed && selectedThread?.id == threadId) goalError = '$error';
    } finally {
      if (!_closed && selectedThread?.id == threadId) {
        goalLoading = false;
        _notify();
      }
    }
  }

  Future<bool> submitMessage(
    String text,
    List<CodexPendingAttachment> attachments, [
    List<CodexComposerReference> references = const [],
  ]) async {
    if (text.trim().isEmpty && attachments.isEmpty && references.isEmpty) {
      return false;
    }
    final message = CodexQueuedMessage(
      id: 'queued-${++_queueSequence}',
      text: text,
      attachments: List.unmodifiable(attachments),
      references: List.unmodifiable(references),
    );
    if (supportsMessageQueue &&
        queueMessagesWhileActive &&
        (activeTurn != null || projectedExternalActiveTurn != null)) {
      return _addQueuedMessage(message);
    }
    return _sendMessageNow(message, steer: activeTurn != null);
  }

  bool _queueContextIsCurrent(String threadId, int epoch) =>
      !_closed &&
      selectedThread?.id == threadId &&
      _connectionGeneration == epoch;

  Future<void> refreshQueue({bool showLoading = true}) async {
    final thread = selectedThread;
    if (_closed || thread == null) return;
    final generation = ++_queueLoadGeneration;
    final epoch = _connectionGeneration;
    if (thread.ephemeral) {
      if (queuedMessages.isEmpty && !queueLoading && queueError == null) return;
      queuedMessages = const [];
      queueLoading = false;
      queueError = null;
      _notify();
      return;
    }
    if (showLoading) {
      queueLoading = true;
      _notify();
    }
    final previousError = queueError;
    var changed = false;
    try {
      final messages = <CodexQueuedMessage>[];
      final cursors = <String>{};
      String? cursor;
      while (true) {
        final response = await connection.listThreadQueue(
          CodexThreadQueueListParams(
            threadId: thread.id,
            cursor: cursor,
            limit: 100,
          ),
        );
        if (!_queueContextIsCurrent(thread.id, epoch) ||
            generation != _queueLoadGeneration) {
          return;
        }
        messages.addAll(response.data.map(CodexQueuedMessage.fromSubmission));
        final next = response.nextCursor;
        if (next == null || next.isEmpty) break;
        if (!cursors.add(next)) {
          throw StateError('Repeated thread/queue/list cursor');
        }
        cursor = next;
      }
      if (!_sameQueue(queuedMessages, messages)) {
        queuedMessages = List.unmodifiable(messages);
        changed = true;
      }
      queueError = null;
    } catch (error) {
      if (_queueContextIsCurrent(thread.id, epoch) &&
          generation == _queueLoadGeneration) {
        queueError = '$error';
      }
    } finally {
      if (_queueContextIsCurrent(thread.id, epoch) &&
          generation == _queueLoadGeneration) {
        final shouldNotify =
            changed || queueLoading || previousError != queueError;
        queueLoading = false;
        if (shouldNotify) _notify();
      }
    }
  }

  Future<bool> _mutateQueue(
    Future<void> Function(String threadId, int epoch) operation,
  ) async {
    final thread = selectedThread;
    if (_closed || thread == null || thread.ephemeral || queueBusy) {
      return false;
    }
    final epoch = _connectionGeneration;
    queueBusy = true;
    queueError = null;
    _queueLoadGeneration++; // In-flight list responses predate this mutation.
    _notify();
    try {
      await operation(thread.id, epoch);
      if (_queueContextIsCurrent(thread.id, epoch)) await refreshQueue();
      return true;
    } catch (error) {
      if (_queueContextIsCurrent(thread.id, epoch)) {
        // A different client may have consumed or deleted the item. Refresh the
        // snapshot, but keep the mutation failure visible after that refresh.
        await refreshQueue();
        if (_queueContextIsCurrent(thread.id, epoch)) queueError = '$error';
      }
      return false;
    } finally {
      if (!_closed) {
        queueBusy = false;
        _notify();
      }
    }
  }

  Future<bool> _addQueuedMessage(CodexQueuedMessage message) =>
      _mutateQueue((threadId, epoch) async {
        final input = await _prepareInputs(message);
        if (!_queueContextIsCurrent(threadId, epoch)) {
          throw StateError('Thread changed while preparing queued input');
        }
        await connection.addThreadQueue(
          CodexThreadQueueAddParams(
            threadId: threadId,
            clientUserMessageId: _nextClientUserMessageId(),
            input: input,
          ),
        );
      });

  Future<bool> deleteQueuedMessage(String messageId) =>
      _mutateQueue((threadId, _) async {
        await connection.deleteThreadQueue(
          CodexThreadQueueDeleteParams(
            threadId: threadId,
            queuedSubmissionId: messageId,
          ),
        );
      });

  Future<bool> updateQueuedMessage(String messageId, String text) async {
    final message = queuedMessages
        .where((item) => item.id == messageId)
        .firstOrNull;
    if (message?.serverInput == null) return false;
    final input = <CodexUserInput>[
      if (text.trim().isNotEmpty) CodexTextUserInput(text: text),
      ...message!.serverInput!.where((item) => item is! CodexTextUserInput),
    ];
    if (input.isEmpty) return false;
    return _mutateQueue((threadId, _) async {
      await connection.updateThreadQueue(
        CodexThreadQueueUpdateParams(
          threadId: threadId,
          queuedSubmissionId: messageId,
          input: input,
        ),
      );
    });
  }

  Future<bool> moveQueuedMessage(String messageId, int offset) async {
    final ids = queuedMessages.map((item) => item.id).toList();
    final index = ids.indexOf(messageId);
    final target = index + offset;
    if (index < 0 || target < 0 || target >= ids.length) return false;
    ids.removeAt(index);
    ids.insert(target, messageId);
    return _mutateQueue((threadId, _) async {
      await connection.reorderThreadQueue(
        CodexThreadQueueReorderParams(
          threadId: threadId,
          queuedSubmissionIds: ids,
        ),
      );
    });
  }

  Future<bool> startQueuedMessage(String messageId) async {
    if (activeTurn != null || projectedExternalActiveTurn != null) return false;
    return _mutateQueue((threadId, epoch) async {
      await ensureThreadResumedForSend(threadId);
      if (!_queueContextIsCurrent(threadId, epoch)) {
        throw StateError('Thread changed before starting queued input');
      }
      final response = await connection.startThreadQueue(
        CodexThreadQueueStartParams(
          threadId: threadId,
          queuedSubmissionId: messageId,
        ),
      );
      if (_queueContextIsCurrent(threadId, epoch)) _upsertTurn(response.turn);
    });
  }

  Future<bool> _sendMessageNow(
    CodexQueuedMessage message, {
    required bool steer,
  }) async {
    final thread = selectedThread;
    if (_closed || thread == null || sending) return false;
    if (projectedExternalActiveTurn != null) {
      sendFailureKind = null;
      sendError = 'This thread is active in another Codex session.';
      _notify();
      return false;
    }
    String? optimisticItemId;
    String? optimisticTurnId;
    sending = true;
    sendError = null;
    sendFailureKind = null;
    _notify();
    try {
      final input = await _prepareInputs(message);
      await ensureThreadResumedForSend(thread.id);
      if (projectedExternalActiveTurn != null) {
        sendFailureKind = null;
        sendError = 'This thread is active in another Codex session.';
        return false;
      }
      final active = activeTurn;
      if (steer && active != null) {
        final clientUserMessageId = _nextClientUserMessageId();
        optimisticItemId = 'optimistic-$clientUserMessageId';
        optimisticTurnId = active.id;
        _upsertItem(
          active.id,
          CodexUserMessageThreadItem(
            clientId: clientUserMessageId,
            content: input,
            id: optimisticItemId,
          ),
        );
        _notify();
        await connection.steerTurn(
          CodexTurnSteerParams(
            clientUserMessageId: clientUserMessageId,
            expectedTurnId: active.id,
            input: input,
            threadId: thread.id,
          ),
        );
      } else {
        final response = await connection.startTurn(
          CodexTurnStartParams(
            threadId: thread.id,
            input: input,
            model: selectedModel?.model,
            effort: selectedReasoningEffort == null
                ? null
                : CodexReasoningEffort(selectedReasoningEffort!),
            permissions: selectedPermissionId,
            collaborationMode: _collaborationMode(),
          ),
        );
        _upsertTurn(response.turn);
        _useFirstMessageAsThreadPreview(thread.id, message.text);
      }
      return true;
    } catch (error) {
      if (!_closed) {
        if (optimisticItemId != null && optimisticTurnId != null) {
          _removeItem(optimisticTurnId, optimisticItemId);
        }
        _recordSendError(error);
      }
      return false;
    } finally {
      if (!_closed) {
        sending = false;
        _notify();
      }
    }
  }

  void _recordSendError(Object error) {
    sendFailureKind = _codexSendFailureKind(error);
    sendError = sendFailureKind == CodexSendFailureKind.activeWriter
        ? 'This thread already has an active writer.'
        : '$error';
  }

  String _nextClientUserMessageId() =>
      'motif-${DateTime.now().microsecondsSinceEpoch}-'
      '${++_clientUserMessageSequence}';

  Future<List<CodexUserInput>> _prepareInputs(
    CodexQueuedMessage message,
  ) async {
    final inputs = <CodexUserInput>[];
    for (final reference in message.references) {
      inputs.add(switch (reference.kind) {
        CodexComposerReferenceKind.skill => CodexSkillUserInput(
          name: reference.name,
          path: reference.path,
        ),
        CodexComposerReferenceKind.plugin => CodexMentionUserInput(
          name: reference.name,
          path: reference.path,
        ),
      });
    }
    final filePaths = <String>[];
    for (final attachment in message.attachments) {
      final remotePath = await _uploadAttachment(attachment);
      if (attachment.isImage) {
        inputs.add(CodexLocalImageUserInput(path: remotePath));
      } else {
        filePaths.add(remotePath);
      }
    }
    final sections = <String>[];
    final text = message.text.trim();
    if (text.isNotEmpty) sections.add(text);
    if (filePaths.isNotEmpty) {
      sections.add(
        'Attached files:\n${filePaths.map((path) => '- $path').join('\n')}',
      );
    }
    if (sections.isNotEmpty) {
      inputs.insert(0, CodexTextUserInput(text: sections.join('\n\n')));
    }
    return inputs;
  }

  CodexCollaborationMode? _collaborationMode() {
    if (!planModeEnabled) return null;
    final mask = collaborationModes
        .where((candidate) => candidate.mode == CodexModeKind.plan)
        .firstOrNull;
    final model = mask?.model ?? selectedModel?.model ?? selectedModelId;
    if (model == null || model.isEmpty) return null;
    final maskEffort = mask?.reasoningEffort;
    return CodexCollaborationMode(
      mode: CodexModeKind.plan,
      settings: CodexSettings(
        model: model,
        reasoningEffort: maskEffort is CodexReasoningEffort
            ? maskEffort
            : selectedReasoningEffort == null
            ? null
            : CodexReasoningEffort(selectedReasoningEffort!),
      ),
    );
  }

  Future<String> _uploadAttachment(CodexPendingAttachment attachment) async {
    final initialize = connection.state.response;
    if (initialize == null) throw StateError('Codex is not initialized');
    final root = _joinCodexPath(
      initialize.codexHome.value,
      '.motif-attachments',
    );
    if (!_attachmentDirectoryReady) {
      await connection.createDirectory(root);
      _attachmentDirectoryReady = true;
    }
    final name = _safeAttachmentName(attachment.name);
    final path = _joinCodexPath(
      root,
      '${DateTime.now().microsecondsSinceEpoch}-${++_attachmentSequence}-$name',
    );
    await connection.writeFile(path, base64Encode(attachment.bytes));
    return path;
  }

  Future<Uint8List> readRemoteFile(String path, {bool refresh = false}) {
    if (refresh) _remoteFileCache.remove(path);
    return _remoteFileCache.putIfAbsent(path, () async {
      final response = await connection.readFile(path);
      return base64Decode(response.dataBase64);
    });
  }

  Future<void> interruptActiveTurn() async {
    final threadId = selectedThread?.id;
    final turn = activeTurn;
    if (threadId == null || turn == null) return;
    try {
      await connection.interruptTurn(threadId, turn.id);
    } catch (error) {
      sendError = '$error';
      _notify();
    }
  }

  Future<void> answerQuestionnaire(
    CodexItemToolRequestUserInputRequest request,
    Map<String, List<String>> answers,
  ) async {
    await connection.respondToServerRequest(
      request.id,
      CodexToolRequestUserInputResponse(
        answers: answers.map(
          (id, values) =>
              MapEntry(id, CodexToolRequestUserInputAnswer(answers: values)),
        ),
      ),
    );
    _removeServerRequest(request.id);
  }

  Future<void> answerCommandApproval(
    CodexItemCommandExecutionRequestApprovalRequest request,
    Object decision,
  ) async {
    await connection.respondToServerRequest(
      request.id,
      CodexCommandExecutionRequestApprovalResponse(
        decision: CodexCommandExecutionApprovalDecision(decision),
      ),
    );
    _removeServerRequest(request.id);
  }

  Future<void> answerFileApproval(
    CodexItemFileChangeRequestApprovalRequest request,
    Object decision,
  ) async {
    await connection.respondToServerRequest(
      request.id,
      CodexFileChangeRequestApprovalResponse(
        decision: CodexFileChangeApprovalDecision(decision),
      ),
    );
    _removeServerRequest(request.id);
  }

  Future<void> answerPermissionsApproval(
    CodexItemPermissionsRequestApprovalRequest request, {
    required bool allow,
    required CodexPermissionGrantScope scope,
  }) async {
    await connection.respondToServerRequest(
      request.id,
      CodexPermissionsRequestApprovalResponse(
        permissions: allow
            ? CodexGrantedPermissionProfile.fromJson(
                request.params.permissions.toJson(),
              )
            : const CodexGrantedPermissionProfile(),
        scope: scope,
      ),
    );
    _removeServerRequest(request.id);
  }

  /// Lazily resumes a thread for the future message-send path.
  ///
  /// Repeated or concurrent sends on the same connection share the first
  /// resume. A reconnect clears this cache because subscriptions belong to the
  /// app-server connection that performed the resume.
  Future<CodexThread> ensureThreadResumedForSend(String threadId) {
    final delegate = _resumeThreadForSendDelegate;
    if (delegate != null) return delegate(threadId);
    return _ensureThreadResumedForSend(threadId);
  }

  Future<CodexThread> _ensureThreadResumedForSend(String threadId) {
    if (_closed) {
      return Future<CodexThread>.error(
        StateError('Codex service state is closed'),
      );
    }
    final resumed = _resumedThreads[threadId];
    if (resumed != null) return Future<CodexThread>.value(resumed);
    return _pendingThreadResumes.putIfAbsent(
      threadId,
      () => _resumeThreadForSend(threadId),
    );
  }

  void _forgetResumedThread(String threadId) {
    _resumedThreads.remove(threadId);
    _pendingThreadResumes.remove(threadId);
  }

  Future<CodexThread> _resumeThreadForSend(String threadId) async {
    try {
      final response = await connection.resumeThread(threadId);
      if (_closed) throw StateError('Codex service state is closed');
      final thread = response.thread;
      if (!_modelSelectionTouched) {
        selectedModelId = models
            .where(
              (candidate) =>
                  candidate.model == response.model ||
                  candidate.id == response.model,
            )
            .firstOrNull
            ?.id;
      }
      if (!_effortSelectionTouched) {
        selectedReasoningEffort = response.reasoningEffort?.value;
        final restoredEffort = selectedReasoningEffort?.trim();
        if (restoredEffort != null && restoredEffort.isNotEmpty) {
          _preferredReasoningEffort = restoredEffort;
          _onReasoningEffortSelected?.call(restoredEffort);
        }
      }
      if (!_permissionSelectionTouched) {
        selectedPermissionId = response.activePermissionProfile?.id;
      }
      _resumedThreads[thread.id] = thread;
      _threads[thread.id] = thread;
      if (selectedThread?.id == thread.id) selectedThread = thread;
      _rebuildCatalog();
      _notify();
      return thread;
    } finally {
      _pendingThreadResumes.remove(threadId);
    }
  }

  // Pin order is a desktop UI preference, not a project assignment. App-server
  // does not expose it; no project data is read from this private preferences file.
  Future<List<String>> _readPinnedThreadIds(String codexHome) async {
    try {
      final response = await connection.readFile(
        _joinCodexPath(codexHome, '.codex-global-state.json'),
      );
      final value = jsonDecode(utf8.decode(base64Decode(response.dataBase64)));
      if (value is! Map || value['pinned-thread-ids'] is! List) return const [];
      return (value['pinned-thread-ids'] as List).whereType<String>().toList();
    } catch (_) {
      return const [];
    }
  }

  void _onConnectionChanged() {
    if (_closed) return;
    final state = connection.state;
    if (state.phase != CodexConnectionPhase.connected) {
      _connectionGeneration++;
      _refreshGeneration++;
      _projectsGeneration++;
      for (final page in [
        timelinePage,
        projectsPage,
        projectlessPage,
        ..._projectThreadPages.values,
        ..._legacyProjectThreadPages.values,
      ]) {
        page.loading = false;
      }
      _queueLoadGeneration++;
      queueLoading = false;
      if (recoverOnReconnect &&
          _loadedInitializeResponse != null &&
          selectedThread != null) {
        _recoverSelectedThreadOnConnect = true;
      }
      _readGeneration++;
      readingThreadId = null;
      _resetTurnPagination();
      _loadedInitializeResponse = null;
      _resumedThreads.clear();
      _pendingThreadResumes.clear();
      _serverRequests.clear();
      pendingServerRequests = const [];
      activePlan = null;
      awaitingPlanDecisionItemId = null;
      activeDiff = null;
      _attachmentDirectoryReady = false;
      _remoteFileCache.clear();
      _notify();
      return;
    }
    final response = state.response;
    if (response != null && !identical(response, _loadedInitializeResponse)) {
      final connectionGeneration = ++_connectionGeneration;
      final threadId = _recoverSelectedThreadOnConnect
          ? selectedThread?.id
          : null;
      final readGeneration = _readGeneration;
      _recoverSelectedThreadOnConnect = false;
      _resumedThreads.clear();
      _pendingThreadResumes.clear();
      _loadedInitializeResponse = response;
      unawaited(_loadModels());
      unawaited(_loadCollaborationModes());
      unawaited(
        refreshCatalog(
          showLoading: true,
          useStateDbOnly: true,
          loadTimeline: shouldLoadTimelineOnConnect?.call() ?? true,
        ),
      );
      unawaited(refreshQueue());
      if (threadId != null) {
        unawaited(
          _recoverSelectedThreadAfterReconnect(
            threadId,
            connectionGeneration: connectionGeneration,
            readGeneration: readGeneration,
          ),
        );
      }
    }
    _notify();
  }

  Future<void> _recoverSelectedThreadAfterReconnect(
    String threadId, {
    required int connectionGeneration,
    required int readGeneration,
  }) async {
    try {
      // Resume only restores this connection's live subscription. Persisted
      // turn summaries are fetched separately so tool output cannot inflate
      // the resume response itself.
      final response = await connection.resumeThread(threadId);
      if (_closed ||
          connection.state.phase != CodexConnectionPhase.connected ||
          connectionGeneration != _connectionGeneration ||
          readGeneration != _readGeneration ||
          selectedThread?.id != threadId) {
        return;
      }
      final history = await loadCodexHistoryPage(
        connection: connection,
        threadId: threadId,
        cursor: response.turnsBackwardsCursor,
      );
      if (_closed ||
          connection.state.phase != CodexConnectionPhase.connected ||
          connectionGeneration != _connectionGeneration ||
          readGeneration != _readGeneration ||
          selectedThread?.id != threadId) {
        return;
      }
      _resetTurnPagination();
      final loadedTurns = _restoreHistoryTurns(history);
      final thread = codexThreadWithTurns(response.thread, loadedTurns);
      _resumedThreads[thread.id] = thread;
      _threads[thread.id] = thread;
      selectedThread = thread;
      turns = loadedTurns;
      _setTurnPagination(thread.id, history.turns.nextCursor);
      readError = null;
      _failedReadThreadId = null;
      _rebuildCatalog();
      _notify();
      unawaited(_loadThreadConfiguration(thread));
    } catch (error) {
      if (_closed ||
          connectionGeneration != _connectionGeneration ||
          readGeneration != _readGeneration ||
          selectedThread?.id != threadId) {
        return;
      }
      _failedReadThreadId = threadId;
      readError = '$error';
      _notify();
    }
  }

  void applyTypedMessage(CodexJsonEncodable message) {
    if (_closed) return;
    if (!_isDeltaNotification(message)) _flushPendingDeltas();
    switch (message) {
      case CodexThreadQueueChangedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        unawaited(refreshQueue());
        return;

      case CodexProjectChangedNotification2():
        unawaited(refreshProjects());
        return;
      case CodexThreadProjectUpdatedNotification2(:final params):
        final current = _threads[params.threadId];
        if (current != null) {
          final updated = CodexThread.fromJson({
            ...current.toJson(),
            'projectId': params.projectId,
          });
          _threads[params.threadId] = updated;
          if (_resumedThreads.containsKey(params.threadId)) {
            _resumedThreads[params.threadId] = updated;
          }
        }

      case CodexThreadStartedNotification2(:final params):
        _removedCatalogThreadIds.remove(params.thread.id);
        timelinePage.threadIds.add(params.thread.id);
        if (!params.thread.ephemeral) {
          if (!_threads.containsKey(params.thread.id)) {
            _recordThreadPlacement(params.thread.id, selectedThread?.id);
          }
          _threads[params.thread.id] = params.thread;
        }
      case CodexThreadStatusChangedNotification2(:final params):
        final current = _threads[params.threadId];
        if (current != null) {
          _threads[params.threadId] = codexThreadWithStatus(
            current,
            params.status,
          );
        }
      case CodexThreadNameUpdatedNotification2(:final params):
        final current = _threads[params.threadId];
        if (current != null) {
          _threads[params.threadId] = codexThreadWithName(
            current,
            params.threadName,
          );
        }
      case CodexThreadArchivedNotification2(:final params):
        _removeThread(params.threadId);
      case CodexThreadDeletedNotification2(:final params):
        _removeThread(params.threadId);
      case CodexThreadUnarchivedNotification2(:final params):
        _removedCatalogThreadIds.remove(params.threadId);
        if (!_threads.containsKey(params.threadId)) {
          unawaited(refreshCatalog(showLoading: false));
        }
      case CodexThreadClosedNotification2(:final params):
        // Closing unloads a thread from app-server memory; its persisted
        // catalog entry remains available and must stay in the sidebar.
        final threadId = params.threadId;
        _resumedThreads.remove(threadId);
        _pendingThreadResumes.remove(threadId);
        break;
      case CodexThreadGoalUpdatedNotification2(:final params)
          when supports(CodexConversationFeature.goals) &&
              params.threadId == selectedThread?.id:
        goal = params.goal;
        goalError = null;
        _notify();
        return;
      case CodexThreadGoalClearedNotification2(:final params)
          when supports(CodexConversationFeature.goals) &&
              params.threadId == selectedThread?.id:
        goal = null;
        goalError = null;
        _notify();
        return;
      case CodexTurnStartedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        _upsertTurn(params.turn);
        _notify();
        return;
      case CodexTurnCompletedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        _completeTurn(params.turn);
        if (planModeEnabled) {
          final completed = turns
              .where((turn) => turn.id == params.turn.id)
              .firstOrNull;
          awaitingPlanDecisionItemId = completed?.items
              .whereType<CodexPlanThreadItem>()
              .where((item) => item.text.trim().isNotEmpty)
              .lastOrNull
              ?.id;
        }
        activePlan = null;
        activeDiff = null;
        _notify();
        unawaited(refreshQueue());
        return;
      case CodexTurnPlanUpdatedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        activePlan = params;
        _notify();
        return;
      case CodexTurnDiffUpdatedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        activeDiff = params.diff;
        _notify();
        return;
      case CodexItemStartedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        final startedId = _threadItemId(params.item);
        if (startedId != null) _streamingItemIds.add(startedId);
        _upsertItem(params.turnId, params.item);
        _notify();
        return;
      case CodexItemCompletedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        final completedId = _threadItemId(params.item);
        if (completedId != null) _streamingItemIds.remove(completedId);
        _upsertItem(params.turnId, params.item);
        final completedItem = params.item;
        if (planModeEnabled && completedItem is CodexPlanThreadItem) {
          awaitingPlanDecisionItemId = completedItem.id;
        }
        _notify();
        return;
      case CodexItemAgentMessageDeltaNotification(:final params)
          when params.threadId == selectedThread?.id:
        _queueDelta(
          threadId: params.threadId,
          turnId: params.turnId,
          itemId: params.itemId,
          kind: _CodexDeltaKind.agent,
          delta: params.delta,
        );
        return;
      case CodexItemPlanDeltaNotification(:final params)
          when params.threadId == selectedThread?.id:
        _queueDelta(
          threadId: params.threadId,
          turnId: params.turnId,
          itemId: params.itemId,
          kind: _CodexDeltaKind.plan,
          delta: params.delta,
        );
        return;
      case CodexItemCommandExecutionOutputDeltaNotification(:final params)
          when params.threadId == selectedThread?.id:
        _queueDelta(
          threadId: params.threadId,
          turnId: params.turnId,
          itemId: params.itemId,
          kind: _CodexDeltaKind.command,
          delta: params.delta,
        );
        return;
      case CodexItemReasoningSummaryTextDeltaNotification(:final params)
          when params.threadId == selectedThread?.id:
        _queueDelta(
          threadId: params.threadId,
          turnId: params.turnId,
          itemId: params.itemId,
          kind: _CodexDeltaKind.reasoningSummary,
          index: params.summaryIndex,
          delta: params.delta,
        );
        return;
      case CodexItemReasoningTextDeltaNotification(:final params)
          when params.threadId == selectedThread?.id:
        _queueDelta(
          threadId: params.threadId,
          turnId: params.turnId,
          itemId: params.itemId,
          kind: _CodexDeltaKind.reasoningContent,
          index: params.contentIndex,
          delta: params.delta,
        );
        return;
      case CodexItemToolRequestUserInputRequest(:final id, :final params)
          when params.threadId == selectedThread?.id:
        _addServerRequest(id, message);
        return;
      case CodexItemCommandExecutionRequestApprovalRequest(
            :final id,
            :final params,
          )
          when params.threadId == selectedThread?.id:
        _addServerRequest(id, message);
        return;
      case CodexItemFileChangeRequestApprovalRequest(:final id, :final params)
          when params.threadId == selectedThread?.id:
        _addServerRequest(id, message);
        return;
      case CodexItemPermissionsRequestApprovalRequest(:final id, :final params)
          when params.threadId == selectedThread?.id:
        _addServerRequest(id, message);
        return;
      case CodexServerRequestResolvedNotification2(:final params)
          when params.threadId == selectedThread?.id:
        _removeServerRequest(params.requestId);
        return;
      default:
        return;
    }
    _rebuildCatalog();
    _syncSelectedThread();
    _notify();
  }

  void _removeThread(String threadId) {
    _removedCatalogThreadIds.add(threadId);
    _pinnedThreadIds = _pinnedThreadIds.where((id) => id != threadId).toList();
    for (final page in [
      timelinePage,
      projectlessPage,
      ..._projectThreadPages.values,
      ..._legacyProjectThreadPages.values,
    ]) {
      page.threadIds.remove(threadId);
    }
    _forgetThreadPlacement(threadId);
    _threads.remove(threadId);
    _resumedThreads.remove(threadId);
    _pendingThreadResumes.remove(threadId);
    if (selectedThread?.id == threadId) {
      selectedThread = null;
      turns = const [];
      _resetTurnPagination();
      goal = null;
      activePlan = null;
      awaitingPlanDecisionItemId = null;
      activeDiff = null;
      queuedMessages = const [];
      _serverRequests.clear();
      pendingServerRequests = const [];
    }
  }

  void _upsertTurn(CodexTurn turn) {
    final index = turns.indexWhere((candidate) => candidate.id == turn.id);
    final updated = turns.toList(growable: true);
    if (index == -1) {
      updated.add(turn);
    } else {
      final existing = updated[index];
      updated[index] = _turnWith(
        turn,
        items: turn.items.isEmpty ? existing.items : turn.items,
      );
    }
    turns = List.unmodifiable(updated);
  }

  void _completeTurn(CodexTurn completed) {
    final existing = turns
        .where((candidate) => candidate.id == completed.id)
        .firstOrNull;
    _upsertTurn(
      _turnWith(
        completed,
        items: completed.items.isEmpty ? existing?.items : completed.items,
      ),
    );
  }

  void _queueDelta({
    required String threadId,
    required String turnId,
    required String itemId,
    required _CodexDeltaKind kind,
    required String delta,
    int index = -1,
  }) {
    if (delta.isEmpty) return;
    _streamingItemIds.add(itemId);
    final key = (
      threadId: threadId,
      turnId: turnId,
      itemId: itemId,
      kind: kind,
      index: index,
    );
    _pendingDeltas.putIfAbsent(key, StringBuffer.new).write(delta);
    _deltaFlushTimer ??= Timer(deltaFlushInterval, _flushPendingDeltas);
  }

  void _flushPendingDeltas() {
    _deltaFlushTimer?.cancel();
    _deltaFlushTimer = null;
    if (_pendingDeltas.isEmpty || _closed) {
      _pendingDeltas.clear();
      return;
    }
    final pending = Map<_CodexDeltaKey, StringBuffer>.of(_pendingDeltas);
    _pendingDeltas.clear();
    observationTransaction(() {
      _applyingDeltas = true;
      try {
        for (final entry in pending.entries) {
          final key = entry.key;
          if (key.threadId != selectedThread?.id) continue;
          final before = _findItem(key.turnId, key.itemId);
          final delta = entry.value.toString();
          switch (key.kind) {
            case _CodexDeltaKind.agent:
              _appendAgentDelta(key.turnId, key.itemId, delta);
              break;
            case _CodexDeltaKind.plan:
              _appendPlanDelta(key.turnId, key.itemId, delta);
              break;
            case _CodexDeltaKind.command:
              _appendCommandDelta(key.turnId, key.itemId, delta);
              break;
            case _CodexDeltaKind.reasoningSummary:
              _appendReasoningDelta(
                key.turnId,
                key.itemId,
                key.index,
                delta,
                summary: true,
              );
              break;
            case _CodexDeltaKind.reasoningContent:
              _appendReasoningDelta(
                key.turnId,
                key.itemId,
                key.index,
                delta,
                summary: false,
              );
              break;
          }
          final after = _findItem(key.turnId, key.itemId);
          final structureChanged =
              before != null &&
              after != null &&
              _itemDefinesTextBoundary(before) !=
                  _itemDefinesTextBoundary(after);
          if (after != null) {
            _syncItemViewModel(
              after,
              turnId: key.turnId,
              structureChanged: structureChanged,
            );
          }
        }
      } finally {
        _applyingDeltas = false;
      }
      viewModel.streamRevision++;
    });
  }

  CodexThreadItem? _findItem(String turnId, String itemId) {
    final turn = turns.where((candidate) => candidate.id == turnId).firstOrNull;
    if (turn == null) return null;
    for (final item in turn.items) {
      if (_threadItemId(item) == itemId) return item;
    }
    return null;
  }

  void _upsertItem(String turnId, CodexThreadItem item) {
    _updateTurnItems(turnId, (items) {
      final updated = items.toList(growable: true);
      var index = updated.indexWhere(
        (candidate) => _threadItemId(candidate) == _threadItemId(item),
      );
      if (index == -1 && item is CodexUserMessageThreadItem) {
        final clientId = item.clientId;
        if (clientId != null) {
          index = updated.indexWhere(
            (candidate) =>
                candidate is CodexUserMessageThreadItem &&
                candidate.clientId == clientId,
          );
        }
      }
      if (index == -1) {
        updated.add(item);
      } else {
        updated[index] = item;
      }
      return updated;
    });
  }

  void _removeItem(String turnId, String itemId) {
    _updateTurnItems(
      turnId,
      (items) => items
          .where((candidate) => _threadItemId(candidate) != itemId)
          .toList(growable: false),
    );
  }

  void _appendAgentDelta(String turnId, String itemId, String delta) {
    _replaceItem(turnId, itemId, (item) {
      if (item is! CodexAgentMessageThreadItem) return item;
      return CodexAgentMessageThreadItem(
        id: item.id,
        memoryCitation: item.memoryCitation,
        phase: item.phase,
        text: '${item.text}$delta',
      );
    });
  }

  void _appendPlanDelta(String turnId, String itemId, String delta) {
    _replaceItem(turnId, itemId, (item) {
      if (item is! CodexPlanThreadItem) return item;
      return CodexPlanThreadItem(id: item.id, text: '${item.text}$delta');
    });
  }

  void _appendCommandDelta(String turnId, String itemId, String delta) {
    _replaceItem(turnId, itemId, (item) {
      if (item is! CodexCommandExecutionThreadItem) return item;
      return CodexCommandExecutionThreadItem(
        aggregatedOutput: '${item.aggregatedOutput ?? ''}$delta',
        command: item.command,
        commandActions: item.commandActions,
        cwd: item.cwd,
        durationMs: item.durationMs,
        exitCode: item.exitCode,
        id: item.id,
        pluginId: item.pluginId,
        processId: item.processId,
        scriptPath: item.scriptPath,
        source: item.source,
        status: item.status,
      );
    });
  }

  void _appendReasoningDelta(
    String turnId,
    String itemId,
    int index,
    String delta, {
    required bool summary,
  }) {
    _replaceItem(turnId, itemId, (item) {
      if (item is! CodexReasoningThreadItem) return item;
      final values = List<String>.of(
        summary ? item.summary ?? const [] : item.content ?? const [],
      );
      while (values.length <= index) {
        values.add('');
      }
      values[index] = '${values[index]}$delta';
      return CodexReasoningThreadItem(
        id: item.id,
        summary: summary ? values : item.summary,
        content: summary ? item.content : values,
      );
    });
  }

  void _replaceItem(
    String turnId,
    String itemId,
    CodexThreadItem Function(CodexThreadItem item) replace,
  ) {
    _updateTurnItems(turnId, (items) {
      final updated = items.toList(growable: true);
      final index = updated.indexWhere(
        (candidate) => _threadItemId(candidate) == itemId,
      );
      if (index != -1) updated[index] = replace(updated[index]);
      return updated;
    });
  }

  void _updateTurnItems(
    String turnId,
    List<CodexThreadItem> Function(List<CodexThreadItem> items) update,
  ) {
    final turnIndex = turns.indexWhere((turn) => turn.id == turnId);
    if (turnIndex == -1) return;
    final updatedTurns = turns.toList(growable: true);
    final turn = updatedTurns[turnIndex];
    updatedTurns[turnIndex] = _turnWith(turn, items: update(turn.items));
    turns = List.unmodifiable(updatedTurns);
  }

  void _addServerRequest(CodexV2RequestId id, CodexServerRequest request) {
    _serverRequests[_requestKey(id)] = request;
    pendingServerRequests = List.unmodifiable(_serverRequests.values);
    _notify();
  }

  void _removeServerRequest(CodexV2RequestId id) {
    _serverRequests.remove(_requestKey(id));
    pendingServerRequests = List.unmodifiable(_serverRequests.values);
    _notify();
  }

  void _rebuildCatalog() {
    catalog = buildCodexCatalog(
      _threads.values,
      _projects,
      pinnedThreadIds: _pinnedThreadIds,
      selectedProjectId: selectedThread?.projectId,
      insertBeforeByThreadId: _insertBeforeByThreadId,
      projectsComplete:
          !catalogPaginationEnabled ||
          (projectsPage.started && !projectsPage.hasMore),
    );
  }

  void _useFirstMessageAsThreadPreview(String threadId, String message) {
    final preview = message.trim();
    final current = _threads[threadId];
    if (preview.isEmpty || current == null) return;
    if (current.name?.trim().isNotEmpty == true ||
        current.preview.trim().isNotEmpty) {
      return;
    }
    final updated = codexThreadWithPreview(current, preview);
    _threads[threadId] = updated;
    if (selectedThread?.id == threadId) selectedThread = updated;
    _rebuildCatalog();
  }

  void _recordThreadPlacement(
    String threadId,
    String? insertBeforeThreadId, {
    bool replace = false,
  }) {
    if (threadId == insertBeforeThreadId) return;
    if (!replace && _insertBeforeByThreadId.containsKey(threadId)) return;
    _insertBeforeByThreadId[threadId] = insertBeforeThreadId;
  }

  void _forgetThreadPlacement(String threadId) {
    final hadPlacement = _insertBeforeByThreadId.containsKey(threadId);
    final replacementAnchor = _insertBeforeByThreadId.remove(threadId);
    for (final placement in _insertBeforeByThreadId.entries.toList()) {
      if (placement.value == threadId) {
        _insertBeforeByThreadId[placement.key] = hadPlacement
            ? replacementAnchor
            : null;
      }
    }
  }

  void _syncSelectedThread() {
    final id = selectedThread?.id;
    // A list snapshot can omit a directly opened notification target (for
    // example, a newly created or archived thread). Absence from the catalog
    // must not undo navigation. Explicit removals clear it in _removeThread.
    if (id != null) selectedThread = _threads[id] ?? selectedThread;
  }

  CodexItemViewModel itemViewModel(CodexThreadItem item) {
    final id = _threadItemId(item);
    if (id == null) {
      return CodexItemViewModel(item: item, structuralItem: item);
    }
    return _itemViewModelsById.putIfAbsent(
      id,
      () => CodexItemViewModel(
        item: item,
        structuralItem: item,
        streaming: _streamingItemIds.contains(id),
      ),
    );
  }

  CodexItemViewModel? observedItemViewModel(CodexThreadItem item) {
    final id = _threadItemId(item);
    return id == null ? null : _itemViewModelsById[id];
  }

  void _syncItemViewModel(
    CodexThreadItem item, {
    String? turnId,
    bool structureChanged = false,
  }) {
    final model = itemViewModel(item);
    model.item = item;
    model.streaming = _streamingItemIds.contains(_threadItemId(item));
    if (!structureChanged) return;
    model.structuralItem = item;
    final turnModel = viewModel.turns
        .where((candidate) => candidate.id == turnId)
        .firstOrNull;
    if (turnModel == null) return;
    final index = turnModel.items.indexOf(model);
    if (index != -1) {
      // The model identity stays stable for item-scoped observers, while the
      // list mutation invalidates only the structural sliver builder.
      turnModel.items.replaceRange(index, index + 1, [model]);
    }
  }

  void _syncTurnsViewModel() {
    final selectedId = selectedThread?.id;
    if (_viewModelThreadId != selectedId) {
      _viewModelThreadId = selectedId;
      _deltaFlushTimer?.cancel();
      _deltaFlushTimer = null;
      _pendingDeltas.clear();
      _streamingItemIds.clear();
      _itemViewModelsById.clear();
      viewModel.turns.clear();
    }

    final existingTurns = <String, CodexTurnViewModel>{
      for (final model in viewModel.turns) model.id: model,
    };
    final nextTurns = <CodexTurnViewModel>[];
    final nextItemsById = <String, CodexItemViewModel>{};

    observationTransaction(() {
      for (final turn in _turns) {
        final existingTurn = existingTurns[turn.id];
        final existingItems = <String, CodexItemViewModel>{};
        for (final model
            in existingTurn?.items ?? const <CodexItemViewModel>[]) {
          final id = _threadItemId(model.structuralItem);
          if (id != null) existingItems[id] = model;
        }
        final nextItems = <CodexItemViewModel>[];
        for (final item in turn.items) {
          final id = _threadItemId(item);
          final model = id == null ? null : existingItems[id];
          final nextModel =
              model ??
              CodexItemViewModel(
                item: item,
                structuralItem: item,
                streaming: id != null && _streamingItemIds.contains(id),
              );
          nextModel.structuralItem = item;
          nextModel.item = item;
          nextModel.streaming = id != null && _streamingItemIds.contains(id);
          if (id != null) nextItemsById[id] = nextModel;
          nextItems.add(nextModel);
        }

        final turnModel =
            existingTurn ??
            CodexTurnViewModel(
              id: turn.id,
              turn: turn,
              items: ObservableList<CodexItemViewModel>(),
            );
        turnModel.turn = turn;
        if (!_sameIdentities(turnModel.items, nextItems)) {
          turnModel.items.replaceRange(0, turnModel.items.length, nextItems);
        }
        nextTurns.add(turnModel);
      }

      _itemViewModelsById
        ..clear()
        ..addAll(nextItemsById);
      _streamingItemIds.removeWhere(
        (itemId) => !nextItemsById.containsKey(itemId),
      );
      if (!_sameIdentities(viewModel.turns, nextTurns)) {
        viewModel.turns.replaceRange(0, viewModel.turns.length, nextTurns);
      }
    });
  }

  void _syncViewModel() {
    observationTransaction(() {
      viewModel.connectionState = connectionState;
      viewModel.selectedThread = selectedThread;
      viewModel.readingThreadId = readingThreadId;

      final fingerprint = Object.hash(
        identityHashCode(catalog),
        catalogPhase,
        catalogError,
        _catalogPageRevision,
        creatingProjectId,
        creatingProjectlessThread,
        createThreadError,
        selectedThread?.id,
        readingThreadId,
      );
      if (_catalogFingerprint != fingerprint) {
        _catalogFingerprint = fingerprint;
        viewModel.catalogRevision++;
      }
    });
  }

  @override
  void notifyListeners() {
    if (_closed) return;
    _syncViewModel();
    super.notifyListeners();
  }

  void _notify() {
    notifyListeners();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _refreshGeneration++;
    _readGeneration++;
    _deltaFlushTimer?.cancel();
    _deltaFlushTimer = null;
    _externalActiveLeaseTimer?.cancel();
    _externalActiveLeaseTimer = null;
    _pendingDeltas.clear();
    await _typedSubscription?.cancel();
    connection.removeListener(_onConnectionChanged);
    await connectionLease.release(connection);
  }

  @override
  void dispose() {
    unawaited(close());
    super.dispose();
  }
}

enum CodexThreadSessionKind { persisted, sideChat }

final class CodexThreadHandle {
  CodexThreadHandle({
    required this.thread,
    required this.kind,
    required this.lastActivityAt,
    this.parentThreadId,
    this.subscribedEpoch,
  });

  CodexThread thread;
  final CodexThreadSessionKind kind;
  final String? parentThreadId;
  DateTime lastActivityAt;
  int? subscribedEpoch;
  bool wasSubscribed = false;
  bool writerActivity = false;
  DateTime? idleSince;
  Timer? evictionTimer;
  final Set<String> visibilityOwners = <String>{};
}

typedef CodexConversationSessionFactory =
    CodexConversationState Function(CodexThreadSessionKind kind);
typedef CodexGlobalMessageHandler = void Function(CodexJsonEncodable message);

/// Owns the lightweight handle and optional heavy conversation session for
/// every thread opened on one app-server connection.
final class CodexConversationRegistry extends ChangeNotifier {
  CodexConversationRegistry({
    required this.serverId,
    required this.connection,
    required this.sessionFactory,
    this.globalMessageHandler,
    this.idleRetention = const Duration(minutes: 5),
  }) : _connectionEpoch = connection.state.epoch {
    connection.addListener(_onConnectionChanged);
    _typedSubscription = connection.typedMessages.listen(
      _onTypedMessage,
      onError: (_) {},
    );
  }

  final String serverId;
  final CodexAppServerClient connection;
  final Duration idleRetention;
  final CodexConversationSessionFactory sessionFactory;
  final CodexGlobalMessageHandler? globalMessageHandler;
  final Map<String, CodexThreadHandle> _handles = {};
  final Map<String, CodexConversationState> _sessions = {};
  final Map<String, VoidCallback> _sessionListeners = {};
  final Map<String, Future<CodexConversationState>> _pendingSessions = {};
  final Map<String, Future<void>> _pendingWriterReleases = {};
  final Map<String, List<CodexJsonEncodable>> _pendingEvents = {};
  late final StreamSubscription<CodexJsonEncodable> _typedSubscription;
  int _connectionEpoch;
  bool _connectionWasInterrupted = false;
  bool _closed = false;

  Iterable<CodexThreadHandle> get handles => _handles.values;

  CodexThreadHandle? handleFor(String threadId) => _handles[threadId];

  CodexConversationState? sessionFor(String threadId) => _sessions[threadId];

  CodexThreadHandle registerThread(
    CodexThread thread, {
    required CodexThreadSessionKind kind,
    String? parentThreadId,
    bool subscribed = false,
  }) {
    final existing = _handles[thread.id];
    if (existing != null) {
      existing.thread = thread;
      existing.lastActivityAt = _threadActivityAt(thread);
      if (subscribed) {
        existing
          ..wasSubscribed = true
          ..subscribedEpoch = _currentConnectedEpoch;
      }
      return existing;
    }
    final handle = CodexThreadHandle(
      thread: thread,
      kind: kind,
      parentThreadId: parentThreadId,
      lastActivityAt: _threadActivityAt(thread),
      subscribedEpoch: subscribed ? _currentConnectedEpoch : null,
    )..wasSubscribed = subscribed;
    _handles[thread.id] = handle;
    notifyListeners();
    return handle;
  }

  CodexConversationState registerFork(
    CodexThreadForkResponse response, {
    required CodexThreadSessionKind kind,
    String? parentThreadId,
  }) {
    final handle = registerThread(
      response.thread,
      kind: kind,
      parentThreadId: parentThreadId,
      subscribed: true,
    );
    final session = _newSession(handle);
    session.openSubscribedConversation(response);
    _sessionChanged(handle, session);
    return session;
  }

  CodexConversationState registerStarted(CodexThreadStartResponse response) {
    final handle = registerThread(
      response.thread,
      kind: CodexThreadSessionKind.persisted,
      subscribed: true,
    );
    final session = _newSession(handle);
    session.openStartedConversation(response);
    _sessionChanged(handle, session);
    return session;
  }

  CodexConversationState registerHydrated(
    CodexThread thread,
    CodexHistoryPage history, {
    required CodexThreadSessionKind kind,
    String? parentThreadId,
  }) {
    final handle = registerThread(
      thread,
      kind: kind,
      parentThreadId: parentThreadId,
    );
    final session = _newSession(handle)
      ..openHydratedConversation(thread, history);
    _sessionChanged(handle, session);
    return session;
  }

  CodexConversationState? registerResumed(
    CodexThreadResumeResponse response, {
    required CodexThreadSessionKind kind,
    String? parentThreadId,
    bool createSession = true,
    CodexHistoryPage? history,
  }) {
    final handle = registerThread(
      response.thread,
      kind: kind,
      parentThreadId: parentThreadId,
      subscribed: true,
    );
    if (!createSession) return null;
    final session = _newSession(handle);
    session.openResumedConversation(response, history: history);
    _sessionChanged(handle, session);
    return session;
  }

  Future<CodexConversationState> ensureSession(String threadId) {
    final current = _sessions[threadId];
    if (current != null) return Future.value(current);
    final pending = _pendingSessions[threadId];
    if (pending != null) return pending;
    final handle = _handles[threadId];
    if (handle == null) {
      return Future.error(StateError('Unknown Codex thread: $threadId'));
    }
    late final Future<CodexConversationState> future;
    future = _hydrateSession(handle).whenComplete(() {
      if (identical(_pendingSessions[threadId], future)) {
        _pendingSessions.remove(threadId);
      }
    });
    _pendingSessions[threadId] = future;
    return future;
  }

  /// Waits for any in-flight writer release before lazily subscribing again.
  /// This serializes `thread/unsubscribe` and `thread/resume`, so a message
  /// submitted exactly as an idle writer is released cannot lose its new
  /// subscription to the older unsubscribe response.
  Future<CodexThread> resumeThreadForSend(String threadId) async {
    final pendingRelease = _pendingWriterReleases[threadId];
    if (pendingRelease != null) await pendingRelease;
    if (_closed) {
      throw StateError('Codex conversation registry is closed');
    }
    final handle = _handles[threadId];
    final session = _sessions[threadId];
    if (handle == null || session == null) {
      throw StateError('Codex thread session is not loaded: $threadId');
    }
    final thread = await session._ensureThreadResumedForSend(threadId);
    if (!_closed && identical(_handles[threadId], handle)) {
      handle
        ..wasSubscribed = true
        ..subscribedEpoch = _currentConnectedEpoch;
      notifyListeners();
    }
    return thread;
  }

  Future<CodexConversationState> _hydrateSession(
    CodexThreadHandle handle,
  ) async {
    final pendingRelease = _pendingWriterReleases[handle.thread.id];
    if (pendingRelease != null) await pendingRelease;
    await _ensureConnected();
    _ensureHydrationCurrent(handle);
    final epoch = _currentConnectedEpoch!;
    late final CodexConversationState session;
    final canHydrateWithoutResume =
        handle.kind == CodexThreadSessionKind.persisted &&
        (!handle.wasSubscribed || handle.subscribedEpoch == epoch);
    if (canHydrateWithoutResume ||
        (handle.wasSubscribed && handle.subscribedEpoch == epoch)) {
      final response = await connection.readThread(handle.thread.id);
      final history = await loadCodexHistoryPage(
        connection: connection,
        threadId: handle.thread.id,
      );
      _ensureHydrationCurrent(handle, epoch: epoch);
      handle.thread = response.thread;
      session = _newSession(handle)
        ..openHydratedConversation(response.thread, history);
    } else {
      final response = await connection.resumeThread(handle.thread.id);
      final history = await loadCodexHistoryPage(
        connection: connection,
        threadId: handle.thread.id,
        cursor: response.turnsBackwardsCursor,
      );
      _validateThread(handle, response.thread);
      _ensureHydrationCurrent(handle, epoch: epoch);
      handle
        ..thread = response.thread
        ..wasSubscribed = true
        ..subscribedEpoch = epoch;
      session = _newSession(handle)
        ..openResumedConversation(response, history: history);
    }
    _replayPendingEvents(handle.thread.id, session);
    _sessionChanged(handle, session);
    return session;
  }

  void _ensureHydrationCurrent(CodexThreadHandle handle, {int? epoch}) {
    if (_closed || !identical(_handles[handle.thread.id], handle)) {
      throw StateError('Codex thread session is no longer registered');
    }
    if (epoch != null && _currentConnectedEpoch != epoch) {
      throw StateError('Codex connection changed while loading the thread');
    }
  }

  void acquireVisibility(String threadId, String owner) {
    final handle = _handles[threadId];
    if (handle == null || !handle.visibilityOwners.add(owner)) return;
    handle
      ..idleSince = null
      ..evictionTimer?.cancel();
    handle.evictionTimer = null;
  }

  void releaseVisibility(String threadId, String owner) {
    final handle = _handles[threadId];
    if (handle == null || !handle.visibilityOwners.remove(owner)) return;
    final session = _sessions[threadId];
    if (handle.visibilityOwners.isEmpty &&
        session != null &&
        !_sessionHasWriterActivity(session)) {
      unawaited(_releaseWriter(handle, session));
    }
    _scheduleEviction(handle);
  }

  Future<void> evictIdleSessions({bool force = false}) async {
    for (final handle in _handles.values.toList(growable: false)) {
      if (_sessions[handle.thread.id] == null || _retainsSession(handle)) {
        continue;
      }
      if (force || _idleExpired(handle)) await _evict(handle);
    }
  }

  CodexConversationState _newSession(CodexThreadHandle handle) {
    final existing = _sessions[handle.thread.id];
    if (existing != null) return existing;
    final session = sessionFactory(handle.kind)
      ..configureResumeThreadForSendDelegate(resumeThreadForSend);
    void listener() => _sessionChanged(handle, session);
    _sessions[handle.thread.id] = session;
    _sessionListeners[handle.thread.id] = listener;
    session.addListener(listener);
    return session;
  }

  void _sessionChanged(
    CodexThreadHandle handle,
    CodexConversationState session,
  ) {
    if (_closed || !identical(_sessions[handle.thread.id], session)) return;
    final thread = session.selectedThread;
    if (thread != null) handle.thread = thread;
    final hadWriterActivity = handle.writerActivity;
    final hasWriterActivity = _sessionHasWriterActivity(session);
    handle.writerActivity = hasWriterActivity;
    if (_sessionHasActivity(session)) {
      handle
        ..lastActivityAt = DateTime.now()
        ..idleSince = null
        ..evictionTimer?.cancel();
      handle.evictionTimer = null;
    } else {
      _scheduleEviction(handle);
    }
    if (session.isThreadResumed(handle.thread.id)) {
      handle
        ..wasSubscribed = true
        ..subscribedEpoch = _currentConnectedEpoch;
    }
    if (hadWriterActivity && !hasWriterActivity) {
      unawaited(_releaseWriter(handle, session));
    }
    notifyListeners();
  }

  bool _sessionHasWriterActivity(CodexConversationState session) =>
      session.activeTurn != null ||
      session.sending ||
      session.queuedMessages.isNotEmpty ||
      session.pendingServerRequests.isNotEmpty;

  bool _sessionHasActivity(CodexConversationState session) =>
      _sessionHasWriterActivity(session) || session.loadingOlderTurns;

  bool _retainsSession(CodexThreadHandle handle) {
    if (handle.visibilityOwners.isNotEmpty) return true;
    final session = _sessions[handle.thread.id];
    return session != null && _sessionHasActivity(session);
  }

  Future<void> _releaseWriter(
    CodexThreadHandle handle,
    CodexConversationState? session, {
    bool force = false,
  }) {
    final threadId = handle.thread.id;
    final existing = _pendingWriterReleases[threadId];
    if (existing != null) return existing;
    if (!handle.wasSubscribed ||
        (!force && (session == null || _sessionHasWriterActivity(session)))) {
      return Future<void>.value();
    }

    // Clear the local fast path before sending unsubscribe. A simultaneous
    // message send will wait for this operation through
    // [resumeThreadForSend], then issue a fresh thread/resume.
    session?._forgetResumedThread(threadId);
    final releasedEpoch = handle.subscribedEpoch;
    late final Future<void> release;
    release = _performWriterRelease(handle, releasedEpoch).whenComplete(() {
      if (identical(_pendingWriterReleases[threadId], release)) {
        _pendingWriterReleases.remove(threadId);
      }
    });
    _pendingWriterReleases[threadId] = release;
    return release;
  }

  Future<void> _performWriterRelease(
    CodexThreadHandle handle,
    int? releasedEpoch,
  ) async {
    final threadId = handle.thread.id;
    var released = false;
    try {
      final currentEpoch = _currentConnectedEpoch;
      if (currentEpoch != null && releasedEpoch == currentEpoch) {
        await connection.unsubscribeThread(threadId);
      }
      released = true;
    } catch (_) {
      released = connection.state.phase != CodexConnectionPhase.connected;
      // A failed unsubscribe keeps the handle marked as subscribed so a
      // reconnect can heal it. Once the socket is gone, its writer is already
      // released and must not be restored merely because the RPC had no reply.
    }
    if (!released || !identical(_handles[threadId], handle)) return;
    // Do not erase a newer subscription acquired after a connection epoch
    // change. Same-epoch sends are serialized behind the pending release.
    if (handle.subscribedEpoch == releasedEpoch) {
      handle
        ..wasSubscribed = false
        ..subscribedEpoch = null;
      if (!_closed) notifyListeners();
    }
  }

  void _scheduleEviction(CodexThreadHandle handle) {
    if (_sessions[handle.thread.id] == null || _retainsSession(handle)) return;
    handle.idleSince ??= DateTime.now();
    if (handle.evictionTimer != null) return;
    final remaining =
        idleRetention - DateTime.now().difference(handle.idleSince!);
    if (remaining <= Duration.zero) {
      unawaited(_evict(handle));
      return;
    }
    handle.evictionTimer = Timer(remaining, () {
      handle.evictionTimer = null;
      if (!_closed && !_retainsSession(handle) && _idleExpired(handle)) {
        unawaited(_evict(handle));
      }
    });
  }

  bool _idleExpired(CodexThreadHandle handle) {
    final since = handle.idleSince;
    return since != null && DateTime.now().difference(since) >= idleRetention;
  }

  Future<void> _evict(CodexThreadHandle handle) async {
    final id = handle.thread.id;
    if (_retainsSession(handle)) return;
    final currentSession = _sessions[id];
    if (currentSession == null) return;
    await _releaseWriter(handle, currentSession);
    if (_retainsSession(handle) || !identical(_sessions[id], currentSession)) {
      return;
    }
    handle
      ..evictionTimer?.cancel()
      ..evictionTimer = null
      ..idleSince = null;
    _sessions.remove(id);
    final listener = _sessionListeners.remove(id);
    if (listener != null) currentSession.removeListener(listener);
    await currentSession.close();
    currentSession.dispose();
    if (!_closed) notifyListeners();
  }

  Future<void> _ensureConnected() async {
    if (connection.state.phase == CodexConnectionPhase.connected) return;
    await connection.start();
    if (connection.state.phase != CodexConnectionPhase.connected) {
      throw StateError(connection.state.error ?? 'Could not connect to Codex');
    }
  }

  int? get _currentConnectedEpoch =>
      connection.state.phase == CodexConnectionPhase.connected
      ? _connectionEpoch
      : null;

  void _onConnectionChanged() {
    if (_closed) return;
    final state = connection.state;
    if (state.phase != CodexConnectionPhase.connected) {
      _connectionWasInterrupted = true;
      return;
    }
    final nextEpoch = state.epoch > 0
        ? state.epoch
        : _connectionWasInterrupted
        ? _connectionEpoch + 1
        : _connectionEpoch;
    _connectionWasInterrupted = false;
    if (_connectionEpoch == nextEpoch) return;
    _connectionEpoch = nextEpoch;
    unawaited(_restoreSubscriptions(nextEpoch));
  }

  Future<void> _restoreSubscriptions(int epoch) async {
    final ordered = _handles.values.toList(growable: false)
      ..sort((a, b) {
        final aPriority = _retainsSession(a) ? 0 : 1;
        final bPriority = _retainsSession(b) ? 0 : 1;
        return aPriority.compareTo(bPriority);
      });
    for (final handle in ordered) {
      if (!_isCurrentEpoch(epoch)) return;
      try {
        final session = _sessions[handle.thread.id];
        if (!handle.wasSubscribed) {
          if (session != null &&
              handle.kind == CodexThreadSessionKind.persisted) {
            final response = await connection.readThread(handle.thread.id);
            final history = await loadCodexHistoryPage(
              connection: connection,
              threadId: handle.thread.id,
            );
            if (!_isCurrentEpoch(epoch)) return;
            handle.thread = response.thread;
            session.openHydratedConversation(response.thread, history);
          }
          continue;
        }
        final response = await connection.resumeThread(handle.thread.id);
        _validateThread(handle, response.thread);
        if (!_isCurrentEpoch(epoch)) return;
        handle
          ..thread = response.thread
          ..subscribedEpoch = epoch;
        if (session != null) {
          final history = await loadCodexHistoryPage(
            connection: connection,
            threadId: handle.thread.id,
            cursor: response.turnsBackwardsCursor,
          );
          if (!_isCurrentEpoch(epoch)) return;
          session.openResumedConversation(response, history: history);
        }
      } catch (_) {
        if (!_isCurrentEpoch(epoch)) return;
        handle.subscribedEpoch = null;
      }
    }
    if (!_closed) notifyListeners();
  }

  bool _isCurrentEpoch(int epoch) =>
      !_closed &&
      connection.state.phase == CodexConnectionPhase.connected &&
      _connectionEpoch == epoch;

  void _onTypedMessage(CodexJsonEncodable message) {
    if (_closed) return;
    globalMessageHandler?.call(message);
    final threadId = _messageThreadId(message);
    final handle = threadId == null ? null : _handles[threadId];
    if (handle != null && _isConversationActivityMessage(message)) {
      handle.lastActivityAt = DateTime.now();
    }
    if (threadId == null) {
      for (final session in _sessions.values.toList(growable: false)) {
        session.applyTypedMessage(message);
      }
    } else {
      _sessions[threadId]?.applyTypedMessage(message);
    }
    if (_updateHandleMetadata(message) && !_closed) notifyListeners();
    if (threadId == null || _sessions.containsKey(threadId)) return;
    if (handle == null || !_isConversationActivityMessage(message)) return;
    final events = _pendingEvents.putIfAbsent(threadId, () => []);
    if (events.length < 64) events.add(message);
    unawaited(
      ensureSession(
        threadId,
      ).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
  }

  bool _updateHandleMetadata(CodexJsonEncodable message) {
    switch (message) {
      case CodexThreadProjectUpdatedNotification2(:final params):
        final handle = _handles[params.threadId];
        if (handle != null) {
          handle.thread = CodexThread.fromJson({
            ...handle.thread.toJson(),
            'projectId': params.projectId,
          });
          return true;
        }
        return false;

      case CodexThreadStartedNotification2(:final params):
        if (!params.thread.ephemeral) {
          registerThread(params.thread, kind: CodexThreadSessionKind.persisted);
        }
        return false;
      case CodexThreadStatusChangedNotification2(:final params):
        final handle = _handles[params.threadId];
        if (handle != null) {
          handle.thread = codexThreadWithStatus(handle.thread, params.status);
          return true;
        }
        return false;
      case CodexThreadNameUpdatedNotification2(:final params):
        final handle = _handles[params.threadId];
        if (handle != null) {
          handle.thread = codexThreadWithName(handle.thread, params.threadName);
          return true;
        }
        return false;
      case CodexThreadClosedNotification2(:final params):
        final handle = _handles[params.threadId];
        if (handle != null) {
          handle
            ..wasSubscribed = false
            ..subscribedEpoch = null;
          return true;
        }
        return false;
      case CodexThreadArchivedNotification2(:final params):
        unawaited(removeThread(params.threadId));
        return false;
      case CodexThreadDeletedNotification2(:final params):
        unawaited(removeThread(params.threadId));
        return false;
      default:
        return false;
    }
  }

  void _replayPendingEvents(String threadId, CodexConversationState session) {
    final events = _pendingEvents.remove(threadId);
    if (events == null) return;
    for (final event in events) {
      session.applyTypedMessage(event);
    }
  }

  void _validateThread(CodexThreadHandle handle, CodexThread thread) {
    if (handle.kind != CodexThreadSessionKind.sideChat) return;
    if (!thread.ephemeral ||
        (thread.parentThreadId != handle.parentThreadId &&
            thread.forkedFromId != handle.parentThreadId)) {
      throw StateError('Unexpected Side Chat thread: ${thread.id}');
    }
  }

  Future<void> removeThread(String threadId) async {
    final handle = _handles[threadId];
    final currentSession = _sessions[threadId];
    if (handle != null) {
      await _releaseWriter(handle, currentSession, force: true);
    }
    if (handle != null && !identical(_handles[threadId], handle)) return;
    _handles.remove(threadId);
    handle?.evictionTimer?.cancel();
    _pendingSessions.remove(threadId);
    _pendingEvents.remove(threadId);
    final session = _sessions.remove(threadId);
    final listener = _sessionListeners.remove(threadId);
    if (session != null) {
      if (listener != null) session.removeListener(listener);
      await session.close();
      session.dispose();
    }
    if (!_closed) notifyListeners();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    connection.removeListener(_onConnectionChanged);
    await _typedSubscription.cancel();
    final handles = _handles.values.toList(growable: false);
    for (final handle in handles) {
      handle.evictionTimer?.cancel();
    }
    await Future.wait([
      for (final handle in handles)
        _releaseWriter(handle, _sessions[handle.thread.id], force: true),
    ]);
    final sessions = _sessions.entries.toList(growable: false);
    _sessions.clear();
    _sessionListeners.clear();
    for (final entry in sessions) {
      await entry.value.close();
      entry.value.dispose();
    }
    _handles.clear();
    _pendingWriterReleases.clear();
    _pendingEvents.clear();
  }

  @override
  void dispose() {
    unawaited(close());
    super.dispose();
  }
}

String? _messageThreadId(CodexJsonEncodable message) {
  final json = message.toJson();
  if (json is! Map) return null;
  final direct = json['threadId'];
  if (direct is String) return direct;
  final params = json['params'];
  if (params is Map && params['threadId'] is String) {
    return params['threadId'] as String;
  }
  return null;
}

bool _isConversationActivityMessage(CodexJsonEncodable message) =>
    message is CodexTurnStartedNotification2 ||
    message is CodexTurnCompletedNotification2 ||
    message is CodexTurnPlanUpdatedNotification2 ||
    message is CodexTurnDiffUpdatedNotification2 ||
    message is CodexItemStartedNotification2 ||
    message is CodexItemCompletedNotification2 ||
    message is CodexItemAgentMessageDeltaNotification ||
    message is CodexItemPlanDeltaNotification ||
    message is CodexItemCommandExecutionOutputDeltaNotification ||
    message is CodexItemReasoningSummaryTextDeltaNotification ||
    message is CodexItemReasoningTextDeltaNotification ||
    message is CodexItemToolRequestUserInputRequest ||
    message is CodexItemCommandExecutionRequestApprovalRequest ||
    message is CodexItemFileChangeRequestApprovalRequest ||
    message is CodexItemPermissionsRequestApprovalRequest;

DateTime _threadActivityAt(CodexThread thread) {
  final seconds =
      thread.recencyAt ??
      (thread.updatedAt == 0 ? thread.createdAt : thread.updatedAt);
  return DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
}

/// Runtime state for the persisted catalog and the currently selected session.
final class CodexServiceState extends CodexConversationState {
  CodexServiceState({
    required super.serverId,
    required super.connection,
    super.externalActiveLeaseDuration,
    super.shouldLoadTimelineOnConnect,
    this.selectedThreadActivePollInterval = const Duration(seconds: 1),
    this.selectedThreadIdlePollInterval = const Duration(seconds: 5),
  }) : super(listenToConnectionMessages: false, recoverOnReconnect: false) {
    conversations = CodexConversationRegistry(
      serverId: serverId,
      connection: connection,
      sessionFactory: _createConversationSession,
      globalMessageHandler: applyTypedMessage,
    )..addListener(_onRegistryChanged);
    connection.addListener(_onSelectedThreadWatchConnectionChanged);
  }

  static const Duration selectedThreadRefreshDebounce = Duration(
    milliseconds: 250,
  );

  final Duration selectedThreadActivePollInterval;
  final Duration selectedThreadIdlePollInterval;
  late final CodexConversationRegistry conversations;
  CodexConversationState? selectedConversation;
  String? _selectedConversationId;
  int _selectionGeneration = 0;
  int _selectedThreadWatchGeneration = 0;
  int _selectedThreadRefreshGeneration = 0;
  String? _selectedThreadWatchId;
  String? _selectedThreadWatchThreadId;
  String? _selectedThreadWatchPath;
  Object? _selectedThreadWatchConnectionToken;
  Timer? _selectedThreadRefreshTimer;
  Timer? _selectedThreadPollTimer;
  bool _registryClosed = false;

  CodexConversationState _createConversationSession(
    CodexThreadSessionKind kind,
  ) =>
      CodexConversationState(
          serverId: serverId,
          connection: connection,
          connectionLease: const CodexSharedConnectionLease(),
          listenToConnectionMessages: false,
          recoverOnReconnect: false,
          externalActiveLeaseDuration: externalActiveLeaseDuration,
          features: kind == CodexThreadSessionKind.persisted
              ? const {CodexConversationFeature.goals}
              : const {},
        )
        ..configureModelPreference(
          preferredModelId: _preferredModelId,
          onSelected: (modelId) {
            _preferredModelId = modelId;
            _onModelSelected?.call(modelId);
          },
        )
        ..configureReasoningEffortPreference(
          preferredReasoningEffort: _preferredReasoningEffort,
          onSelected: (effort) {
            _preferredReasoningEffort = effort;
            _onReasoningEffortSelected?.call(effort);
          },
          onInvalidated: () {
            _preferredReasoningEffort = null;
            _onReasoningEffortPreferenceInvalidated?.call();
          },
        )
        ..configurePermissionPreference(
          hasPreference: _hasPermissionPreference,
          preferredPermissionId: _preferredPermissionId,
          onSelected: (permissionId) {
            _hasPermissionPreference = true;
            _preferredPermissionId = permissionId;
            _onPermissionSelected?.call(permissionId);
          },
          onInvalidated: () {
            _hasPermissionPreference = false;
            _preferredPermissionId = null;
            _onPermissionPreferenceInvalidated?.call();
          },
        )
        ..configureForkThreadDelegate(
          kind == CodexThreadSessionKind.persisted ? forkThreadAtTurn : null,
        )
        ..configureForkThreadForSendDelegate(
          kind == CodexThreadSessionKind.persisted
              ? (message) => forkThreadAndSubmitMessage(
                  message.text,
                  message.attachments,
                  message.references,
                )
              : null,
        );

  @override
  Future<void> readThread(String threadId) => selectThread(threadId);

  @override
  Future<CodexThread> ensureThreadResumedForSend(String threadId) {
    final session = conversations.sessionFor(threadId);
    return session == null
        ? super.ensureThreadResumedForSend(threadId)
        : session.ensureThreadResumedForSend(threadId);
  }

  @override
  bool get hasOlderTurns =>
      selectedConversation?.hasOlderTurns ?? super.hasOlderTurns;

  @override
  CodexTurnItemsState turnItemsState(String turnId) =>
      selectedConversation?.turnItemsState(turnId) ??
      super.turnItemsState(turnId);

  @override
  Future<bool> loadOlderTurns() async {
    final session = selectedConversation;
    if (session == null) return super.loadOlderTurns();
    final loaded = await session.loadOlderTurns();
    _syncSelectedConversation();
    return loaded;
  }

  @override
  Future<bool> loadTurnItems(String turnId) async {
    final session = selectedConversation;
    if (session == null) return super.loadTurnItems(turnId);
    final loaded = await session.loadTurnItems(turnId);
    _syncSelectedConversation();
    return loaded;
  }

  Future<void> selectThread(String threadId) async {
    if (_closed || readingThreadId == threadId) return;
    final generation = ++_selectionGeneration;
    final previousId = _selectedConversationId;
    var hydratedDuringSelection = false;
    var preview =
        _threads[threadId] ??
        catalog.allThreads
            .where((candidate) => candidate.id == threadId)
            .firstOrNull;
    if (preview == null) {
      await super.readThread(threadId);
      if (_closed || generation != _selectionGeneration) return;
      preview = selectedThread?.id == threadId ? selectedThread : null;
      if (preview == null) return;
      conversations.registerHydrated(
        preview,
        CodexHistoryPage(
          turns: CodexThreadTurnsListResponse(
            data: turns.reversed.toList(growable: false),
            nextCursor: _olderTurnsCursor,
          ),
        ),
        kind: CodexThreadSessionKind.persisted,
      );
      hydratedDuringSelection = true;
    }
    _threads[threadId] = preview;
    conversations.registerThread(
      preview,
      kind: CodexThreadSessionKind.persisted,
    );
    if (previousId != null && previousId != threadId) {
      conversations.releaseVisibility(previousId, 'main');
    }
    conversations.acquireVisibility(threadId, 'main');
    _selectedConversationId = threadId;
    selectedThread = preview;
    if (previousId != threadId) _replaceSelectedThreadWatch(null);
    final cached = conversations.sessionFor(threadId);
    if (cached != null) {
      selectedConversation = cached;
      readingThreadId = null;
      readError = null;
      _syncSelectedConversation();
      if (!hydratedDuringSelection) {
        await _refreshCachedConversationOnEntry(
          threadId: threadId,
          selectionGeneration: generation,
          conversation: cached,
        );
      }
      return;
    }
    selectedConversation = null;
    turns = preview.turns;
    _resetTurnPagination();
    goal = null;
    goalError = null;
    activePlan = null;
    awaitingPlanDecisionItemId = null;
    activeDiff = null;
    sendError = null;
    queuedMessages = const [];
    _serverRequests.clear();
    pendingServerRequests = const [];
    readingThreadId = threadId;
    readError = null;
    _notify();
    try {
      final session = await conversations.ensureSession(threadId);
      if (_closed || generation != _selectionGeneration) return;
      selectedConversation = session;
      _syncSelectedConversation();
    } catch (error) {
      if (_closed || generation != _selectionGeneration) return;
      readError = '$error';
    } finally {
      if (!_closed && generation == _selectionGeneration) {
        readingThreadId = null;
        _notify();
      }
    }
  }

  @override
  void didOpenStartedThread(CodexThreadStartResponse response) {
    final session = conversations.registerStarted(response);
    _adoptConversation(response.thread.id, session);
  }

  @override
  CodexConversationState didOpenForkedThread(CodexThreadForkResponse response) {
    final session = conversations.registerFork(
      response,
      kind: CodexThreadSessionKind.persisted,
    );
    _adoptConversation(response.thread.id, session);
    return session;
  }

  void _adoptConversation(
    String threadId,
    CodexConversationState conversation,
  ) {
    final previousId = _selectedConversationId;
    if (previousId != null && previousId != threadId) {
      conversations.releaseVisibility(previousId, 'main');
    }
    conversations.acquireVisibility(threadId, 'main');
    _selectedConversationId = threadId;
    selectedConversation = conversation;
    _syncSelectedConversation();
  }

  void _onRegistryChanged() {
    if (_closed) return;
    _syncSelectedConversation();
  }

  @override
  void applyTypedMessage(CodexJsonEncodable message) {
    super.applyTypedMessage(message);
    if (message case CodexFsChangedNotification2(
      :final params,
    ) when params.watchId == _selectedThreadWatchId) {
      _scheduleSelectedThreadRefresh(selectedThreadRefreshDebounce);
    }
  }

  void _syncSelectedConversation() {
    final id = _selectedConversationId;
    if (id == null) return;
    final session = conversations.sessionFor(id);
    if (session == null) {
      if (identical(selectedConversation, session)) return;
      selectedConversation = null;
      return;
    }
    selectedConversation = session;
    final thread = session.selectedThread;
    if (thread != null) {
      _threads[thread.id] = thread;
      selectedThread = thread;
      _replaceSelectedThreadWatch(thread);
    }
    turns = session.turns;
    models = session.models;
    permissionProfiles = session.permissionProfiles;
    collaborationModes = session.collaborationModes;
    skills = session.skills;
    plugins = session.plugins;
    selectedModelId = session.selectedModelId;
    selectedReasoningEffort = session.selectedReasoningEffort;
    selectedPermissionId = session.selectedPermissionId;
    configurationError = session.configurationError;
    goal = session.goal;
    goalLoading = session.goalLoading;
    goalError = session.goalError;
    _rebuildCatalog();
    _notify();
  }

  void _onSelectedThreadWatchConnectionChanged() {
    if (_closed) return;
    if (connection.state.phase != CodexConnectionPhase.connected) {
      _selectedThreadWatchGeneration++;
      _selectedThreadRefreshGeneration++;
      _selectedThreadRefreshTimer?.cancel();
      _selectedThreadRefreshTimer = null;
      _selectedThreadPollTimer?.cancel();
      _selectedThreadPollTimer = null;
      _selectedThreadWatchId = null;
      _selectedThreadWatchThreadId = null;
      _selectedThreadWatchPath = null;
      _selectedThreadWatchConnectionToken = null;
      return;
    }
    _replaceSelectedThreadWatch(selectedConversation?.selectedThread);
  }

  void _replaceSelectedThreadWatch(CodexThread? thread) {
    final path = thread?.path?.trim();
    final normalizedPath = path == null || path.isEmpty ? null : path;
    final connectionToken = _currentWatchConnectionToken;
    if (_selectedThreadWatchThreadId == thread?.id &&
        _selectedThreadWatchPath == normalizedPath &&
        _selectedThreadWatchConnectionToken == connectionToken) {
      return;
    }

    final generation = ++_selectedThreadWatchGeneration;
    _selectedThreadRefreshGeneration++;
    _selectedThreadRefreshTimer?.cancel();
    _selectedThreadRefreshTimer = null;
    _selectedThreadPollTimer?.cancel();
    _selectedThreadPollTimer = null;
    final previousWatchId = _selectedThreadWatchId;
    final watchId = normalizedPath == null || connectionToken == null
        ? null
        : 'motif-selected-thread-$generation';
    _selectedThreadWatchId = watchId;
    _selectedThreadWatchThreadId = thread?.id;
    _selectedThreadWatchPath = normalizedPath;
    _selectedThreadWatchConnectionToken = connectionToken;
    unawaited(
      _installSelectedThreadWatch(
        generation: generation,
        previousWatchId: previousWatchId,
        watchId: watchId,
        path: normalizedPath,
      ),
    );
  }

  Object? get _currentWatchConnectionToken {
    final state = connection.state;
    if (state.phase != CodexConnectionPhase.connected) return null;
    return state.epoch > 0 ? state.epoch : state.response;
  }

  Future<void> _installSelectedThreadWatch({
    required int generation,
    required String? previousWatchId,
    required String? watchId,
    required String? path,
  }) async {
    if (previousWatchId != null) {
      try {
        await connection.unwatchFile(previousWatchId);
      } catch (_) {
        // A selection can change while its connection is being replaced.
      }
    }
    if (_closed ||
        generation != _selectedThreadWatchGeneration ||
        watchId == null ||
        path == null) {
      return;
    }
    try {
      await connection.watchFile(path, watchId);
    } catch (_) {
      if (!_closed &&
          generation == _selectedThreadWatchGeneration &&
          _selectedThreadWatchId == watchId) {
        _scheduleSelectedThreadRefresh(Duration.zero);
      }
      return;
    }
    if (_closed ||
        generation != _selectedThreadWatchGeneration ||
        _selectedThreadWatchId != watchId) {
      try {
        await connection.unwatchFile(watchId);
      } catch (_) {
        // The watch disappeared with its connection.
      }
      return;
    }
    // Close the read-before-watch race without parsing the rollout locally.
    // The watch is only a change signal; snapshots still come from app-server.
    _scheduleSelectedThreadRefresh(Duration.zero);
  }

  void _scheduleSelectedThreadRefresh(Duration delay) {
    final threadId = _selectedThreadWatchThreadId;
    final connectionToken = _selectedThreadWatchConnectionToken;
    if (_closed || threadId == null || connectionToken == null) return;
    final generation = ++_selectedThreadRefreshGeneration;
    _selectedThreadRefreshTimer?.cancel();
    _selectedThreadPollTimer?.cancel();
    _selectedThreadPollTimer = null;
    _selectedThreadRefreshTimer = Timer(delay, () {
      _selectedThreadRefreshTimer = null;
      unawaited(
        _refreshSelectedThreadSnapshot(
          threadId: threadId,
          connectionToken: connectionToken,
          generation: generation,
        ),
      );
    });
  }

  Future<void> _refreshSelectedThreadSnapshot({
    required String threadId,
    required Object connectionToken,
    required int generation,
  }) async {
    try {
      final snapshot = await _readPersistedThreadSnapshot(threadId);
      if (_closed ||
          generation != _selectedThreadRefreshGeneration ||
          _selectedThreadWatchConnectionToken != connectionToken ||
          _selectedThreadWatchThreadId != threadId ||
          _selectedConversationId != threadId) {
        return;
      }
      final session = selectedConversation;
      if (session == null || session.selectedThread?.id != threadId) return;
      session.refreshPersistedSnapshot(snapshot.thread, snapshot.history);
      // Read-only threads may not be subscribed to queue notifications.
      unawaited(session.refreshQueue(showLoading: false));
    } catch (_) {
      // Live refresh is best-effort; the existing snapshot remains usable.
    } finally {
      if (!_closed &&
          _selectedThreadWatchConnectionToken == connectionToken &&
          _selectedThreadWatchThreadId == threadId &&
          _selectedConversationId == threadId) {
        _scheduleSelectedThreadPoll(_selectedThreadPollInterval);
      }
    }
  }

  Duration get _selectedThreadPollInterval =>
      activeTurn != null || projectedExternalActiveTurn != null
      ? selectedThreadActivePollInterval
      : selectedThreadIdlePollInterval;

  void _scheduleSelectedThreadPoll(Duration delay) {
    if (_closed ||
        connection.state.phase != CodexConnectionPhase.connected ||
        _selectedThreadWatchThreadId == null ||
        _selectedThreadWatchConnectionToken == null ||
        _selectedConversationId != _selectedThreadWatchThreadId ||
        _selectedThreadRefreshTimer != null) {
      return;
    }
    _selectedThreadPollTimer?.cancel();
    _selectedThreadPollTimer = Timer(delay, () {
      _selectedThreadPollTimer = null;
      _scheduleSelectedThreadRefresh(Duration.zero);
    });
  }

  Future<void> _refreshCachedConversationOnEntry({
    required String threadId,
    required int selectionGeneration,
    required CodexConversationState conversation,
  }) async {
    try {
      final snapshot = await _readPersistedThreadSnapshot(threadId);
      if (_closed ||
          selectionGeneration != _selectionGeneration ||
          _selectedConversationId != threadId ||
          !identical(selectedConversation, conversation)) {
        return;
      }
      conversation.refreshPersistedSnapshot(snapshot.thread, snapshot.history);
      unawaited(conversation.refreshQueue());
    } catch (_) {
      // Cached content remains usable when the best-effort entry refresh
      // fails. A later file change or reconnect will retry it.
    }
  }

  Future<({CodexThread thread, CodexHistoryPage history})>
  _readPersistedThreadSnapshot(String threadId) async {
    final results = await Future.wait<Object>([
      connection.readThread(threadId),
      loadCodexHistoryPage(
        connection: connection,
        threadId: threadId,
        refreshTurnIds: {
          for (final turn in selectedConversation?.turns ?? <CodexTurn>[])
            if (turn.status == CodexTurnStatus.inProgress) turn.id,
          if (selectedConversation?._externalActiveCandidate case final turn?)
            turn.id,
        },
      ),
    ]);
    final response = results[0] as CodexThreadReadResponse;
    return (thread: response.thread, history: results[1] as CodexHistoryPage);
  }

  @override
  Future<void> close() async {
    connection.removeListener(_onSelectedThreadWatchConnectionChanged);
    _selectedThreadWatchGeneration++;
    _selectedThreadRefreshGeneration++;
    _selectedThreadRefreshTimer?.cancel();
    _selectedThreadRefreshTimer = null;
    _selectedThreadPollTimer?.cancel();
    _selectedThreadPollTimer = null;
    final watchId = _selectedThreadWatchId;
    _selectedThreadWatchId = null;
    if (watchId != null &&
        connection.state.phase == CodexConnectionPhase.connected) {
      try {
        await connection.unwatchFile(watchId);
      } catch (_) {
        // The socket may close while the service is being disposed.
      }
    }
    if (!_registryClosed) {
      _registryClosed = true;
      conversations.removeListener(_onRegistryChanged);
      await conversations.close();
      conversations.dispose();
    }
    await super.close();
  }
}

String _joinCodexPath(String root, String child) {
  if (root.isEmpty) return child;
  final windowsStyle = root.contains('\\') && !root.contains('/');
  final separator = windowsStyle ? '\\' : '/';
  var normalized = root;
  while (normalized.endsWith('/') || normalized.endsWith('\\')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return '$normalized$separator$child';
}

CodexTurn _turnWith(CodexTurn turn, {List<CodexThreadItem>? items}) {
  return CodexTurn(
    completedAt: turn.completedAt,
    durationMs: turn.durationMs,
    error: turn.error,
    id: turn.id,
    items: List.unmodifiable(items ?? turn.items),
    itemsView: turn.itemsView,
    startedAt: turn.startedAt,
    status: turn.status,
  );
}

final class _CodexTurnItemPageState {
  _CodexTurnItemPageState({required this.summaryItems});

  List<CodexThreadItem> summaryItems;
  List<CodexThreadItem> items = const [];
  String? nextCursor;
  String? prependBeforeItemId;
  String? error;
  bool started = false;
  bool loading = false;
}

String? _normalizedNextCursor(String? value, String? current) {
  final normalized = value?.trim();
  if (normalized == null || normalized.isEmpty || normalized == current) {
    return null;
  }
  return normalized;
}

List<CodexThreadItem> _composeTurnItems(
  List<CodexThreadItem> summary,
  List<CodexThreadItem> details,
) {
  if (details.isEmpty) return summary;
  var leadingEnd = 0;
  while (leadingEnd < summary.length &&
      summary[leadingEnd] is CodexUserMessageThreadItem) {
    leadingEnd++;
  }
  final withLeading = _mergeThreadItems(
    summary.take(leadingEnd).toList(growable: false),
    details,
    prepend: false,
  );
  return _mergeThreadItems(
    withLeading,
    summary.skip(leadingEnd).toList(growable: false),
    prepend: false,
  );
}

List<CodexThreadItem> _mergeThreadItems(
  List<CodexThreadItem> current,
  List<CodexThreadItem> incoming, {
  required bool prepend,
}) {
  if (incoming.isEmpty) return current;
  final ordered = prepend
      ? <CodexThreadItem>[...incoming, ...current]
      : <CodexThreadItem>[...current, ...incoming];
  final merged = <CodexThreadItem>[];
  final indexById = <String, int>{};
  for (final item in ordered) {
    final id = _threadItemId(item);
    final index = id == null ? null : indexById[id];
    if (index == null) {
      if (id != null) indexById[id] = merged.length;
      merged.add(item);
    } else {
      // Cursor pages can overlap at their boundary. Keep the later copy in
      // [ordered], which is also the fresher representation during refresh.
      merged[index] = item;
    }
  }
  return List.unmodifiable(merged);
}

String? _threadItemId(CodexThreadItem item) {
  final json = item.toJson();
  return json is Map<String, Object?> ? json['id'] as String? : null;
}

enum _CodexDeltaKind {
  agent,
  plan,
  command,
  reasoningSummary,
  reasoningContent,
}

typedef _CodexDeltaKey = ({
  String threadId,
  String turnId,
  String itemId,
  _CodexDeltaKind kind,
  int index,
});

bool _isDeltaNotification(CodexJsonEncodable message) =>
    message is CodexItemAgentMessageDeltaNotification ||
    message is CodexItemPlanDeltaNotification ||
    message is CodexItemCommandExecutionOutputDeltaNotification ||
    message is CodexItemReasoningSummaryTextDeltaNotification ||
    message is CodexItemReasoningTextDeltaNotification;

bool _itemDefinesTextBoundary(CodexThreadItem item) => switch (item) {
  CodexUserMessageThreadItem() => true,
  CodexAgentMessageThreadItem value => value.text.trim().isNotEmpty,
  CodexPlanThreadItem value => value.text.trim().isNotEmpty,
  _ => false,
};

String _requestKey(CodexV2RequestId id) => jsonEncode(id.toJson());

String _safeAttachmentName(String name) {
  final leaf = name.split(RegExp(r'[/\\]')).last.trim();
  final sanitized = leaf.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
  return sanitized.isEmpty ? 'attachment' : sanitized;
}

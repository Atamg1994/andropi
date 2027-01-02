import 'dart:async';

import 'package:flutter/foundation.dart';

import 'agent_client.dart';
import 'compaction.dart';
import 'features.dart';
import 'integrations.dart';
import 'models.dart';

enum BootStatus { starting, ready, failed }

/// App-wide agent state: boot, the active session's transcript rebuilt from
/// pi's event stream, and model/provider selection.
class AgentController extends ChangeNotifier {
  AgentController(this.client) {
    client.records.listen(_onRecord);
  }

  final AgentClient client;
  late final integrations = Integrations(client);
  late final features = Features(client);

  BootStatus status = BootStatus.starting;
  String? bootError;
  Map<String, dynamic> info = const {};

  // Session state
  ModelInfo? model;
  String thinkingLevel = 'off';
  List<String> thinkingLevels = const ['off'];
  String? sessionId;
  String? sessionName;
  String? sessionFile;
  String cwd = '';
  bool busy = false;

  /// Set when the current model is billed differently than the user may expect.
  String? billingNotice;

  // Context compaction rows and the messages held back while one runs.
  CompactionEntry? _runningCompaction;
  Timer? _compactionWatchdog;
  final List<({String text, List<Map<String, String>> images})> _queuedDuringCompaction = [];
  String? _returnedInput;

  /// Plan mode: the agent plans first and changes nothing until approved.
  bool planMode = false;
  String approvalMode = 'ask_risky';

  final entries = <ChatEntry>[];
  final tools = <String, ToolRun>{};

  List<ProviderInfo> providers = const [];
  List<ModelInfo> models = const [];

  /// Endpoints the user defined in models.json (any OpenAI-compatible server).
  List<CustomProviderInfo> customProviders = const [];
  List<CustomApiInfo> customApis = const [];

  /// Context compaction settings (per-model percents), loaded with the providers.
  CompactionSettings? compaction;

  /// Login prompts and notices from pi's auth flow, handled by the UI.
  final authRecords = StreamController<Map<String, dynamic>>.broadcast();

  AssistantEntry? _streaming;
  Timer? _notifyTimer;

  bool get hasModel => model != null;

  // -------------------------------------------------------------------------
  // Lifecycle

  Future<void> boot() async {
    status = BootStatus.starting;
    bootError = null;
    notifyListeners();
    try {
      await client.start();
      info = await client.call<Map<String, dynamic>>('hello', {'webview': true});
      _applyState(info);
      await Future.wait([loadHistory(), refreshProviders()]);
      unawaited(integrations.refresh().then((_) => integrations.refreshProjects()).catchError((_) {}));
      status = BootStatus.ready;
    } catch (e) {
      status = BootStatus.failed;
      final tail = client.stderrTail;
      bootError = [
        e.toString(),
        if (tail.isNotEmpty) tail.skip(tail.length > 20 ? tail.length - 20 : 0).join('\n'),
      ].join('\n\n');
    }
    notifyListeners();
  }

  Future<void> restart() async {
    status = BootStatus.starting;
    notifyListeners();
    await client.stop();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await boot();
  }

  // -------------------------------------------------------------------------
  // Conversation

  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (_isCompactCommand(trimmed)) return _compactCommand(trimmed);
    if (compacting) {
      _queuedDuringCompaction.add((text: trimmed, images: const []));
      notifyListeners();
      return;
    }
    try {
      await client.call('prompt', {'text': trimmed});
    } on AgentError catch (e) {
      _addNotice(e.message, error: true);
    }
  }

  Future<void> abort() => client.call('abort');

  /// Starts a session, in [dir] when given (a project folder), else the workspace.
  Future<void> newSession({String? dir}) async {
    _applyState(await client.call<Map<String, dynamic>>('new_session', {'cwd': ?dir}));
    _resetTranscript();
    notifyListeners();
  }

  Future<void> openSession(String path) async {
    _applyState(await client.call<Map<String, dynamic>>('open_session', {'path': path}));
    await loadHistory();
  }

  Future<void> renameSession(String path, String name) async {
    await client.call('rename_session', {'path': path, 'name': name});
    if (path == sessionFile) sessionName = name;
    notifyListeners();
  }

  Future<void> deleteSession(String path) => client.call('delete_session', {'path': path});

  Future<List<SessionSummary>> listSessions() async {
    final list = await client.call<List>('sessions');
    final out = list.map((e) => SessionSummary((e as Map).cast<String, dynamic>())).toList()
      ..sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  Future<void> loadHistory() async {
    final messages = await client.call<List>('messages');
    List notes = const [];
    try {
      notes = await client.call<List>('compaction_notes');
    } on AgentError catch (_) {
      notes = const [];
    }
    _resetTranscript();
    // Compaction outcomes (kept in the session file) are shown as feed rows;
    // the summary message pi keeps for the model is replaced by that row.
    final hasNotes = notes.isNotEmpty;
    final items = <({int time, int order, bool note, Map<String, dynamic> data})>[];
    var i = 0;
    for (final m in messages.cast<Map>()) {
      items.add((
        time: (m['timestamp'] as num?)?.toInt() ?? 0,
        order: i++,
        note: false,
        data: m.cast<String, dynamic>(),
      ));
    }
    for (final n in notes.cast<Map>()) {
      items.add((
        time: (n['time'] as num?)?.toInt() ?? 0,
        order: 1 << 30,
        note: true,
        data: n.cast<String, dynamic>(),
      ));
    }
    items.sort((a, b) {
      final t = a.time.compareTo(b.time);
      return t != 0 ? t : a.order.compareTo(b.order);
    });
    for (final item in items) {
      if (item.note) {
        entries.add(_compactionFromNote(item.data));
      } else {
        _addMessage(item.data, fromHistory: true, hideCompactionSummary: hasNotes);
      }
    }
    final live = info['compaction'];
    if (live is Map && _runningCompaction == null) {
      _startCompactionRow(
        reason: live['reason'] as String?,
        startedAt: live['since'] is num ? DateTime.fromMillisecondsSinceEpoch((live['since'] as num).toInt()) : null,
      );
    }
    notifyListeners();
  }

  CompactionEntry _compactionFromNote(Map<String, dynamic> n) {
    final status = switch ((n['status'] as String? ?? '').toLowerCase()) {
      'done' => CompactionStatus.done,
      'aborted' => CompactionStatus.aborted,
      'nothing' => CompactionStatus.nothing,
      _ => CompactionStatus.failed,
    };
    final start = (n['startedAt'] as num?)?.toInt() ?? (n['time'] as num?)?.toInt() ?? 0;
    return CompactionEntry(
      status: status,
      startedAt: start > 0 ? DateTime.fromMillisecondsSinceEpoch(start) : null,
      tokensBefore: (n['tokensBefore'] as num?)?.toInt(),
      tokensAfter: (n['tokensAfter'] as num?)?.toInt(),
      summary: n['summary'] as String?,
      error: n['error'] as String?,
      reason: n['reason'] as String?,
    );
  }

  // -------------------------------------------------------------------------
  // Models & providers

  Future<void> refreshProviders() async {
    final list = await client.call<List>('providers');
    providers = list.map((e) => ProviderInfo((e as Map).cast<String, dynamic>())).toList()
      ..sort((a, b) {
        if (a.configured != b.configured) return a.configured ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    final available = await client.call<List>('models');
    models = available.map((e) => ModelInfo((e as Map).cast<String, dynamic>())).toList();
    final customs = await client.call<List>('custom_providers');
    customProviders = customs.map((e) => CustomProviderInfo((e as Map).cast<String, dynamic>())).toList();
    try {
      compaction = await features.compactionGet();
    } catch (_) {}
    notifyListeners();
  }

  /// Re-reads the compaction settings after the settings sheet changed them.
  Future<void> refreshCompaction() async {
    try {
      compaction = await features.compactionGet();
      notifyListeners();
    } catch (_) {}
  }

  /// Called by the compaction sheets with the payload the host just returned.
  void applyCompactionSettings(CompactionSettings next) {
    compaction = next;
    notifyListeners();
  }

  /// The API shapes pi can speak; fetched once and reused by the edit sheet.
  Future<List<CustomApiInfo>> loadCustomApis() async {
    if (customApis.isEmpty) {
      final apis = await client.call<List>('custom_apis');
      customApis = apis.map((e) => CustomApiInfo((e as Map).cast<String, dynamic>())).toList();
    }
    return customApis;
  }

  /// Writes the endpoint to models.json and reloads pi, so its models appear.
  Future<String?> saveCustomProvider(Map<String, dynamic> provider) async {
    final res = await client.call<Map>('custom_provider_save', {'provider': provider});
    await _afterCustomChange();
    final saved = (res['provider'] as Map?)?.cast<String, dynamic>();
    return saved?['id'] as String?;
  }

  Future<void> deleteCustomProvider(String providerId) async {
    await client.call('custom_provider_delete', {'providerId': providerId});
    await _afterCustomChange();
  }

  Future<void> _afterCustomChange() async {
    await refreshProviders();
    _applyState(await client.call<Map<String, dynamic>>('state'));
    notifyListeners();
  }

  /// Asks the endpoint itself for its model list (`GET <baseUrl>/models`).
  Future<List<Map<String, dynamic>>> discoverModels({required String baseUrl, String apiKey = ''}) async {
    final list = await client.call<List>('custom_provider_models', {'baseUrl': baseUrl, 'apiKey': apiKey});
    return list.map((e) => (e as Map).cast<String, dynamic>()).toList();
  }

  Future<void> setModel(ModelInfo m) async {
    _applyState(await client.call<Map<String, dynamic>>('set_model', {'provider': m.provider, 'model': m.id}));
    notifyListeners();
  }

  Future<void> setPlanMode(bool on) async {
    _applyState(await client.call<Map<String, dynamic>>('plan_mode', {'on': on}));
    notifyListeners();
  }

  /// Leaves plan mode and tells the agent to carry out its plan.
  Future<void> approvePlan([String? text]) async {
    _applyState(await client.call<Map<String, dynamic>>('plan_approve', {'text': ?text}));
    notifyListeners();
  }

  /// Sends with images (base64) attached; files are referenced by path in [text].
  Future<void> sendWith(String text, {List<Map<String, String>> images = const []}) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty && images.isEmpty) return;
    if (_isCompactCommand(trimmed)) return _compactCommand(trimmed);
    if (compacting) {
      _queuedDuringCompaction.add((text: trimmed, images: images));
      notifyListeners();
      return;
    }
    try {
      await client.call('prompt', {'text': trimmed.isEmpty ? 'See the attached image.' : trimmed, 'images': images});
    } on AgentError catch (e) {
      _addNotice(e.message, error: true);
    }
  }

  // -------------------------------------------------------------------------
  // Context compaction (/compact and pi's own compaction)

  static final _compactPattern = RegExp(r'^/compact(?:\s+([\s\S]*))?$');

  bool _isCompactCommand(String text) => _compactPattern.hasMatch(text);

  /// True while a compaction row is running (manual or automatic).
  bool get compacting => _runningCompaction != null && _runningCompaction!.status == CompactionStatus.running;

  /// Messages waiting for the running compaction to finish.
  int get queuedDuringCompaction => _queuedDuringCompaction.length;

  /// Text handed back to the composer because compaction failed; read once.
  String? takeReturnedInput() {
    final text = _returnedInput;
    _returnedInput = null;
    return text;
  }

  /// `/compact` or `/compact <wish>`: never sent to the model as a message.
  Future<void> _compactCommand(String text) async {
    final match = _compactPattern.firstMatch(text);
    final instructions = (match?.group(1) ?? '').trim();
    if (compacting) {
      _addNotice('Сжатие уже идёт');
      return;
    }
    try {
      await client.call('compact', {if (instructions.isNotEmpty) 'instructions': instructions});
    } on AgentError catch (e) {
      _addNotice(e.message.contains('already in progress') ? 'Сжатие уже идёт' : e.message, error: true);
    }
  }

  /// Retry from the failed compaction row.
  Future<void> retryCompaction() => _compactCommand('/compact');

  void _startCompactionRow({String? reason, DateTime? startedAt}) {
    if (_runningCompaction != null) return;
    final entry = CompactionEntry(status: CompactionStatus.running, reason: reason, startedAt: startedAt);
    _runningCompaction = entry;
    entries.add(entry);
    _compactionWatchdog?.cancel();
    _compactionWatchdog = Timer(const Duration(minutes: 5), () {
      final running = _runningCompaction;
      if (running == null) return;
      _runningCompaction = null;
      running.status = CompactionStatus.failed;
      running.error = 'Сжатие не ответило за 5 минут: агент не прислал результат.';
      unawaited(client.call('abort').catchError((_) => null));
      _returnQueued();
      notifyListeners();
    });
    notifyListeners();
  }

  void _finishCompaction(Map<String, dynamic> e) {
    _compactionWatchdog?.cancel();
    _compactionWatchdog = null;
    var entry = _runningCompaction;
    if (entry == null) {
      // The host compacted before this app instance saw compaction_start.
      entry = CompactionEntry(status: CompactionStatus.running, reason: e['reason'] as String?);
      entries.add(entry);
    }
    _runningCompaction = null;
    final result = (e['result'] as Map?)?.cast<String, dynamic>();
    final message = (e['errorMessage'] as String? ?? '').trim();
    if (e['aborted'] == true) {
      entry.status = CompactionStatus.aborted;
      _returnQueued();
    } else if (result != null) {
      entry.status = CompactionStatus.done;
      entry.tokensBefore = (result['tokensBefore'] as num?)?.toInt();
      entry.tokensAfter = (result['estimatedTokensAfter'] as num?)?.toInt();
      entry.summary = result['summary'] as String?;
      _sendQueued();
    } else if (RegExp(r'nothing to compact|already compacted', caseSensitive: false).hasMatch(message)) {
      entry.status = CompactionStatus.nothing;
      _returnQueued();
    } else {
      entry.status = CompactionStatus.failed;
      entry.error = message.isEmpty ? 'Сжатие не удалось: агент не прислал текст ошибки' : message;
      _returnQueued();
    }
    if (e['willRetry'] == true) {
      entries.add(CompactionEntry(status: CompactionStatus.retrying));
    }
    _refreshStateQuietly();
    notifyListeners();
  }

  /// Messages typed while compaction ran go out now that it succeeded.
  void _sendQueued() {
    if (_queuedDuringCompaction.isEmpty) return;
    final queue = List.of(_queuedDuringCompaction);
    _queuedDuringCompaction.clear();
    for (final q in queue) {
      unawaited(sendWith(q.text, images: q.images));
    }
  }

  /// ... and come back to the composer when it failed or was cancelled.
  void _returnQueued() {
    if (_queuedDuringCompaction.isEmpty) return;
    final queue = List.of(_queuedDuringCompaction);
    _queuedDuringCompaction.clear();
    final text = queue.map((q) => q.text).where((t) => t.isNotEmpty).join('\n');
    if (text.isNotEmpty) _returnedInput = text;
    notifyListeners();
  }

  /// Rewinds to just before a user message; returns its text for editing.
  Future<String> editMessage(String entryId) async {
    final r = await client.call<Map>('edit_message', {'entryId': entryId});
    await loadHistory();
    return r['text'] as String? ?? '';
  }

  /// Copies this chat into a new one, rewound to just before [entryId].
  Future<String> forkAt(String? entryId) async {
    final r = (await client.call<Map>('fork_session', {'entryId': ?entryId})).cast<String, dynamic>();
    _applyState(r);
    await loadHistory();
    return r['text'] as String? ?? '';
  }

  Future<void> setThinking(String level) async {
    _applyState(await client.call<Map<String, dynamic>>('set_thinking', {'level': level}));
    notifyListeners();
  }

  Future<void> login(String provider, String method) async {
    await client.call('login', {'provider': provider, 'method': method});
    await refreshProviders();
    if (model == null) {
      _applyState(await client.call<Map<String, dynamic>>('state'));
      if (model == null && models.isNotEmpty) await setModel(models.first);
    }
    notifyListeners();
  }

  void answerAuth(int authId, String? value) {
    client.call('auth_reply', {'authId': authId, 'value': value, 'cancel': value == null});
  }

  Future<void> logout(String provider) async {
    await client.call('logout', {'provider': provider});
    await refreshProviders();
    _applyState(await client.call<Map<String, dynamic>>('state'));
    notifyListeners();
  }

  // -------------------------------------------------------------------------
  // Event handling

  void _onRecord(Map<String, dynamic> record) {
    switch (record['type']) {
      case 'event':
        _onEvent((record['event'] as Map).cast<String, dynamic>());
      case 'auth_prompt' || 'auth_event' || 'auth_dismiss':
        authRecords.add(record);
      case 'notice':
        // Startup hints ("no models") are covered by the empty state; the rest
        // (model fallback, triggers) are worth showing.
        final message = record['message'] as String? ?? '';
        if (!message.startsWith('No models available')) _addNotice(message);
      // The host changed session state on its own (e.g. a fallback model).
      case 'state':
        _applyState((record['state'] as Map).cast<String, dynamic>());
        notifyListeners();
      case 'error':
        _addNotice(readableError(record['message'] as String? ?? 'Error'), error: true);
      case 'exit':
        if (status == BootStatus.ready) {
          status = BootStatus.failed;
          bootError = 'The agent process stopped (code ${record['code']}).\n\n${client.stderrTail.join('\n')}';
          _setBusy(false);
          _compactionWatchdog?.cancel();
          _compactionWatchdog = null;
          final running = _runningCompaction;
          if (running != null) {
            _runningCompaction = null;
            running.status = CompactionStatus.failed;
            running.error = 'Агент остановился во время сжатия (код ${record['code']}).';
            _returnQueued();
          }
          notifyListeners();
        }
    }
  }

  void _onEvent(Map<String, dynamic> e) {
    switch (e['type']) {
      case 'agent_start':
        _setBusy(true);
      case 'agent_settled':
        _setBusy(false);
        _streaming = null;
        _refreshStateQuietly();
      case 'message_start':
        _addMessage((e['message'] as Map).cast<String, dynamic>());
      case 'message_update':
        _applyDelta((e['assistantMessageEvent'] as Map).cast<String, dynamic>());
      case 'message_end':
        final message = (e['message'] as Map).cast<String, dynamic>();
        if (message['role'] == 'assistant') {
          (_streaming ?? _lastAssistant())?.applyMessage(message);
          _streaming = null;
        }
      case 'tool_execution_start':
        tools[e['toolCallId'] as String] = ToolRun(e['toolCallId'] as String);
      case 'tool_execution_update':
        final run = tools.putIfAbsent(e['toolCallId'] as String, () => ToolRun(e['toolCallId'] as String));
        run.output = contentText((e['partialResult'] as Map?)?['content']);
      case 'tool_execution_end':
        final run = tools.putIfAbsent(e['toolCallId'] as String, () => ToolRun(e['toolCallId'] as String));
        run.output = contentText((e['result'] as Map?)?['content']);
        run.status = e['isError'] == true ? ToolStatus.failed : ToolStatus.done;
      case 'compaction_start':
        _startCompactionRow(reason: e['reason'] as String?);
      case 'compaction_end':
        _finishCompaction(e.cast<String, dynamic>());
      case 'session_info_changed':
        sessionName = e['name'] as String?;
      case 'thinking_level_changed':
        thinkingLevel = e['level'] as String? ?? thinkingLevel;
      default:
        return;
    }
    _scheduleNotify();
  }

  void _addMessage(Map<String, dynamic> m, {bool fromHistory = false, bool hideCompactionSummary = false}) {
    switch (m['role']) {
      case 'user':
        entries.add(UserEntry(contentText(m['content']), images: contentImages(m['content'])));
      case 'assistant':
        final entry = AssistantEntry();
        if (fromHistory || (m['content'] as List?)?.isNotEmpty == true) entry.applyMessage(m);
        entry.streaming = !fromHistory;
        entries.add(entry);
        if (!fromHistory) _streaming = entry;
      case 'toolResult':
        final run = tools.putIfAbsent(m['toolCallId'] as String, () => ToolRun(m['toolCallId'] as String));
        run.output = contentText(m['content']);
        run.status = m['isError'] == true ? ToolStatus.failed : ToolStatus.done;
      case 'bashExecution':
        entries.add(NoticeEntry('\$ ${m['command']}\n${m['output']}'));
      case 'compactionSummary':
        // Older sessions have no persisted compaction note; show the summary row anyway.
        if (hideCompactionSummary) return;
        entries.add(CompactionEntry(
          status: CompactionStatus.done,
          tokensBefore: (m['tokensBefore'] as num?)?.toInt(),
          summary: m['summary'] as String?,
        ));
    }
  }

  void _applyDelta(Map<String, dynamic> d) {
    final entry = _streaming ??= _lastAssistant();
    if (entry == null) return;
    final index = d['contentIndex'] as int? ?? 0;
    switch (d['type']) {
      case 'text_start':
        entry.block(index, BlockKind.text);
      case 'text_delta':
        entry.block(index, BlockKind.text).buffer.write(d['delta'] ?? '');
      case 'text_end':
        entry.block(index, BlockKind.text).text = d['content'] as String? ?? '';
      case 'thinking_start':
        entry.block(index, BlockKind.thinking);
      case 'thinking_delta':
        entry.block(index, BlockKind.thinking).buffer.write(d['delta'] ?? '');
      case 'thinking_end':
        entry.block(index, BlockKind.thinking).text = d['content'] as String? ?? '';
      case 'toolcall_start':
        entry.block(index, BlockKind.toolCall)
          ..toolCallId = d['id'] as String?
          ..toolName = d['toolName'] as String?;
      case 'toolcall_delta':
        final block = entry.block(index, BlockKind.toolCall);
        block.toolCallId ??= d['id'] as String?;
        block.toolName ??= d['toolName'] as String?;
        block.buffer.write(d['delta'] ?? '');
      case 'toolcall_end':
        final call = (d['toolCall'] as Map?)?.cast<String, dynamic>();
        if (call != null) {
          entry.block(index, BlockKind.toolCall)
            ..toolCallId = call['id'] as String?
            ..toolName = call['name'] as String?
            ..args = (call['arguments'] as Map?)?.cast<String, dynamic>();
        }
    }
  }

  AssistantEntry? _lastAssistant() {
    for (final e in entries.reversed) {
      if (e is AssistantEntry) return e.streaming ? e : null;
    }
    return null;
  }

  void _addNotice(String text, {bool error = false}) {
    entries.add(NoticeEntry(text, error: error));
    notifyListeners();
  }

  void _resetTranscript() {
    entries.clear();
    tools.clear();
    _streaming = null;
    _runningCompaction = null;
    _compactionWatchdog?.cancel();
    _compactionWatchdog = null;
    _queuedDuringCompaction.clear();
  }

  void _setBusy(bool value) {
    if (busy == value) return;
    busy = value;
    client.setBusy(value);
  }

  void _applyState(Map<String, dynamic> s) {
    final m = s['model'];
    model = m == null ? null : ModelInfo((m as Map).cast<String, dynamic>());
    thinkingLevel = s['thinkingLevel'] as String? ?? 'off';
    thinkingLevels = (s['thinkingLevels'] as List? ?? const ['off']).cast<String>();
    sessionId = s['sessionId'] as String?;
    sessionName = s['sessionName'] as String?;
    sessionFile = s['sessionFile'] as String?;
    cwd = s['cwd'] as String? ?? cwd;
    billingNotice = s['billingNotice'] as String?;
    planMode = s['planMode'] == true;
    approvalMode = s['approvalMode'] as String? ?? approvalMode;
    if (s['isStreaming'] is bool) _setBusy(s['isStreaming'] as bool);
    // Keep the compaction row in step with the host: a run started while the app
    // was away gets its row; a row still marked running when the host is idle ended
    // without its event reaching us (process restart, lost connection).
    final live = s['compaction'];
    if (live is Map) {
      if (_runningCompaction == null) {
        _startCompactionRow(
          reason: live['reason'] as String?,
          startedAt: live['since'] is num ? DateTime.fromMillisecondsSinceEpoch((live['since'] as num).toInt()) : null,
        );
      }
    } else if (_runningCompaction != null) {
      _compactionWatchdog?.cancel();
      _compactionWatchdog = null;
      final running = _runningCompaction!;
      _runningCompaction = null;
      running.status = CompactionStatus.failed;
      running.error = 'Связь с агентом прервалась во время сжатия.';
      _returnQueued();
    }
  }

  /// Re-reads session state after something outside the chat changed it (the shell).
  Future<void> refreshState() async {
    _applyState(await client.call<Map<String, dynamic>>('state'));
    notifyListeners();
  }

  Future<void> _refreshStateQuietly() async {
    try {
      _applyState(await client.call<Map<String, dynamic>>('state'));
      notifyListeners();
    } catch (_) {}
  }

  /// Coalesces streaming updates to roughly one rebuild per frame.
  void _scheduleNotify() {
    if (_notifyTimer?.isActive ?? false) return;
    _notifyTimer = Timer(const Duration(milliseconds: 32), notifyListeners);
  }

  @override
  void dispose() {
    _notifyTimer?.cancel();
    _compactionWatchdog?.cancel();
    authRecords.close();
    super.dispose();
  }
}

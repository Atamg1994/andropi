/// Subagents: pi extensions that spawn a separate pi process for a task, and
/// the agent definitions they read. See agent/src/subagents.ts.

class AgentInfo {
  AgentInfo(this.json);
  final Map<String, dynamic> json;

  String get name => json['name'] as String? ?? '';
  String get file => json['file'] as String? ?? '';
  String get path => json['path'] as String? ?? '';
  String get scope => json['scope'] as String? ?? 'user';
  bool get project => scope == 'project';
  bool get builtin => json['builtin'] == true;
  String get description => json['description'] as String? ?? '';
  String get instructions => json['instructions'] as String? ?? '';
  /// null means "all tools".
  List<String>? get tools => (json['tools'] as List?)?.cast<String>();
  /// null means "same as the chat".
  String? get model => json['model'] as String?;
  String? get thinking => json['thinking'] as String?;
  /// Another file with the same agent name wins over this one.
  bool get shadowed => json['shadowed'] == true;
}

/// What the manager screen needs: the agents, the model list for the picker and
/// the chat's current model/thinking (shown as "same as chat").
class AgentsSnapshot {
  AgentsSnapshot(this.json);
  final Map<String, dynamic> json;

  List<AgentInfo> get agents =>
      ((json['agents'] as List?) ?? const []).map((e) => AgentInfo((e as Map).cast<String, dynamic>())).toList();

  String get dir => json['dir'] as String? ?? '';

  List<String> get thinkingLevels =>
      ((json['defaults']?['thinkingLevels'] as List?) ?? const ['off', 'low', 'medium', 'high']).cast<String>();

  String? get chatModel => json['defaults']?['model'] as String?;
  String? get chatThinking => json['defaults']?['thinking'] as String?;

  List<String> get log => ((json['log']?['lines'] as List?) ?? const []).cast<String>();
}

/// What the editor sends back to the host.
class AgentDraft {
  const AgentDraft({
    this.path,
    this.scope = 'user',
    required this.name,
    required this.description,
    required this.instructions,
    this.tools,
    this.model,
    this.thinking,
    this.builtin = false,
  });

  /// Existing file to overwrite; null creates <scope>/<name>.md.
  final String? path;
  final String scope;
  final String name;
  final String description;
  final String instructions;
  final List<String>? tools;
  final String? model;
  final String? thinking;
  final bool builtin;

  Map<String, dynamic> toJson() => {
    'path': ?path,
    'scope': scope,
    'name': name,
    'description': description,
    'instructions': instructions,
    'tools': tools,
    'model': model,
    'thinking': thinking,
    'builtin': builtin,
  };
}

import 'package:flutter/foundation.dart';

enum SshAlgorithmKind { cipher, hostKey, kex, mac }

/// An empty category uses CommandS's usual OpenSSH options.
class SshAlgorithms {
  const SshAlgorithms.defaults() : _values = const {};

  SshAlgorithms(Map<SshAlgorithmKind, Iterable<String>> values)
    : _values = {
        for (final entry in values.entries)
          entry.key: List.unmodifiable(
            entry.value.where(isAlgorithmName).toSet(),
          ),
      };

  final Map<SshAlgorithmKind, List<String>> _values;

  // These names can appear in the Windows SSH launcher. Reject shell syntax,
  // wildcards and OpenSSH list modifiers even when a profile is imported.
  static final _name = RegExp(r'[a-zA-Z0-9][a-zA-Z0-9@._+-]{0,127}');
  static bool isAlgorithmName(String value) =>
      _name.matchAsPrefix(value)?.end == value.length;

  List<String> operator [](SshAlgorithmKind kind) => _values[kind] ?? const [];
  bool get isDefault => _values.values.every((names) => names.isEmpty);

  Map<String, List<String>> toJson() => {
    for (final kind in SshAlgorithmKind.values)
      if (this[kind].isNotEmpty) kind.name: this[kind],
  };

  factory SshAlgorithms.fromJson(Object? value) {
    if (value is! Map) return const SshAlgorithms.defaults();
    return SshAlgorithms({
      for (final kind in SshAlgorithmKind.values)
        if (value[kind.name] case final List names)
          kind: names.whereType<String>(),
    });
  }

  @override
  bool operator ==(Object other) =>
      other is SshAlgorithms &&
      SshAlgorithmKind.values.every(
        (kind) => listEquals(this[kind], other[kind]),
      );

  @override
  int get hashCode => Object.hashAll(
    SshAlgorithmKind.values.map((kind) => Object.hashAll(this[kind])),
  );
}

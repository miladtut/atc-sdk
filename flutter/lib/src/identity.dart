/// The control plane namespaces identities as `<projectId>:<identity>`; an app only ever sees its own identities.
class IdentityMapper {
  String? _prefix;
  String _myIdentity = '';
  String _localFull = '';

  /// [prefix] is `identityPrefix` from the token response. Without it, the prefix is derived from the local identity.
  void configure({required String myIdentity, String? prefix}) {
    _myIdentity = myIdentity;
    _prefix = prefix;
    _localFull = '';
  }

  /// Call once connected, so the prefix can be derived when the backend does not send `identityPrefix`.
  void learnLocal(String fullIdentity) => _localFull = fullIdentity;

  String get prefix {
    final p = _prefix;
    if (p != null && p.isNotEmpty) return p;
    return _myIdentity.isNotEmpty && _localFull.endsWith(_myIdentity) ? _localFull.substring(0, _localFull.length - _myIdentity.length) : '';
  }

  /// LiveKit identity -> the identity your app chose.
  String plain(String identity) {
    final p = prefix;
    return p.isNotEmpty && identity.startsWith(p) ? identity.substring(p.length) : identity;
  }

  /// The identity your app chose -> LiveKit identity (what you address data messages and RPC to).
  String full(String identity) {
    final p = prefix;
    return p.isNotEmpty && !identity.startsWith(p) ? '$p$identity' : identity;
  }
}

/// Turns the platform's cryptic device errors into sentences an app can show.
String mediaErrorMessage(Object error, String what) {
  final s = error.toString().toLowerCase();
  if (s.contains('notallowed') || s.contains('permissiondenied') || s.contains('permission denied') || s.contains('permission_denied') || s.contains('denied')) {
    return 'permission to use the $what was denied';
  }
  if (s.contains('notfound') || s.contains('devicesnotfound') || s.contains('overconstrained') || s.contains('no device') || s.contains('requested device not found')) {
    return 'no $what was found';
  }
  if (s.contains('notreadable') || s.contains('in use') || s.contains('could not start') || s.contains('trackstart')) {
    return 'the $what is in use by another application';
  }
  return error is Exception || error is Error ? error.toString() : '$error';
}

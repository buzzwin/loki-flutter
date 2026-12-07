import 'dart:convert';

/// How structured fields are written into the log line.
enum LokiLineFormat {
  /// `{"msg":"...","key":"value"}`; query with `| json`.
  json,

  /// `msg="..." key=value`; query with `| logfmt`.
  logfmt;

  /// Formats [message] and [fields] as a single line.
  String format(String message, Map<String, Object?> fields) {
    switch (this) {
      case LokiLineFormat.json:
        return _json(message, fields);
      case LokiLineFormat.logfmt:
        return _logfmt(message, fields);
    }
  }
}

String _json(String message, Map<String, Object?> fields) {
  final map = <String, Object?>{'msg': message};
  fields.forEach((k, v) => map[k == 'msg' ? 'field_msg' : k] = v);
  return jsonEncode(map, toEncodable: (o) => o.toString());
}

String _logfmt(String message, Map<String, Object?> fields) {
  final buf = StringBuffer('msg=${_logfmtValue(message)}');
  fields.forEach((k, v) {
    final key = k == 'msg' ? 'field_msg' : k.replaceAll(RegExp(r'[\s="]'), '_');
    buf.write(' $key=${_logfmtValue(_stringify(v))}');
  });
  return buf.toString();
}

String _stringify(Object? v) {
  if (v == null) return '';
  if (v is String) return v;
  if (v is num || v is bool) return v.toString();
  try {
    return jsonEncode(v, toEncodable: (o) => o.toString());
  } on Object {
    return v.toString();
  }
}

final _needsQuote = RegExp(r'[\s="\\]');

String _logfmtValue(String v) {
  if (v.isNotEmpty && !_needsQuote.hasMatch(v)) return v;
  final escaped = v
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n')
      .replaceAll('\r', r'\r')
      .replaceAll('\t', r'\t');
  return '"$escaped"';
}

import 'dart:io';

/// Gzip-compresses [bytes], or returns `null` where compression is not
/// available (the web).
List<int>? gzipBytes(List<int> bytes) => gzip.encode(bytes);

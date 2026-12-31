// Sentence chunking and markdown stripping for TTS synthesis.
//
// Direct port of `spoken()` and `Chunker` from `serve_chat.py`.

const Set<String> _hardStops = {'。', '！', '？', '；', '…', '\n'};
const Set<String> _softStops = {'.', '!', '?', ';'};
const Set<String> _pauses = {'，', ',', '、', '：', ':'};
const Set<String> _closers = {'"', "'", '”', '’', '」', '』', '）', ')', ']'};
const Set<String> _trailing = {..._closers, ..._hardStops, ..._softStops};

const int _firstChunkChars = 12;
const int _maxChunkChars = 150;
const int _minSpokenChars = 2;

final RegExp _markdownLink = RegExp(r'\[([^\]]*)\]\([^)]*\)');
final RegExp _urlPattern = RegExp(r'https?://\S+');
final RegExp _headingOrList = RegExp(
  r'^\s{0,3}(#{1,6}|[-*+]|\d+[.)])\s+',
  multiLine: true,
);
final RegExp _markdownPunct = RegExp(r'[*_`~#|>]+');
final RegExp _emojiPattern = RegExp(
  r'[\u{1F000}-\u{1FAFF}\u2600-\u27BF\uFE0F\u200D]',
  unicode: true,
);
final RegExp _whitespace = RegExp(r'\s+');
final RegExp _isSpace = RegExp(r'\s');

/// Strip markdown, links, URLs, and emoji before sending text to TTS.
String spoken(String text) {
  var out = text.replaceAllMapped(_markdownLink, (m) => m.group(1) ?? '');
  out = out.replaceAll(_urlPattern, '');
  out = out.replaceAll(_headingOrList, '');
  out = out.replaceAll(_markdownPunct, '');
  out = out.replaceAll(_emojiPattern, '');
  out = out.replaceAll(_whitespace, ' ');
  return out.trim();
}

/// Splits streamed LLM text into speakable chunks while the reply generates.
class TextChunker {
  String _buffer = '';
  bool _first = true;

  /// Feed incremental text delta. Pass [isFinal] = true when the stream ends.
  List<String> feed(String text, {bool isFinal = false}) {
    _buffer += text;
    final rawChunks = <String>[];
    var start = 0;
    var i = 0;

    while (i < _buffer.length) {
      final c = _buffer[i];
      final length = i + 1 - start;
      final isCut =
          _hardStops.contains(c) ||
          (_softStops.contains(c) &&
              i + 1 < _buffer.length &&
              _isSpace.hasMatch(_buffer[i + 1])) ||
          (_pauses.contains(c) &&
              length >= (_first ? _firstChunkChars : _maxChunkChars));

      if (isCut) {
        var end = i + 1;
        while (end < _buffer.length && _trailing.contains(_buffer[end])) {
          end++;
        }
        if (end == _buffer.length && !isFinal) {
          // The next token may still continue this run of punctuation/closers.
          break;
        }
        final slice = _buffer.substring(start, end);
        if (spoken(slice).length >= _minSpokenChars) {
          rawChunks.add(slice);
          start = end;
          _first = false;
        }
        i = end;
      } else {
        i++;
      }
    }

    _buffer = _buffer.substring(start);
    if (isFinal && spoken(_buffer).isNotEmpty) {
      rawChunks.add(_buffer);
      _buffer = '';
    }

    return [
      for (final chunk in rawChunks)
        if (spoken(chunk).isNotEmpty) spoken(chunk),
    ];
  }
}

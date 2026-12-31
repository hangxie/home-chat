import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/core/text_chunker.dart';

void main() {
  group('spoken()', () {
    test('strips markdown links, urls, headings, formatting, and emoji', () {
      expect(
        spoken(
          '### **Hello** [world](https://example.com) 🎉 https://foo.bar/baz !',
        ),
        'Hello world !',
      );
      expect(spoken('Check https://foo.bar/baz!'), 'Check');
      expect(
        spoken('- item one\n1. item two\n`code`'),
        'item one item two code',
      );
    });
  });

  group('TextChunker', () {
    test(
      'keeps decimal numbers intact and splits on sentence stop + space',
      () {
        final chunker = TextChunker();
        expect(chunker.feed('Pi is 3.14. '), ['Pi is 3.14.']);
        expect(chunker.feed('Next sentence!', isFinal: true), [
          'Next sentence!',
        ]);
      },
    );

    test('splits CJK sentences on hard stops and keeps trailing closers', () {
      final chunker = TextChunker();
      expect(chunker.feed('你好世界。”然后'), ['你好世界。”']);
      expect(chunker.feed('再见。', isFinal: true), ['然后再见。']);
    });

    test('splits early at a pause on the first chunk once >= 12 chars', () {
      final chunker = TextChunker();
      expect(chunker.feed('Good morning everyone, '), [
        'Good morning everyone,',
      ]);
      // Subsequent chunks do not split on short commas.
      expect(chunker.feed('short pause, still going '), isEmpty);
      expect(chunker.feed('done.', isFinal: true), [
        'short pause, still going done.',
      ]);
    });

    test('holds trailing punctuation until next token unless final', () {
      final chunker = TextChunker();
      expect(chunker.feed('Really?'), isEmpty);
      expect(chunker.feed('! Yes'), ['Really?!']);
      expect(chunker.feed('', isFinal: true), ['Yes']);
    });
  });
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('lib/ 下全部 CachedNetworkImage 调用均显式设置 memCacheWidth 或 memCacheHeight', () {
    final missing = <String>[];
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));

    for (final file in files) {
      final content = file.readAsStringSync();
      var idx = 0;
      while (true) {
        final pos = content.indexOf('CachedNetworkImage(', idx);
        if (pos == -1) break;
        // 提取匹配的括号区间
        var depth = 0;
        var end = pos + 'CachedNetworkImage'.length;
        for (var i = end; i < content.length; i++) {
          final ch = content[i];
          if (ch == '(') {
            depth++;
          } else if (ch == ')') {
            depth--;
            if (depth == 0) {
              end = i + 1;
              break;
            }
          }
        }
        final callSrc = content.substring(pos, end);
        if (!callSrc.contains('memCacheWidth') &&
            !callSrc.contains('memCacheHeight')) {
          final line = content.substring(0, pos).split('\n').length;
          missing.add('${file.path.replaceAll('\\', '/')}:$line');
        }
        idx = end;
      }
    }

    expect(
      missing,
      isEmpty,
      reason: '以下 CachedNetworkImage 未设置 memCacheWidth/memCacheHeight: $missing',
    );
  });
}

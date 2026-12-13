import 'dart:convert';

import 'package:conduit_core/services/structured_output.dart';
import 'package:flutter_test/flutter_test.dart';

/// 致学超脑AI v4.4.12：AI 生成文件产物解析回归测试。
void main() {
  group('generatedChatFiles', () {
    test('抽取 code_interpreter 条目的 files 并归一化', () {
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'code_interpreter',
          'code': 'write_excel()',
          'files': <dynamic>[
            <String, dynamic>{
              'id': 'f1',
              'filename': 'report.xlsx',
              'size': 1234,
            },
          ],
        },
      ];
      final files = generatedChatFiles(output);
      expect(files, hasLength(1));
      expect(files.single['id'], 'f1');
      expect(files.single['name'], 'report.xlsx');
      expect(files.single['url'], '/api/v1/files/f1/content');
      expect(files.single['size'], 1234);
    });

    test('抽取工具结果 JSON 文本里的 files，并按 id 去重三来源', () {
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'function_call',
          'call_id': 'call1',
          'name': 'code_interpreter',
          'files': <dynamic>[
            <String, dynamic>{'id': 'f2', 'filename': 'slides.pptx'},
          ],
        },
        <String, dynamic>{
          'type': 'function_call_output',
          'call_id': 'call1',
          'output': jsonEncode(<String, dynamic>{
            'files': <dynamic>[
              <String, dynamic>{'id': 'f2', 'filename': 'slides.pptx'},
              <String, dynamic>{'id': 'f3', 'filename': 'data.csv'},
            ],
          }),
        },
        <String, dynamic>{
          'type': 'custom_tool_call_output',
          'call_id': 'call2',
          'files': <dynamic>[
            <String, dynamic>{
              'id': 'f3',
              'filename': 'data.csv',
              'url': '/api/v1/files/f3/content?token=abc',
            },
          ],
        },
      ];
      final files = generatedChatFiles(output);
      expect(files.map((file) => file['id']), <String>['f2', 'f3']);
    });

    test('代码解释器结构块的 files 字段被保留', () {
      final blocks = parseOpenWebUIStructuredOutput(<dynamic>[
        <String, dynamic>{
          'type': 'code_interpreter',
          'code': 'x = 1',
          'files': <dynamic>[
            <String, dynamic>{'id': 'f4', 'name': 'chart.png'},
          ],
        },
      ]);
      final block = blocks.single;
      expect(block, isA<StructuredOutputCodeInterpreterBlock>());
      expect((block as StructuredOutputCodeInterpreterBlock).files, isNotNull);
    });

    test('空 output 与无 files 时不产生产物', () {
      expect(generatedChatFiles(null), isEmpty);
      expect(
        generatedChatFiles(<dynamic>[
          <String, dynamic>{'type': 'message', 'content': 'hello'},
        ]),
        isEmpty,
      );
    });
  });
}

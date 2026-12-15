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

    test('工具结果 output 的 input_text JSON 内的 output_files 也能解析', () {
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'function_call_output',
          'call_id': 'call_real_1',
          'output': <dynamic>[
            <String, dynamic>{
              'type': 'input_text',
              'text': jsonEncode(<String, dynamic>{
                'output_files': <dynamic>[
                  <String, dynamic>{
                    'file_id': 'f-real-1',
                    'filename': '季度报告.docx',
                    'url': '/api/v1/files/f-real-1/content?token=signed',
                    'size': 2048,
                  },
                ],
              }),
            },
          ],
        },
      ];

      final files = generatedChatFiles(output);
      expect(files, hasLength(1));
      expect(files.single['id'], 'f-real-1');
      expect(files.single['filename'], '季度报告.docx');
      expect(files.single['url'], contains('token=signed'));
      expect(files.single['size'], 2048);
    });

    test('代码块包裹的 artifacts 与仅有文件名的条目不会整块丢失', () {
      final payload = jsonEncode(<String, dynamic>{
        'artifacts': <dynamic>[
          <String, dynamic>{'filename': 'chart.png', 'path': 'sandbox:/mnt/data/chart.png'},
          <String, dynamic>{'filename': 'summary.txt'},
        ],
      });
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'function_call_output',
          'call_id': 'call_real_2',
          'output': '```json\n$payload\n```',
        },
      ];

      final files = generatedChatFiles(output);
      expect(files.map((file) => file['filename']), <String>[
        'chart.png',
        'summary.txt',
      ]);
      expect(files.first['id'], 'sandbox:/mnt/data/chart.png');
      expect(files.last['id'], 'generated:summary.txt');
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

    // v4.4.15：以下覆盖用户实测“AI 生成 Excel/PPT 后说附件在下面却无卡片”
    // 的多种真实返回形态，确保 filesArray 非空从而触发现有卡片 UI。

    test('output 数组里裸文件描述符（无 files 键包裹）也被收下', () {
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'function_call_output',
          'call_id': 'call_bare',
          'output': <dynamic>[
            <String, dynamic>{
              'type': 'input_text',
              'text': '已完成',
            },
            <String, dynamic>{
              'id': 'f-bare',
              'filename': '季度汇报.xlsx',
              'url': '/api/v1/files/f-bare/content',
            },
          ],
        },
      ];
      final files = generatedChatFiles(output);
      expect(files.map((file) => file['id']), contains('f-bare'));
      expect(
        files.firstWhere((file) => file['id'] == 'f-bare')['filename'],
        '季度汇报.xlsx',
      );
    });

    test('files 被多层包裹（message > content > output > input_text JSON）仍能解析', () {
      final nested = jsonEncode(<String, dynamic>{
        'output': <dynamic>[
          <String, dynamic>{
            'type': 'input_text',
            'text': jsonEncode(<String, dynamic>{
              'generated_files': <dynamic>[
                <String, dynamic>{
                  'file_id': 'f-deep',
                  'file_name': '方案.pptx',
                  'size': 4096,
                },
              ],
            }),
          },
        ],
      });
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'message',
          'role': 'assistant',
          'content': <dynamic>[
            <String, dynamic>{'type': 'output_text', 'text': '附件在下面'},
          ],
          'metadata': <String, dynamic>{'tool_result': nested},
        },
      ];
      final files = generatedChatFiles(output);
      expect(files.map((file) => file['id']), contains('f-deep'));
      final deep = files.firstWhere((file) => file['id'] == 'f-deep');
      expect(deep['filename'], '方案.pptx');
      expect(deep['url'], '/api/v1/files/f-deep/content');
    });

    test('0.14.x 新字段名 created_files / outputFiles 也被识别', () {
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'function_call',
          'name': 'make_slides',
          'created_files': <dynamic>[
            <String, dynamic>{'id': 'f-new', 'filename': 'deck.pptx'},
          ],
        },
        <String, dynamic>{
          'type': 'custom_tool_call_output',
          'call_id': 'c-new',
          'outputFiles': <dynamic>[
            <String, dynamic>{'id': 'f-new2', 'filename': 'sheet.xlsx'},
          ],
        },
      ];
      expect(
        generatedChatFiles(output).map((file) => file['id']),
        <String>['f-new', 'f-new2'],
      );
    });

    test('display_file 结果即使调用条目缺失也能由 generatedChatFiles 兜底', () {
      final output = <dynamic>[
        <String, dynamic>{
          'type': 'function_call_output',
          'call_id': 'c-display',
          'output': <dynamic>[
            <String, dynamic>{
              'type': 'input_text',
              'text': jsonEncode(<String, dynamic>{
                'type': 'file',
                'source': 'open_webui',
                'exists': true,
                'displayed': true,
                'path': '/api/v1/files/f-disp/content',
                'name': '合同.pdf',
                'content_type': 'application/pdf',
              }),
            },
          ],
        },
      ];
      final files = generatedChatFiles(output);
      expect(files.map((file) => file['id']), contains('f-disp'));
    });
  });
}

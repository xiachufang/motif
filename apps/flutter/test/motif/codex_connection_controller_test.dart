import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/codex/codex_connection_controller.dart';
import 'package:motif/motif/codex/protocol/generated/codex_app_server_protocol.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('representative generated protocol messages round-trip', () {
    final requestJson = <String, Object?>{
      'method': 'initialize',
      'id': 7,
      'params': {
        'capabilities': {'experimentalApi': true},
        'clientInfo': {'name': 'motif', 'title': 'Motif', 'version': '1.2.3'},
      },
    };
    final request = CodexClientRequest.fromJson(requestJson);
    expect(request, isA<CodexInitializeRequest>());
    expect(request.toJson(), requestJson);

    final responseJson = <String, Object?>{
      'codexHome': '/tmp/codex',
      'platformFamily': 'unix',
      'platformOs': 'macos',
      'userAgent': 'codex-test',
    };
    expect(
      CodexInitializeResponse.fromJson(responseJson).toJson(),
      responseJson,
    );

    final notificationJson = <String, Object?>{'method': 'initialized'};
    expect(
      CodexClientNotification.fromJson(notificationJson).toJson(),
      notificationJson,
    );

    final errorJson = <String, Object?>{
      'id': 7,
      'error': {
        'code': -32000,
        'message': 'not ready',
        'data': {'retryable': true},
      },
    };
    expect(CodexJSONRPCError.fromJson(errorJson).toJson(), errorJson);
  });

  test(
    'performs experimental initialize then initialized and detaches',
    () async {
      late final _FakeWebSocket socket;
      final sent = <Map<String, Object?>>[];
      socket = _FakeWebSocket((message) {
        final json = (jsonDecode(message as String) as Map)
            .cast<String, Object?>();
        sent.add(json);
        if (json['method'] == 'initialize') {
          scheduleMicrotask(
            () => socket.addIncoming(
              jsonEncode({
                'id': json['id'],
                'result': {
                  'codexHome': '/tmp/codex',
                  'platformFamily': 'unix',
                  'platformOs': 'macos',
                  'userAgent': 'codex-cli/0.147.0',
                },
              }),
            ),
          );
        }
      });
      final transport = _FakeTransport(socket);
      final controller = CodexConnectionController(
        transport: transport,
        appVersionProvider: () async => '1.2.3',
      );

      await controller.start();

      expect(transport.connectCount, 1);
      expect(controller.state.phase, CodexConnectionPhase.connected);
      expect(controller.state.epoch, 1);
      expect(controller.state.response?.platformOs, 'macos');
      expect(sent.map((message) => message['method']), [
        'initialize',
        'initialized',
      ]);
      expect(sent.first['params'], {
        'capabilities': {'experimentalApi': true},
        'clientInfo': {'name': 'motif', 'title': 'Motif', 'version': '1.2.3'},
      });

      await controller.close();
      expect(transport.closeCount, 1);
    },
  );

  test(
    'project/list decodes projects with and without numeric positions',
    () async {
      late final _FakeWebSocket socket;
      final sent = <Map<String, Object?>>[];
      socket = _FakeWebSocket((message) {
        final json = (jsonDecode(message as String) as Map)
            .cast<String, Object?>();
        sent.add(json);
        final result = switch (json['method']) {
          'initialize' => <String, Object?>{
            'codexHome': '/tmp/codex',
            'platformFamily': 'unix',
            'platformOs': 'macos',
            'userAgent': 'codex-test',
          },
          'project/list' => <String, Object?>{
            'data': [
              {
                'id': 'project',
                'name': 'Project',
                'roots': [
                  {'path': '/one'},
                  {'path': '/two'},
                ],
                'metadata': {},
                'createdAt': 1,
                'updatedAt': 2,
              },
              {
                'id': 'legacy-project',
                'name': 'Legacy Project',
                'roots': [],
                'metadata': {},
                'position': 2,
                'createdAt': 1,
                'updatedAt': 2,
              },
            ],
            'nextCursor': 'next',
          },
          _ => null,
        };
        if (result != null) {
          scheduleMicrotask(
            () => socket.addIncoming(
              jsonEncode({'id': json['id'], 'result': result}),
            ),
          );
        }
      });
      final controller = CodexConnectionController(
        transport: _FakeTransport(socket),
        appVersionProvider: () async => '1.0',
      );
      await controller.start();
      final response = await controller.listProjects(
        const CodexProjectListParams(
          cursor: 'page',
          limit: 100,
          sortKey: CodexProjectSortKey.position,
        ),
      );
      expect(sent.last['method'], 'project/list');
      expect(sent.last['params'], {
        'cursor': 'page',
        'limit': 100,
        'sortKey': 'position',
      });
      expect(response.nextCursor, 'next');
      expect(response.data.map((project) => project.position), [null, 2]);
      expect(response.data.first.roots.map((r) => r.path.value), [
        '/one',
        '/two',
      ]);
      await controller.close();
    },
  );

  test(
    'queue RPCs serialize identifiers and decode server responses',
    () async {
      late final _FakeWebSocket socket;
      final sent = <Map<String, Object?>>[];
      final item = <String, Object?>{
        'id': 'queued',
        'clientUserMessageId': 'client',
        'input': [
          {'type': 'text', 'text': 'hello'},
        ],
      };
      socket = _FakeWebSocket((message) {
        final json = (jsonDecode(message as String) as Map)
            .cast<String, Object?>();
        sent.add(json);
        final result = switch (json['method']) {
          'initialize' => <String, Object?>{
            'codexHome': '/tmp/codex',
            'platformFamily': 'unix',
            'platformOs': 'macos',
            'userAgent': 'codex-test',
          },
          'thread/queue/add' ||
          'thread/queue/update' => <String, Object?>{'queuedSubmission': item},
          'thread/queue/list' => <String, Object?>{
            'data': [item],
            'nextCursor': 'next',
          },
          'thread/queue/delete' => <String, Object?>{'deleted': true},
          'thread/queue/reorder' => <String, Object?>{},
          'thread/queue/start' => <String, Object?>{
            'turn': {'id': 'turn', 'items': [], 'status': 'inProgress'},
          },
          _ => null,
        };
        if (result != null) {
          scheduleMicrotask(
            () => socket.addIncoming(
              jsonEncode({'id': json['id'], 'result': result}),
            ),
          );
        }
      });
      final controller = CodexConnectionController(
        transport: _FakeTransport(socket),
        appVersionProvider: () async => '1.0',
      );
      await controller.start();
      expect(
        (await controller.addThreadQueue(
          const CodexThreadQueueAddParams(
            threadId: 'thread',
            clientUserMessageId: 'client',
            input: [CodexTextUserInput(text: 'hello')],
          ),
        )).queuedSubmission.id,
        'queued',
      );
      expect(sent.last['params'], {
        'threadId': 'thread',
        'clientUserMessageId': 'client',
        'input': [
          {'type': 'text', 'text': 'hello'},
        ],
      });
      expect(
        (await controller.listThreadQueue(
          const CodexThreadQueueListParams(
            threadId: 'thread',
            cursor: 'page',
            limit: 10,
          ),
        )).nextCursor,
        'next',
      );
      expect(sent.last['params'], {
        'threadId': 'thread',
        'cursor': 'page',
        'limit': 10,
      });
      await controller.updateThreadQueue(
        const CodexThreadQueueUpdateParams(
          threadId: 'thread',
          queuedSubmissionId: 'queued',
          input: [CodexTextUserInput(text: 'edited')],
        ),
      );
      expect((sent.last['params'] as Map)['queuedSubmissionId'], 'queued');
      expect(
        (await controller.deleteThreadQueue(
          const CodexThreadQueueDeleteParams(
            threadId: 'thread',
            queuedSubmissionId: 'queued',
          ),
        )).deleted,
        isTrue,
      );
      await controller.reorderThreadQueue(
        const CodexThreadQueueReorderParams(
          threadId: 'thread',
          queuedSubmissionIds: ['b', 'a'],
        ),
      );
      expect((sent.last['params'] as Map)['queuedSubmissionIds'], ['b', 'a']);
      expect(
        (await controller.startThreadQueue(
          const CodexThreadQueueStartParams(
            threadId: 'thread',
            queuedSubmissionId: 'queued',
          ),
        )).turn.id,
        'turn',
      );
      expect(sent.skip(2).map((m) => m['method']), [
        'thread/queue/add',
        'thread/queue/list',
        'thread/queue/update',
        'thread/queue/delete',
        'thread/queue/reorder',
        'thread/queue/start',
      ]);
      await controller.close();
    },
  );

  test('unknown notification is retained as raw and typed fallback', () async {
    late final _FakeWebSocket socket;
    socket = _FakeWebSocket((message) {
      final json = jsonDecode(message as String) as Map;
      if (json['method'] == 'initialize') {
        scheduleMicrotask(
          () => socket.addIncoming(
            jsonEncode({
              'id': json['id'],
              'result': {
                'codexHome': '/tmp/codex',
                'platformFamily': 'unix',
                'platformOs': 'linux',
                'userAgent': 'codex-test',
              },
            }),
          ),
        );
      }
    });
    final controller = CodexConnectionController(
      transport: _FakeTransport(socket),
      appVersionProvider: () async => '1.0.0',
    );
    final raw = <Map<String, Object?>>[];
    final typed = <CodexJsonEncodable>[];
    final rawSub = controller.rawMessages.listen(raw.add);
    final typedSub = controller.typedMessages.listen(typed.add);
    await controller.start();

    socket.addIncoming(
      jsonEncode({
        'method': 'future/notification',
        'params': {'value': 1},
      }),
    );
    await Future<void>.delayed(Duration.zero);

    expect(raw.last['method'], 'future/notification');
    expect(typed.last, isA<CodexUnknownMessage>());

    await rawSub.cancel();
    await typedSub.cancel();
    await controller.close();
  });

  test('JSON-RPC initialization error can be retried', () async {
    _FakeWebSocket respondingSocket({required bool fail}) {
      late final _FakeWebSocket socket;
      socket = _FakeWebSocket((message) {
        final json = jsonDecode(message as String) as Map;
        if (json['method'] != 'initialize') return;
        scheduleMicrotask(
          () => socket.addIncoming(
            jsonEncode({
              'id': json['id'],
              if (fail)
                'error': {'code': -32000, 'message': 'not ready'}
              else
                'result': {
                  'codexHome': '/tmp/codex',
                  'platformFamily': 'unix',
                  'platformOs': 'linux',
                  'userAgent': 'codex-retry',
                },
            }),
          ),
        );
      });
      return socket;
    }

    final transport = _RetryTransport([
      respondingSocket(fail: true),
      respondingSocket(fail: false),
    ]);
    final controller = CodexConnectionController(
      transport: transport,
      appVersionProvider: () async => '1.0.0',
    );

    await controller.start();
    expect(controller.state.phase, CodexConnectionPhase.failed);
    expect(controller.state.error, contains('not ready'));

    await controller.retry();
    expect(controller.state.phase, CodexConnectionPhase.connected);
    expect(controller.state.epoch, 1);
    expect(controller.state.response?.userAgent, 'codex-retry');
    expect(transport.closeCount, 1);
    await controller.close();
    expect(transport.closeCount, 2);
  });

  test('automatically reconnects after an established socket closes', () async {
    _FakeWebSocket respondingSocket(String userAgent) {
      late final _FakeWebSocket socket;
      socket = _FakeWebSocket((message) {
        final json = jsonDecode(message as String) as Map;
        if (json['method'] != 'initialize') return;
        scheduleMicrotask(
          () => socket.addIncoming(
            jsonEncode({
              'id': json['id'],
              'result': {
                'codexHome': '/tmp/codex',
                'platformFamily': 'unix',
                'platformOs': 'linux',
                'userAgent': userAgent,
              },
            }),
          ),
        );
      });
      return socket;
    }

    final first = respondingSocket('codex-first');
    final transport = _RetryTransport([
      first,
      respondingSocket('codex-reconnected'),
    ]);
    final controller = CodexConnectionController(
      transport: transport,
      appVersionProvider: () async => '1.0.0',
      reconnectDelay: (_) => Duration.zero,
    );

    await controller.start();
    expect(controller.state.response?.userAgent, 'codex-first');

    await first.closeIncoming();
    await _waitFor(
      () => controller.state.response?.userAgent == 'codex-reconnected',
    );

    expect(controller.state.phase, CodexConnectionPhase.connected);
    expect(controller.state.epoch, 2);
    expect(transport.connectCount, 2);
    expect(transport.closeCount, 1);
    await controller.close();
  });

  test('closing the controller cancels a scheduled reconnect', () async {
    late final _FakeWebSocket socket;
    socket = _FakeWebSocket((message) {
      final json = jsonDecode(message as String) as Map;
      if (json['method'] != 'initialize') return;
      scheduleMicrotask(
        () => socket.addIncoming(
          jsonEncode({
            'id': json['id'],
            'result': {
              'codexHome': '/tmp/codex',
              'platformFamily': 'unix',
              'platformOs': 'linux',
              'userAgent': 'codex-test',
            },
          }),
        ),
      );
    });
    final transport = _FakeTransport(socket);
    final controller = CodexConnectionController(
      transport: transport,
      appVersionProvider: () async => '1.0.0',
      reconnectDelay: (_) => const Duration(milliseconds: 20),
    );

    await controller.start();
    await socket.closeIncoming();
    await controller.close();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(transport.connectCount, 1);
  });

  test('foreground resume actively probes a healthy Codex socket', () async {
    late final _FakeWebSocket socket;
    final methods = <Object?>[];
    socket = _FakeWebSocket((message) {
      final json = jsonDecode(message as String) as Map;
      methods.add(json['method']);
      final result = switch (json['method']) {
        'initialize' => {
          'codexHome': '/tmp/codex',
          'platformFamily': 'unix',
          'platformOs': 'linux',
          'userAgent': 'codex-test',
        },
        'account/read' => {'account': null, 'requiresOpenaiAuth': false},
        _ => null,
      };
      if (result != null) {
        scheduleMicrotask(
          () => socket.addIncoming(
            jsonEncode({'id': json['id'], 'result': result}),
          ),
        );
      }
    });
    final transport = _FakeTransport(socket);
    final controller = CodexConnectionController(
      transport: transport,
      appVersionProvider: () async => '1.0.0',
    );

    await controller.start();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await controller.probeOnResume();

    expect(methods, contains('account/read'));
    expect(transport.connectCount, 1);
    expect(controller.state.phase, CodexConnectionPhase.connected);
    await controller.close();
  });

  test('foreground resume immediately reconnects a half-open socket', () async {
    late final _FakeWebSocket first;
    first = _FakeWebSocket((message) {
      final json = jsonDecode(message as String) as Map;
      if (json['method'] != 'initialize') return;
      scheduleMicrotask(
        () => first.addIncoming(
          jsonEncode({
            'id': json['id'],
            'result': {
              'codexHome': '/tmp/codex',
              'platformFamily': 'unix',
              'platformOs': 'linux',
              'userAgent': 'codex-first',
            },
          }),
        ),
      );
    });
    late final _FakeWebSocket second;
    second = _FakeWebSocket((message) {
      final json = jsonDecode(message as String) as Map;
      if (json['method'] != 'initialize') return;
      scheduleMicrotask(
        () => second.addIncoming(
          jsonEncode({
            'id': json['id'],
            'result': {
              'codexHome': '/tmp/codex',
              'platformFamily': 'unix',
              'platformOs': 'linux',
              'userAgent': 'codex-reconnected',
            },
          }),
        ),
      );
    });
    final transport = _RetryTransport([first, second]);
    final controller = CodexConnectionController(
      transport: transport,
      appVersionProvider: () async => '1.0.0',
      reconnectDelay: (_) => const Duration(days: 1),
      resumeProbeTimeout: const Duration(milliseconds: 10),
    );

    await controller.start();
    await controller.probeOnResume();

    expect(transport.connectCount, 2);
    expect(controller.state.phase, CodexConnectionPhase.connected);
    expect(controller.state.response?.userAgent, 'codex-reconnected');
    await controller.close();
  });

  test(
    'missing Codex CLI is classified separately from socket failures',
    () async {
      final controller = CodexConnectionController(
        transport: const _FailingTransport(
          CodexCliNotFoundException('could not find an executable Codex CLI'),
        ),
        appVersionProvider: () async => '1.0.0',
      );

      await controller.start();

      expect(controller.state.phase, CodexConnectionPhase.failed);
      expect(
        controller.state.failureKind,
        CodexConnectionFailureKind.cliNotFound,
      );
      expect(controller.state.error, contains('Install the Codex CLI'));
      expect(controller.state.error, contains('MOTIFD_CODEX_PATH'));

      await controller.close();
    },
  );

  test(
    'typed requests use generated wire shapes and correlate responses',
    () async {
      late final _FakeWebSocket socket;
      final sent = <Map<String, Object?>>[];
      socket = _FakeWebSocket((message) {
        final json = (jsonDecode(message as String) as Map)
            .cast<String, Object?>();
        sent.add(json);
        final id = json['id'];
        Object? result;
        Object? error;
        switch (json['method']) {
          case 'initialize':
            result = {
              'codexHome': '/tmp/codex',
              'platformFamily': 'unix',
              'platformOs': 'macos',
              'userAgent': 'codex-test',
            };
          case 'thread/list':
            result = {'data': <Object?>[], 'nextCursor': null};
          case 'thread/search':
            result = {
              'data': [
                {'thread': threadJson('search-hit'), 'snippet': 'matched text'},
              ],
              'nextCursor': 'next-search',
            };
          case 'thread/read':
            result = {'thread': threadJson('thread-1')};
          case 'thread/turns/list':
            result = {
              'data': [
                {
                  'id': 'turn-page-1',
                  'items': <Object?>[],
                  'status': 'completed',
                },
              ],
              'nextCursor': 'older',
              'backwardsCursor': 'newer',
            };
          case 'thread/items/list':
            result = {
              'data': <Object?>[],
              'nextCursor': 'older-items',
              'backwardsCursor': 'newer-items',
            };
          case 'thread/name/set':
          case 'thread/archive':
          case 'thread/delete':
            result = <String, Object?>{};
          case 'thread/unarchive':
            result = {'thread': threadJson('thread-1')};
          case 'thread/start':
            result = {
              'approvalPolicy': 'never',
              'approvalsReviewer': 'user',
              'cwd': '/work/new-project',
              'model': 'codex-test',
              'modelProvider': 'openai',
              'sandbox': {'type': 'dangerFullAccess'},
              'thread': {
                ...threadJson('thread-new'),
                'cwd': '/work/new-project',
              },
            };
          case 'thread/fork':
            result = {
              'approvalPolicy': 'never',
              'approvalsReviewer': 'user',
              'cwd': '/work/motif',
              'model': 'codex-test',
              'modelProvider': 'openai',
              'sandbox': {'type': 'dangerFullAccess'},
              'thread': threadJson('thread-fork'),
            };
          case 'thread/unsubscribe':
            result = {'status': 'unsubscribed'};
          case 'fs/readFile':
            result = {'dataBase64': 'e30='};
          case 'fs/watch':
            result = {'path': '/tmp/state.json'};
          case 'fs/unwatch':
            result = <String, Object?>{};
          case 'fs/createDirectory':
          case 'fs/writeFile':
          case 'turn/interrupt':
            result = <String, Object?>{};
          case 'turn/start':
            result = {
              'turn': {
                'id': 'turn-1',
                'items': <Object?>[],
                'status': 'inProgress',
              },
            };
          case 'turn/steer':
            result = {'turnId': 'turn-1'};
          case 'model/list':
          case 'permissionProfile/list':
            result = {'data': <Object?>[]};
          case 'collaborationMode/list':
          case 'skills/list':
            result = {'data': <Object?>[]};
          case 'plugin/list':
            result = {'marketplaces': <Object?>[]};
          case 'thread/goal/get':
            result = {'goal': null};
          case 'thread/resume':
            error = {'code': -32000, 'message': 'resume unavailable'};
          default:
            return;
        }
        scheduleMicrotask(
          () => socket.addIncoming(
            jsonEncode({
              'id': id,
              if (error != null) 'error': error else 'result': result,
            }),
          ),
        );
      });
      final controller = CodexConnectionController(
        transport: _FakeTransport(socket),
        appVersionProvider: () async => '1.0.0',
      );
      await controller.start();

      final list = await controller.listThreads(
        const CodexThreadListParams(
          archived: false,
          limit: 100,
          sortDirection: CodexSortDirection.desc,
          sortKey: CodexThreadSortKey.recencyAt,
        ),
      );
      expect(list.data, isEmpty);
      final search = await controller.searchThreads(
        const CodexThreadSearchParams(
          archived: true,
          searchTerm: 'text',
          limit: 25,
          cursor: 'search-page',
          sortKey: CodexThreadSearchSortKey.recencyAt,
          sortDirection: CodexSortDirection.desc,
        ),
      );
      expect(search.data.single.thread.id, 'search-hit');
      expect(search.data.single.snippet, 'matched text');
      expect(search.nextCursor, 'next-search');
      await controller.setThreadName('thread-1', 'Renamed thread');
      await controller.archiveThread('thread-1');
      expect(
        (await controller.unarchiveThread('thread-1')).thread.id,
        'thread-1',
      );
      await controller.deleteThread('thread-1');
      expect((await controller.readThread('thread-1')).thread.id, 'thread-1');
      expect(
        (await controller.listThreadTurns(
          const CodexThreadTurnsListParams(
            itemsView: CodexTurnItemsView('full'),
            limit: 10,
            sortDirection: CodexSortDirection.desc,
            threadId: 'thread-1',
          ),
        )).data.single.id,
        'turn-page-1',
      );
      expect(
        (await controller.listThreadItems(
          const CodexThreadItemsListParams(
            cursor: CodexThreadItemsListCursor('items-anchor'),
            limit: 10,
            sortDirection: CodexSortDirection.desc,
            threadId: 'thread-1',
          ),
        )).nextCursor,
        'older-items',
      );
      expect(
        (await controller.startThread(
          const CodexThreadStartParams(
            cwd: '/work/new-project',
            model: 'codex-test',
            permissions: 'full-access',
          ),
        )).thread.id,
        'thread-new',
      );
      expect(
        (await controller.forkThread(
          const CodexThreadForkParams(
            threadId: 'thread-1',
            lastTurnId: 'turn-0',
          ),
        )).thread.id,
        'thread-fork',
      );
      expect(
        (await controller.unsubscribeThread('thread-fork')).status,
        CodexThreadUnsubscribeStatus.unsubscribed,
      );
      expect((await controller.readFile('/tmp/state.json')).dataBase64, 'e30=');
      expect(
        (await controller.watchFile('/tmp/state.json', 'watch')).path.value,
        '/tmp/state.json',
      );
      await controller.unwatchFile('watch');
      expect(
        (await controller.startTurn(
          const CodexTurnStartParams(
            effort: CodexReasoningEffort('high'),
            input: [CodexTextUserInput(text: 'hello')],
            model: 'codex-test',
            permissions: 'full-access',
            threadId: 'thread-1',
          ),
        )).turn.id,
        'turn-1',
      );
      expect(
        (await controller.steerTurn(
          const CodexTurnSteerParams(
            expectedTurnId: 'turn-1',
            input: [CodexTextUserInput(text: 'follow-up')],
            threadId: 'thread-1',
          ),
        )).turnId,
        'turn-1',
      );
      await controller.interruptTurn('thread-1', 'turn-1');
      expect(
        (await controller.listModels(const CodexModelListParams())).data,
        isEmpty,
      );
      expect(
        (await controller.listPermissionProfiles(
          const CodexPermissionProfileListParams(cwd: '/work/motif'),
        )).data,
        isEmpty,
      );
      expect((await controller.listCollaborationModes()).data, isEmpty);
      expect(
        (await controller.listSkills(
          const CodexSkillsListParams(cwds: ['/work/motif']),
        )).data,
        isEmpty,
      );
      expect(
        (await controller.listPlugins(
          const CodexPluginListParams(
            cwds: [CodexV2AbsolutePathBuf('/work/motif')],
          ),
        )).marketplaces,
        isEmpty,
      );
      expect((await controller.getThreadGoal('thread-1')).goal, isNull);
      await controller.createDirectory('/tmp/attachments');
      await controller.writeFile('/tmp/attachments/a.txt', 'aGVsbG8=');
      await controller.respondToServerRequest(
        const CodexV2RequestId(99),
        const CodexToolRequestUserInputResponse(answers: {}),
      );
      await expectLater(
        controller.resumeThread('thread-1'),
        throwsA(isA<CodexRpcException>()),
      );
      await expectLater(
        controller.resumeThread('thread-2', includeTurns: true),
        throwsA(isA<CodexRpcException>()),
      );
      await expectLater(
        controller.resumeThread(
          'thread-3',
          initialTurnsPage: const CodexThreadResumeInitialTurnsPageParams(
            itemsView: CodexTurnItemsView('full'),
            limit: 10,
            sortDirection: CodexSortDirection.desc,
          ),
        ),
        throwsA(isA<CodexRpcException>()),
      );

      final requests = {
        for (final message in sent)
          if (message['method'] is String) message['method']: message,
      };
      expect(requests['thread/list']?['params'], {
        'archived': false,
        'limit': 100,
        'sortDirection': 'desc',
        'sortKey': 'recency_at',
      });
      expect(requests['thread/search']?['params'], {
        'archived': true,
        'cursor': 'search-page',
        'limit': 25,
        'searchTerm': 'text',
        'sortKey': 'recency_at',
        'sortDirection': 'desc',
      });
      expect(requests['thread/name/set']?['params'], {
        'name': 'Renamed thread',
        'threadId': 'thread-1',
      });
      expect(requests['thread/archive']?['params'], {'threadId': 'thread-1'});
      expect(requests['thread/unarchive']?['params'], {'threadId': 'thread-1'});
      expect(requests['thread/delete']?['params'], {'threadId': 'thread-1'});
      expect(requests['thread/read']?['params'], {
        'includeTurns': false,
        'threadId': 'thread-1',
      });
      expect(requests['thread/turns/list']?['params'], {
        'itemsView': 'full',
        'limit': 10,
        'sortDirection': 'desc',
        'threadId': 'thread-1',
      });
      expect(requests['thread/items/list']?['params'], {
        'cursor': 'items-anchor',
        'limit': 10,
        'sortDirection': 'desc',
        'threadId': 'thread-1',
      });
      expect(requests['thread/start']?['params'], {
        'cwd': '/work/new-project',
        'model': 'codex-test',
        'permissions': 'full-access',
      });
      expect(requests['thread/fork']?['params'], {
        'lastTurnId': 'turn-0',
        'threadId': 'thread-1',
      });
      expect(requests['thread/unsubscribe']?['params'], {
        'threadId': 'thread-fork',
      });
      expect(requests['fs/readFile']?['params'], {'path': '/tmp/state.json'});
      expect(requests['fs/watch']?['params'], {
        'path': '/tmp/state.json',
        'watchId': 'watch',
      });
      expect(requests['fs/unwatch']?['params'], {'watchId': 'watch'});
      expect(
        sent
            .where((message) => message['method'] == 'thread/resume')
            .map((message) => message['params']),
        [
          {'excludeTurns': true, 'threadId': 'thread-1'},
          {'excludeTurns': false, 'threadId': 'thread-2'},
          {
            'excludeTurns': true,
            'initialTurnsPage': {
              'itemsView': 'full',
              'limit': 10,
              'sortDirection': 'desc',
            },
            'threadId': 'thread-3',
          },
        ],
      );
      expect(requests['turn/start']?['params'], {
        'effort': 'high',
        'input': [
          {'type': 'text', 'text': 'hello'},
        ],
        'model': 'codex-test',
        'permissions': 'full-access',
        'threadId': 'thread-1',
      });
      expect(requests['turn/steer']?['params'], {
        'expectedTurnId': 'turn-1',
        'input': [
          {'type': 'text', 'text': 'follow-up'},
        ],
        'threadId': 'thread-1',
      });
      expect(requests['turn/interrupt']?['params'], {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
      });
      expect(requests['permissionProfile/list']?['params'], {
        'cwd': '/work/motif',
      });
      expect(requests['collaborationMode/list']?['params'], isEmpty);
      expect(requests['skills/list']?['params'], {
        'cwds': ['/work/motif'],
      });
      expect(requests['plugin/list']?['params'], {
        'cwds': ['/work/motif'],
      });
      expect(requests['fs/createDirectory']?['params'], {
        'path': '/tmp/attachments',
        'recursive': true,
      });
      expect(requests['fs/writeFile']?['params'], {
        'dataBase64': 'aGVsbG8=',
        'path': '/tmp/attachments/a.txt',
      });
      expect(sent.where((message) => message['id'] == 99).single['result'], {
        'answers': <String, Object?>{},
      });
      final ids = requests.values
          .where((request) => request['id'] != null)
          .map((request) => request['id'])
          .toSet();
      expect(ids, hasLength(28));
      await controller.close();
    },
  );
}

Map<String, Object?> threadJson(String id) => {
  'id': id,
  'sessionId': id,
  'preview': '',
  'modelProvider': 'openai',
  'createdAt': 1,
  'updatedAt': 1,
  'status': {'type': 'notLoaded'},
  'ephemeral': false,
  'turns': <Object?>[],
  'source': 'cli',
  'cwd': '/work/motif',
  'cliVersion': 'test',
};

final class _FakeTransport implements CodexTransport {
  _FakeTransport(this.socket);
  final WebSocketChannel socket;
  int connectCount = 0;
  int closeCount = 0;

  @override
  Future<void> connect() async => connectCount++;

  @override
  WebSocketChannel openCodexWebSocket() => socket;

  @override
  Future<void> close() async => closeCount++;
}

final class _RetryTransport implements CodexTransport {
  _RetryTransport(this.sockets);
  final List<WebSocketChannel> sockets;
  int index = -1;
  int connectCount = 0;
  int closeCount = 0;

  @override
  Future<void> connect() async {
    index++;
    connectCount++;
  }

  @override
  WebSocketChannel openCodexWebSocket() => sockets[index];

  @override
  Future<void> close() async => closeCount++;
}

final class _FailingTransport implements CodexTransport {
  const _FailingTransport(this.error);

  final Object error;

  @override
  Future<void> connect() async => throw error;

  @override
  WebSocketChannel openCodexWebSocket() => throw StateError('not connected');

  @override
  Future<void> close() async {}
}

final class _FakeWebSocket
    with StreamChannelMixin<Object?>
    implements WebSocketChannel {
  _FakeWebSocket(void Function(Object?) onSend) {
    sink = _FakeSink(onSend, _incoming.close);
  }

  final StreamController<Object?> _incoming = StreamController<Object?>();

  void addIncoming(Object? message) => _incoming.add(message);
  Future<void> closeIncoming() => _incoming.close();

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  late final WebSocketSink sink;

  @override
  Future<void> get ready => Future<void>.value();

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;
}

final class _FakeSink implements WebSocketSink {
  _FakeSink(this.onSend, this.onClose);
  final void Function(Object?) onSend;
  final Future<void> Function() onClose;
  final Completer<void> _done = Completer<void>();

  @override
  void add(Object? event) => onSend(event);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<Object?> stream) async {
    await for (final event in stream) {
      add(event);
    }
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    await onClose();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;
}

Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 1));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition was not met before the deadline');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

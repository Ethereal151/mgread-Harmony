// Exercises page ownership, operations and teardown against the fake platform.
part of 'windows_browser_session_host_test.dart';

void _registerPageLifecycleTests() {
  group('Windows page lifecycle', () {
    late Directory root;
    late _FakeBrowserPlatform platform;
    late WindowsBrowserSessionHost host;
    var id = 0;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('mgread-windows-lifecycle-');
      platform = _FakeBrowserPlatform();
      host = WindowsBrowserSessionHost(root, platform: platform);
    });
    tearDown(() async {
      await host.dispose();
      await root.delete(recursive: true);
    });
    Future<Map<String, Object?>> send(
      Map<String, Object?> request, {
      String? jobId,
    }) => host.request(
      jobId: jobId ?? 'test:${++id}',
      deadlineUnixMs: DateTime.now()
          .add(const Duration(seconds: 10))
          .millisecondsSinceEpoch,
      raw: request,
    );
    Future<Map<String, Object?>> page(
      String name, [
      Map<String, Object?> args = const {},
    ]) => send(_page('page.$name', args));
    Matcher fails(String code) => throwsA(
      isA<WindowsBrowserSessionException>().having((e) => e.code, 'code', code),
    );

    const hidden = {
      'input': 'headless',
      'reservation': '65366aab-5e63-4116-b478-9b4be61a266f',
    };
    const openHidden = {...hidden, 'visible': false};
    const clickHidden = {...hidden, 'x': 45.5, 'y': 12};
    const typeHidden = {...hidden, 'text': '中文 👋 "test"'};

    test(
      'hidden input uses browser coordinates and atomic press/release pairs',
      () async {
        expect(await page('open', openHidden), {'input': 'headless'});
        await page('click', clickHidden);
        await page('input', typeHidden);
        await page('key', {
          ...hidden,
          'key': 'Enter',
          'modifiers': ['control', 'shift'],
        });
        await page('key', {
          ...hidden,
          'key': 'ArrowUp',
          'modifiers': <String>[],
        });
        expect(platform.cdpCalls, ['Page.getLayoutMetrics:{}']);
        final calls = platform.hiddenInputs;
        expect(calls.map((e) => e.method), [
          'Input.dispatchMouseEvent',
          'Input.insertText',
          'Input.dispatchKeyEvent',
          'Input.dispatchKeyEvent',
        ]);
        expect(calls.first.press, {
          'type': 'mousePressed',
          'x': 45.5,
          'y': 12,
          'button': 'left',
          'buttons': 1,
          'clickCount': 1,
        });
        expect(calls.first.release, {
          ...calls.first.press,
          'type': 'mouseReleased',
          'buttons': 0,
        });
        expect(calls[1].press, {'text': typeHidden['text']});
        expect(calls[1].release, isNull);
        expect(calls[2].press, {
          'type': 'keyDown',
          'key': 'Enter',
          'code': 'Enter',
          'windowsVirtualKeyCode': 13,
          'modifiers': 10,
          'text': '\r',
        });
        expect(calls[2].release?['type'], 'keyUp');
        expect(calls[2].release?.containsKey('text'), false);
        expect(calls.last.press['type'], 'rawKeyDown');
        expect(calls.last.press['windowsVirtualKeyCode'], 38);
        expect(platform.showCalls + platform.hideCalls, 0);
        expect(platform.dispatchMouseInputCalls, 0);
        expect(platform.scriptCalls, 0);
        expect(platform.targets, ['1:capture', '1:text', '1:key', '1:key']);
        expect(platform.inputDeadlines.toSet(), hasLength(1));
      },
    );

    test(
      'headless permission must be requested explicitly and expires on release',
      () async {
        await expectLater(
          page('open', {'input': 'headless', 'visible': false}),
          fails('plugin_execution_failed'),
        );
        await expectLater(
          page('open', {...openHidden, 'visible': true}),
          fails('plugin_execution_failed'),
        );
        expect(platform.createCalls, 0);
        await page('open', {
          'visible': false,
          'reservation': hidden['reservation'],
        });
        await expectLater(page('input', typeHidden), fails('cancelled'));
        await page('open', openHidden);
        await expectLater(
          page('input', {
            ...typeHidden,
            'reservation': 'c53ed463-f842-4e45-94c7-d231510d1670',
          }),
          fails('cancelled'),
        );
        await expectLater(
          page('input', {'text': 'legacy'}),
          fails('interaction_required'),
        );
        await expectLater(
          page('click', {...clickHidden, 'x': 800}),
          fails('plugin_execution_failed'),
        );
        await expectLater(
          page('click', {...clickHidden, 'y': 600}),
          fails('plugin_execution_failed'),
        );
        await page('release', {'reservation': hidden['reservation']});
        await expectLater(page('input', typeHidden), fails('cancelled'));
        expect(platform.hiddenInputs, isEmpty);
      },
    );

    test(
      'presenting a page interrupts pending input and hiding cannot revive it',
      () async {
        await page('open', openHidden);
        final gate = platform.holdCdp = Completer<void>();
        final pending = expectLater(
          page('click', clickHidden),
          fails('interaction_required'),
        );
        await platform.firstCdp.future;
        await send(_page('debug', {'action': 'enter'}));
        await pending;
        await expectLater(
          page('open', openHidden),
          fails('interaction_required'),
        );
        await send(_page('debug', {'action': 'exit'}));
        gate.complete();
        await expectLater(page('input', typeHidden), fails('cancelled'));
        expect(platform.hiddenInputs, isEmpty);
        await page('open', {'visible': true});
        await expectLater(
          page('open', openHidden),
          fails('interaction_required'),
        );
        expect(platform.visibleSession, isNotNull);
      },
    );

    test(
      'failed clicks and changed focus cannot write to the prior editor',
      () async {
        await page('open', openHidden);
        await page('click', clickHidden);
        await expectLater(
          page('click', {...clickHidden, 'x': 800}),
          fails('plugin_execution_failed'),
        );
        await expectLater(
          page('input', typeHidden),
          fails('interaction_required'),
        );
        await page('click', clickHidden);
        platform.focusMatches = false;
        await expectLater(
          page('input', typeHidden),
          fails('interaction_required'),
        );
        expect(platform.hiddenInputs.map((e) => e.method), [
          'Input.dispatchMouseEvent',
          'Input.dispatchMouseEvent',
        ]);
        platform.focusMatches = true;
        await page('key', {...hidden, 'key': 'Tab', 'modifiers': <String>[]});
        expect(platform.targets.last, '3:clear');
        await page('input', typeHidden);
        expect(platform.hiddenInputs.last.method, 'Input.insertText');
      },
    );

    test(
      'release cancels a pending focus check and permits the next owner',
      () async {
        await page('open', openHidden);
        await page('click', clickHidden);
        final gate = platform.holdFocus = Completer<void>();
        final pending = expectLater(
          page('input', typeHidden),
          fails('cancelled'),
        );
        await platform.firstFocus.future;
        await page('release', {'reservation': hidden['reservation']});
        await pending;
        const next = '40b808ef-27ef-4cfe-a20f-f745b9af61f0';
        await page('open', {...openHidden, 'reservation': next});
        await page('click', {...clickHidden, 'reservation': next});
        gate.complete();
        await page('input', {
          ...typeHidden,
          'reservation': next,
          'text': 'new',
        });
        expect(platform.hiddenInputs.map((e) => e.method), [
          'Input.dispatchMouseEvent',
          'Input.dispatchMouseEvent',
          'Input.insertText',
        ]);
        expect(platform.hiddenInputs.last.press, {'text': 'new'});
      },
    );

    test(
      'a stalled focus callback cannot outlive its page reservation',
      () async {
        await page('open', {...openHidden, 'timeoutMs': 600});
        await page('click', clickHidden);
        final gate = platform.holdFocus = Completer<void>();
        await expectLater(
          page('input', typeHidden).timeout(const Duration(seconds: 2)),
          fails('timeout'),
        );
        expect(platform.firstFocus.isCompleted, isTrue);
        const next = '40b808ef-27ef-4cfe-a20f-f745b9af61f0';
        await page('open', {...openHidden, 'reservation': next});
        gate.complete();
        await page('input', {
          ...typeHidden,
          'reservation': next,
          'text': 'fresh',
        });
        expect(platform.hiddenInputs, hasLength(2));
        expect(platform.hiddenInputs.last.press, {'text': 'fresh'});
      },
    );

    test('cancelling a queued edit revokes just its native action', () async {
      await page('open', openHidden);
      final gate = platform.holdInput = Completer<void>();
      final pending = expectLater(
        send(_page('page.input', typeHidden), jobId: 'queued'),
        fails('cancelled'),
      );
      await platform.firstInput.future;
      await host.cancel('queued');
      await pending;
      expect(platform.revokedInputs, [platform.inputTokens.single]);
      gate.complete();
      await page('input', {...typeHidden, 'text': 'next'});
      expect(platform.inputTokens.toSet(), hasLength(2));
      expect(platform.hiddenInputs.single.press, {'text': 'next'});
      expect(platform.stopCalls, 0);
    });

    test(
      'handoff while creating cannot revive a released reservation',
      () async {
        final gate = platform.holdCreate = Completer<void>();
        final pending = expectLater(
          page('open', openHidden),
          fails('cancelled'),
        );
        await platform.firstCreate.future;
        await page('release', {'reservation': hidden['reservation']});
        gate.complete();
        await pending.timeout(const Duration(seconds: 1));
        await expectLater(page('input', typeHidden), fails('unsupported'));
        expect(platform.hiddenInputs, isEmpty);
      },
    );

    test('handoff stops only the matching hidden navigation', () async {
      await page('open', openHidden);
      final gate = platform.holdLoad = Completer<void>();
      final pending = expectLater(
        page('navigate', {...hidden, 'url': 'https://example.invalid/first'}),
        fails('cancelled'),
      );
      await platform.firstLoad.future;
      await page('release', {
        'reservation': hidden['reservation'],
        'pluginId': 'org.mgread.other',
      });
      await page('release', {'reservation': 'stale'});
      expect(platform.stopCalls, 0);
      await page('release', {'reservation': hidden['reservation']});
      await pending.timeout(const Duration(seconds: 1));
      expect(platform.stopCalls, 1);
      const next = '40b808ef-27ef-4cfe-a20f-f745b9af61f0';
      await page('open', {...openHidden, 'reservation': next});
      gate.complete();
      await page('getUrl', {...hidden, 'reservation': next});
      expect(platform.polls, 0);
      expect(platform.stopCalls, 1);
    });

    test(
      'handoff revokes pending script results without stopping navigation',
      () async {
        await page('open', openHidden);
        platform.holdPageResult = true;
        final pending = expectLater(
          page('evaluate', {...hidden, 'code': 'return 1;'}),
          fails('cancelled'),
        );
        await platform.firstPageScript.future;
        await page('release', {'reservation': hidden['reservation']});
        await pending.timeout(const Duration(seconds: 1));
        platform.completeHeldPageScript();
        expect(platform.pageJobActive, isFalse);
        expect(platform.pageResults, isEmpty);
        expect(platform.stopCalls, 0);
      },
    );

    for (final control in ['page.hide', 'page.open', 'debug']) {
      test(
        'control handoff via $control prevents a late hidden navigation',
        () async {
          await page('open', openHidden);
          final gate = platform.holdLoad = Completer<void>();
          final pending = expectLater(
            page('navigate', {
              ...hidden,
              'url': 'https://example.invalid/late',
            }),
            fails('cancelled'),
          );
          await platform.firstLoad.future;
          await send(
            _page(control, {
              if (control == 'debug') 'action': 'exit',
              if (control == 'page.open') 'visible': false,
            }),
          );
          gate.complete();
          await pending;
          await page('getUrl');
          expect(platform.stopCalls, 1);
          expect(platform.polls, 0);
          await expectLater(page('input', typeHidden), fails('cancelled'));
        },
      );
    }

    test('late viewport reply cannot click in the next reservation', () async {
      await page('open', openHidden);
      final gate = platform.holdCdp = Completer<void>();
      final pending = expectLater(
        send(_page('page.click', clickHidden), jobId: 'old'),
        fails('cancelled'),
      );
      await platform.firstCdp.future;
      await host.cancel('old');
      await pending;
      const next = '40b808ef-27ef-4cfe-a20f-f745b9af61f0';
      await page('open', {...openHidden, 'reservation': next});
      await page('release', {'reservation': hidden['reservation']});
      gate.complete();
      await page('input', {...typeHidden, 'reservation': next});
      expect(platform.hiddenInputs.single.method, 'Input.insertText');
    });

    test(
      'only open creates pages and reusing hidden actually hides the previous window',
      () async {
        await expectLater(page('getUrl'), fails('unsupported'));
        expect(platform.createCalls, 0);
        await page('open', {'visible': true});
        await page('open', {'visible': false});
        expect(platform.hideCalls, 1);
        await expectLater(
          page('input', {'text': 'blocked'}),
          fails('interaction_required'),
        );
        await page('close');
        await page('close');
        await expectLater(page('getUrl'), fails('unsupported'));
        expect(platform.createCalls, 1);
        expect(platform.disposeCalls, 1);
        await page('open', {'visible': false});
        expect(platform.createCalls, 2);
      },
    );
    test(
      'close while creating discards stale owner before reopening',
      () async {
        final gate = platform.holdCreate = Completer<void>();
        final first = expectLater(
          page('open', {'visible': true}),
          fails('cancelled'),
        );
        await platform.firstCreate.future;
        await page('close');
        await first;
        final second = page('open', {'visible': false});
        // No global creation mutex. A different source can open immediately.
        await page('open', {'visible': false, 'pluginId': 'org.mgread.other'});
        gate.complete();
        await second;
        expect(platform.createCalls, 3);
        expect(platform.showCalls, 0);
        expect(platform.disposed, hasLength(1));
        expect(platform.disposed.single, contains('org.mgread.fixture'));
        await page('getUrl');
      },
    );
    test(
      'close cancels an outstanding platform callback and ignores late results',
      () async {
        await page('open', {'visible': false});
        final pending = platform.holdCdp = Completer<void>();
        final old = expectLater(
          page('cdp', {'method': 'Page.enable', 'params': {}}),
          fails('cancelled'),
        );
        await platform.firstCdp.future;
        await page('close');
        await old;
        await page('open', {'visible': false});
        pending.complete();
        await page('getUrl');
        expect(platform.createCalls, 2);
      },
    );
    test(
      'cancelling navigation releases only its own slot even when load is stalled',
      () async {
        await page('open', {'visible': false});
        final gate = platform.holdLoad = Completer<void>();
        final first = expectLater(
          send(
            _page('page.navigate', {'url': 'https://example.com/1'}),
            jobId: 'navigation',
          ),
          fails('cancelled'),
        );
        await platform.firstLoad.future;
        await host.cancel('navigation');
        await first;
        expect(platform.stopCalls, 1);
        await page('getUrl');
        gate.complete();
        await page('getUrl');
        expect(platform.polls, 0);
        expect(platform.stopCalls, 1);
      },
    );
    test(
      'old complete document with a matching nonce cannot satisfy navigation',
      () async {
        platform.stalePolls = 1;
        await page('open', {'visible': false});
        await page('navigate', {'url': 'https://example.com/page'});
        expect(platform.polls, 2);
      },
    );
    test(
      'one-shot debug show, pin and exit have distinct visibility semantics',
      () async {
        await send(_page('debug', {'action': 'show'}));
        await page('hide');
        expect(platform.visibleSession, isNull);
        await send(_page('debug', {'action': 'enter'}));
        await page('hide');
        expect(platform.visibleSession, isNotNull);
        await send(_page('debug', {'action': 'exit'}));
        expect(platform.visibleSession, isNull);
        await page('open', {'visible': false});
        expect(platform.visibleSession, isNull);
        expect(platform.createCalls, 1);
      },
    );
    test(
      'background cannot surface, displace, hide, destroy or navigate a foreground page',
      () async {
        const bg = {'background': true};
        await expectLater(
          page('open', {...bg, 'visible': true}),
          fails('interaction_required'),
        );
        expect(platform.createCalls, 0);
        await page('open', {'visible': true});
        for (final op in ['show', 'hide', 'close', 'getUrl']) {
          await expectLater(page(op, bg), fails('interaction_required'));
        }
        await expectLater(
          page('open', {...bg, 'visible': false}),
          fails('interaction_required'),
        );
        await expectLater(
          page('navigate', {...bg, 'url': 'https://example.com/2'}),
          fails('interaction_required'),
        );
        await expectLater(
          send({..._request(presentation: 'hidden', transport: 'html'), ...bg}),
          fails('interaction_required'),
        );
        expect(platform.loadedUrls, isEmpty);
        expect(platform.hideCalls, 0);
        expect(platform.disposeCalls, 0);
        await page('hide');
        await page('navigate', {...bg, 'url': 'https://example.com/2'});
      },
    );
    test(
      'foreground cancels a background navigation before presenting the page',
      () async {
        await page('open', {'visible': false});
        final gate = platform.holdLoad = Completer<void>();
        final first = expectLater(
          page('navigate', {
            'url': 'https://example.com/1',
            'background': true,
          }),
          fails('interaction_required'),
        );
        await platform.firstLoad.future;
        await page('show');
        await first;
        gate.complete();
        expect(platform.stopCalls, 1);
        expect(platform.visibleSession, isNotNull);
      },
    );
    test(
      'native visibility is rechecked after a manual close or foreground switch',
      () async {
        await page('open', {'visible': true});
        platform.hideDuringClick = true;
        await expectLater(
          page('click', {'x': 1, 'y': 2}),
          fails('interaction_required'),
        );
        expect(platform.dispatchMouseInputCalls, 0);
        await page('show');
        await page('open', {'visible': true, 'pluginId': 'org.mgread.other'});
        await expectLater(
          page('input', {'text': 'x'}),
          fails('interaction_required'),
        );
        expect(platform.insertedTexts, isEmpty);
      },
    );
    test(
      'withPage reservations protect idle gaps, reject stale release, and expire',
      () async {
        await host.dispose();
        var now = DateTime.now();
        host = WindowsBrowserSessionHost(
          root,
          platform: platform,
          clock: () => now,
        );
        await page('release', {'reservation': 'missing'});
        expect(platform.createCalls, 0);
        await page('open', {'visible': false, 'reservation': 'old'});
        await page('open', {'visible': false, 'reservation': 'current'});
        await page('release', {'reservation': 'old'});
        for (var i = 0; i < 7; i++) {
          await page('open', {
            'visible': false,
            'pluginId': 'org.mgread.reserved$i',
            'reservation': 'job$i',
          });
        }
        await expectLater(
          page('open', {'visible': false, 'pluginId': 'org.mgread.next'}),
          fails('overloaded'),
        );
        expect(platform.disposed, isEmpty);
        await page('release', {'reservation': 'current', 'background': true});
        await page('open', {
          'visible': false,
          'pluginId': 'org.mgread.next',
          'reservation': 'next',
        });
        expect(platform.disposed.single, contains('org.mgread.fixture'));
        now = now.add(const Duration(seconds: 6));
        await page('open', {'visible': false});
        expect(platform.disposed, hasLength(2));
      },
    );
    test(
      'stalled callback respects the command budget and frees the page',
      () async {
        await page('open', {'visible': false});
        final stalled = platform.holdCdp = Completer<void>();
        await expectLater(
          page('cdp', {'method': 'Page.enable', 'params': {}, 'timeoutMs': 50}),
          fails('timeout'),
        );
        await page('getUrl');
        stalled.complete();
        expect(platform.createCalls, 1);
      },
    );
    for (final expires in [false, true]) {
      test(
        'pool handoff wakes a waiting source on ${expires ? "expiry" : "release"}',
        () async {
          await page('open', {'visible': false});
          for (var i = 0; i < 7; i++) {
            await page('open', {
              'visible': false,
              'pluginId': 'org.mgread.reserved$i',
              'reservation': 'job$i',
              if (expires && i == 0) 'timeoutMs': 500,
            });
          }
          final gate = platform.holdCdp = Completer<void>();
          final busy = page('cdp', {'method': 'Page.enable', 'params': {}});
          await platform.firstCdp.future;
          final count = expires ? 1 : 2;
          final waiting = Future.wait([
            for (var i = 0; i < count; i++)
              page('open', {
                'visible': false,
                'pluginId': 'org.mgread.waiting$i',
                'reservation': 'next$i',
              }),
          ]);
          final retired = expectLater(
            send(
              _page('page.open', {
                'visible': false,
                'pluginId': 'org.mgread.retired',
              }),
              jobId: 'retired',
            ),
            fails('cancelled'),
          );
          await Future<void>.delayed(Duration.zero);
          expect(platform.createCalls, 8);
          await host.cancel('retired');
          await retired;
          if (!expires) {
            await Future.wait([
              for (var i = 0; i < count; i++)
                page('release', {
                  'pluginId': 'org.mgread.reserved$i',
                  'reservation': 'job$i',
                }),
            ]);
          }
          try {
            await waiting.timeout(const Duration(seconds: 2));
            expect(
              platform.disposed,
              unorderedEquals([
                for (var i = 0; i < count; i++)
                  contains('org.mgread.reserved$i'),
              ]),
            );
            expect(platform.createCalls, 8 + count);
          } finally {
            gate.complete();
            await busy;
          }
        },
      );
    }
    test(
      'the resident pool never evicts a foreground or pinned page',
      () async {
        await page('open', {'visible': true});
        for (var i = 0; i < 8; i++) {
          await page('open', {
            'visible': false,
            'pluginId': 'org.mgread.other$i',
          });
        }
        expect(platform.disposed, hasLength(1));
        expect(platform.disposed.single, contains('other0'));
        await page('input', {'text': 'x'});
        expect(platform.insertedTexts, ['x']);
      },
    );
    test(
      'session HTTP is independent of an active page and its visibility',
      () async {
        await host.dispose();
        final client = _FakeHttpClient(
          _FakeRequest(_FakeResponse(200, _FakeHeaders(), utf8.encode('ok'))),
        );
        host = WindowsBrowserSessionHost(
          root,
          platform: platform,
          httpClientFactory: () => client,
        );
        await page('open', {'visible': true});
        final pending = platform.holdCdp = Completer<void>();
        final first = page('cdp', {'method': 'Page.enable', 'params': {}});
        await platform.firstCdp.future;
        final response = await send({
          ..._request(presentation: 'hidden', transport: 'http'),
          'background': true,
          'timeoutMs': 100,
        });
        expect(response['body'], 'ok');
        expect(platform.loadedUrls, isEmpty);
        expect(platform.showCalls, 1);
        expect(platform.hideCalls, 0);
        pending.complete();
        await first;
      },
    );
    test('close bypasses saturation and cancels pending creates', () async {
      final gate = platform.holdCreate = Completer<void>();
      final all = List.generate(
        16,
        (_) =>
            expectLater(page('open', {'visible': false}), fails('cancelled')),
      );
      await platform.firstCreate.future;
      await expectLater(page('open', {'visible': false}), fails('overloaded'));
      await page('close');
      await Future.wait(all);
      gate.complete();
      await page('open', {'visible': false});
      expect(platform.createCalls, 2);
    });
    test(
      'HTML and fetch enforce the UTF-8 budget before wire serialization',
      () async {
        const limit = 10 * 1024 * 1024;
        await page('open', {'visible': false});
        platform.htmlBody = 'é' * (limit ~/ 2);
        expect((await page('html'))['html'], hasLength(limit ~/ 2));
        platform.htmlBody += 'a';
        await expectLater(page('html'), fails('overloaded'));
        platform.responseBody = platform.htmlBody;
        await expectLater(
          page('fetch', {
            'url': 'https://example.com/api',
            'method': 'GET',
            'headers': {},
            'responseType': 'text',
          }),
          fails('overloaded'),
        );
        await page('getUrl');
        expect(platform.createCalls, 1);
      },
    );
    test(
      'real emitted JavaScript rejects lossy JSON, preserves null and bounds the encoded value',
      () async {
        await page('open', {'visible': false});
        final scripts = <String>[];
        for (final code in [
          'return [null, {nested: 2}, false, "text"];',
          'return null;',
          'return {x:undefined};',
          'return [NaN];',
          'return {value:Infinity};',
          'return {value:()=>false};',
          'return new Date();',
          'return "z".repeat(10*1024*1024);',
        ]) {
          await page('evaluate', {'code': code});
          scripts.add(platform.scripts.last);
        }
        final node = File.fromUri(
          nodeRuntimeRepositoryRoot.uri.resolve(
            Platform.isMacOS
                ? 'tools/node-v26.10.0-darwin-arm64/bin/node'
                : 'tools/node-v26.10.0-win-x64/node.exe',
          ),
        );
        final process = await Process.start(node.path, [
          '--input-type=module',
          '-',
        ]);
        final out = process.stdout.transform(utf8.decoder).join();
        final errors = process.stderr.transform(utf8.decoder).join();
        process.stdin.writeln('globalThis.window=globalThis;');
        for (final script in scripts) {
          process.stdin.writeln('$script;');
        }
        process.stdin.writeln(
          'await new Promise(resolve=>setImmediate(resolve));console.log(JSON.stringify(Object.values(globalThis.__mgreadPageResults).map(s=>JSON.parse(s))));',
        );
        await process.stdin.close();
        expect(await process.exitCode, 0, reason: await errors);
        final responses = (jsonDecode(await out) as List).cast<Map>();
        expect(responses[0]['response']['value'], [
          null,
          {'nested': 2},
          false,
          'text',
        ]);
        expect(responses[1]['response'], {'value': null});
        expect(
          responses.skip(2).take(5).map((r) => r['code']),
          everyElement('plugin_execution_failed'),
        );
        expect(responses.last['code'], 'overloaded');
      },
      skip: !Platform.isWindows && !Platform.isMacOS,
    );
  });
}

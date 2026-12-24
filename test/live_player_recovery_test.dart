import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:media_core/media_core.dart';
import 'package:media_core/testing.dart';
import 'package:pure_live/core/models/live_room/live_room.dart';
import 'package:pure_live/core/utils/hive_pref_util.dart';
import 'package:pure_live/modules/live/playback/controllers/live_play_controller.dart';
import 'package:pure_live/player/live_player_facade.dart';
import 'package:pure_live/player/models/player_engine.dart';
import 'package:pure_live/services/settings/settings.dart';

class _Factory implements PlayerAdapterFactory {
  final adapters = <FakePlayerAdapter>[];

  @override
  bool supports(String id) => id == BackendIds.mediaKit;

  @override
  PlayerAdapter create(String id) {
    final adapter = FakePlayerAdapter(id: id);
    adapters.add(adapter);
    return adapter;
  }

  List<PlayerSource> get opened => adapters.expand((adapter) => adapter.openedSources).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const old = 'https://a.huya.com/live.flv?key=old';
  const fresh = 'https://a.huya.com/live.flv?key=new';
  const other = 'https://b.huya.com/live.flv';
  const room = LiveRoom(platform: 'huya', title: 'Live');
  const headers = {'Referer': 'https://www.huya.com/'};

  group('live player recovery', () {
    late LivePlayerFacade player;
    late _Factory factory;

    setUpAll(() async {
      final dir = await Directory.systemTemp.createTemp('live_recovery');
      Hive.init(dir.path);
      await HivePrefUtil.init();
      final container = ProviderContainer();
      SettingsService.to.init(container);
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        await dir.delete(recursive: true);
      });
    });

    setUp(() {
      factory = _Factory();
      final kernel = PlayerKernel();
      kernel.registerBackend(
        PlayerAdapterRegistration(
          id: BackendIds.mediaKit,
          factory: factory,
          capabilities: FakePlayerAdapterBehavior.defaultCapabilities,
          priority: 10,
        ),
      );
      player = LivePlayerFacade(kernel, defaultEngine: PlayerEngine.mediaKit);
      // The real controller verifies advancing playback before accepting a line.
      final clock = Timer.periodic(const Duration(milliseconds: 30), (timer) {
        if (factory.adapters.isNotEmpty && !factory.adapters.last.disposed) {
          unawaited(factory.adapters.last.seek(Duration(seconds: timer.tick)));
        }
      });
      addTearDown(kernel.dispose);
      addTearDown(player.dispose);
      addTearDown(clock.cancel);
    });

    test('automatic recovery replaces signed URLs and closes the previous relay', () async {
      await player.play('https://cdn.17app.co/live.flv', [], headers, room: room);
      final relay = factory.opened.single.uri;
      expect(relay.host, '127.0.0.1');
      final recover = player.controller.onRecoverySources!;
      expect(await recover(player.controller.sources), isEmpty);
      player.onRecoveryUrls = () async => ['  '];
      expect(await recover(player.controller.sources), isEmpty);
      final socket = await Socket.connect(relay.host, relay.port);
      socket.destroy();

      player.onRecoveryUrls = () async => [' ', ' $fresh '];
      final sources = await recover(player.controller.sources);
      expect(sources.single.uri.toString(), fresh);
      expect(sources.single.title, room.title);
      expect(sources.single.headers?.values, headers);
      await expectLater(Socket.connect(relay.host, relay.port), throwsA(isA<SocketException>()));
      await player.switchEngine(PlayerEngine.mediaKit);
      expect(factory.opened.last.uri.toString(), fresh);
    });

    test('engine fallback filters blank lines and remembers the refreshed request', () async {
      await player.play(old, [], headers, room: room);
      final fallback = player.controller.onEngineFallbackSources!;
      player.onEngineFallbackUrls = (_) async => [' '];
      expect(await fallback(BackendIds.mediaKit, player.controller.sources), isEmpty);
      player.onEngineFallbackUrls = (_) async => [' ', ' $fresh '];
      final sources = await fallback(BackendIds.mediaKit, player.controller.sources);
      expect(sources.single.uri.toString(), fresh);
      player.onEngineFallbackUrls = null;
      await player.switchEngine(PlayerEngine.mediaKit);
      expect(factory.opened.last.uri.toString(), fresh);
      expect(factory.opened.last.title, room.title);
      expect(factory.opened.last.headers?.values, headers);
    });

    test('a failed room refresh can fall back without fetching twice', () async {
      await player.play(old, [], headers);
      var calls = 0;
      player.onRecoveryUrls = () async {
        calls++;
        return [];
      };
      await player.retry(refreshUrls: false);
      expect(calls, 0);
      expect(factory.opened.map((source) => source.uri.toString()), [old, old]);
    });

    test('adapter error asks for a fresh source before reopening', () async {
      await player.play(old, [], headers, room: room);
      player.onRecoveryUrls = () async => [fresh];
      final recovered = player.controller.onStateChanged.firstWhere(
        (state) => state.playback == PlayerPlaybackState.playing && factory.opened.length > 1,
      );
      factory.adapters.last.emitError('403 Forbidden');
      await recovered.timeout(const Duration(seconds: 8));
      expect(factory.opened.last.uri.toString(), fresh);
    });

    test('retry refreshes once and remembers the request for engine switches', () async {
      await player.play(old, [], headers, room: room);
      var calls = 0;
      player.onRecoveryUrls = () async {
        calls++;
        return [' ', ' $fresh '];
      };
      await player.retry();
      expect(calls, 1);
      expect(factory.opened.last.uri.toString(), fresh);
      await player.switchEngine(PlayerEngine.mediaKit);
      expect(factory.opened.last.uri.toString(), fresh);
      expect(factory.opened.last.headers?.values, headers);
      expect(factory.opened.last.title, room.title);
    });

    for (final mode in ['null', 'blank', 'throws']) {
      test('retry reopens the current line when resolver is $mode', () async {
        await player.play(old, [], headers);
        if (mode == 'blank') player.onRecoveryUrls = () async => [' '];
        if (mode == 'throws') player.onRecoveryUrls = () async => throw StateError('offline');
        await player.retry();
        expect(factory.opened.map((source) => source.uri.toString()), [old, old]);
      });
    }

    test('late retry cannot replace the next owner’s playback', () async {
      await player.play(old, [], headers);
      final pending = Completer<List<String>>();
      player.onRecoveryUrls = () => pending.future;
      final retry = player.retry();
      player.onRecoveryUrls = null;
      await player.play(other, [], headers);
      pending.complete([fresh]);
      await retry;
      expect(factory.opened.last.uri.toString(), other);
    });
  });

  group('manual line selection', () {
    final expired = DateTime.utc(2000);
    final valid = DateTime.utc(2100);

    for (final retry in [true, false]) {
      test('Huya keeps the selected CDN after reordering (retry=$retry)', () async {
        final result = await refreshLiveLine(
          room: room,
          urls: [other, old],
          index: 1,
          fetch: () async => [fresh, other],
          retry: retry,
          refreshAt: retry ? valid : expired,
        );
        expect(result!.index, 0);
        expect(result.urls, [fresh, other]);
      });
    }

    test('a fresh or unknown lease skips the network on line change', () async {
      for (final date in [valid, null]) {
        expect(
          await refreshLiveLine(
            room: room,
            urls: [old, other],
            index: 1,
            fetch: () async => fail('unexpected refresh'),
            retry: false,
            refreshAt: date,
          ),
          isNull,
        );
      }
    });

    test('other sites clamp a missing line and keep the old plan on empty refresh', () async {
      for (final lines in [
        <String>[],
        [fresh],
      ]) {
        final result = await refreshLiveLine(
          room: const LiveRoom(platform: 'douyu'),
          urls: [old, other],
          index: 1,
          fetch: () async => lines,
          retry: false,
          refreshAt: expired,
        );
        expect(result?.index, lines.isEmpty ? null : 0);
      }
    });
  });
}

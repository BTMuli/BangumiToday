// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/models/playback/playback_renderer.dart';

void main() {
  test('D3D11 is the default and saved preferences override benchmark env', () {
    const d3d11 = PlaybackRendererBackend.d3d11;
    const angle = PlaybackRendererBackend.angle;
    expect(PlaybackRendererBackend.resolve(null), d3d11);
    expect(PlaybackRendererBackend.resolve('unknown'), d3d11);
    expect(
      PlaybackRendererBackend.resolve(null, environmentOverride: 'angle'),
      angle,
    );
    expect(
      PlaybackRendererBackend.resolve('angle', environmentOverride: 'd3d11'),
      angle,
    );
    expect(
      PlaybackRendererBackend.resolve('d3d11', environmentOverride: 'angle'),
      d3d11,
    );
    expect(
      PlaybackRendererBackend.resolve(null, environmentOverride: 'invalid'),
      d3d11,
    );
  });

  test('actual backend is reported independently and handles fallback', () {
    expect(PlaybackRendererBackend.activeLabel('"d3d11"'), 'D3D11');
    expect(PlaybackRendererBackend.activeLabel('"angle"'), 'ANGLE');
    expect(PlaybackRendererBackend.activeLabel('angle'), 'ANGLE');
    expect(PlaybackRendererBackend.activeLabel('"software"'), '软件渲染');
    expect(PlaybackRendererBackend.activeLabel(null), isNull);
    expect(PlaybackRendererBackend.activeLabel('""'), isNull);
    expect(PlaybackRendererBackend.activeLabel('unknown'), isNull);
  });

  test(
    'selection saves without restarting and switching back clears pending',
    () async {
      var saved = <PlaybackRendererBackend>[];
      var restarts = 0;
      var selection = PlaybackRendererSelection(
        startup: PlaybackRendererBackend.d3d11,
        persist: (backend) async => saved.add(backend),
        onChanged: () {},
      );
      Future<void> restart() async => restarts++;

      await selection.select(PlaybackRendererBackend.angle);
      expect(selection.desired, PlaybackRendererBackend.angle);
      expect(selection.startup, PlaybackRendererBackend.d3d11);
      expect(selection.pendingRestart, isTrue);
      await selection.select(PlaybackRendererBackend.angle);
      await selection.select(PlaybackRendererBackend.d3d11);
      expect(selection.pendingRestart, isFalse);
      await selection.restartPending(restart: restart);
      expect(restarts, 0);
      expect(saved, [
        PlaybackRendererBackend.angle,
        PlaybackRendererBackend.d3d11,
      ]);
      await selection.select(PlaybackRendererBackend.angle);
      expect(restarts, 0);
      await selection.restartPending(restart: restart);
      expect(restarts, 1);
    },
  );

  test('pending restart and actual fallback are independent', () async {
    var selection = PlaybackRendererSelection(
      startup: PlaybackRendererBackend.d3d11,
      persist: (_) async {},
      onChanged: () {},
    );
    expect(selection.isFallback(null), isFalse);
    expect(selection.isFallback(PlaybackActiveRenderer.angle), isTrue);
    expect(selection.isFallback(PlaybackActiveRenderer.software), isTrue);
    expect(selection.pendingRestart, isFalse);
    await selection.select(PlaybackRendererBackend.angle);
    expect(selection.pendingRestart, isTrue);
    expect(selection.isFallback(PlaybackActiveRenderer.angle), isTrue);
    expect(selection.isFallback(PlaybackActiveRenderer.d3d11), isFalse);
    var restarts = 0;
    await selection.restartPending(restart: () async => restarts++);
    expect(restarts, 1);
    // Only the next process changes its startup selection.
    expect(selection.pendingRestart, isTrue);
  });

  test('rapid clicks cannot overlap saves or explicit restart', () async {
    var persistGate = Completer<void>();
    var restartGate = Completer<void>();
    var writes = 0;
    var restarts = 0;
    var selection = PlaybackRendererSelection(
      startup: PlaybackRendererBackend.d3d11,
      persist: (_) {
        writes++;
        return persistGate.future;
      },
      onChanged: () {},
    );
    Future<void> restart() {
      restarts++;
      return restartGate.future;
    }

    var changing = selection.select(PlaybackRendererBackend.angle);
    expect(selection.busy, isTrue);
    expect(selection.desired, PlaybackRendererBackend.d3d11);
    await selection.select(PlaybackRendererBackend.angle);
    await selection.restartPending(restart: restart);
    persistGate.complete();
    await changing;
    expect(selection.desired, PlaybackRendererBackend.angle);
    expect(selection.busy, isFalse);
    expect(writes, 1);
    expect(restarts, 0);

    var restarting = selection.restartPending(restart: restart);
    expect(selection.busy, isTrue);
    await selection.select(PlaybackRendererBackend.d3d11);
    await selection.restartPending(restart: restart);
    expect(writes, 1);
    expect(restarts, 1);
    restartGate.complete();
    await restarting;
    expect(selection.busy, isFalse);
  });

  test(
    'failed persistence preserves desired selection and allows retry',
    () async {
      var fails = true;
      var selection = PlaybackRendererSelection(
        startup: PlaybackRendererBackend.d3d11,
        persist: (_) async {
          if (fails) throw StateError('write failed');
        },
        onChanged: () {},
      );
      await expectLater(
        selection.select(PlaybackRendererBackend.angle),
        throwsStateError,
      );
      expect(selection.busy, isFalse);
      expect(selection.pendingRestart, isFalse);
      fails = false;
      await selection.select(PlaybackRendererBackend.angle);
      expect(selection.pendingRestart, isTrue);
    },
  );

  test(
    'failed explicit restart leaves the preference saved and allows retry',
    () async {
      var selection = PlaybackRendererSelection(
        startup: PlaybackRendererBackend.angle,
        persist: (_) async {},
        onChanged: () {},
      );
      await selection.select(PlaybackRendererBackend.d3d11);
      await expectLater(
        selection.restartPending(
          restart: () async => throw StateError('restart failed'),
        ),
        throwsStateError,
      );
      expect(selection.busy, isFalse);
      expect(selection.pendingRestart, isTrue);
      expect(selection.desired, PlaybackRendererBackend.d3d11);
      var restarts = 0;
      await selection.restartPending(restart: () async => restarts++);
      expect(restarts, 1);
    },
  );

  test('stale renderer reports cannot revive a cleared backend', () {
    var status = PlaybackRendererStatus();
    expect(status.actual, isNull);
    expect(status.update(1, PlaybackActiveRenderer.d3d11), isTrue);
    expect(status.update(2, PlaybackActiveRenderer.angle), isTrue);
    expect(status.actual, PlaybackActiveRenderer.angle);
    expect(status.update(1, PlaybackActiveRenderer.d3d11), isFalse);
    status.clear(3);
    expect(status.actual, isNull);
    expect(status.update(2, PlaybackActiveRenderer.angle), isFalse);
    expect(status.update(4, PlaybackActiveRenderer.software), isTrue);
    expect(status.update(5, null), isTrue);
    expect(status.actual, isNull);
  });
}

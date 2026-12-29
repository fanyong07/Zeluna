import 'dart:io';
import 'package:anime/src/player/playback_journal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('late stop and release cannot replace a newer page or open', () async {
    final root = await Directory.systemTemp.createTemp('zp-check-');
    addTearDown(() async {
      await PlaybackJournal.stop();
      await root.delete(recursive: true);
    });
    await PlaybackJournal.start(root.path);
    final a = PlaybackJournal.newPage();
    final b = PlaybackJournal.newPage();
    PlaybackJournal.note(PlaybackStep.leaving, page: a, serial: 9);
    PlaybackJournal.note(PlaybackStep.firstFrame, page: b, serial: 2);
    PlaybackJournal.note(PlaybackStep.stopped, page: b, serial: 1);
    PlaybackJournal.note(PlaybackStep.controllerReturned, page: a, serial: 9);
    await PlaybackJournal.start(root.path);
    expect(PlaybackJournal.previous, PlaybackStep.firstFrame);
    final history = await root
        .listSync()
        .whereType<File>()
        .single
        .readAsString();
    expect(history, contains('controllerReturned,'));
    expect(history, contains('stopped,'));
  });
  test(
    'restart retains recent milestones across opens without recording URIs',
    () async {
      final root = await Directory.systemTemp.createTemp('zp-check-');
      addTearDown(() async {
        await PlaybackJournal.stop();
        await root.delete(recursive: true);
      });
      await PlaybackJournal.start(root.path);
      for (var i = 1; i <= 75; i++) {
        PlaybackJournal.note(PlaybackStep.requested, episode: i, serial: i);
        PlaybackJournal.note(PlaybackStep.ended, episode: i, serial: i);
      }
      PlaybackJournal.note(PlaybackStep.stopBegin, episode: 75, serial: 75);
      await PlaybackJournal.stop();
      await PlaybackJournal.start(root.path);
      expect(PlaybackJournal.previous, PlaybackStep.stopBegin);
      PlaybackJournal.note(PlaybackStep.firstFrame, episode: 76, serial: 76);
      await PlaybackJournal.stop();
      final history = root
          .listSync()
          .whereType<File>()
          .single
          .readAsStringSync();
      expect(history.length, lessThan(12288));
      expect(history, contains('stopBegin'));
      expect(history, contains('firstFrame'));
      expect(history, isNot(contains('http')));
      expect(history, isNot(contains('requested,1,1,')));
    },
  );
  test('concurrent starts keep journal directories isolated', () async {
    final root = await Directory.systemTemp.createTemp('zp-check-');
    addTearDown(() async {
      await PlaybackJournal.stop();
      await root.delete(recursive: true);
    });
    final a = await root.createTemp('first-');
    final b = await root.createTemp('second-');
    final first = File('${a.path}/playback-steps.csv');
    final second = File('${b.path}/playback-steps.csv');
    await first.writeAsString('open,11,11,11');
    await second.writeAsString('ended,22,22,22');
    await Future.wait([
      PlaybackJournal.start(a.path),
      PlaybackJournal.start(b.path),
    ]);
    expect(PlaybackJournal.previous, PlaybackStep.ended);
    PlaybackJournal.note(PlaybackStep.controllerReturned);
    await PlaybackJournal.stop();
    expect(await first.readAsString(), 'open,11,11,11');
    final right = await second.readAsString();
    expect(right, startsWith('ended,22,22,22\ncontrollerReturned,'));
    expect(right, isNot(contains('open,')));
  });

  test(
    'truncated history or an unavailable path cannot block playback',
    () async {
      final root = await Directory.systemTemp.createTemp('zp-check-');
      addTearDown(() async {
        await PlaybackJournal.stop();
        await root.delete(recursive: true);
      });
      await PlaybackJournal.start(root.path);
      PlaybackJournal.note(PlaybackStep.ended);
      await PlaybackJournal.stop();
      final file = root.listSync().whereType<File>().single;
      await file.writeAsString('bad input\nwith noise');
      await PlaybackJournal.start(root.path);
      expect(PlaybackJournal.previous, isNull);
      await PlaybackJournal.stop();
      await PlaybackJournal.start(file.path);
      PlaybackJournal.note(PlaybackStep.stopBegin);
      await PlaybackJournal.stop();
    },
  );
}

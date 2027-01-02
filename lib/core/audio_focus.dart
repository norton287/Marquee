import 'package:audio_session/audio_session.dart';

import 'car_log.dart';
import 'music_engine.dart';

/// Pauses and resumes music for what the system reports, and says so in the
/// car log: pauses with no "control pause" couldn't be explained after a drive.
void watchAudioFocus(MusicEngine engine,
    {Stream<void>? noisy,
    Stream<AudioInterruptionEvent>? interruptions,
    CarLog? log}) {
  String doing() => engine.state.playing ? 'playing' : 'paused';

  // The car's Bluetooth dropped (car off) or headphones came out: pause
  // rather than play from the phone's speaker.
  noisy?.listen((_) {
    log?.add('audio output lost (unplugged or disconnected) while ${doing()}');
    engine.pause();
  });
  // Calls and other music apps pause us; Android ducks for navigation on
  // its own. Resume after a pause-type interruption if we were playing.
  var resume = false;
  interruptions?.listen((e) {
    final duck = e.type == AudioInterruptionType.duck;
    if (e.begin) {
      log?.add('audio focus lost (${e.type.name}) while ${doing()}');
      if (duck) return;
      // Already paused: nothing to pause, and a stray loss-begin here must
      // not clear a pending resume. The system sends a permanent loss
      // ("unknown") a moment after the transient one ("pause") on every
      // pause; letting it recompute resume to false meant music never came
      // back after a call or a navigation prompt.
      if (!engine.state.playing) return;
      resume = e.type == AudioInterruptionType.pause;
      engine.pause();
    } else if (!duck) {
      log?.add('audio focus back (${e.type.name})${resume ? ': resuming' : ''}');
      if (!resume) return;
      resume = false;
      engine.play();
    }
  });
}

/// Source resolution comes from the selected codec and its decoder, never
/// from the output device or a lossy decoder's floating-point container.
class PlaybackAudioSource {
  const PlaybackAudioSource({
    required this.id,
    required this.codec,
    required this.sampleRate,
    required this.format,
    required this.channels,
    this.encodedBits,
  });

  final String id;
  final String codec;
  final int sampleRate;
  final String format;
  final int channels;
  final int? encodedBits;

  bool get lossless =>
      codec.startsWith('pcm_') ||
      const {'flac', 'alac', 'truehd', 'mlp', 'ape', 'tta'}.contains(codec);

  bool get lossy => const {
    'aac',
    'aac_latm',
    'ac3',
    'eac3',
    'mp1',
    'mp2',
    'mp3',
    'opus',
    'vorbis',
    'wmav1',
    'wmav2',
    'wmapro',
  }.contains(codec);

  int? get pcmBits => int.tryParse(
    RegExp(r'^pcm_[suf](\d+)').firstMatch(codec)?.group(1) ?? '',
  );
  int? get bits =>
      encodedBits ??
      pcmBits ??
      (const {'ape', 'tta'}.contains(codec) &&
              const {'s32', 's32p'}.contains(format)
          ? 24
          : null);

  /// Selected lossless decoders use s32 only for > 16 bits. An s16 container
  /// may hold fewer than 16 encoded bits and establishes no lower bound.
  /// s32 does not establish the exact encoded depth (e.g. FLAC 24 vs 32).
  int get minimumBits =>
      bits ??
      switch (format) {
        // FFmpeg's TrueHD parser always assigns 24, even for a 16-bit
        // recording. Its s32 output alone cannot prove a HiRes source.
        's32' || 's32p' when codec == 'truehd' => 0,
        's32' || 's32p'
            when const {'flac', 'alac', 'mlp', 'ape', 'tta'}.contains(codec) =>
          17,
        _ => 0,
      };

  bool get hiRes =>
      lossless &&
      sampleRate >= 44100 &&
      minimumBits >= 16 &&
      (sampleRate > 48000 || minimumBits > 16);

  // For unknown encoded depth, preserve the full decoder precision.
  int get requiredPrecision => bits == null
      ? codec == 'truehd'
            ? 24
            : playbackAudioPrecision(format)
      : codec.startsWith('pcm_f')
      ? playbackAudioPrecision(format)
      : bits!;

  String get precisionLabel => lossy
      ? '有损编码（$format 解码）'
      : bits != null
      ? '$bits 位${codec.startsWith('pcm_f') ? '浮点' : ''}'
      : minimumBits > 16
      ? '>16 位（$format 解码）'
      : minimumBits == 16
      ? '16 位'
      : '源位深未知（$format 解码）';

  String get description =>
      '$codec · ${playbackAudioRate(sampleRate)} · '
      '$precisionLabel · $channels 声道';
}

class PlaybackAudioOutput {
  const PlaybackAudioOutput({
    required this.sampleRate,
    required this.format,
    required this.channels,
    required this.driver,
    this.devicePrecision,
    this.exclusive,
  });

  final int sampleRate;
  final String format;
  final int channels;
  final String driver;
  final int? devicePrecision;
  final bool? exclusive;

  int get precision =>
      devicePrecision ??
      (driver == 'wasapi' ? 0 : playbackAudioPrecision(format));

  String get description =>
      '${playbackAudioRate(sampleRate)} · $format'
      '${devicePrecision == null ? '' : '（有效 $devicePrecision 位）'} · '
      '$channels 声道 · $driver'
      '${exclusive == null ? '' : ' · ${exclusive! ? '独占' : '共享'}'}';
}

/// mpv's pinned WASAPI backend reports the accepted WAVEFORMAT here. Its
/// s32 audio-out-params can represent 24 valid bits in a 32-bit container.
class PlaybackWasapiFormat {
  const PlaybackWasapiFormat(
    this.format,
    this.precision,
    this.sampleRate,
    this.exclusive,
  );
  final String format;
  final int precision;
  final int sampleRate;
  final bool exclusive;

  static PlaybackWasapiFormat? parse(String text) {
    var match = RegExp(
      r'^Accepted as .* -> .* (\S+) '
      r'\((\d+)/(\d+) bits\) @ (\d+)hz \((exclusive|shared)\)',
    ).firstMatch(text.trim());
    if (match == null) return null;
    var format = match[1]!;
    var valid = int.parse(match[3]!);
    return PlaybackWasapiFormat(
      format,
      format == 'float' ? 24 : valid,
      int.parse(match[4]!),
      match[5] == 'exclusive',
    );
  }
}

/// Floating-point storage size is not its effective sample precision.
int playbackAudioPrecision(String format) => switch (format) {
  'u8' || 'u8p' => 8,
  's16' || 's16p' => 16,
  's32' || 's32p' => 32,
  's64' || 's64p' => 64,
  'float' || 'floatp' || 'flt' || 'fltp' => 24,
  'double' || 'doublep' || 'dbl' || 'dblp' => 53,
  _ => 0,
};

String playbackAudioRate(int rate) => rate <= 0
    ? '采样率未知'
    : '${rate / 1000 == rate ~/ 1000 ? rate ~/ 1000 : rate / 1000} kHz';

enum PlaybackAudioOutputMode {
  shared('共享输出'),
  exclusive('独占输出');

  const PlaybackAudioOutputMode(this.label);

  final String label;

  static PlaybackAudioOutputMode parse(String? value) =>
      value == exclusive.name ? exclusive : shared;
}

class PlaybackAudioState {
  const PlaybackAudioState({
    this.source,
    this.output,
    this.outputMode = PlaybackAudioOutputMode.shared,
    this.configured = false,
    this.supported = true,
    this.rate = 1,
    this.failure,
  });

  final PlaybackAudioSource? source;
  final PlaybackAudioOutput? output;
  final PlaybackAudioOutputMode outputMode;
  final bool configured;
  final bool supported;
  final double rate;
  final String? failure;

  bool get exclusiveRequested =>
      outputMode == PlaybackAudioOutputMode.exclusive;

  bool get isHiResSource => source?.hiRes ?? false;

  String get sourceStatus {
    var input = source;
    if (input == null) return '等待当前音轨参数';
    if (input.hiRes) return 'Hi-Res 无损音源';
    if (!input.lossless) {
      return input.lossy ? '有损音源' : '音源无损属性无法确认';
    }
    if (input.sampleRate <= 0 || input.minimumBits == 0) {
      return '音源解析度无法确认';
    }
    return '普通解析度无损音源';
  }

  String get sourceTooltip =>
      '音源：${source?.description ?? '等待检测'}\n$sourceStatus';

  /// Device failures must still recover while playing at a different rate.
  String? get deviceMismatch {
    var input = source;
    var actual = output;
    if (input == null || actual == null || actual.sampleRate <= 0) {
      return '等待输出设备参数';
    }
    if (!const {
      'wasapi',
      'coreaudio',
      'coreaudio_exclusive',
    }.contains(actual.driver)) {
      return '当前输出设备不支持此输出模式';
    }
    var exclusive = switch (actual.driver) {
      'wasapi' => actual.exclusive,
      'coreaudio_exclusive' => true,
      _ => false,
    };
    if (exclusive != exclusiveRequested) {
      var mode = exclusiveRequested ? '独占' : '共享';
      return exclusive == null ? '等待设备$mode格式确认' : '设备未进入$mode输出';
    }
    // A shared device uses the system mix format. Conversion is reported as
    // a fidelity limitation, not a device failure requiring audio recovery.
    return exclusiveRequested ? _formatMismatch : null;
  }

  String? get _formatMismatch {
    var input = source;
    var actual = output;
    if (input == null || actual == null) return null;
    if (actual.sampleRate != input.sampleRate) return '输出未保持源采样率';
    if (input.requiredPrecision == 0 ||
        actual.precision < input.requiredPrecision) {
      return '输出精度不足或无法确认';
    }
    if (actual.channels != input.channels) return '输出未保持源声道数';
    return null;
  }

  String? get outputMismatch =>
      deviceMismatch ?? _formatMismatch ?? (rate == 1 ? null : '倍速播放中');

  bool get active =>
      supported &&
      (!exclusiveRequested || configured) &&
      failure == null &&
      outputMismatch == null;

  String get status {
    if (!supported) return '当前平台不支持切换音频输出模式';
    if (failure != null) return '${outputMode.label}失败：$failure';
    var mode = outputMode.label;
    if (source == null) return '$mode · 等待当前音轨参数';
    if (exclusiveRequested && !configured) return '正在切换$mode';
    var mismatch = outputMismatch;
    return mismatch == null
        ? exclusiveRequested
              ? '$mode · 播放器输出格式与音源一致'
              : '$mode · 使用系统混音'
        : '$mode · $mismatch';
  }

  String get tooltip =>
      '音源：${source?.description ?? '等待检测'}\n'
      '输出：${output?.description ?? '等待设备参数'}\n$status';
}

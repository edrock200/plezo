/// Which surround formats audio passthrough may send to the receiver or TV.
///
/// Some sound systems claim a format they cannot play: DTS-HD films are then
/// silent while standard DTS works, and nothing the player can ask reveals it
/// (Silo Android #1407).
enum AudioPassthroughFormats {
  /// Everything the audio route says it takes.
  all,

  /// No DTS-HD: mpv sends its standard DTS part, ExoPlayer decodes it.
  noDtsHd,

  /// Dolby formats only; every DTS track is decoded.
  dolby;

  /// An mpv `audio-spdif` list with what this leaves out removed.
  String limit(String codecs) => [
    for (final codec in codecs.split(','))
      if (codec.isNotEmpty && allows(codec)) codec,
  ].join(',');

  bool allows(String codec) => switch (this) {
    all => true,
    noDtsHd => codec != 'dts-hd',
    dolby => !codec.startsWith('dts'),
  };
}

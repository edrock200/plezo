import '../i18n/strings.g.dart';
import '../models/audio_channel_limit.dart';
import '../models/audio_passthrough_formats.dart';

/// User-facing name of an [AudioChannelLimit].
String audioChannelLimitLabel(AudioChannelLimit limit) => switch (limit) {
  AudioChannelLimit.original => t.settings.audioChannelLimitOriginal,
  AudioChannelLimit.surround51 => t.settings.audioChannelLimitSurround51,
  AudioChannelLimit.stereo => t.settings.audioChannelLimitStereo,
};

/// What choosing [limit] does, for the option lists.
String audioChannelLimitDescription(AudioChannelLimit limit) => switch (limit) {
  AudioChannelLimit.original => t.settings.audioChannelLimitOriginalDescription,
  AudioChannelLimit.surround51 => t.settings.audioChannelLimitSurround51Description,
  AudioChannelLimit.stereo => t.settings.audioChannelLimitStereoDescription,
};

/// User-facing name of an [AudioPassthroughFormats].
String audioPassthroughFormatsLabel(AudioPassthroughFormats formats) => switch (formats) {
  AudioPassthroughFormats.all => t.settings.audioPassthroughFormatsAll,
  AudioPassthroughFormats.noDtsHd => t.settings.audioPassthroughFormatsNoDtsHd,
  AudioPassthroughFormats.dolby => t.settings.audioPassthroughFormatsDolby,
};

/// What choosing [formats] does, for the option list.
String audioPassthroughFormatsDescription(AudioPassthroughFormats formats) => switch (formats) {
  AudioPassthroughFormats.all => t.settings.audioPassthroughFormatsAllDescription,
  AudioPassthroughFormats.noDtsHd => t.settings.audioPassthroughFormatsNoDtsHdDescription,
  AudioPassthroughFormats.dolby => t.settings.audioPassthroughFormatsDolbyDescription,
};

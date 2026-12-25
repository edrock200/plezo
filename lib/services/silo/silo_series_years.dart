import '../../media/media_backend.dart';
import '../../media/media_item.dart';
import '../../media/media_kind.dart';
import '../../utils/json_utils.dart';
import 'silo_catalog_strings.dart';

/// The years under a card's title. A Silo series shows the years it ran
/// ("2019 – 2023") once it has ended and "2021 – Present" while it is running
/// (Silo Android #1441); everything else, and a series whose row says neither,
/// shows its year. Null without a year.
String? cardYearsLabel(MediaItem item) {
  final year = item.year;
  if (year == null) return null;
  if (item.backend != MediaBackend.silo || item.kind != MediaKind.show || year <= 0) return '$year';
  final status = item.raw?['show_status'];
  if (status == 'returning') {
    return SiloCatalogStrings.format('shell.card.yearsToPresent', {'from': '$year'}) ?? '$year';
  }
  if (status != 'ended' && status != 'cancelled') return '$year';
  final lastAired = item.raw?['last_air_date'];
  final last = lastAired is String && lastAired.length >= 4 ? flexibleInt(lastAired.substring(0, 4)) : null;
  if (last == null || last <= year) return '$year';
  return SiloCatalogStrings.format('shell.card.yearRange', {'from': '$year', 'to': '$last'}) ?? '$year';
}

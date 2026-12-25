import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/silo/silo_catalog_strings.dart';
import 'package:plezy/services/silo/silo_series_years.dart';

void main() {
  tearDown(() => SiloCatalogStrings.debugSetTables());

  String? years(String? status, String? lastAired, {MediaKind kind = MediaKind.show, int? year = 2019}) =>
      cardYearsLabel(
        MediaItem.silo(
          id: 's1',
          kind: kind,
          title: 'Show',
          year: year,
          raw: {'show_status': status, 'last_air_date': lastAired},
        ),
      );

  test('a series card shows the years it ran (Silo Android #1441)', () {
    SiloCatalogStrings.debugSetTables(
      english: {'shell.card.yearRange': '{from} – {to}', 'shell.card.yearsToPresent': '{from} – Present'},
    );
    expect(years('ended', '2023-05-28'), '2019 – 2023');
    expect(years('cancelled', '2023-05-28'), '2019 – 2023');
    expect(years('returning', '2023-05-28'), '2019 – Present');
    expect(years('ended', '2019-12-01'), '2019');
    expect(years('ended', null), '2019');
    expect(years('in_production', '2023-05-28'), '2019');
    expect(years(null, '2023-05-28'), '2019');
    expect(years('ended', '2023-05-28', kind: MediaKind.movie), '2019');
    expect(years('returning', null, year: null), isNull);
  });

  test('without the catalog the year alone is shown', () => expect(years('returning', null), '2019'));
}

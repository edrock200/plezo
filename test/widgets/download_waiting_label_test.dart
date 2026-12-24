import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/models/download_models.dart';
import 'package:plezy/providers/offline_mode_provider.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/widgets/download_tree_view.dart';
import 'package:provider/provider.dart';

import '../test_helpers/media_items.dart';
import '../test_helpers/prefs.dart';

void main() {
  setUp(() async {
    LocaleSettings.setLocaleSync(AppLocale.en);
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
  });

  testWidgets('a queued download says what it waits for (Silo Android #1332)', (tester) async {
    final manager = MultiServerManager();
    final network = OfflineModeProvider(manager);
    addTearDown(() {
      network.dispose();
      manager.dispose();
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<OfflineModeProvider>.value(
        value: network,
        child: InputModeTracker(
          child: MaterialApp(
            home: Scaffold(
              body: DownloadTreeView(
                downloads: const {'srv:m': DownloadProgress(globalKey: 'srv:m', status: DownloadStatus.queued)},
                metadata: {
                  'srv:m': testMediaItem(id: 'm', backend: MediaBackend.silo, kind: MediaKind.movie, title: 'Heat'),
                },
                onPause: (_) {},
                onRetry: (_) {},
                onDelete: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    Future<void> connection(List<ConnectivityResult> results) async {
      network.applyConnectivityResults(results);
      await tester.pumpAndSettle();
    }

    await connection([ConnectivityResult.mobile]);
    expect(find.text(t.downloads.downloadQueued), findsOneWidget);

    await SettingsService.instance.write(SettingsService.downloadOnWifiOnly, true);
    await connection([ConnectivityResult.none]);
    expect(find.text(t.downloads.waitingForConnection), findsOneWidget);
    await connection([ConnectivityResult.mobile]);
    expect(find.text(t.downloads.waitingForWifi), findsOneWidget);
    await connection([ConnectivityResult.wifi]);
    expect(find.text(t.downloads.downloadQueued), findsOneWidget);
  });
}

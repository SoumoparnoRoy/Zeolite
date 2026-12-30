import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zeolite/core/date_utils.dart';
import 'package:zeolite/data/models/attendance_record.dart';
import 'package:zeolite/data/models/attendance_status.dart';
import 'package:zeolite/data/models/class_category.dart';
import 'package:zeolite/data/models/class_slot.dart';
import 'package:zeolite/data/models/extra_class.dart';
import 'package:zeolite/data/models/holiday.dart';
import 'package:zeolite/data/models/subject.dart';
import 'package:zeolite/data/settings/app_settings.dart';
import 'package:zeolite/domain/home_widget_payload.dart';
import 'package:zeolite/features/timetable/week_widget_image.dart';
import 'package:zeolite/services/home_widget_service.dart';
import 'package:zeolite/state/home_widget_providers.dart';
import 'package:zeolite/state/providers.dart';

class _StaticSettings extends SettingsController {
  @override
  Future<AppSettings> build() async => const AppSettings(
        onboarded: true,
        dayStartMinutes: 9 * 60,
        dayEndMinutes: 17 * 60,
        blockMinutes: 60,
      );
}

/// Drawing with no surface crashed the app on phones using OpenGL ES, which no
/// test here can show. What can be held to is that nothing is drawn off screen
/// and that the pictures owed are drawn on the way back.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final TestDefaultBinaryMessenger messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const MethodChannel widgets = MethodChannel('home_widget');
  const MethodChannel paths = MethodChannel('plugins.flutter.io/path_provider');

  final DateTime today = Dates.today();
  final String todaysPicture = HomeWidgetService.weekImageKey(today);

  late Directory folder;
  late Map<String, Object?> stored;
  late List<String> drawn;
  String? refused;
  late List<AttendanceRecord> records;
  late ProviderContainer container;
  void Function()? onDrawn;

  Future<void> lifecycle(AppLifecycleState state) =>
      messenger.handlePlatformMessage(
        SystemChannels.lifecycle.name,
        const StringCodec().encodeMessage('$state'),
        (_) {},
      );

  Future<void> until(bool Function() done) async {
    final Stopwatch waited = Stopwatch()..start();
    while (!done()) {
      if (waited.elapsed > const Duration(seconds: 10)) fail('never happened');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Long enough for a picture nobody should be drawing to turn up.
  Future<void> quiet() =>
      Future<void>.delayed(const Duration(milliseconds: 700));

  Set<String> datesDrawn() => (jsonDecode(
              stored[HomeWidgetService.weekImageDatesKey] as String? ?? '{}')
          as Map<String, Object?>)
      .keys
      .toSet();

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('week_image');
    stored = <String, Object?>{};
    drawn = <String>[];
    refused = null;
    records = <AttendanceRecord>[];
    onDrawn = null;
    messenger
      ..setMockMethodCallHandler(paths, (_) async => folder.path)
      ..setMockMethodCallHandler(widgets, (MethodCall call) async {
        final Map<Object?, Object?> args =
            (call.arguments as Map<Object?, Object?>?) ?? <Object?, Object?>{};
        final String? id = args['id'] as String?;
        if (call.method == 'getWidgetData') return stored[id];
        if (call.method == 'saveWidgetData' && id != null) {
          if (id == refused) throw PlatformException(code: 'full');
          stored[id] = args['data'];
          if (args['data'] != null && RegExp(r'^weekImage\d$').hasMatch(id)) {
            drawn.add(id);
            onDrawn?.call();
          }
        }
        return true;
      });
    container = ProviderContainer(
      overrides: [
        settingsProvider.overrideWith(_StaticSettings.new),
        timetableProvider.overrideWith(
          (Ref ref) async => TimetableData(
            categories: const <ClassCategory>[],
            subjects: const <Subject>[
              Subject(id: 1, name: 'Subject 1', colorValue: 0xFF7C6BFF),
            ],
            slots: <ClassSlot>[
              ClassSlot(
                id: 1,
                subjectId: 1,
                weekday: today.weekday,
                startMinutes: 9 * 60,
                endMinutes: 10 * 60,
                startDate: Dates.startOfWeek(today),
              ),
            ],
            extras: const <ExtraClass>[],
            holidays: const <Holiday>[],
            records: records,
          ),
        ),
      ],
    );
    await lifecycle(AppLifecycleState.resumed);
    container
      ..listen(homeWidgetSyncProvider, (_, __) {})
      ..listen(weekWidgetImageProvider, (_, __) {});
  });

  tearDown(() async {
    container.dispose();
    await lifecycle(AppLifecycleState.resumed);
    messenger
      ..setMockMethodCallHandler(paths, null)
      ..setMockMethodCallHandler(widgets, null);
    await folder.delete(recursive: true);
  });

  test('a mark made with the app hidden is drawn on the next resume', () async {
    await until(() => datesDrawn().contains('${Dates.keyOf(today)}'));
    await lifecycle(AppLifecycleState.paused);
    await quiet();
    drawn.clear();

    records = <AttendanceRecord>[
      AttendanceRecord(
        subjectId: 1,
        date: today,
        startMinutes: 9 * 60,
        status: AttendanceStatus.present,
      ),
    ];
    container.invalidate(timetableProvider);
    // The Today widget has no picture to wait for.
    await until(
      () => '${stored[HomeWidgetService.todayKey]}'.contains('present'),
    );
    await quiet();
    expect(drawn, isEmpty);

    await lifecycle(AppLifecycleState.resumed);
    await until(() => drawn.contains(todaysPicture));
    await until(() => datesDrawn().length == HomeWidgetPayload.daysAhead);
  });

  test('leaving while the coming days are drawn owes the rest', () async {
    await until(() => datesDrawn().length == 1);
    // As the first of the coming days lands, five are still to go.
    onDrawn = () {
      onDrawn = null;
      lifecycle(AppLifecycleState.inactive);
    };
    await until(() => onDrawn == null);
    await quiet();
    expect(drawn, hasLength(2));

    await lifecycle(AppLifecycleState.paused);
    await quiet();
    expect(drawn, hasLength(2));

    await lifecycle(AppLifecycleState.resumed);
    await until(() => datesDrawn().length == HomeWidgetPayload.daysAhead);
  });

  test('leaving before the coming days are drawn draws none of them', () async {
    await until(() => datesDrawn().length == 1);
    await lifecycle(AppLifecycleState.paused);
    // Past the wait for the timetable to settle, which runs out hidden.
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(drawn, <String>[todaysPicture]);
  });

  test('a picture that fails costs only its own day', () async {
    refused = HomeWidgetService.weekImageKey(Dates.addDays(today, 2));
    await until(
      () => datesDrawn().length == HomeWidgetPayload.daysAhead - 1,
    );

    drawn.clear();
    await lifecycle(AppLifecycleState.paused);
    await lifecycle(AppLifecycleState.resumed);
    await quiet();
    // Not tried again until something changes.
    expect(drawn, isEmpty);
  });
}

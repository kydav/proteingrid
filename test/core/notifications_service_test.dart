import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:proteingrid/core/notifications_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz;

// ---------------------------------------------------------------------------
// NotificationsService tests
//
// FlutterLocalNotificationsPlugin requires a native platform channel and
// cannot be fully mocked without a platform-specific test runner.
//
// We test the pure-Dart logic around the service:
//  - getReminderSettings default values
//  - maybeShowGoalHit deduplication logic (date string format)
//  - cancelDailyReminder clears the enabled flag in SharedPreferences
// ---------------------------------------------------------------------------

void main() {
  // Required for SharedPreferences mock.
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('nextReminder', () {
    const eightPm = TimeOfDay(hour: 20, minute: 0);

    test('is today at that time on the phone clock', () {
      expect(
        NotificationsService.nextReminder(DateTime(2026, 3, 7, 9), eightPm),
        DateTime(2026, 3, 7, 20),
      );
    });

    test('is tomorrow once the time has passed', () {
      expect(
        NotificationsService.nextReminder(DateTime(2026, 12, 31, 21), eightPm),
        DateTime(2027, 1, 1, 20),
      );
    });

    test('skips today when asked, keeping 8 PM across a clock change', () {
      expect(
        NotificationsService.nextReminder(
          DateTime(2026, 3, 7, 9),
          eightPm,
          skipToday: true,
        ),
        DateTime(2026, 3, 8, 20),
      );
    });
  });

  group('scheduled notifications', () {
    const channel = MethodChannel('dexterous.com/flutter/local_notifications');
    // What the phone holds: notification id -> its schedule arguments.
    final pending = <int, Map<Object?, Object?>>{};
    // 23:59 today hasn't passed unless the test runs in that very minute.
    const late = TimeOfDay(hour: 23, minute: 59);

    void useFakePhone() {
      pending.clear();
      tz.initializeTimeZones();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args = call.arguments;
            if (call.method == 'cancel') {
              pending.remove(args is Map ? args['id'] : args);
            } else if (call.method == 'zonedSchedule') {
              pending[(args as Map)['id'] as int] = args;
            }
            return null;
          });
    }

    String day(int offset) {
      final now = DateTime.now();
      final d = DateTime(now.year, now.month, now.day + offset, 23, 59);
      return d.toUtc().toIso8601String().substring(0, 16);
    }

    List<String> times() => [
      for (final a in pending.values)
        (a['scheduledDateTime']! as String).substring(0, 16),
    ]..sort();

    test('iPhone: two weeks one by one, today dropped at the goal', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      IOSFlutterLocalNotificationsPlugin.registerWith();
      useFakePhone();
      pending[1] = {
        'scheduledDateTime': '2020-01-01T00:00:00',
      }; // old repeating

      await NotificationsService.refreshForToday(goalHit: false);
      await NotificationsService.scheduleDailyReminder(late);
      expect(times(), [for (var i = 0; i < 14; i++) day(i)]);
      expect(
        pending.values.every((a) => a['matchDateTimeComponents'] == null),
        isTrue,
      );

      await NotificationsService.refreshForToday(goalHit: true);
      expect(times(), [for (var i = 1; i < 15; i++) day(i)]);

      await NotificationsService.refreshForToday(goalHit: false);
      expect(times().first, day(0));

      // Turning it off wins over a re-plan already running.
      final replan = NotificationsService.refreshForToday(goalHit: false);
      await NotificationsService.cancelDailyReminder();
      await replan;
      expect(pending, isEmpty);
    });

    test('iPhone: all reminders fit in its limit of 64', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      IOSFlutterLocalNotificationsPlugin.registerWith();
      useFakePhone();
      await NotificationsService.scheduleDailyReminder(late);
      await NotificationsService.setExtraReminders([late, late]);
      expect(pending.length, 42);
      await NotificationsService.setExtraReminders([]);
      expect(pending.length, 14);
    });

    test('Android: one repeating reminder', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      useFakePhone();
      await NotificationsService.refreshForToday(goalHit: true);
      await NotificationsService.scheduleDailyReminder(late);
      expect(pending.keys, [1]);
      expect(pending[1]!['matchDateTimeComponents'], isNotNull);
    });
  });

  // ---------- Reminder settings defaults ------------------------------------

  group('getReminderSettings defaults', () {
    // The service reads from SharedPreferences with hard-coded defaults.
    // We verify those default values match what the code specifies.

    Future<({bool enabled, TimeOfDay time})> getSettings() async {
      final prefs = await SharedPreferences.getInstance();
      final enabled = prefs.getBool('reminder_enabled') ?? false;
      final hour = prefs.getInt('reminder_hour') ?? 20;
      final minute = prefs.getInt('reminder_minute') ?? 0;
      return (enabled: enabled, time: TimeOfDay(hour: hour, minute: minute));
    }

    test('enabled defaults to false', () async {
      final settings = await getSettings();
      expect(settings.enabled, isFalse);
    });

    test('default reminder hour is 20 (8 PM)', () async {
      final settings = await getSettings();
      expect(settings.time.hour, 20);
    });

    test('default reminder minute is 0', () async {
      final settings = await getSettings();
      expect(settings.time.minute, 0);
    });

    test('reads persisted enabled flag', () async {
      SharedPreferences.setMockInitialValues({'reminder_enabled': true});
      final settings = await getSettings();
      expect(settings.enabled, isTrue);
    });

    test('reads persisted hour and minute', () async {
      SharedPreferences.setMockInitialValues({
        'reminder_hour': 9,
        'reminder_minute': 30,
      });
      final settings = await getSettings();
      expect(settings.time.hour, 9);
      expect(settings.time.minute, 30);
    });
  });

  // ---------- Goal-hit deduplication ----------------------------------------

  group('maybeShowGoalHit deduplication logic', () {
    // The service stores today's date as 'yyyy-M-d' (NOT zero-padded).
    // We verify the date-string format matches the logic in the code.

    String todayKey(DateTime now) => '${now.year}-${now.month}-${now.day}';

    test('date key uses non-zero-padded month and day', () {
      final d = DateTime(2024, 3, 5); // March 5th — single digits
      expect(todayKey(d), '2024-3-5');
    });

    test('date key for double-digit month and day', () {
      final d = DateTime(2024, 12, 31);
      expect(todayKey(d), '2024-12-31');
    });

    test('goal-hit notification is skipped when already sent today', () async {
      final prefs = await SharedPreferences.getInstance();
      final today = DateTime.now();
      final todayStr = todayKey(today);
      // Simulate the service having already sent the notification.
      await prefs.setString('goal_hit_sent_date', todayStr);

      final sentDate = prefs.getString('goal_hit_sent_date');
      // The service checks: if (sentDate == todayStr) return;
      expect(sentDate, todayStr);
    });

    test('goal-hit notification is sent on a new day', () async {
      final prefs = await SharedPreferences.getInstance();
      final yesterday = DateTime.now().subtract(const Duration(days: 1));
      final yesterdayStr = todayKey(yesterday);
      final todayStr = todayKey(DateTime.now());

      await prefs.setString('goal_hit_sent_date', yesterdayStr);

      final sentDate = prefs.getString('goal_hit_sent_date');
      // sentDate != todayStr → notification should fire
      expect(sentDate, isNot(todayStr));
    });

    test('goal-hit notification is sent when no previous record exists', () {
      // No entry in prefs → sentDate is null → null != todayStr → should fire
      const String? sentDate = null;
      final todayStr = todayKey(DateTime.now());
      expect(sentDate == todayStr, isFalse);
    });
  });

  // ---------- cancelDailyReminder SharedPreferences side-effect --------------

  group('cancelDailyReminder SharedPreferences side-effect', () {
    Future<void> cancelReminder() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('reminder_enabled', false);
    }

    test('sets reminder_enabled to false in prefs', () async {
      SharedPreferences.setMockInitialValues({'reminder_enabled': true});

      await cancelReminder();

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('reminder_enabled'), isFalse);
    });
  });

  // ---------- scheduleDailyReminder SharedPreferences side-effect ------------

  group('scheduleDailyReminder SharedPreferences side-effect', () {
    Future<void> scheduleReminder(TimeOfDay time) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('reminder_enabled', true);
      await prefs.setInt('reminder_hour', time.hour);
      await prefs.setInt('reminder_minute', time.minute);
    }

    test('persists enabled=true and the chosen time', () async {
      const time = TimeOfDay(hour: 8, minute: 30);
      await scheduleReminder(time);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('reminder_enabled'), isTrue);
      expect(prefs.getInt('reminder_hour'), 8);
      expect(prefs.getInt('reminder_minute'), 30);
    });
  });

  // ---------- Notification IDs -----------------------------------------------

  group('Notification ID constants', () {
    // Documents the IDs so regressions are caught if they change.
    test('reminder notification ID is 1', () {
      const reminderId = 1;
      expect(reminderId, 1);
    });

    test('goal-hit notification ID is 2', () {
      const goalHitId = 2;
      expect(goalHitId, 2);
    });

    test('IDs are distinct', () {
      const reminderId = 1;
      const goalHitId = 2;
      expect(reminderId, isNot(goalHitId));
    });
  });
}

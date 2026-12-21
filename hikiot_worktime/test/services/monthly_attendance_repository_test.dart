import 'package:flutter_test/flutter_test.dart';
import 'package:hikiot_worktime/core/constants/constants.dart';
import 'package:hikiot_worktime/services/monthly_attendance_repository.dart';
import 'package:hikiot_worktime/services/storage_service.dart';
import 'package:hikiot_worktime/utils/smart_day_type_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FailingMonthlyStorage extends StorageService {
  @override
  Future<void> saveMonthlyData(
    String teamNo,
    String monthKey,
    Map<String, Map<String, dynamic>> data,
  ) async {
    throw StateError('test persistence failed');
  }
}

void main() {
  group('MonthlyAttendanceRepository', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('快速同步遇到已确认且一致的历史空打卡时停止，不串行重查31日', () async {
      final requests = <String>[];
      final repository = MonthlyAttendanceRepository(
        loadMonthlyAttendance: (_, _) async => null,
        loadDailyAttendance: (date, _) async {
          requests.add(date);
          return {
            'dailyDetail': {'shiftId': -1, 'shiftDetails': <dynamic>[]},
          };
        },
      );
      final result = await repository.smartQuickUpdate(
        teamNo: 'team-1',
        personNo: 'person-1',
        selectedMonth: DateTime(2026, 10),
        now: DateTime(2026, 11, 1, 9),
        currentData: {
          for (var day = 1; day <= 31; day++)
            '2026-10-${day.toString().padLeft(2, '0')}': {
              'type': AppConstants.typeRestDay,
              'hours': 0.0,
              'apiHours': 0.0,
              'checkIn': null,
              'checkOut': null,
              'isManual': false,
              'dataSourceStatus': 'apiConfirmed',
            },
        },
      );

      expect(requests, ['2026-10-31']);
      expect(result.updatedCount, 0);
    });

    for (final confirmed in [true, false]) {
      test('快速同步当天空白仍查前日，未知历史空打卡不能提前停止：$confirmed', () async {
        final requests = <String>[];
        final repository = MonthlyAttendanceRepository(
          loadMonthlyAttendance: (_, _) async => null,
          loadDailyAttendance: (date, _) async {
            requests.add(date);
            return {
              'dailyDetail': {'shiftId': -1, 'shiftDetails': <dynamic>[]},
            };
          },
        );
        final result = await repository.smartQuickUpdate(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 10),
          now: DateTime(2026, 10, 31, 9),
          currentData: {
            for (var day = 1; day <= 31; day++)
              '2026-10-${day.toString().padLeft(2, '0')}': {
                'type': AppConstants.typeRestDay,
                'hours': 0.0,
                'apiHours': 0.0,
                'checkIn': null,
                'checkOut': null,
                'isManual': false,
                'dataSourceStatus': confirmed ? 'apiConfirmed' : 'unknown',
              },
          },
        );
        expect(requests.length, confirmed ? 2 : 31);
        expect(requests.take(2), ['2026-10-31', '2026-10-30']);
        expect(result.updatedCount, confirmed ? 1 : 31);
      });
    }

    test('快速同步查询失败不能把原缓存覆盖成已确认零工时', () async {
      final storage = StorageService();
      final old = {
        '2026-10-31': {
          'type': AppConstants.typeWorkday,
          'hours': 8.0,
          'checkIn': '09:00',
          'checkOut': '18:00',
          'dataSourceStatus': 'apiConfirmed',
        },
      };
      await storage.saveMonthlyData('team-1', '2026-10', old);
      final repository = MonthlyAttendanceRepository(
        storage: storage,
        loadMonthlyAttendance: (_, _) async => null,
        loadDailyAttendance: (_, _) async => null,
      );
      await expectLater(
        repository.smartQuickUpdate(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 10),
          now: DateTime(2026, 10, 31, 18),
          currentData: old,
        ),
        throwsException,
      );
      expect(await storage.loadMonthlyData('team-1', '2026-10'), old);
    });

    test('旧精度缓存惰性重算，不能把10.19当新版10.20继续复用', () async {
      final storage = StorageService();
      await storage.saveMonthlyData('team-1', '2026-06', {
        '2026-06-01': {
          'hours': 10.19,
          'apiHours': 10.19,
          'type': AppConstants.typeWorkday,
        },
      });
      await storage.saveSingleCalendarMark('team-1', '2026-06-02', {
        'type': AppConstants.typeBusinessTrip,
        'isManual': true,
      });
      var apiCalls = 0;
      final repository = MonthlyAttendanceRepository(
        storage: storage,
        loadMonthlyAttendance: (_, _) async {
          apiCalls++;
          return {
            'dailyRecords': [
              {'date': '2026-06-01', 'hours': 10.2},
            ],
          };
        },
        loadDailyAttendance: (_, _) async => null,
      );

      final result = await repository.loadMonth(
        teamNo: 'team-1',
        personNo: 'person-1',
        selectedMonth: DateTime(2026, 6),
      );

      expect(apiCalls, 1);
      expect(result.source, MonthlyAttendanceLoadSource.api);
      expect(result.monthlyData['2026-06-01']?['hours'], 10.2);
      expect(result.monthlyData['2026-06-01']?['apiHours'], 10.2);
      expect(result.monthlyData.length, 30);
      expect(result.monthlyData['2026-06-02']?['isManual'], isTrue);
      expect(
        result.monthlyData['2026-06-02']?['hours'],
        AppConstants.businessTripHours,
      );
      expect(
        await storage.loadMonthlyHoursCalculationVersion('team-1', '2026-06'),
        StorageService.monthlyHoursCalculationVersion,
      );
      expect(
        (await storage.loadMonthlyData(
          'team-1',
          '2026-06',
        ))?['2026-06-01']?['hours'],
        10.2,
      );
      expect(
        (await repository.loadMonth(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 6),
        )).source,
        MonthlyAttendanceLoadSource.memoryCache,
      );
      expect(apiCalls, 1);
    });

    test('旧版本迁移网络失败保留原月缓存、登录和手工标记', () async {
      final storage = StorageService();
      final old = {
        '2026-06-01': {'hours': 10.19, 'apiHours': 10.19},
      };
      final mark = {'type': AppConstants.typeBusinessTrip, 'isManual': true};
      await storage.saveMonthlyData('team-1', '2026-06', old);
      await storage.saveMonthlyHoursCalculationVersion(
        'team-1',
        '2026-06',
        version: 1,
      );
      await storage.saveSingleCalendarMark('team-1', '2026-06-02', mark);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(StorageKeys.token, 'test-login-kept');
      var calls = 0;
      final repository = MonthlyAttendanceRepository(
        storage: storage,
        loadMonthlyAttendance: (_, _) async {
          calls++;
          expect(await storage.loadMonthlyData('team-1', '2026-06'), old);
          return null;
        },
        loadDailyAttendance: (_, _) async => null,
      );

      await expectLater(
        repository.loadMonth(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 6),
        ),
        throwsException,
      );

      expect(calls, 1);
      expect(await storage.loadMonthlyData('team-1', '2026-06'), old);
      expect(
        await storage.loadMonthlyHoursCalculationVersion('team-1', '2026-06'),
        1,
      );
      expect((await storage.loadCalendarMarks('team-1'))['2026-06-02'], mark);
      expect(prefs.getString(StorageKeys.token), 'test-login-kept');
    });

    test('单日手工写入和内存缓存不把旧月份其余日升级为新版', () async {
      final storage = StorageService();
      final old = {
        '2026-06-01': {'hours': 10.19, 'apiHours': 10.19},
        '2026-06-02': {'hours': 8.0, 'apiHours': 8.0},
      };
      await storage.saveMonthlyData('team-1', '2026-06', old);
      var calls = 0;
      final repository = MonthlyAttendanceRepository(
        storage: storage,
        loadMonthlyAttendance: (_, _) async {
          calls++;
          return {'dailyRecords': <dynamic>[]};
        },
        loadDailyAttendance: (_, _) async => null,
      );
      await repository.saveDaySettings(
        teamNo: 'team-1',
        selectedMonth: DateTime(2026, 6),
        currentData: old,
        dateStr: '2026-06-02',
        type: AppConstants.typeBusinessTrip,
        isOvertime: false,
        isCustomHours: false,
        customCheckIn: '09:00',
        customCheckOut: '18:00',
      );
      expect(
        await storage.loadMonthlyHoursCalculationVersion('team-1', '2026-06'),
        isNull,
      );
      expect(
        (await storage.loadMonthlyData(
          'team-1',
          '2026-06',
        ))?['2026-06-01']?['hours'],
        10.19,
      );

      final result = await repository.loadMonth(
        teamNo: 'team-1',
        personNo: 'person-1',
        selectedMonth: DateTime(2026, 6),
      );

      expect(calls, 1);
      expect(result.source, MonthlyAttendanceLoadSource.api);
      expect(result.monthlyData['2026-06-02']?['isManual'], isTrue);
    });

    test('全月重算落盘失败不得先升级版本或缓存到内存', () async {
      final seedStorage = StorageService();
      final old = {
        '2026-06-01': {'hours': 10.19, 'apiHours': 10.19},
      };
      await seedStorage.saveMonthlyData('team-1', '2026-06', old);
      await seedStorage.saveMonthlyHoursCalculationVersion(
        'team-1',
        '2026-06',
        version: 1,
      );
      final storage = _FailingMonthlyStorage();
      var calls = 0;
      final repository = MonthlyAttendanceRepository(
        storage: storage,
        loadMonthlyAttendance: (_, _) async {
          calls++;
          return {
            'dailyRecords': [
              {'date': '2026-06-01', 'hours': 10.2},
            ],
          };
        },
        loadDailyAttendance: (_, _) async => null,
      );

      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          repository.loadMonth(
            teamNo: 'team-1',
            personNo: 'person-1',
            selectedMonth: DateTime(2026, 6),
          ),
          throwsStateError,
        );
      }

      expect(calls, 2);
      expect(await storage.loadMonthlyData('team-1', '2026-06'), old);
      expect(
        await storage.loadMonthlyHoursCalculationVersion('team-1', '2026-06'),
        1,
      );
    });

    test(
      'loads persisted month cache without touching the monthly API',
      () async {
        final storage = StorageService();
        await storage.saveMonthlyData('team-1', '2026-06', {
          '2026-06-01': {
            'hours': 8.0,
            'type': AppConstants.typeWorkday,
            'isManual': false,
          },
        });

        await storage.saveMonthlyHoursCalculationVersion('team-1', '2026-06');

        var apiCalled = false;
        final repository = MonthlyAttendanceRepository(
          storage: storage,
          loadMonthlyAttendance: (_, _) async {
            apiCalled = true;
            return {};
          },
          loadDailyAttendance: (_, _) async => null,
        );

        final result = await repository.loadMonth(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 6),
        );

        expect(result.source, MonthlyAttendanceLoadSource.persistentCache);
        expect(apiCalled, isFalse);
        expect(result.monthlyData['2026-06-01']?['hours'], 8.0);
        expect(
          result.monthlyData['2026-06-01']?[SmartDayTypeHelper
              .dataSourceStatusKey],
          isNull,
        );
      },
    );

    test(
      'force refresh merges API data, saved marks, and persists cache',
      () async {
        final storage = StorageService();
        await storage.saveHolidayPlan(2026, {
          '2026-06-01': AppConstants.typeWorkday,
        });
        await storage.saveSingleCalendarMark('team-1', '2026-06-02', {
          'type': AppConstants.typeBusinessTrip,
          'isManual': true,
        });

        final repository = MonthlyAttendanceRepository(
          storage: storage,
          loadMonthlyAttendance: (_, _) async => {
            'personName': '测试用户',
            'dailyRecords': [
              {
                'date': '2026-06-01',
                'hours': 1.0,
                'checkIn': '09:00',
                'checkOut': null,
                'isRestDay': true,
                SmartDayTypeHelper.dataSourceStatusKey:
                    SmartDayTypeHelper.dataSourceStatusApiConfirmed,
              },
            ],
          },
          loadDailyAttendance: (_, _) async => null,
        );

        final result = await repository.loadMonth(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 6),
          forceRefresh: true,
        );

        expect(result.source, MonthlyAttendanceLoadSource.api);
        expect(result.personName, '测试用户');
        expect(result.holidayPlan['2026-06-01'], AppConstants.typeRestDay);
        expect(
          result.monthlyData['2026-06-01']?['type'],
          AppConstants.typeOvertime,
        );
        expect(
          result.monthlyData['2026-06-02']?['type'],
          AppConstants.typeBusinessTrip,
        );

        final cached = await storage.loadMonthlyData('team-1', '2026-06');
        expect(cached?['2026-06-02']?['hours'], AppConstants.businessTripHours);

        final holidayPlan = await storage.getHolidayPlan(2026);
        expect(holidayPlan['2026-06-01'], AppConstants.typeRestDay);
        expect(await storage.loadUserName(), '测试用户');
      },
    );

    test('saves and restores day settings through the repository', () async {
      final storage = StorageService();
      final repository = MonthlyAttendanceRepository(
        storage: storage,
        loadMonthlyAttendance: (_, _) async => {},
        loadDailyAttendance: (_, _) async => null,
      );
      final currentData = {
        '2026-06-08': {
          'hours': 8.0,
          'apiHours': 8.0,
          'type': AppConstants.typeWorkday,
          'isManual': false,
        },
      };

      final saved = await repository.saveDaySettings(
        teamNo: 'team-1',
        selectedMonth: DateTime(2026, 6),
        currentData: currentData,
        dateStr: '2026-06-08',
        type: AppConstants.typeCustom,
        isOvertime: false,
        isCustomHours: true,
        customCheckIn: '10:00',
        customCheckOut: '19:30',
      );

      expect(saved.monthlyData['2026-06-08']?['type'], AppConstants.typeCustom);
      expect(saved.monthlyData['2026-06-08']?['hours'], 8.5);
      var marks = await storage.loadCalendarMarks('team-1');
      expect(marks['2026-06-08']?['isManual'], isTrue);

      final restored = await repository.restoreDefaultType(
        teamNo: 'team-1',
        selectedMonth: DateTime(2026, 6),
        currentData: saved.monthlyData,
        holidayPlan: {'2026-06-08': AppConstants.typeWorkday},
        dateStr: '2026-06-08',
      );

      expect(
        restored.monthlyData['2026-06-08']?['type'],
        AppConstants.typeWorkday,
      );
      expect(restored.monthlyData['2026-06-08']?['hours'], 8.0);
      marks = await storage.loadCalendarMarks('team-1');
      expect(marks.containsKey('2026-06-08'), isFalse);
    });

    test(
      'smart update restores stale automatic leave cache when API has work hours',
      () async {
        final storage = StorageService();
        final repository = MonthlyAttendanceRepository(
          storage: storage,
          loadMonthlyAttendance: (_, _) async => {},
          loadDailyAttendance: (_, _) async => {
            'dailyDetail': {
              'shiftId': 1,
              'shiftName': '工作日',
              'shiftDetails': [
                {
                  'clockInTime': '09:00',
                  'clockOffTime': '18:30',
                  'clockInStatusType': 0,
                  'clockOffStatusType': 0,
                },
              ],
            },
          },
        );

        final result = await repository.smartQuickUpdate(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 6),
          currentData: {
            '2026-06-10': {
              'type': AppConstants.typeLeave,
              'hours': 0.0,
              'apiHours': 0.0,
              'checkIn': null,
              'checkOut': null,
              'isManual': false,
              SmartDayTypeHelper.dataSourceStatusKey:
                  SmartDayTypeHelper.dataSourceStatusApiConfirmed,
            },
          },
          now: DateTime(2026, 6, 10),
        );

        expect(
          result.monthlyData['2026-06-10']?['type'],
          AppConstants.typeWorkday,
        );
        expect(result.monthlyData['2026-06-10']?['hours'], 8.5);
        expect(result.monthlyData['2026-06-10']?['isManual'], isFalse);
      },
    );

    test('当日刷新收到空响应时保留已确认的打卡记录', () async {
      final repository = MonthlyAttendanceRepository(
        storage: StorageService(),
        loadMonthlyAttendance: (_, _) async => {},
        loadDailyAttendance: (_, _) async => {},
      );
      final existing = {
        '2026-06-08': {'hours': 8.5, 'checkIn': '09:00', 'isLate': true},
      };
      final result = await repository.refreshDate(
        teamNo: 'team-1',
        personNo: 'person-1',
        selectedMonth: DateTime(2026, 6),
        targetDate: DateTime(2026, 6, 8),
        currentData: existing,
      );
      expect(result.updatedCount, 0);
      expect(result.monthlyData, existing);
    });

    test(
      'refreshes a selected day so monthly cache follows daily page updates',
      () async {
        final storage = StorageService();
        final repository = MonthlyAttendanceRepository(
          storage: storage,
          loadMonthlyAttendance: (_, _) async => {},
          loadDailyAttendance: (date, _) async {
            expect(date, '2026-06-08');
            return {
              'dailyDetail': {
                'shiftId': 1,
                'shiftName': '工作日',
                'shiftDetails': [
                  {
                    'clockInTime': '09:00',
                    'clockOffTime': '18:30',
                    'clockInStatusType': 0,
                    'clockOffStatusType': 0,
                  },
                ],
              },
            };
          },
        );

        final result = await repository.refreshDate(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 6),
          targetDate: DateTime(2026, 6, 8),
          currentData: {
            '2026-06-08': {
              'type': AppConstants.typeWorkday,
              'hours': 0.0,
              'apiHours': 0.0,
              'checkIn': null,
              'checkOut': null,
              'isManual': false,
            },
          },
        );

        expect(result.updatedCount, 1);
        expect(result.monthlyData['2026-06-08']?['hours'], 8.5);
        expect(result.monthlyData['2026-06-08']?['apiHours'], 8.5);
        expect(result.monthlyData['2026-06-08']?['checkIn'], '09:00');
        expect(result.monthlyData['2026-06-08']?['checkOut'], '18:30');

        final cached = await storage.loadMonthlyData('team-1', '2026-06');
        expect(cached?['2026-06-08']?['hours'], 8.5);
        expect(
          await storage.loadMonthlyHoursCalculationVersion('team-1', '2026-06'),
          isNull,
        );
      },
    );

    test(
      'safe smart update reports background errors without throwing',
      () async {
        final storage = StorageService();
        final repository = MonthlyAttendanceRepository(
          storage: storage,
          loadMonthlyAttendance: (_, _) async => {},
          loadDailyAttendance: (_, _) async => throw StateError('network down'),
        );

        final result = await repository.smartQuickUpdateSafely(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 6),
          currentData: {
            '2026-06-10': {
              'hours': 0.0,
              'type': AppConstants.typeWorkday,
              'isManual': false,
            },
          },
          now: DateTime(2026, 6, 10),
        );

        expect(result.updateResult, isNull);
        expect(result.error, isA<StateError>());
        expect(result.stackTrace, isNotNull);
      },
    );

    test(
      '周一智能更新不会因周中预拉的未来空缓存或周日盘中快照而漏查周六休息日加班',
      () async {
        final storage = StorageService();
        final requestedDates = <String>[];

        final repository = MonthlyAttendanceRepository(
          storage: storage,
          loadMonthlyAttendance: (_, _) async => {
            'personName': '测试用户',
            'dailyRecords': [
              for (var day = 1; day <= 31; day++)
                {
                  'date': '2026-12-${day.toString().padLeft(2, '0')}',
                  'hours': day <= 18 && DateTime(2026, 12, day).weekday <= 5
                      ? 8.0
                      : 0.0,
                  'checkIn': day <= 18 && DateTime(2026, 12, day).weekday <= 5
                      ? '09:00'
                      : null,
                  'checkOut': day <= 18 && DateTime(2026, 12, day).weekday <= 5
                      ? '18:00'
                      : null,
                  'isRestDay': DateTime(2026, 12, day).weekday > 5,
                  // 周五(12-18)全量拉月时，12-19(周六)、12-20(周日)尚在未来，保持 unknown
                  'dataSourceStatus': day <= 18 ? 'apiConfirmed' : 'unknown',
                  if (day == 18) 'intradayOnly': true,
                },
            ],
          },
          loadDailyAttendance: (date, _) async {
            requestedDates.add(date);
            if (date == '2026-12-19') {
              // 非排班周六休息日：shiftDetails 含 1 条空占位，真实打卡在 restClockTime
              return {
                'dailyDetail': {
                  'shiftId': -1,
                  'shiftName': '休息',
                  'shiftDetails': [
                    {'order': 1},
                  ],
                  'restClockTime': [
                    {'clockTime': '09:00'},
                    {'clockTime': '18:30'},
                  ],
                },
              };
            }
            if (date == '2026-12-18' || date == '2026-12-17') {
              return {
                'dailyDetail': {
                  'shiftId': 1,
                  'shiftName': '工作日',
                  'shiftDetails': [
                    {'clockInTime': '09:00', 'clockOffTime': '18:00'},
                  ],
                },
              };
            }
            return {
              'dailyDetail': {
                'shiftId': -1,
                'shiftName': '休息',
                'shiftDetails': [
                  {'order': 1},
                ],
              },
            };
          },
        );

        // 1. 模拟周五首次加载整月（未来日期 12-19、12-20 不会被锁成 apiConfirmed）
        final fridayLoad = await repository.loadMonth(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 12),
          forceRefresh: true,
        );
        var current = fridayLoad.monthlyData;

        // 2. 即使周日(12-20)在后台切页同步过一次当日空快照（intradayOnly=true），也不能在周一阻断回查周六
        current['2026-12-20']!['dataSourceStatus'] = 'apiConfirmed';
        current['2026-12-20']!['intradayOnly'] = true;

        // 3. 周一(12-21)启动触发智能更新：必须穿透周日，查到周六(12-19)并正确识别为 8.5h 加班日，再在已终态的 12-17 停止
        final mondayUpdate = await repository.smartQuickUpdate(
          teamNo: 'team-1',
          personNo: 'person-1',
          selectedMonth: DateTime(2026, 12),
          currentData: current,
          now: DateTime(2026, 12, 21, 9, 15),
        );

        expect(
          requestedDates,
          ['2026-12-21', '2026-12-20', '2026-12-19', '2026-12-18', '2026-12-17'],
        );
        final sat = mondayUpdate.monthlyData['2026-12-19']!;
        expect(sat['hours'], 8.5);
        expect(sat['checkIn'], '09:00');
        expect(sat['checkOut'], '18:30');
        expect(sat['type'], AppConstants.typeOvertime);
        expect(sat['dataSourceStatus'], 'apiConfirmed');
        expect(sat.containsKey('intradayOnly'), isFalse);
      },
    );
  });
}

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../utils/work_log_auditor_lookup.dart';
import '../utils/work_log_boss_hours.dart';
import '../utils/work_log_constants_scanner.dart';
import '../utils/work_log_csv_parser.dart';
import '../utils/work_log_diagnostics_script.dart';
import '../utils/work_log_edit_script.dart';
import '../utils/work_log_history_lookup.dart';
import '../utils/work_log_project_list_lookup.dart';
import '../utils/work_log_request_capture.dart';
import '../utils/work_log_saved_capture.dart';
import '../utils/work_log_submit_script.dart';
import 'boss_session_runner.dart';
import 'boss_credentials_service.dart';
import 'storage_service.dart';
import 'monthly_report_balance_service.dart';
import '../models/monthly_report_balance.dart';
import '../utils/perf_frame_probe.dart';

typedef BossWriteIdentity = ({String scope, int authRevision, String userId});

/// 提交配置的解析结果
class BossConstantsResolution {
  const BossConstantsResolution({
    this.constants,
    this.needsProjectPick = false,
    this.projects = const [],
    this.auditors = const [],
    this.reason,
  });

  /// 取到的提交配置，null 表示没拿到。
  ///
  /// [needsProjectPick] 为 true 时这只是**预选值**，项目部分甚至可能是空的
  /// （清单扫到了但历史日志学不到时就是这样），必须等用户挑完才算数。
  final Map<String, String>? constants;

  /// 是否需要用户从 [projects] 里挑出正确的项目。
  ///
  /// **确认前不写绑定**，用户放弃时不会留下一个错误的对应关系，下次仍会重问。
  final bool needsProjectPick;

  /// 从 BOSS 爬到的全量项目清单，供选择框列出；扫不到时为空。
  final List<BossProject> projects;

  /// 扫到的审核人候选，供选择框列出；扫不到时为空。
  final List<BossAuditor> auditors;

  /// 没能给出可提交配置时的原因，一句话，直接显示给用户。
  final String? reason;

  bool get hasConstants => constants != null;

  /// 还缺审核人，得让用户从 [auditors] 里挑一个。
  ///
  /// **和项目是两件独立的事**。早先审核人是「能不能选项目」的前置条件，
  /// 于是审核人扫不到时直接返回原因、连清单都不端出来——清单明明已经爬到手，
  /// 用户却永远走不到选择框。缺哪环补哪环，不该因为一环缺失就把整条路封死。
  bool get needsAuditorPick => (constants?['auditor'] ?? '').isEmpty;
}

enum WorkLogSubmitStatus {
  /// 已确认新日志写入成功。
  submitted,

  /// 该日已有日志，主动跳过本次写入。
  alreadySubmitted,

  /// 网络或响应不可靠，为避免重复而暂缓提交。
  deferred,

  /// 已确认没有写入的业务错误。
  failed,
}

/// 提交结果
class WorkLogSubmitResult {
  const WorkLogSubmitResult({
    required this.status,
    this.objectId,
    this.message,
    this.existingHours,
  });

  final WorkLogSubmitStatus status;
  final String? objectId;
  final String? message;
  final double? existingHours;

  bool get ok => status == WorkLogSubmitStatus.submitted;
}

/// BOSS 工作日志提交的业务编排
///
/// 从网页页面里抽出来，是为了让「后台无头会话」和「可见网页页」共用同一套流程。
/// 两处各写一遍的话，改一处漏一处——本项目已经在 `findPara` 上吃过这个亏
/// （见 docs/踩坑记录.md 2.7、3.11）。
///
/// 本类只做业务，不碰 UI：确认对话框、提示、剪贴板都由调用方负责。
class WorkLogSubmitService {
  WorkLogSubmitService(
    this._controller, {
    StorageService? storage,
    MonthlyReportBalanceService? monthlyBalanceService,
  }) : _storage = storage ?? StorageService(),
       _monthlyBalanceService =
           monthlyBalanceService ??
           MonthlyReportBalanceService(storage: storage);

  final InAppWebViewController _controller;
  final StorageService _storage;
  final MonthlyReportBalanceService _monthlyBalanceService;

  static const String _store = WorkLogRequestCapture.storeName;

  /// 记录「这份配置是为 CSV 里的哪个项目名学的」，作为缓存匹配键。
  static const String bindingKey = 'csvProjectName';

  /// 标记这份配置是用户在「提交配置」里**手工填**的。
  ///
  /// 必须把手工配置和「自动学到但没带项目名」区分开。两者存下来长得一模一样
  /// （都只有三个 ID、没有 `projectName`），但含义相反：手工填的是用户自己
  /// 负责、有意为之；自动学到却没名字的那份**恰恰是最可疑的一种**——
  /// `learnConstants` 的第 2、3 条来源（保存报文 / 正则扫描）只吐三个 ID，
  /// 名字一律为空，而它们扫到的可能根本是别的项目。
  ///
  /// 早先两者共用同一条「没名字就放行」的分支，后果是：这类配置对**任何**
  /// CSV 项目名都判为可用，于是永远命中缓存、永不重学、永不弹选择框，
  /// 确认框里也因为没有 BOSS 名而不做任何提示——项目对不上却一路畅通。
  static const String manualKey = 'manual';

  /// 这份配置是否可信到能不经确认就直接拿去提交。
  ///
  /// 要求项目 ID **和** BOSS 项目名都在。名字不是装饰——它是用户在确认框里
  /// **唯一**能核对「这个 PROJECTID 到底是哪个项目」的依据。没有名字的配置，
  /// 界面只能显示 CSV 的写法，看起来一切正常，实际可能指向任何项目。
  ///
  /// **绑定表也要过这一关**。曾经这里只查 `projectId` 是否非空，而上一版的
  /// BUG 恰恰会把一份无名配置正式写成绑定（`_rememberedConstants` 里那句
  /// 「旧配置就地补上绑定」）。于是错误配置被盖上「已确认」的章，绑定表又是
  /// 先查的，整个爬清单 + 用户选的流程被彻底短路——用户看到的是一个没有任何
  /// 出路的确认框。**存疑的东西不该因为被存过一次就变得可信。**
  ///
  /// 手工填的除外：用户自己填的没有项目名可比，那是他的决定。
  static bool trustworthy(Map<String, String> constants) {
    if (constants['projectId']?.isNotEmpty != true) return false;
    if (constants[manualKey] == 'true') return true;
    return constants['projectName']?.isNotEmpty == true;
  }

  /// 已保存的配置是否可用于 CSV 里的 [csvProjectName] 这个项目。
  ///
  /// 用户的项目和审核人会换，一次学会就永久沿用是错的：换项目后继续用
  /// 旧的 PROJECTID，会把新项目的日志记到旧项目名下，而且不会报错。
  ///
  /// **比的是绑定键，不是 BOSS 那边的项目名。** 两边写法本就可能不同
  /// （BOSS 多个「(2)」之类），拿 BOSS 名去比 CSV 名会永远不等，于是
  /// 每次提交都重学；更要命的是 `learnConstants` 的项目偏好匹配用的是
  /// 同一个比较，失效后会静默取历史日志的第一行——用户做过多个项目时
  /// 直接学到别的项目的 ID，且全程无提示。
  static bool constantsUsableFor(
    Map<String, String> saved,
    String csvProjectName,
  ) {
    if (saved['projectId']?.isNotEmpty != true) return false;

    // 手工填的配置没有项目名可比，拦下来只会让用户没法用自己填的东西。
    // 这是他自己的决定，也只有他能判断对不对。
    if (saved[manualKey] == 'true') return true;

    final boundTo = saved[bindingKey];
    if (boundTo == null) {
      // 旧版本存的配置没有绑定键。名字一致的可以就地认作已绑定；
      // 不一致的恰恰可能是当初静默 fallback 学来的，不能无声沿用，
      // 交给调用方重新解析一次并让用户确认。
      final bossName = saved['projectName'] ?? '';

      // **没有 BOSS 项目名 = 无从核对，一律视为未绑定。**
      // 这里以前是无条件放行，结果自动学到的无名配置对任何 CSV 项目名都算数，
      // 于是永远命中缓存、永不重学，项目对不上也一路畅通直到提交成功。
      if (bossName.isEmpty) return false;

      if (csvProjectName.isEmpty) return true;
      return bossName == csvProjectName;
    }

    if (boundTo.isEmpty || csvProjectName.isEmpty) return true;
    return boundTo == csvProjectName;
  }

  /// CSV 里的 [csvProjectName] 是否已经有可用配置。
  ///
  /// 按项目名记住的绑定和那份「最近一次使用的配置」都要看。只看后者的话，
  /// 已经绑好的项目会被后台学习当成「还没配置」，一边反复去学，一边弹
  /// 「已自动获取配置」——用户明明什么都没做。
  static Future<bool> hasUsableConstantsFor(
    String csvProjectName, {
    StorageService? storage,
  }) async {
    final store = storage ?? StorageService();
    final bound = await store.loadBossBinding(csvProjectName);
    if (bound?['projectId']?.isNotEmpty == true) return true;
    return constantsUsableFor(await store.loadBossConstants(), csvProjectName);
  }

  /// 读取已完整落盘的本地提交配置（项目和审核人均齐全），命中时可跳过确认前无头 WebView。
  static Future<Map<String, String>?> loadCompleteLocalConstants(
    String csvProjectName, {
    StorageService? storage,
  }) async {
    final store = storage ?? StorageService();
    Map<String, String>? candidate;
    final bound = await store.loadBossBinding(csvProjectName);
    if (bound != null && trustworthy(bound)) {
      candidate = bound;
    } else {
      final saved = await store.loadBossConstants();
      if (constantsUsableFor(saved, csvProjectName) && trustworthy(saved)) {
        candidate = saved;
      }
    }
    if (candidate == null) return null;
    if ((candidate['projectId'] ?? '').isEmpty ||
        (candidate['auditor'] ?? '').isEmpty) {
      return null;
    }
    if (candidate[manualKey] == 'true') return candidate;
    if ((candidate['projectName'] ?? '').isEmpty ||
        (candidate['auditorName'] ?? '').isEmpty) {
      return null;
    }
    return candidate;
  }

  /// 取提交所需的业务标识。
  ///
  /// 顺序刻意是「**先爬全量项目清单，再谈其他**」：
  ///
  /// 项目清单登录后就能扫到（首页自动发 `GetMyJoinProjectGrid`，踩坑记录 3.21），
  /// 不要求用户在 BOSS 里做过任何事，是整条链上最稳的一环。而
  /// [learnConstants] 靠的是历史日志，用户没在 BOSS 填过这个项目就学不到。
  /// 早先把清单挂在「学到之后」才用，等于让最稳的一环去等最脆的一环：
  /// 项目名对不上又恰好没有历史日志时，明明扫得到、用户也认得出的那个项目
  /// 根本没机会拿出来给他选，直接就报「未取到项目信息」了。
  ///
  /// 现在清单是主路径，[learnConstants] 降为「提供审核人 + 提供一个预选项」。
  ///
  /// 名字**完全相同**时自动选中，不打扰用户；对不上才把
  /// [BossConstantsResolution.needsProjectPick] 置位，交给调用方弹选择框。
  /// 排序上「像」不算数——是不是同一个项目只有用户知道。
  Future<BossConstantsResolution> resolveConstants(
    String csvProjectName,
  ) async {
    final remembered = await _rememberedConstants(csvProjectName);
    if (remembered != null) {
      // 已经绑好了，不该为了「万一用户要改选」去等清单——扫一次就走，
      // 扫到就在确认框里给「改选」入口，扫不到这次就没有，不影响提交
      final projects = await listProjects(retries: 0);
      var constants = fillProjectName(remembered, projects);
      var auditors = const <BossAuditor>[];
      final auditorId = constants['auditor'] ?? '';
      // 项目绑定可能在选择审核人之前保存；不能把命中项目缓存当作人员已齐全。
      if (auditorId.isEmpty || (constants['auditorName'] ?? '').isEmpty) {
        auditors = await lookupAuditors(
          projectId: constants['projectId'] ?? '',
        );
        BossAuditor? selected;
        if (auditorId.isEmpty) {
          selected = preferredAuditor(auditors);
        } else {
          // 已选过的人只补姓名，不因抓到其他默认人而替换用户选择。
          for (final candidate in auditors) {
            if (candidate.id == auditorId) {
              selected = candidate;
              break;
            }
          }
        }
        if (selected != null) {
          constants = await _bind(
            constantsForAuditor(constants, selected),
            csvProjectName,
          );
        }
      }
      return BossConstantsResolution(
        constants: constants,
        projects: projects,
        auditors: auditors,
      );
    }

    // —— 主路径：爬全量项目清单 ——
    final projects = await listProjects();

    // 历史日志仍然试一次：它同时给出审核人，也给出一个「上次用的项目」当预选
    final learned = await learnConstants(csvProjectName);

    final exact = csvProjectName.isEmpty
        ? null
        : _findExact(projects, csvProjectName);
    final learnedMatches =
        learned != null &&
        csvProjectName.isNotEmpty &&
        (learned['projectName'] ?? '') == csvProjectName;

    // 网页按当前项目查询审核人；CSV 尚未确定对应项目时先取默认候选。
    //
    // **拿不到也照样往下走。** 早先这里是一道闸：审核人为空就直接返回原因，
    // 于是清单明明爬到手了，用户却永远走不到项目选择框。项目和审核人是两件
    // 独立的事，缺哪环补哪环。审核人最后由调用方让用户从候选里挑。
    final auditors = await lookupAuditors(
      projectId:
          exact?.id ?? (learnedMatches ? learned['projectId'] ?? '' : ''),
    );
    // 当前个人设置优先于旧日志；只有没有默认设置才沿用历史记录。
    final defaultAuditors = auditors
        .where((a) => a.source == BossAuditorSource.setting)
        .toList();
    final hasCurrentAuditors = auditors.any(
      (a) => a.source == BossAuditorSource.service,
    );
    final auditor = hasCurrentAuditors || defaultAuditors.isNotEmpty
        ? preferredAuditor(auditors)
        : learnedMatches
        ? _auditorFrom(learned)
        : null;
    final learnedWithAuditor = learned == null
        ? null
        : {
            ...learned,
            'auditor': auditor?.id ?? '',
            'auditorName': auditor?.name ?? '',
          };

    // 清单里有与 CSV 一字不差的项目 → 就是它，不必打扰用户。
    // 只认「一字不差」：差一个「(2)」就可能是另一个项目，替用户判等于
    // 把「静默绑错项目」换身衣服重来一遍，而且更难被发现。
    if (exact != null) {
      final composed = _composeConstants(auditor: auditor, project: exact);
      return BossConstantsResolution(
        // 审核人还没定下来时先别落绑定，免得把一份残缺配置记成「已确认」
        constants: auditor == null
            ? composed
            : await _bind(composed, csvProjectName),
        projects: projects,
        auditors: auditors,
      );
    }

    // 清单没扫到，但历史日志学到的就是同名项目 → 同样不必打扰
    if (learnedMatches) {
      return BossConstantsResolution(
        constants: auditor == null
            ? learnedWithAuditor
            : await _bind(learnedWithAuditor!, csvProjectName),
        projects: projects,
        auditors: auditors,
      );
    }

    if (projects.isEmpty && learned == null) {
      return BossConstantsResolution(
        auditors: auditors,
        reason: '没扫到任何项目。请确认 BOSS 已登录，再重试',
      );
    }

    // 对不上：把全量清单端出来让用户自己选。
    // learned 为 null 时预选配置里没有项目，选择框必须强制选一个才放行。
    return BossConstantsResolution(
      constants: learnedWithAuditor ?? _composeConstants(auditor: auditor),
      needsProjectPick: true,
      projects: projects,
      auditors: auditors,
    );
  }

  /// 候选里那个可以直接用、不必问用户的审核人。
  ///
  /// 当前业务接口优先；同一来源有多人时交给用户选择，不能用旧设置盖掉。
  static BossAuditor? preferredAuditor(List<BossAuditor> auditors) {
    final current = auditors
        .where((a) => a.source == BossAuditorSource.service)
        .toList();
    if (current.isNotEmpty) return current.length == 1 ? current.single : null;
    final defaults = auditors
        .where((a) => a.source == BossAuditorSource.setting)
        .toList();
    if (defaults.length == 1) return defaults.single;
    // 历史候选可能来自别的项目；即使只剩一个，也不能自动认作当前审核人。
    return null;
  }

  /// 用户选定审核人之后，据此重建配置。
  static Map<String, String> constantsForAuditor(
    Map<String, String> constants,
    BossAuditor auditor,
  ) => {...constants, 'auditor': auditor.id, 'auditorName': auditor.name};

  /// 之前为这个 CSV 项目名记住过的配置。
  ///
  /// 先查按项目名分开存的绑定，再退回那份「最近一次使用的配置」——后者只存得下
  /// 一个项目，是老版本留下的形状，只在用户还没为当前项目确认过时才轮得到它。
  Future<Map<String, String>?> _rememberedConstants(
    String csvProjectName,
  ) async {
    final bound = await _storage.loadBossBinding(csvProjectName);
    if (bound != null && trustworthy(bound)) return bound;

    final saved = await _storage.loadBossConstants();
    if (!constantsUsableFor(saved, csvProjectName)) return null;
    // 不可信的一律回到爬清单 + 用户选，绝不因为「存过一次」就放行
    if (!trustworthy(saved)) return null;

    // 旧配置就地补上绑定，免得每次都走兼容分支。
    // **只给可信的配置补**——上一版就是在这里把一份无名配置写成了正式绑定，
    // 从此盖着「已确认」的章短路掉整个选择流程。
    if (saved[bindingKey] == null && csvProjectName.isNotEmpty) {
      return _bind(saved, csvProjectName);
    }
    return saved;
  }

  /// 把审核人与项目拼成一份提交配置。
  ///
  /// [project] 为空时项目三项留空，表示「等用户挑」——留空是刻意的，
  /// 随手填个占位值会在忘记覆盖时变成一次静默的错误提交。
  static Map<String, String> _composeConstants({
    BossAuditor? auditor,
    BossProject? project,
  }) => {
    'projectId': project?.id ?? '',
    'projectCode': project?.code ?? '',
    'projectName': project?.name ?? '',
    'auditor': auditor?.id ?? '',
    'auditorName': auditor?.name ?? '',
  };

  /// 从历史日志学到的配置里取审核人，取不到返回 null。
  static BossAuditor? _auditorFrom(Map<String, String>? learned) {
    final id = learned?['auditor'] ?? '';
    if (!id.startsWith(';USERINFO_')) return null;
    return BossAuditor(id: id, name: learned?['auditorName'] ?? '');
  }

  /// 配置里缺 BOSS 项目名时，按 `projectId` 从清单里反查补上。
  ///
  /// 「有 ID 没名字」的配置是历史遗留：`learnConstants` 的保存报文 / 正则扫描
  /// 两条来源只吐三个 ID。名字缺失的直接后果是**用户没法在确认框里核对**——
  /// 界面只能显示 CSV 的写法，看起来一切正常，实际可能指向别的项目。
  /// 现在既然爬得到全量清单，就地把名字补回去，这类配置自己就治好了。
  ///
  /// 查不到就保持原样：补不上时确认框会挂出「未能确认 BOSS 那边的项目名」，
  /// 那也比编一个名字强。
  static Map<String, String> fillProjectName(
    Map<String, String> constants,
    List<BossProject> projects,
  ) {
    if (constants['projectName']?.isNotEmpty == true) return constants;

    final id = constants['projectId'] ?? '';
    if (id.isEmpty) return constants;

    for (final project in projects) {
      if (project.id != id) continue;
      return {
        ...constants,
        'projectName': project.name,
        // 编码同样可能是空的，顺手补齐；但绝不覆盖已有的值
        if (constants['projectCode']?.isNotEmpty != true &&
            project.code.isNotEmpty)
          'projectCode': project.code,
      };
    }
    return constants;
  }

  /// 清单里名字与 [csvProjectName] 一字不差的项目，没有则返回 null。
  static BossProject? _findExact(
    List<BossProject> projects,
    String csvProjectName,
  ) {
    for (final project in projects) {
      if (project.name == csvProjectName) return project;
    }
    return null;
  }

  /// 报文里该填的项目名。
  ///
  /// 一律优先用 BOSS 的写法，让 `PROJECTNAME` 与 `PROJECTID` 同源；
  /// 只有手工配置（没有 BOSS 名）时才退回 CSV 的写法。
  static String payloadProjectName(
    Map<String, String> constants,
    String csvProjectName,
  ) => constants['projectName']?.isNotEmpty == true
      ? constants['projectName']!
      : csvProjectName;

  /// 用户在确认框里改选了别的项目时，据此重建配置。
  ///
  /// **`projectCode` 用新项目的 `EUID`**：实际抓包比对确认，日志的
  /// `PROJECTID` 就是项目的 `EID`、`PROJECTCODE` 就是项目的 `EUID`
  /// （比亚迪那条日志的两个值与项目对象的 EID/EUID 逐字相同）。
  /// 项目网格里两者同行可取，所以改选后能给出正确的编码。
  /// 只有扫不到 `EUID` 时才清空——旧项目的编码带过去是个确定错误的值，
  /// 留空还能由服务端兜底（手工配置一直是这么用的）。
  ///
  /// 项目改变时清除旧审核人，避免选择框先保存绑定后又取消查询而留下错配。
  static Map<String, String> constantsForProject(
    Map<String, String> constants,
    BossProject project,
  ) => {
    ...constants,
    'projectId': project.id,
    'projectName': project.name,
    'projectCode': project.code,
    if (constants['projectId'] != project.id) ...{
      'auditor': '',
      'auditorName': '',
    },
  };

  /// 记住「这份配置对应 CSV 里的哪个项目」，之后同名项目不再询问也不再重学。
  ///
  /// 做成静态方法是因为它只写存储、不碰网页：用户在确认框上点「是同一个」时，
  /// 后台无头会话早已销毁，此时拿不到也不需要 `InAppWebViewController`。
  /// **两处都写**：`saveBossConstants` 只存得下一份，是「最近一次使用的配置」，
  /// 供设置页显示和后台学习判断；`saveBossBinding` 按 CSV 项目名分开存，
  /// 才是真正的记忆。只写前者的话，用户在两个项目之间来回切会互相覆盖，
  /// 界面上承诺的「之后不再询问」就成了空话——而多项目正是这套机制的受众。
  static Future<Map<String, String>> bindConstants(
    Map<String, String> constants,
    String csvProjectName, {
    StorageService? storage,
  }) async {
    final bound = {...constants, bindingKey: csvProjectName};
    final store = storage ?? StorageService();
    await store.saveBossConstants(bound);
    await store.saveBossBinding(csvProjectName, bound);
    return bound;
  }

  Future<Map<String, String>> _bind(
    Map<String, String> constants,
    String csvProjectName,
  ) => bindConstants(constants, csvProjectName, storage: _storage);

  /// 扫一次网页会话，尝试学到提交配置；成功则落盘并返回。
  ///
  /// 三种来源按可靠度依次尝试：
  /// 1. 历史日志网格——按行解 JSON，三个值同源，还能拿到审核人姓名
  /// 2. 保存报文——语义精确，但要求用户先在网页上填过一条
  /// 3. 正则扫描其余响应——兜底
  Future<Map<String, String>?> learnConstants(String projectName) async {
    final fromHistory = _parseConstants(
      await runScript(
        WorkLogHistoryLookup.build(
          captureStoreName: _store,
          preferredProjectName: projectName,
        ),
      ),
    );
    if (fromHistory != null) {
      await _storage.saveBossConstants(fromHistory);
      return fromHistory;
    }

    final fromSave = _parseConstants(
      await runScript(
        WorkLogSubmitScript.buildExtractConstantsScript(
          captureStoreName: _store,
        ),
      ),
    );
    if (fromSave != null) {
      await _storage.saveBossConstants(fromSave);
      return fromSave;
    }

    final scanned = _parseConstants(
      await runScript(
        WorkLogConstantsScanner.build(
          captureStoreName: _store,
          preferredProjectName: projectName,
        ),
      ),
    );
    if (scanned != null) {
      await _storage.saveBossConstants(scanned);
      return scanned;
    }

    return null;
  }

  /// 扫出抓包里能认出的所有 BOSS 项目。
  ///
  /// **必须重试**：会话就绪的判定只要求抓到任意一条带 `para` 的请求
  /// （见 `BossSessionRunner._awaitSession`），而首页的「我的项目」网格
  /// 往往稍晚才返回。第一次扫空就断定「没有项目」是错的。
  ///
  /// 扫不到时返回空列表，调用方应退回到不依赖项目清单的老路径。
  Future<List<BossProject>> listProjects({
    int retries = 6,
    Duration interval = const Duration(milliseconds: 500),
  }) async {
    for (var attempt = 0; ; attempt++) {
      final projects = WorkLogProjectListLookup.parse(
        await runScript(
          WorkLogProjectListLookup.build(captureStoreName: _store),
        ),
      );
      if (projects.isNotEmpty || attempt >= retries) return projects;
      await Future.delayed(interval);
    }
  }

  /// 扫出所有能认出的审核人候选，扫不到时返回空列表。
  ///
  /// 复用网页 GetWorkLogAuditor 查询，按项目取候选；个人设置和历史抓包作兜底。
  ///
  /// 和 [listProjects] 一样要重试：会话就绪只要求抓到任意一条带 `para` 的请求，
  /// 承载设置项的那个响应可能稍晚才回来，第一次扫空不代表没有。
  Future<List<BossAuditor>> lookupAuditors({
    String projectId = '',
    int retries = 4,
    Duration interval = const Duration(milliseconds: 500),
  }) async {
    for (var attempt = 0; ; attempt++) {
      final auditors = WorkLogAuditorLookup.parse(
        await runScript(
          WorkLogAuditorLookup.build(
            captureStoreName: _store,
            projectId: projectId,
          ),
        ),
      );
      if (auditors.isNotEmpty || attempt >= retries) return auditors;
      await Future.delayed(interval);
    }
  }

  /// 查询该日在 BOSS 已填报的工时，取不到返回 null（未知，不等于 0）。
  Future<double?> queryExistingHours(
    String dateStr, {
    String? expectedUserId,
  }) => PerfFrameProbe.measure('boss.used_hours', () async {
    final raw = await runScript(
      WorkLogBossHours.buildFetchSingleDayScript(
        dateStr: dateStr,
        expectedUserId: expectedUserId,
        captureStoreName: _store,
      ),
    );
    return WorkLogBossHours.parseSingleDay(raw);
  });

  /// 并发查询指定日期列表的 BOSS 已填报工时（至多 3 并发异步 XHR）。
  Future<BossDatesQueryResult> queryExistingHoursBatch(
    List<String> dates, {
    String? expectedUserId,
    bool stopOnFailure = true,
    bool stopOnNonZero = false,
  }) => PerfFrameProbe.measure('boss.batch_used_hours', () async {
    if (!BossSessionRunner.isActionActive(_controller)) {
      return const BossDatesQueryResult(ok: false, reason: 'inactive');
    }
    final raw = await WorkLogBossHours.fetchDates(
      controller: _controller,
      dates: dates,
      expectedUserId: expectedUserId,
      captureStoreName: _store,
      stopOnFailure: stopOnFailure,
      stopOnNonZero: stopOnNonZero,
    );
    if (!BossSessionRunner.isActionActive(_controller)) {
      return const BossDatesQueryResult(ok: false, reason: 'inactive');
    }
    return WorkLogBossHours.parseDatesResult(raw);
  });

  /// 提交前已查到的服务端合计也要通知各页面，迟到查询不能覆盖新保存。
  Future<double?> queryAndCacheExistingHours(
    String dateStr, {
    BossWriteIdentity? identity,
  }) async {
    final revision = StorageService.bossHoursRevision;
    final hours = await queryExistingHours(
      dateStr,
      expectedUserId: identity?.userId,
    );
    if (identity != null && await captureWriteIdentity() != identity) {
      return null;
    }
    if (hours != null && hours.isFinite && hours >= 0) {
      try {
        await _storage.saveBossHoursForDate(
          dateStr,
          hours,
          expectedRevision: revision,
          expectedScope: identity?.scope,
          expectedAuthRevision: identity?.authRevision,
        );
      } catch (_) {
        // 本地缓存失败不改变去重查询结果，不能因此再次提交已有日志。
      }
    }
    return hours;
  }

  /// 增量读取网页保存成功事件，查询动作本身不向 BOSS 写入任何日志。
  Future<List<BossWorkLogReference>> readConfirmedWebSaves(
    BossWriteIdentity identity,
  ) async {
    return WorkLogSavedCapture.parse(
      await runScript(
        WorkLogSavedCapture.build(
          captureStoreName: _store,
          expectedUserId: identity.userId,
        ),
        logResult: false,
      ),
    );
  }

  Future<String?> _expectedUserName(String scope) async {
    final credentials = BossCredentialsService(storage: _storage);
    return await credentials.boundUserName(scope) ??
        (await credentials.loadForCurrentScope())?.userName;
  }

  /// 在展示确认界面之前固定主账号与当前网页账号，后续每次写入重新核对。
  Future<BossWriteIdentity?> captureWriteIdentity() async {
    final revision = await _storage.loadAuthRevision();
    final scope = await _storage.loadBossCredentialScope();
    if (scope == null) return null;
    final expectedUserName = await _expectedUserName(scope);
    if (expectedUserName == null) return null;
    final raw = await runScript(
      WorkLogSubmitScript.buildSessionProbeScript(
        captureStoreName: _store,
        expectedUserName: expectedUserName,
      ),
      logResult: false,
    );
    final decoded = jsonDecode(raw ?? '{}');
    if (decoded is! Map ||
        decoded['ready'] != true ||
        decoded['userId'] is! String ||
        !await _matchesIdentity((scope: scope, authRevision: revision))) {
      return null;
    }
    return (
      scope: scope,
      authRevision: revision,
      userId: decoded['userId'] as String,
    );
  }

  /// 发起提交。
  Future<WorkLogSubmitResult> submit({
    required WorkLogEntry entry,
    required String actWork,
    required Map<String, String> constants,
    MonthlyReportSnapshot? monthlyBalance,
    required BossWriteIdentity identity,
  }) async {
    final expectedIdentity = (
      scope: identity.scope,
      authRevision: identity.authRevision,
    );
    try {
      // 月度建议只在用户采用且整月数据仍一致时使用；不影响原有单日手填流程。
      if (monthlyBalance != null) {
        final suggested = monthlyBalance.plan?.suggestions[entry.date];
        if (suggested == null ||
            suggested <= 0 ||
            actWork != MonthlyReportBalance.formatHundredths(suggested) ||
            !await _monthlyBalanceService.isCurrent(monthlyBalance)) {
          return const WorkLogSubmitResult(
            status: WorkLogSubmitStatus.deferred,
            message: '整月工时已变化，请重新生成建议并确认，本次未提交',
          );
        }
      }
      final workLogData = WorkLogSubmitScript.buildWorkLogData(
        entry: entry,
        actWork: actWork,
        projectId: constants['projectId']!,
        projectCode: constants['projectCode'] ?? '',
        projectName: payloadProjectName(constants, entry.projectName),
        auditor: constants['auditor'] ?? '',
      );

      if (!await _matchesIdentity(expectedIdentity)) {
        return const WorkLogSubmitResult(
          status: WorkLogSubmitStatus.deferred,
          message: '账号已变化，请重新核对后填报',
        );
      }
      final raw = await runScript(
        WorkLogSubmitScript.build(
          workLogData: workLogData,
          dateStr: entry.date,
          expectedUserId: identity.userId,
          captureStoreName: _store,
        ),
      );

      final result = parseSubmitResult(raw);
      if (result.status == WorkLogSubmitStatus.submitted) {
        final objectId = result.objectId;
        if (objectId != null && await _matchesIdentity(expectedIdentity)) {
          try {
            await _storage.bindWorkLogOwner(
              objectId,
              expectedIdentity.scope,
              identity.userId,
            );
            await _storage.saveWorkLogObjectId(entry.date, objectId);
          } catch (_) {
            // 服务端已确认保存；本地编辑索引失败不能改成失败或阻断合计回读。
          }
        }
      }
      if (result.status == WorkLogSubmitStatus.submitted ||
          result.status == WorkLogSubmitStatus.alreadySubmitted) {
        await refreshReportedHoursAfterSave(
          entry.date,
          confirmedHours: result.existingHours,
          identity: identity,
        );
      }
      return result;
    } on ArgumentError catch (e) {
      return WorkLogSubmitResult(
        status: WorkLogSubmitStatus.failed,
        message: '${e.message}',
      );
    } catch (e) {
      return WorkLogSubmitResult(
        status: WorkLogSubmitStatus.deferred,
        message: '提交结果无法确认：$e',
      );
    }
  }

  /// 周报批量提交专用的单日异步写入：不阻塞 WebView，不在循环内落盘或触发广播。
  Future<WorkLogSubmitResult> submitBatchRowAsync({
    required WorkLogEntry entry,
    required String actWork,
    required Map<String, String> constants,
    required BossWriteIdentity identity,
  }) async {
    final expectedIdentity = (
      scope: identity.scope,
      authRevision: identity.authRevision,
    );
    try {
      final workLogData = WorkLogSubmitScript.buildWorkLogData(
        entry: entry,
        actWork: actWork,
        projectId: constants['projectId']!,
        projectCode: constants['projectCode'] ?? '',
        projectName: payloadProjectName(constants, entry.projectName),
        auditor: constants['auditor'] ?? '',
      );
      if (!await _matchesIdentity(expectedIdentity)) {
        return const WorkLogSubmitResult(
          status: WorkLogSubmitStatus.deferred,
          message: '账号已变化，请重新核对后填报',
        );
      }
      final raw = await runAsyncScript(
        WorkLogSubmitScript.buildAsyncSave(
          workLogData: workLogData,
          dateStr: entry.date,
          expectedUserId: identity.userId,
          captureStoreName: _store,
          skipPreflight: true,
        ),
      );
      return parseSubmitResult(raw);
    } on ArgumentError catch (e) {
      return WorkLogSubmitResult(
        status: WorkLogSubmitStatus.failed,
        message: '${e.message}',
      );
    } catch (e) {
      return WorkLogSubmitResult(
        status: WorkLogSubmitStatus.deferred,
        message: '提交结果无法确认：$e',
      );
    }
  }

  /// 保存确认后复用当前网页查询该日总填报工时，前台/后台提交共用此路径。
  /// 更新失败不改变已经确认的提交结果，也不把“没查到”写成0。
  Future<void> refreshReportedHoursAfterSave(
    String date, {
    double? confirmedHours,
    required BossWriteIdentity identity,
  }) async {
    try {
      if (!await _matchesIdentity((
        scope: identity.scope,
        authRevision: identity.authRevision,
      ))) {
        return;
      }
      await _storage.markBossHoursDateChanged(
        date,
        expectedScope: identity.scope,
        expectedAuthRevision: identity.authRevision,
      );
      if (confirmedHours != null &&
          confirmedHours.isFinite &&
          confirmedHours > 0) {
        await _storage.saveBossHoursForDate(
          date,
          confirmedHours,
          expectedScope: identity.scope,
          expectedAuthRevision: identity.authRevision,
        );
      }
      final revision = StorageService.bossHoursRevision;
      final hours = await queryExistingHours(
        date,
        expectedUserId: identity.userId,
      );
      // 刚保存成功却读到0属于尚未确认，保留已有记录等待后续单日刷新。
      if (hours == null || !hours.isFinite || hours <= 0) return;
      await _storage.saveBossHoursForDate(
        date,
        hours,
        expectedRevision: revision,
        expectedScope: identity.scope,
        expectedAuthRevision: identity.authRevision,
      );
    } catch (_) {
      // 页面稍后仍可刷新；不要把查询失败包装成提交失败而诱导重复提交。
    }
  }

  Future<bool> _matchesIdentity(
    ({String scope, int authRevision})? expected,
  ) async =>
      expected == null ||
      (await _storage.loadBossCredentialScope() == expected.scope &&
          await _storage.loadAuthRevision() == expected.authRevision);

  /// 把网页脚本的返回值归一成调用方可直接处理的状态。
  static WorkLogSubmitResult parseSubmitResult(String? raw) {
    try {
      final decoded = jsonDecode(raw ?? '{}');
      if (decoded is! Map) {
        return const WorkLogSubmitResult(
          status: WorkLogSubmitStatus.deferred,
          message: '提交结果无法确认，请稍后重试',
        );
      }

      final hoursValue = decoded['existingHours'];
      final existingHours = hoursValue is num
          ? hoursValue.toDouble()
          : double.tryParse('${hoursValue ?? ''}');
      if (decoded['ok'] == true) {
        final objectId = decoded['objectId']?.toString();
        return WorkLogSubmitResult(
          status: WorkLogSubmitStatus.submitted,
          objectId: objectId?.isEmpty == true ? null : objectId,
          message: decoded['message']?.toString(),
          existingHours: existingHours,
        );
      }
      if (decoded['alreadySubmitted'] == true) {
        return WorkLogSubmitResult(
          status: WorkLogSubmitStatus.alreadySubmitted,
          message: decoded['message']?.toString(),
          existingHours: existingHours,
        );
      }
      if (decoded['deferred'] == true) {
        return WorkLogSubmitResult(
          status: WorkLogSubmitStatus.deferred,
          message: decoded['message']?.toString(),
        );
      }
      if (decoded['failed'] == true) {
        return WorkLogSubmitResult(
          status: WorkLogSubmitStatus.failed,
          message: '${decoded['message'] ?? decoded['reason'] ?? '未知错误'}',
        );
      }
      return WorkLogSubmitResult(
        status: WorkLogSubmitStatus.deferred,
        message: '${decoded['message'] ?? '提交结果无法确认，请稍后重试'}',
      );
    } catch (_) {
      return const WorkLogSubmitResult(
        status: WorkLogSubmitStatus.deferred,
        message: '提交结果无法确认，请稍后重试',
      );
    }
  }

  /// 按已知的 BOSS 记录 ID 读取服务端原始日志。
  Future<BossWorkLogRecord?> loadSubmittedLog(
    String objectId, {
    required BossWriteIdentity identity,
  }) async {
    if (!objectId.startsWith('WORKLOG_') ||
        !await _storage.ownsWorkLog(
          objectId,
          identity.scope,
          identity.userId,
        )) {
      return null;
    }
    return WorkLogEditScript.parseFetchResult(
      await runScript(
        WorkLogEditScript.buildFetch(
          expectedUserId: identity.userId,
          objectId: objectId,
          captureStoreName: _store,
        ),
      ),
    );
  }

  /// 记住用户刚在可见 BOSS 页面打开的历史日志，供返回工作日志页后编辑。
  Future<BossWorkLogReference?> rememberLatestViewedLog() async {
    final revision = await _storage.loadAuthRevision();
    final scope = await _storage.loadBossCredentialScope();
    if (scope == null) return null;
    final userName = await _expectedUserName(scope);
    if (userName == null) return null;
    final reference = WorkLogEditScript.parseDiscoveredReference(
      await runScript(
        WorkLogEditScript.buildDiscoverCaptured(
          captureStoreName: _store,
          expectedUserName: userName,
        ),
        logResult: false,
      ),
    );
    if (reference?.userId != null &&
        await _matchesIdentity((scope: scope, authRevision: revision))) {
      await _storage.bindWorkLogOwner(
        reference!.objectId,
        scope,
        reference.userId!,
      );
      await _storage.saveWorkLogObjectId(reference.date, reference.objectId);
    }
    return reference;
  }

  /// 更新已提交日志，并在服务端复读验证后刷新本地 BOSS 工时缓存。
  Future<WorkLogUpdateResult> updateSubmittedLog({
    required BossWorkLogRecord record,
    required BossWriteIdentity identity,
    required String title,
    required String content,
    required String actWork,
  }) async {
    final expected = (
      scope: identity.scope,
      authRevision: identity.authRevision,
    );
    if (!await _matchesIdentity(expected)) {
      return const WorkLogUpdateResult(
        status: WorkLogUpdateStatus.deferred,
        message: '账号已变化，请重新打开原日志',
      );
    }
    if (!await _storage.ownsWorkLog(
      record.objectId,
      identity.scope,
      identity.userId,
    )) {
      return const WorkLogUpdateResult(
        status: WorkLogUpdateStatus.deferred,
        message: '请先在当前 BOSS 账号的我的工作日志中打开原记录，再返回编辑',
      );
    }
    final workLogData = WorkLogEditScript.buildUpdatedData(
      record: record,
      title: title,
      content: content,
      actWork: actWork,
    );
    final result = WorkLogEditScript.parseUpdateResult(
      await runScript(
        WorkLogEditScript.buildUpdate(
          expectedUserId: identity.userId,
          workLogData: workLogData,
          captureStoreName: _store,
        ),
      ),
    );
    if (result.status == WorkLogUpdateStatus.updated ||
        result.status == WorkLogUpdateStatus.readbackDiffers) {
      final date = record.date;
      if (date.isNotEmpty) {
        // 编辑返回的是单条记录时长，日期总填报工时必须重新查询。
        await refreshReportedHoursAfterSave(date, identity: identity);
      }
    }
    return result;
  }

  /// 收集诊断信息，供学不到配置时反馈。
  ///
  /// 返回可读结论与固定结构的统计报告。
  Future<(String?, String)> collectDiagnostics(String projectName) async {
    final raw = await runScript(
      WorkLogDiagnosticsScript.build(
        captureStoreName: _store,
        preferredProjectName: projectName,
      ),
    );

    Object? decoded;
    try {
      decoded = raw == null || raw.isEmpty ? null : jsonDecode(raw);
    } catch (_) {
      decoded = null;
    }

    final report = const JsonEncoder.withIndent('  ').convert({
      'stage': 'learnConstantsFailed',
      'diagnostics': decoded is Map && decoded.containsKey('frameCount')
          ? decoded
          : null,
    });
    final conclusion = decoded is Map
        ? decoded['conclusion']?.toString()
        : null;
    return (conclusion, report);
  }

  Future<String?> runScript(String script, {bool logResult = true}) async {
    try {
      if (!BossSessionRunner.isActionActive(_controller)) return null;
      final raw = await _controller.evaluateJavascript(source: script);
      if (!BossSessionRunner.isActionActive(_controller)) return null;
      if (logResult) debugPrint('[日志提交] 脚本执行结束');
      return raw?.toString();
    } catch (e) {
      return jsonEncode({'ok': false, 'reason': 'evalError'});
    }
  }

  /// 通过异步 JS 桥接执行返回 Promise 的脚本，避免同步 XHR 阻塞页面线程。
  Future<String?> runAsyncScript(
    String script, {
    Duration timeout = const Duration(seconds: 30),
    bool logResult = true,
  }) async {
    try {
      if (!BossSessionRunner.isActionActive(_controller)) return null;
      final result = await _controller
          .callAsyncJavaScript(functionBody: 'return await $script')
          .timeout(timeout);
      if (!BossSessionRunner.isActionActive(_controller)) return null;
      if (logResult) debugPrint('[日志提交] 异步脚本执行结束');
      if (result == null || result.error != null || result.value is! String) {
        return jsonEncode({'ok': false, 'reason': 'evalError'});
      }
      return result.value as String;
    } catch (_) {
      return jsonEncode({'ok': false, 'reason': 'evalError'});
    }
  }

  /// 解析脚本返回的常量。
  ///
  /// **自动获取时审核人必须一并拿到**：首页的「我的项目」网格里有
  /// `PROJECT_xxx` 却没有工作日志的审核人；而抓包别处出现的 `USERINFO_`
  /// 往往是用户自己的 ID。只要项目 ID 就落盘的话，会拿一个错的（或空的）
  /// 审核人去提交，日志就发给了错误的审批人。
  static Map<String, String>? _parseConstants(String? raw) {
    try {
      final decoded = jsonDecode(raw ?? '{}');
      if (decoded is! Map || decoded['ok'] != true) return null;

      final projectId = '${decoded['projectId'] ?? ''}';
      final auditor = '${decoded['auditor'] ?? ''}';
      if (projectId.isEmpty || auditor.isEmpty) return null;

      return {
        'projectId': projectId,
        'projectCode': '${decoded['projectCode'] ?? ''}',
        // 保存报文里审核人带前导分号，历史网格里不带，统一补齐
        'auditor': auditor.startsWith(';') ? auditor : ';$auditor',
        'projectName': '${decoded['projectName'] ?? ''}',
        'auditorName': '${decoded['auditorName'] ?? ''}',
      };
    } catch (e) {
      return null;
    }
  }
}

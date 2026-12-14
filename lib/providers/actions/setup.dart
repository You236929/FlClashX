part of '../action.dart';

enum _SetupTaskResult { completed, handoffToCoreRestart, failed }

typedef _SetupInputs = (
  SetupState,
  PatchClashConfig,
  NetworkProps,
  AccessControlProps,
  SetupParams,
);

typedef BuiltProfile = ({
  String yaml,
  String md5,
  ConfigCounts counts,
  SetupBase? base,
});

class _RunRequest {
  final bool running;
  final bool initialize;

  /// Adopts a run the Android service has, config and groups alike.
  final bool resume;
  final DateTime? previousStartTime;

  const _RunRequest({
    required this.running,
    required this.initialize,
    required this.resume,
    required this.previousStartTime,
  });
}

const _minRuntimeUpdateGap = Duration(milliseconds: 500);

@Riverpod(keepAlive: true)
class SetupAction extends _$SetupAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  Timer? _runtimeTimer;
  final _setupScheduler = SerialTaskScheduler();
  final _listenerScheduler = SerialTaskScheduler();
  _RunRequest? _latestRunRequest;
  Future<void>? _initialStatus;
  Future<void>? _initialRun;
  DateTime? _startTime;
  DateTime? _runtimeUpdatedAt;
  var _resumeOnRestart = false;
  _SetupInputs? _appliedInputs;
  var _lastPushDuration = Duration.zero;
  var _pendingForceApply = false;

  bool get _isRunning => _startTime != null && _startTime!.isBeforeNow;

  DateTime? get runningSince => _startTime;

  @override
  void build() {
    ref.onDispose(_stopRuntimeTicker);
    ref.listen(appVisibleProvider, (_, _) => _syncRuntimeTicker());
    ref.listen(screensSeenProvider, (_, _) => _syncRuntimeTicker());
    ref.listen(
      appSettingProvider.select((state) => state.showTrayTitle),
      (_, _) => _syncRuntimeTicker(),
    );
  }

  bool get _isTrafficShown =>
      ref.read(screensSeenProvider) &&
      (ref.read(appVisibleProvider) ||
          (system.isMacOS &&
              !ref.read(safeModeProvider) &&
              ref.read(appSettingProvider).showTrayTitle));

  SetupParams get _setupParams {
    final selectedMap = ref.read(selectedMapProvider);
    final appSetting = ref.read(appSettingProvider);
    return SetupParams(
      selectedMap: selectedMap,
      testUrl: ref.read(patchClashConfigProvider).testUrl,
      skipCertVerify: !appSetting.checkCertificate,
      delayTestTimeout: appSetting.delayTestTimeout,
    );
  }

  // The selection reaches the Core through changeProxy, not through an apply.
  SetupParams get _appliedParams =>
      _setupParams.copyWith(selectedMap: const {});

  Future<bool> fullSetup() async {
    if (!ref.read(initProvider)) return true;
    ref.read(proxiesActionProvider.notifier).cancelDelayTests();
    ref.read(delayDataSourceProvider.notifier).value = {};
    final setupResult = applyProfile(force: true);
    ref.read(logsProvider.notifier).value = FixedList(maxLogsLength);
    ref.read(requestsProvider.notifier).clear();
    ref.read(dnsQueriesProvider.notifier).value = FixedList(
      maxDnsQueriesLength,
    );
    ref.read(dnsQueryCountProvider.notifier).value = 0;
    ref.read(requestCountProvider.notifier).value = 0;
    try {
      return await setupResult;
    } catch (e, s) {
      commonPrint.log('fullSetup ===> ${compactError(e)}, $s');
      return false;
    }
  }

  void _setLocalRunning(bool running) {
    _stopRuntimeTicker();
    if (!running) {
      _startTime = null;
      debouncer.cancel(FunctionTag.applyProfile);
      _pendingForceApply = false;
      _updateRunTime();
      return;
    }

    _startTime ??= DateTime.now();
    _updateRunTime();
    _syncRuntimeTicker();
  }

  void _syncRuntimeTicker() {
    if (_startTime == null || !_isTrafficShown) {
      _stopRuntimeTicker();
      return;
    }
    if (_runtimeTimer != null) {
      return;
    }
    _refreshRunningState();
    _runtimeTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _refreshRunningState(),
    );
  }

  void _stopRuntimeTicker() {
    _runtimeTimer?.cancel();
    _runtimeTimer = null;
  }

  void _refreshRunningState() {
    final startTime = _startTime;
    // A hidden window shows neither the totals nor the uptime, but the macOS
    // tray title still needs the live speed.
    final visible = ref.read(appVisibleProvider);
    unawaited(
      ref
          .read(commonActionProvider.notifier)
          .updateTraffic(includeTotal: visible)
          .whenComplete(() {
            if (ref.mounted &&
                identical(_startTime, startTime) &&
                visible &&
                _isTrafficShown) {
              _updateRunTime();
            }
          }),
    );
  }

  void _updateRunTime() {
    final startTime = _startTime;
    final runtime = ref.read(runTimeProvider.notifier);
    if (startTime == null) {
      _runtimeUpdatedAt = null;
      runtime.value = null;
      return;
    }
    final now = DateTime.now();
    final previousUpdate = _runtimeUpdatedAt;
    if (previousUpdate != null &&
        now.difference(previousUpdate) < _minRuntimeUpdateGap) {
      return;
    }
    _runtimeUpdatedAt = now;
    final elapsed = now.difference(startTime).inMilliseconds;
    final next = (runtime.value ?? -1000) + 1000;
    runtime.value = (next - elapsed).abs() <= 1000
        ? next
        : (elapsed / 1000).round() * 1000;
  }

  @protected
  Future<DateTime?> serviceStartTime() async => service?.getRunTime();

  Future<void> initStatus() => _initialStatus ??= _initStatus();

  Future<void> _initStatus() async {
    if (_initialRun == null) {
      await _restoreStatus();
    }
    Future<void>? joined;
    while (!identical(joined, _initialRun)) {
      joined = _initialRun;
      await joined;
    }
  }

  Future<void> _restoreStatus() async {
    final desktopResume =
        desktopBackground.resumeState ?? OhosCoreTransport.resumeState;
    if (desktopResume != null) {
      desktopBackground.resumeState = null;
      OhosCoreTransport.resumeState = null;
      final startTime = desktopResume.runningSince;
      final running = startTime?.isBeforeNow ?? false;
      final digest = desktopResume.coreReused
          ? await preferences.getAppliedConfigMd5()
          : null;
      final options = desktopResume.coreReused && running
          ? await ref.read(vpnOptionsProvider.future)
          : null;
      if (_initialRun != null) return;
      final mode = switch (desktopResume.mode) {
        'rule' => Mode.rule,
        'global' => Mode.global,
        'direct' => Mode.direct,
        _ => null,
      };
      if (mode != null) {
        ref
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith(mode: mode));
      }
      _startTime = startTime;
      if (desktopResume.coreReused) {
        final profile = ref.read(currentProfileProvider);
        if (profile != null &&
            profile.id.toString() == desktopResume.profileId &&
            desktopResume.selectedMap.isNotEmpty) {
          ref
              .read(profilesProvider.notifier)
              .put(
                profile.copyWith(
                  selectedMap: {
                    ...profile.selectedMap,
                    ...desktopResume.selectedMap,
                  },
                ),
              );
        }
        globalState.lastConfigMd5 = digest;
        _setLocalRunning(running);
        ref.read(runningVpnOptionsProvider.notifier).value = options;
        return;
      }
      if (running) {
        globalState.lastConfigMd5 = null;
        await _run(true, initialize: true);
      } else {
        _setLocalRunning(false);
        await globalState.safeRun(() => applyProfile(force: true));
      }
      return;
    }
    final resumeAfterUpdate = await preferences.takeUpdateResume();
    final lightweightResume =
        system.isAndroid && await preferences.takeLightweightResume();
    final startTime = await serviceStartTime();
    final running = startTime?.isBeforeNow ?? false;
    if (_initialRun != null) return;
    final digest = running ? await preferences.getAppliedConfigMd5() : null;
    if (_initialRun != null) return;
    _startTime = startTime;
    if (running) {
      globalState.lastConfigMd5 = digest;
      await _run(true, initialize: true, resume: true);
    } else if (lightweightResume) {
      _setLocalRunning(false);
    } else if (resumeAfterUpdate ?? ref.read(appSettingProvider).autoRun) {
      await setRunning(true, initialize: true);
    } else {
      await globalState.safeRun(() => applyProfile(force: true));
    }
  }

  Future<bool> setRunning(bool running, {bool initialize = false}) {
    if (running && !initialize && !ref.read(initProvider)) {
      return Future.value(true);
    }
    return _run(running, initialize: running && initialize);
  }

  bool get wantsRunning => ref.read(isStartProvider) || _resumeOnRestart;

  void onCoreLost() {
    if (!_isRunning) return;
    _resumeOnRestart = true;
    _latestRunRequest = null;
    _setLocalRunning(false);
    ref.read(runningVpnOptionsProvider.notifier).value = null;
  }

  Future<bool> _run(
    bool running, {
    required bool initialize,
    bool resume = false,
  }) {
    final request = _RunRequest(
      running: running,
      initialize: initialize,
      resume: resume,
      previousStartTime: _startTime,
    );
    _latestRunRequest = request;
    _resumeOnRestart = false;
    if (running) {
      ref.read(coreStopReasonProvider.notifier).value = null;
    }
    _setLocalRunning(running);
    final task = running ? _start(request) : _stop(request);
    if (!ref.read(initProvider)) {
      _initialRun = task.then<void>((_) {}, onError: (Object _) {});
    }
    return task;
  }

  Future<bool> _start(_RunRequest request) async {
    if (request.initialize) {
      var applied = false;
      try {
        applied = await applyProfile(
          force: !request.resume,
          preloadInvoke: () => _startCoreRunning(request),
        );
      } catch (_) {
        applied = false;
      }
      if (!applied && _isCurrent(request)) {
        await globalState.safeRun(() => setRunning(false));
      }
      return applied;
    }

    try {
      await _startCoreRunning(request);
    } catch (_) {
      _rollbackRunning(request);
      rethrow;
    }
    final applied = await inputsApplied();
    if (_isCurrent(request) && !applied) {
      applyProfileDebounce(force: true, silence: true);
    }
    return true;
  }

  Future<void> _startCoreRunning(_RunRequest request) async {
    if (!await _setCoreRunning(request) && _isCurrent(request)) {
      throw _unanswered(CoreMethod.startListener);
    }
  }

  Future<bool> _stop(_RunRequest request) async {
    final bool answered;
    try {
      answered = await _setCoreRunning(request);
    } catch (error) {
      if (_isCurrent(request)) {
        if (isUnansweredCoreError(error)) {
          _clearStoppedTraffic();
        } else {
          _rollbackRunning(request);
        }
      }
      rethrow;
    }
    if (!_isCurrent(request)) {
      return true;
    }
    _clearStoppedTraffic();
    // A silent Core is gone or hung; running again would proxy traffic to it.
    if (!answered) {
      throw _unanswered(CoreMethod.stopListener);
    }
    return true;
  }

  void _clearStoppedTraffic() {
    ref.read(runningVpnOptionsProvider.notifier).value = null;
    resetCoreTraffic();
    ref.read(trafficsProvider.notifier).clear();
    ref.read(totalTrafficProvider.notifier).value = const Traffic();
  }

  Future<bool> _setCoreRunning(_RunRequest request) {
    return _listenerScheduler.run(() async {
      if (!_isCurrent(request)) {
        return true;
      }
      if (request.running && ref.read(suspendProvider)) {
        return true;
      }
      if (ref.read(safeModeProvider)) {
        return true;
      }
      return _setListening(request.running);
    });
  }

  Future<bool> _setListening(bool running) async {
    final vpnOptions = await ref.read(vpnOptionsProvider.future);
    final answered = await setCoreRunning(running);
    ref.read(runningVpnOptionsProvider.notifier).value = running && answered
        ? vpnOptions
        : null;
    return answered;
  }

  CoreMethodException _unanswered(CoreMethod method) => CoreMethodException(
    code: 'no_response',
    message: 'Core did not answer ${method.name}',
  );

  /// An excluded SSID parks the listener without ending the run.
  void syncSuspend() {
    debouncer.call(FunctionTag.suspend, () {
      return _listenerScheduler.run(() async {
        if (!ref.read(isStartProvider) || ref.read(safeModeProvider)) {
          return;
        }
        await _setListening(!ref.read(suspendProvider));
      });
    });
  }

  Future<void> restartVpn() async {
    if (!ref.read(isStartProvider)) {
      return;
    }
    await setRunning(false);
    await setRunning(true);
  }

  void _rollbackRunning(_RunRequest request) {
    if (!_isCurrent(request)) {
      return;
    }
    _startTime = request.previousStartTime;
    _setLocalRunning(!request.running);
  }

  bool _isCurrent(_RunRequest request) => identical(_latestRunRequest, request);

  Future<void> updateConfigDebounce() async {
    debouncer.call(FunctionTag.updateConfig, updateConfig);
  }

  @protected
  Future<bool> setCoreRunning(bool running) {
    return running ? _core.startListener() : _core.stopListener();
  }

  @protected
  void resetCoreTraffic() {
    _core.resetTraffic();
  }

  @visibleForTesting
  Future<void> updateConfig() async {
    await globalState.safeRun(() async {
      final patchConfig = ref.read(patchClashConfigProvider);
      final shouldContinueSetup = await requestAdmin(patchConfig.tun.enable);
      if (!shouldContinueSetup) {
        await _restartCoreAfterAuthorization();
        return;
      }
      final networkSetting = ref.read(networkSettingProvider);
      final message = await _core.updateConfig(
        _effectivePatchConfig(patchConfig).toUpdateParams(
          authentication: networkSetting.authentication.credentials,
          skipCertVerify: !ref.read(appSettingProvider).checkCertificate,
        ),
      );
      if (message.isNotEmpty) throw MessageException(message);
    });
  }

  @protected
  Duration get minApplyDebounce => const Duration(seconds: 2);

  /// A push held up by a rule-set download or a Core timeout says little
  /// about the load, yet would hold back every apply after it.
  @protected
  Duration get maxApplyDebounce => const Duration(seconds: 10);

  void applyProfileDebounce({bool silence = false, bool force = false}) {
    _pendingForceApply |= force;
    debouncer.call(
      FunctionTag.applyProfile,
      (silence) {
        final force = _pendingForceApply;
        _pendingForceApply = false;
        applyProfile(silence: silence, force: force);
      },
      args: [silence],
      duration: Duration(
        microseconds: _lastPushDuration.inMicroseconds.clamp(
          minApplyDebounce.inMicroseconds,
          maxApplyDebounce.inMicroseconds,
        ),
      ),
    );
  }

  void changeMode(Mode mode) {
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith(mode: mode));
    if (mode == Mode.global) {
      ref
          .read(proxiesActionProvider.notifier)
          .updateCurrentGroupName(GroupName.GLOBAL.name);
    }
  }

  /// For leaving an editor: a profile whose inputs match the config the Core
  /// already runs is not rebuilt, which on a large profile takes a while.
  void autoApplyProfile() {
    runAfterFrame(() async {
      if (!await inputsApplied()) {
        await applyProfile();
      }
    });
  }

  void applyIfGlobalRulesUsed() {
    final enabled = ref.read(enabledProfileIdsProvider);
    final profiles = ref.read(profilesProvider);
    if (!profiles.any(
      (profile) =>
          enabled.contains(profile.id) &&
          profile.type != ProfileType.custom &&
          profile.extendType.usesRules,
    )) {
      return;
    }
    applyProfileDebounce(silence: true);
  }

  /// Whether the Core runs what the current profile and settings make now.
  Future<bool> inputsApplied() async {
    final applied = _appliedInputs;
    if (applied == null ||
        ref.read(enabledProfileIdsProvider).length > 1 ||
        _applicationRoutes.isNotEmpty) {
      return false;
    }
    final profileId = ref.read(currentProfileIdProvider);
    final SetupState setupState;
    try {
      setupState = await ref.read(setupStateProvider(profileId).future);
    } catch (_) {
      return false;
    }
    return applied ==
        (
          setupState,
          _effectivePatchConfig(ref.read(patchClashConfigProvider)),
          ref.read(networkSettingProvider),
          _desktopAccessControl,
          _appliedParams,
        );
  }

  // False means building the profile, the config write, or the Core setup
  // step failed; a profile that fails to build is still pushed to the Core
  // as the empty config so it never keeps serving the previous one.
  // authorizeCore failures still throw.
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    final result = await _runSetup(
      force: force,
      silence: silence,
      preloadInvoke: preloadInvoke,
    );
    return result != _SetupTaskResult.failed;
  }

  Future<_SetupTaskResult> _runSetup({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    final result = await _setupScheduler.run(() {
      return _setupConfig(
        force: force,
        silence: silence,
        preloadInvoke: preloadInvoke,
        onUpdated: () async {
          await ref.read(proxiesActionProvider.notifier).updateGroups();
          await ref.read(providersProvider.notifier).syncProviders();
        },
      );
    });
    if (result != _SetupTaskResult.handoffToCoreRestart) {
      return result;
    }
    // Release the current serial task before restartCore reapplies the profile.
    final restarted = await _restartCoreAfterAuthorization();
    return restarted ? _SetupTaskResult.completed : _SetupTaskResult.failed;
  }

  Future<bool> _restartCoreAfterAuthorization() async {
    try {
      return await ref.read(coreActionProvider.notifier).restartCore();
    } catch (_) {
      _forgetTunAuthorization();
      rethrow;
    }
  }

  void _forgetTunAuthorization() {
    ref.read(authorizedTunEnableProvider.notifier).value =
        TunAuthorizationState.none;
  }

  /// With a base, [BuiltProfile.yaml] is only the overlay the Core applies.
  Future<BuiltProfile> getProfile({
    required SetupState setupState,
    required PatchClashConfig patchConfig,
    bool fusionSource = false,
    bool includeGlobalRules = true,
  }) async {
    final profileId = setupState.profileId;
    if (profileId == null) {
      final yaml = await encodeYamlTask(
        inboundConfigOf(
          patchConfig,
          authentication: ref
              .read(networkSettingProvider)
              .authentication
              .credentials,
        ),
      );
      return (
        yaml: yaml,
        md5: yaml.toMd5(),
        counts: configCountsOf(const {}),
        base: null,
      );
    }
    final defaultUA = globalState.packageInfo.ua;
    final networkSetting = ref.read(
      networkSettingProvider.select(
        (state) => (
          appendSystemDns: state.appendSystemDns,
          autoSetSystemDns: state.autoSetSystemDns,
          bypassPrivateRoute: state.bypassPrivateRoute,
          authentication: state.authentication,
        ),
      ),
    );
    final appendSystemDns = networkSetting.appendSystemDns;
    final isCustom = setupState.profileType == ProfileType.custom;
    final scriptContent = !isCustom && setupState.extendType.usesScript
        ? await setupState.script?.content
        : null;
    final hasScript = scriptContent?.isNotEmpty == true;
    final profileBase = !isCustom && !hasScript
        ? await _core.getProfileBase(profileId)
        : null;
    Map<String, dynamic> rawConfig = isCustom
        ? {
            'proxies': appProxiesPayload(
              setupState.appProxies,
              dialers: setupState.proxyDialers,
              groups: setupState.proxyGroups,
            ),
          }
        : profileBase?.base.config ?? await _core.getConfig(profileId);
    final proxyGroups = isCustom ? setupState.proxyGroups : <ProxyGroup>[];
    final rules = isCustom ? setupState.rules : <Rule>[];
    if (hasScript) {
      rawConfig = await handleEvaluate(scriptContent!, rawConfig);
    }
    final outboundNames =
        profileBase != null &&
            setupState.addedRules.any((rule) => rule.customExit)
        ? outboundNamesOf(await _core.getProfileOutbounds(profileId))
        : null;
    final directory = await appPath.profilesPath;
    final injected = await _resolveInjectedProviders(
      setupState,
      proxyGroups: proxyGroups,
      rules: rules,
    );
    final res = await makeRealProfileTask(
      MakeRealProfileState(
        rules: rules,
        proxyGroups: proxyGroups,
        injectedProxyProviders: injected.proxies,
        injectedRuleProviders: injected.rules,
        profilesPath: directory,
        profileId: profileId,
        rawConfig: rawConfig,
        realPatchConfig: patchConfig,
        overrides: setupState.overrides,
        bypassPrivateRoute: networkSetting.bypassPrivateRoute,
        appendSystemDns: appendSystemDns,
        defaultTunDnsMode: system.isMacOS
            ? (networkSetting.autoSetSystemDns ? 'native' : 'disabled')
            : null,
        accessControlProps: fusionSource
            ? const AccessControlProps()
            : _desktopAccessControl,
        addedRules: includeGlobalRules
            ? setupState.addedRules
            : setupState.addedRules
                  .where((rule) => rule.profileId != null)
                  .toList(),
        exitTargets: setupState.exitTargets,
        outboundNames: outboundNames,
        defaultExitTarget: profileBase == null
            ? null
            : lastMatchTarget(profileBase.base.matchRules),
        defaultUA: defaultUA,
        authentication: networkSetting.authentication.credentials,
        matchTarget:
            profileBase == null ||
                setupState.matchTarget?.trim().isNotEmpty == true
            ? setupState.matchTarget
            : lastMatchTarget(profileBase.base.matchRules),
        safeMode: ref.read(safeModeProvider),
      ),
    );
    if (profileBase == null) {
      return (yaml: res.yaml, md5: res.md5, counts: res.counts, base: null);
    }
    final (:base, :path) = profileBase;
    return (
      yaml: res.yaml,
      md5: '${res.md5}${base.digest}'.toMd5(),
      counts: (
        groups: res.counts.groups + base.proxyGroups,
        proxies: res.counts.proxies + base.proxies,
        rules: res.counts.rules + base.rules,
      ),
      base: SetupBase(path: path, overlay: res.yaml),
    );
  }

  List<Map<String, Object?>> get _applicationRoutes {
    final routes = ref.read(profileRoutingProvider).applicationRoutes;
    final appKeys = routes.keys.toList()
      ..sort((a, b) {
        int specificity(String key) => key.contains(':PROCESS-PATH:')
            ? 0
            : key.contains(':PROCESS-PATH-REGEX:')
            ? 1
            : 2;
        final order = specificity(a).compareTo(specificity(b));
        return order == 0 ? a.compareTo(b) : order;
      });
    final result = <Map<String, Object?>>[];
    for (final appKey in appKeys) {
      final targets = routes[appKey]!;
      final condition = applicationProxyCondition(
        appKey,
        windows: system.isWindows,
        macOS: system.isMacOS,
        android: system.isAndroid,
      );
      if (targets.isEmpty || condition == null) continue;
      final name = applicationProxyGroupName(appKey);
      result.add({
        'name': name,
        'rule': 'AND,((IN-TYPE,TUN),$condition),$name',
        'sources': [
          for (final target in targets)
            {
              'id': target.profileId,
              'group': target.group,
              'keyword': target.keyword,
            },
        ],
      });
    }
    return result;
  }

  Future<BuiltProfile> _buildRunningProfile(
    SetupState current,
    PatchClashConfig patch,
  ) async {
    final enabled = ref.read(enabledProfileIdsProvider);
    final routes = _applicationRoutes;
    if (enabled.length <= 1 && routes.isEmpty) {
      return getProfile(setupState: current, patchConfig: patch);
    }
    final ids = {
      for (final profile in ref.read(profilesProvider))
        if (enabled.contains(profile.id)) profile.id,
      ...enabled,
    };
    final sources = <Map<String, Object?>>[];
    final digests = <String>[];
    var groups = 0;
    var proxies = 0;
    var rules = 0;
    var hasPreparedSource = false;
    var hasGlobalRules = false;
    for (final id in ids) {
      try {
        final state = id == current.profileId
            ? current
            : await ref.read(setupStateProvider(id).future);
        final prepared = await getProfile(
          setupState: state,
          patchConfig: patch,
          fusionSource: true,
          includeGlobalRules: !hasGlobalRules,
        );
        sources.add({
          'id': id,
          'path': ?prepared.base?.path,
          'yaml': prepared.yaml,
        });
        digests.add(prepared.md5);
        groups += prepared.counts.groups;
        proxies += prepared.counts.proxies;
        rules += prepared.counts.rules;
        hasPreparedSource = true;
        hasGlobalRules |= state.addedRules.any(
          (rule) => rule.profileId == null,
        );
      } catch (error) {
        sources.add({'id': id, 'yaml': ''});
        digests.add('$id:unavailable');
        commonPrint.log(compactError(error), logLevel: LogLevel.warning);
      }
    }
    if (ids.isNotEmpty && !hasPreparedSource) {
      throw StateError('No enabled profile could be prepared');
    }
    final empty = ids.isEmpty
        ? await getProfile(setupState: current, patchConfig: patch)
        : null;
    final base = SetupBase(
      path: '',
      overlay: empty?.yaml ?? '',
      sources: sources,
      accessRules: applicationAccessRules(
        _desktopAccessControl,
        windows: system.isWindows,
      ),
      applicationRoutes: routes,
      testUrl: patch.testUrl,
    );
    return (
      yaml: '',
      md5: jsonEncode([
        digests,
        empty?.md5,
        ids.toList(),
        base.accessRules,
        routes,
        patch.testUrl,
      ]).toMd5(),
      counts: (groups: groups, proxies: proxies, rules: rules + routes.length),
      base: base,
    );
  }

  /// Only what the custom profile actually references is injected, so an
  /// app-level provider costs nothing in the profiles that never name it.
  Future<({Map<String, dynamic> proxies, Map<String, dynamic> rules})>
  _resolveInjectedProviders(
    SetupState setupState, {
    required List<ProxyGroup> proxyGroups,
    required List<Rule> rules,
  }) async {
    final usedProxyProviders = <String>{
      for (final proxyGroup in proxyGroups) ...?proxyGroup.use,
    };
    final usedRuleProviders = <String>{
      for (final rule in rules) ...rule.ruleSets,
      if (setupState.profileType == ProfileType.custom)
        ...setupState.overrides.ruleSets,
    };
    if (usedProxyProviders.isEmpty && usedRuleProviders.isEmpty) {
      return (
        proxies: const <String, dynamic>{},
        rules: const <String, dynamic>{},
      );
    }
    final options = setupState.overrides.proxyProviders;
    final proxies = <String, dynamic>{};
    for (final entry in setupState.profileProviders.entries) {
      if (!usedProxyProviders.contains(entry.key)) {
        continue;
      }
      proxies[entry.key] = {
        'type': 'file',
        'path': await appPath.getProfilePath(entry.value.toString()),
        ...?options[entry.key]?.definition,
      };
    }
    final clashProvidersAction = ref.read(
      clashProvidersActionProvider.notifier,
    );
    final ruleProviders = <String, dynamic>{};
    for (final provider in setupState.clashProviders) {
      if (!usedRuleProviders.contains(provider.label)) {
        continue;
      }
      final prepared = await clashProvidersAction.prepare(provider);
      ruleProviders[prepared.label] = prepared.definition(
        await prepared.corePath,
      );
    }
    return (proxies: proxies, rules: ruleProviders);
  }

  Future<String> getProfileWithId(int profileId) async {
    try {
      final setupState = await ref.read(setupStateProvider(profileId).future);
      final patchClashConfig = ref.read(patchClashConfigProvider);
      final res = await getProfile(
        setupState: setupState,
        patchConfig: patchClashConfig,
      );
      return switch (res.base) {
        final base? => await _core.buildProfile(base),
        null => res.yaml,
      };
    } catch (e) {
      dialogs.showNotifier(e.toString(), level: MessageLevel.error);
    }
    return '';
  }

  AccessControlProps get _desktopAccessControl =>
      system.isWindows || system.isMacOS
      ? ref.read(vpnSettingProvider).accessControlProps.forRouting
      : const AccessControlProps();

  PatchClashConfig _effectivePatchConfig(PatchClashConfig patchConfig) {
    final config = patchConfig.withApplicationProxy(
      _desktopAccessControl.enable || _applicationRoutes.isNotEmpty,
      discoverApplications: system.isWindows || system.isMacOS,
    );
    if (ref.read(safeModeProvider)) {
      return config.copyWith(
        tun: config.tun.copyWith(enable: false),
        externalController: ExternalControllerStatus.close,
      );
    }
    final authorized =
        ref.read(authorizedTunEnableProvider) ==
        TunAuthorizationState.authorized;
    return config.copyWith(
      tun: config.tun.copyWith(enable: config.tun.enable && authorized),
      externalController: config.secret.isEmpty
          ? ExternalControllerStatus.close
          : config.externalController,
    );
  }

  @protected
  Future<AuthorizeCode> authorizeCore() {
    return system.authorizeCore(
      coreExecutablePath: ref.read(coreHandlerProvider).desktopExecutablePath,
    );
  }

  @visibleForTesting
  Future<bool> requestAdmin(bool enableTun) async {
    if (!enableTun || ref.read(safeModeProvider)) {
      return true;
    }
    final authorizationState = ref.read(authorizedTunEnableProvider);
    if (authorizationState != TunAuthorizationState.none) {
      return true;
    }

    final authorizationNotifier = ref.read(
      authorizedTunEnableProvider.notifier,
    );
    authorizationNotifier.value = TunAuthorizationState.unauthorized;

    final code = await authorizeCore();

    switch (code) {
      case AuthorizeCode.success:
        authorizationNotifier.value = TunAuthorizationState.authorized;
        return false;
      case AuthorizeCode.none:
        authorizationNotifier.value = TunAuthorizationState.authorized;
        return true;
      case AuthorizeCode.error:
        authorizationNotifier.value = TunAuthorizationState.none;
        ref
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: false));
        dialogs.showNotifier(
          currentAppLocalizations.tunAuthorizationFailed,
          level: MessageLevel.error,
        );
        return true;
    }
  }

  /// An empty profile list is left alone: it is the first-run state, and it is
  /// what the profile stream holds before its first emission.
  @visibleForTesting
  Profile? recoverMissingProfile() {
    final profileId = ref.read(currentProfileIdProvider);
    if (profileId == null) return null;
    final profiles = ref.read(profilesProvider);
    if (profiles.isEmpty) return null;
    final fallback = profiles.first;
    commonPrint.log(
      'profile $profileId is missing, falling back to ${fallback.id}',
      logLevel: LogLevel.warning,
    );
    ref.read(currentProfileIdProvider.notifier).value = fallback.id;
    return fallback;
  }

  Future<_SetupTaskResult> _setupConfig({
    bool force = false,
    bool silence = false,
    Future<void> Function()? preloadInvoke,
    FutureOr Function()? onUpdated,
  }) async {
    final explicit = ref.read(profileRoutingProvider).enabledProfileIds;
    var profile = explicit == null
        ? ref.read(currentProfileProvider) ?? recoverMissingProfile()
        : explicit.isEmpty
        ? null
        : ref.read(profilesProvider).getProfile(explicit.first);
    if (ref.read(initProvider)) {
      final refreshing = explicit == null
          ? [?profile]
          : [
              for (final source in ref.read(profilesProvider))
                if (explicit.contains(source.id)) source,
            ];
      for (final source in refreshing) {
        final next = await globalState.safeRun(
          () => source.checkAndUpdateAndCopy(
            validate: (path, key) => _core.validateProfile(path, key),
          ),
        );
        if (next != null) {
          if (next.id == profile?.id) profile = next;
          ref.read(profilesProvider.notifier).put(next);
        }
      }
    }
    commonPrint.log('setup ===> ${profile?.realLabel}');
    final patchConfig = ref.read(patchClashConfigProvider);
    final shouldContinueSetup = await requestAdmin(patchConfig.tun.enable);
    if (!shouldContinueSetup) {
      return _SetupTaskResult.handoffToCoreRestart;
    }
    final pushWatch = Stopwatch()..start();
    final realPatchConfig = _effectivePatchConfig(patchConfig);
    final networkSetting = ref.read(networkSettingProvider);
    SetupState? setupState;
    final realProfile = await globalState.safeRun(() async {
      final state = await ref.read(
        setupStateProvider(explicit?.firstOrNull ?? profile?.id).future,
      );
      setupState = state;
      return _buildRunningProfile(state, realPatchConfig);
    }, title: 'build profile');
    final profileFailed = realProfile == null;
    final isFusion =
        ref.read(enabledProfileIdsProvider).length > 1 ||
        _applicationRoutes.isNotEmpty;
    if (profileFailed && isFusion) return _SetupTaskResult.failed;
    final setupParams = _setupParams.copyWith(base: realProfile?.base);
    final inputs = switch (setupState) {
      final state? when !profileFailed => (
        state,
        realPatchConfig,
        networkSetting,
        _desktopAccessControl,
        _appliedParams,
      ),
      _ => null,
    };
    final yamlString = realProfile?.yaml ?? '';
    final yamlMd5 = realProfile?.md5 ?? '';
    if (!profileFailed && yamlMd5 == globalState.lastConfigMd5 && !force) {
      _appliedInputs = inputs;
      globalState.lastConfigCounts = realProfile.counts;
      await preloadInvoke?.call();
      return _SetupTaskResult.completed;
    }
    // Go answers a config it rejects by running its built-in default, which
    // has no proxies, so until this push succeeds no applied config is known.
    if (!isFusion) {
      _appliedInputs = null;
      globalState.lastConfigMd5 = null;
      globalState.lastConfigCounts = null;
    }
    if (system.isAndroid) {
      await ref.read(vpnOptionsProvider.future);
      await preferences.saveShareState(ref.read(sharedStateProvider));
      if (!isFusion) await preferences.saveAppliedConfigMd5(null);
    }
    // Recaptured so _start's catch can roll back after safeRun swallows it.
    (Object, StackTrace)? handoffFailure;
    var setupFailed = false;
    await globalState.loadingRun(
      () async {
        try {
          if (setupParams.base == null) {
            final configFilePath = await appPath.configFilePath;
            await File(configFilePath).writeAsStringAtomically(yamlString);
          }
          for (final profileId in {
            ...ref.read(enabledProfileIdsProvider),
            if (profile != null) profile.id,
          }) {
            await appPath.ensureProviderDirs(profileId);
          }
          final message = await _core.setupConfig(
            params: setupParams,
            preloadInvoke: preloadInvoke,
          );
          if (message.isNotEmpty) {
            if (!isFusion) {
              globalState.lastConfigCounts = configCountsOf(const {});
            }
            await globalState.safeRun(() => onUpdated?.call());
            throw MessageException(message);
          }
        } catch (e, s) {
          setupFailed = true;
          if (preloadInvoke != null) {
            handoffFailure = (e, s);
          }
          rethrow;
        }
        globalState.lastConfigMd5 = yamlMd5;
        globalState.lastConfigCounts =
            realProfile?.counts ?? configCountsOf(const {});
        _appliedInputs = inputs;
        if (system.isAndroid) {
          await preferences.saveAppliedConfigMd5(yamlMd5);
        }
        await onUpdated?.call();
      },
      silence: true,
      tag: !silence ? LoadingTag.proxies : null,
    );
    _lastPushDuration = pushWatch.elapsed;
    if (handoffFailure != null) {
      Error.throwWithStackTrace(handoffFailure!.$1, handoffFailure!.$2);
    }
    if (setupFailed || profileFailed) {
      return _SetupTaskResult.failed;
    }
    return _SetupTaskResult.completed;
  }
}

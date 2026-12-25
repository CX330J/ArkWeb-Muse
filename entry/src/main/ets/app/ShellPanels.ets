import { systemToastOptions } from '../ui/shell/SystemToast';
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import { extractWebUrlHost, evaluateWebViewLoadIntercept, SchemeActionKind } from '../web/WebSchemeRouter';
import { appLogger } from '../core/logging/SafeLogger';
/**
 * ShellPanels.ets — thin host components that bind the Phase 2 tab views and
 * modal sheets to AppCoordinator. Keeps pages/Index.ets under its 280-line
 * budget while still wiring every callback explicitly.
 */
import { IME_HEIGHT_VP } from '../core/constants/StorageKeys';
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { DownloadTaskUiState, WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import {
  MobileUsFingerprint,
  MuseAccountProfile
} from '../contracts/ProfileContracts';
import {
  AutoSelectScoreWeights,
  ChainAdvancedConfig,
  NodeFilterConfig,
  ProxyMode,
  ProxyRuntimeState
} from '../contracts/ProxyContracts';
import { UiWifiSsidRule } from '../ui/proxy/ProxyUiModels';
import { getPalette, Palette, SHEET_RADIUS } from '../ui/theme/DesignTokens';
import { normalizeLandingRoleName } from '../proxy/chain/ChainModel';
import { buildArkWebUserAgentMetadata } from '../fingerprint/FingerprintGenerator';
import { US_MOBILE_DEVICE_PRESETS } from '../fingerprint/UsPersonaPresets';
import { AccountTabView, isSwitchStageActive } from '../ui/accounts/AccountTabView';
import { CloudPushPanel } from '../ui/accounts/CloudPushPanel';
import { LocalNotificationPanel } from '../ui/accounts/LocalNotificationPanel';
import { FingerprintDetailSheet } from '../ui/accounts/FingerprintDetailSheet';
import { AdvancedProxyTabView } from '../ui/advanced/AdvancedProxyTabView';
import { ControlHubSheet, HubTab } from '../ui/hub/ControlHubSheet';
import { ProxyNodeListState, ProxyTabView } from '../ui/proxy/ProxyTabView';
import { SubscriptionSheet } from '../ui/proxy/SubscriptionSheet';
import {
  buildContextMenuActions,
  classifyContextMenu,
  ContextMenuActions,
  ContextMenuKind,
  WebContextMenuView
} from '../web/WebContextMenu';
import { WebOAuthSheet } from '../web/WebOAuthSheet';
import { DownloadConfirmDialog } from '../web/WebDownloadService';
import { handleShowFileSelector } from '../web/WebFileChooser';
import { MuseWebHost } from '../web/MuseWebHost';
import { NotificationHostScope } from '../core/notifications/NotificationModels';
import { CLOUD_SERVICES_ENABLED, MUSE_HOME_URL } from '../core/constants/AppConfig';
import { AppCoordinator, AppUiSnapshot, buildDefaultAppUiSnapshot } from './AppCoordinator';
import { isOAuthPopupTarget } from './CoordinatorHelpers';

/** Account tab host: profile list, isolation audit, switch progress. */
@Component
export struct AccountTabHost {
  @Prop ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop isDark: boolean = false;
  @State private cloudModeRevision: number = 0;
  coordinator: AppCoordinator | null = null;
  onEditFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onOpenSelfTest: () => void = (): void => {
  };
  onCloseHub: () => void = (): void => {
  };

  @Builder
  private renderNotificationSettings() {
    LocalNotificationPanel({
      isDark: this.isDark,
      profileId: this.ui.activeProfile.id,
      cloudModeRevision: this.cloudModeRevision,
      onChanged: (): void => { this.coordinator?.onLocalChatNotificationSettingChanged(); }
    })
    if (CLOUD_SERVICES_ENABLED && !this.ui.activeProfile.isIncognito) {
      Column({ space: 8 }) {
        CloudPushPanel({
          profileId: this.ui.activeProfile.id,
          isDark: this.isDark,
          coordinator: this.coordinator
        })
      }
      .width('100%')
    }
  }

  build() {
    AccountTabView({
      profiles: this.ui.profiles,
      activeProfileId: this.ui.activeProfile.id,
      cloudPushPanel: (): void => { this.renderNotificationSettings(); },
      auditState: this.ui.auditState,
      switchProgress: this.ui.switchProgress,
      isDark: this.isDark,
      onSwitchProfile: (profileId: string): void => {
        this.coordinator?.switchProfile(profileId);
      },
      onCreateProfile: (): void => {
        this.coordinator?.createProfile();
      },
      onOpenIncognito: (): void => {
        this.onCloseHub();
        this.coordinator?.openIncognitoSession();
      },
      onEditFingerprint: (profileId: string): void => {
        this.onEditFingerprint(profileId);
      },
      onRenameProfile: (profileId: string, newName: string): void => {
        const coordinator: AppCoordinator | null = this.coordinator;
        if (coordinator === null) { return; }
        coordinator.renameProfile(profileId, newName).catch((): void => {
          appLogger.warn('ShellPanels', 'profile rename callback rejected');
        });
      },
      onRegenerateFingerprint: (profileId: string): void => {
        this.coordinator?.regenerateFingerprint(profileId);
      },
      onClearSession: (profileId: string): void => {
        this.coordinator?.clearProfileSession(profileId);
      },
      onDeleteProfile: (profileId: string): void => {
        this.coordinator?.deleteProfile(profileId);
      },
      onOpenSelfTest: (): void => {
        this.onCloseHub();
        this.onOpenSelfTest();
      }
    })
  }
}

/** Proxy network tab host. */
@Component
export struct ProxyTabHost {
  @Prop @Watch('syncNodeListFromUi') ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;
  onManageSubscriptions: () => void = (): void => {
  };
  /**
   * One @Observed wrapper handed to ProxyTabView's @ObjectLink. Swapping the
   * `nodes` field notifies the child without copying the host array; the same
   * reference is only reassigned when the coordinator publishes a new array.
   */
  @State private nodeList: ProxyNodeListState = new ProxyNodeListState();

  aboutToAppear(): void {
    this.syncNodeListFromUi();
  }

  private syncNodeListFromUi(): void {
    if (this.nodeList.nodes !== this.ui.nodes) {
      this.nodeList.nodes = this.ui.nodes;
    }
  }

  build() {
    ProxyTabView({
      snapshot: this.ui.proxySnapshot,
      subscriptions: this.ui.subscriptions,
      enabledSubscriptionIds: this.ui.enabledSubscriptionIds,
      activeSubscriptionName: this.ui.activeSubName,
      activeSubscriptionNodeCount: this.ui.activeSubNodeCount,
      batchTesting: this.ui.batchTesting,
      batchTestStatusText: this.ui.batchTestStatusText,
      batchResumeText: this.ui.batchResumeText,
      autoSelecting: this.ui.autoSelecting,
      pingingNodeName: this.ui.pingingNodeName,
      pingingNodeNames: this.ui.pingingNodeNames,
      screeningActive: this.ui.screeningActive,
      screeningDraining: this.ui.screeningDraining,
      nodeList: this.nodeList,
      purityEntries: this.ui.purityEntries,
      automationState: this.ui.automationState,
      networkEnv: this.ui.networkEnv,
      // P1-UI-10/P1-UI-11: live chained-pool membership + mode so node rows
      // badge the ~60 pool members and the explorer can refuse outside taps.
      chainedEligibleNames: this.ui.chainedEligibleNames,
      isChainedMode: this.ui.proxySnapshot.mode === ProxyMode.CHAINED
        || this.ui.chainConfig.enabled,
      // Dual-mode hero: STANDARD reads 普通 · Clash, CHAINED reads
      // 链式 · <landing name or server IP>, DIRECT reads 直连 only without a
      // saved chain. A legacy `落地出口` prefix never leaks into the pill.
      chainConfigured: this.ui.chainConfig.enabled,
      landingDisplayName: normalizeLandingRoleName(this.ui.chainConfig.landing.name,
        this.ui.chainConfig.landing.server),
      autoProbeIntervalSec: this.ui.autoProbeIntervalSec,
      autoSwitchCooldownSec: this.ui.autoSwitchCooldownSec,
      autoSwitchEnabled: this.ui.autoSwitchEnabled,
      autoSwitchGainMs: this.ui.autoSwitchGainMs,
      autoScheduleSaving: this.ui.autoScheduleSaving,
      refreshAfterSwitch: this.ui.refreshAfterSwitch,
      autoSelectOnStart: this.ui.autoSelectOnStart,
      onAutoScheduleChange: (probeSec: number, cooldownSec: number, enabled: boolean, gainMs: number): void => {
        this.coordinator?.updateAutoSchedule(probeSec, cooldownSec, enabled, gainMs);
      },
      onRefreshAfterSwitchChange: (enabled: boolean) => {
        this.coordinator?.updateRefreshAfterSwitch(enabled);
      },
      onAutoSelectOnStartChange: (enabled: boolean) => {
        this.coordinator?.updateAutoSelectOnStart(enabled);
      },
      onToggleProxy: (): void => {
        this.coordinator?.toggleProxy(
          this.ui.proxySnapshot.state !== ProxyRuntimeState.RUNNING);
      },
      onSmartSelect: (): void => {
        this.coordinator?.runSmartAutoSelect();
      },
      onBatchTest: (): void => {
        this.coordinator?.batchPingVisibleNodes();
      },
      // Iter 51: the empty-state recovery CTA runs the gentle silent pool
      // screen (bounded concurrency) instead of a full 60-target batch.
      onRequestAutoScreen: (): void => {
        this.coordinator?.triggerSilentPoolScreenNow();
      },
      // Empty-state CTA under an active search/region filter tests only the
      // matching subset instead of rescanning the whole pool.
      onRequestSpeedTest: (nodeNames: Array<string>): void => {
        this.coordinator?.batchPingVisibleNodes(nodeNames);
      },
      onRefreshSubscription: (): void => {
        this.coordinator?.refreshActiveSubscription();
      },
      onSelectNode: (nodeName: string): void => {
        this.coordinator?.selectNode(this.ui.proxySnapshot.activeGroup, nodeName);
      },
      onPingNode: (nodeName: string): void => {
        this.coordinator?.pingSingleNode(nodeName);
      },
      onAutomationMasterToggle: (enabled: boolean): void => {
        this.coordinator?.setAutomationEnabled(enabled);
      },
      onAutomationBaseChange: (transport: string, action: string): void => {
        this.coordinator?.setAutomationBaseAction(transport, action);
      },
      onAutomationSaveRule: (rule: UiWifiSsidRule): Promise<boolean> => {
        const coordinator: AppCoordinator | null = this.coordinator;
        if (coordinator === null) {
          return Promise.resolve(false);
        }
        return coordinator.upsertSsidRule(rule);
      },
      onAutomationDeleteRule: (ruleId: string): void => {
        this.coordinator?.deleteSsidRule(ruleId);
      },
      onAutomationToggleRule: (ruleId: string, enabled: boolean): void => {
        this.coordinator?.toggleSsidRule(ruleId, enabled);
      },
      onAutomationOverrideToggle: (enabled: boolean): void => {
        this.coordinator?.setManualOverride(enabled);
      },
      onAutomationRunOnce: (): void => {
        this.coordinator?.runAutomationNow();
      },
      onManageSubscriptions: (): void => {
        this.onManageSubscriptions();
      }
    })
  }
}

/** Advanced proxy tab host (chained proxy + smart screening). */
@Component
export struct AdvancedTabHost {
  @Prop ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;

  build() {
    AdvancedProxyTabView({
      chainEnabled: this.ui.chainConfig.enabled,
      chainConfig: this.ui.chainConfig,
      attribution: this.ui.proxySnapshot.attribution,
      transitCandidates: this.ui.nodes,
      eligibleNames: this.ui.chainedEligibleNames,
      // P2-APP-2: the editor sees the DRAFT; only 保存 commits it.
      filterConfig: this.ui.filterDraft,
      screeningProgress: this.ui.screeningProgress,
      screeningActive: this.ui.screeningActive,
      screeningTopNodes: this.ui.screeningTopNodes,
      hasPendingResult: this.ui.hasPendingScreeningResult,
      chainSaving: this.ui.chainSaving,
      filterSaving: this.ui.filterSaving,
      chainError: this.ui.chainError,
      filterError: this.ui.filterError,
      // P0-UI-1: the attribution probe is only meaningful on a live kernel.
      proxyRunning: this.ui.proxySnapshot.state === ProxyRuntimeState.RUNNING,
      // Iter 51: unmistakable STANDARD vs CHAINED banner + screening toggles.
      // `chainEnabled` alone could disagree with the live runtime during a
      // transition, so both signals feed the view.
      isChainedMode: this.ui.proxySnapshot.mode === ProxyMode.CHAINED
        || this.ui.chainConfig.enabled,
      autoSilentScreen: this.ui.filterDraft.autoSilentScreen !== false,
      enableMultiVerify: this.ui.filterDraft.enableMultiVerify === true,
      enableScoring: this.ui.filterDraft.enableScoring === true,
      enableAdvancedRules: this.ui.filterDraft.enableAdvancedRules === true,
      onChainToggle: (enabled: boolean): void => {
        this.coordinator?.setChainEnabled(enabled);
      },
      onRunAttributionProbe: (): void => {
        this.coordinator?.runHopAttributionProbe();
      },
      onChainConfigChange: (config: ChainAdvancedConfig): void => {
        this.coordinator?.updateChainConfigDraft(config);
      },
      // P0-UI-2: persist the EXACT config the card just emitted (a zero-arg
      // call falls back to the host draft) so a typed landing secret is not
      // dropped between the editor and the save.
      onChainSave: (config?: ChainAdvancedConfig): void => {
        this.coordinator?.saveChainConfig(
          config !== undefined ? config : this.ui.chainConfig, '');
      },
      // Iter 51: forward the EXACT draft the panel emitted (zero-arg stays
      // assignable; the coordinator then falls back to its own draft).
      onStartScreening: (config?: NodeFilterConfig): void => {
        this.coordinator?.startSmartScreening(config);
      },
      onCancelScreening: (): void => {
        this.coordinator?.cancelSmartScreening();
      },
      onApplyResult: (): void => {
        this.coordinator?.applyScreeningResult();
      },
      onApplyScreenedNode: (nodeName: string): void => {
        this.coordinator?.applyScreeningResult(nodeName);
      },
      onFilterConfigChange: (config: NodeFilterConfig): void => {
        this.coordinator?.updateFilterConfigDraft(config);
      },
      // Commit synchronously in memory; durable preference writes and any
      // chained-pool rebuild continue asynchronously inside the coordinator.
      onFilterSave: (config?: NodeFilterConfig): void => {
        const committed: NodeFilterConfig = config !== undefined ? config : this.ui.filterDraft;
        this.coordinator?.saveFilterConfig(committed);
      },
      // Policy toggles publish synchronously and persist in the background.
      onToggleAutoSilentScreen: (enabled: boolean): void => {
        this.coordinator?.setAutoSilentScreenEnabled(enabled);
      },
      onPoolTargetSave: (count: number): void => {
        this.coordinator?.setMinAliveThreshold(count);
      },
      onAutoSelectWeightsSave: (weights: AutoSelectScoreWeights): void => {
        this.coordinator?.setAutoSelectScoreWeights(weights);
      },
      onToggleMultiVerify: (enabled: boolean): void => {
        this.coordinator?.updateFilterToggle('enableMultiVerify', enabled);
      },
      onToggleScoring: (enabled: boolean): void => {
        this.coordinator?.updateFilterToggle('enableScoring', enabled);
      },
      onToggleAdvancedRules: (enabled: boolean): void => {
        this.coordinator?.updateFilterToggle('enableAdvancedRules', enabled);
      }
    })
  }
}

/**
 * Control Hub modal host (phone bindSheet + tablet docked panel).
 *
 * CRITICAL ArkUI fix: `ControlHubSheet({ accountsTabBuilder: this.someBuilder })`
 * used to rebind `this` inside the @Builder to ControlHubSheet, so the tab
 * bodies read `this.ui` / `this.coordinator` from the WRONG instance (both
 * undefined) — every tab rendered empty defaults (暂无账号 / 离线) and every
 * button was dead. This host owns the live @State snapshot and passes the
 * tab slots as ARROW WRAPPERS, which preserve the lexical `this` of this
 * component. The header and the visible tab follow every publish. Hidden
 * tabs retain their last inputs until the shared tab selection changes.
 */
@Component
export struct ControlHubModalHost {
  // Keep IME updates off the page root while the hub is closed.
  @StorageProp(IME_HEIGHT_VP) @Watch('reportHubKeyboard') private keyboardSample: number = 0;
  onHubKeyboard: (height: number) => void = (): void => {};
  coordinator: AppCoordinator | null = null;
  @Prop isDark: boolean = false;
  @Prop surfaceWidthVp: number = 400;
  @Prop webLoadState: WebLoadState = buildEmptyWebLoadState();
  /** Two-way bound active tab (shared with the page). */
  @Link @Watch('syncVisibleTab') currentTab: HubTab;

  onNavCommand: (cmd: WebNavCommand) => void = (cmd: WebNavCommand): void => {
  };
  onClose: () => void = (): void => {
  };
  onEditFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onManageSubscriptions: () => void = (): void => {
  };

  @State private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @State private accountsUi: AppUiSnapshot = this.ui;
  @State private proxyUi: AppUiSnapshot = this.ui;
  @State private advancedUi: AppUiSnapshot = this.ui;
  private unsub: (() => void) | null = null;
  private reportingKeyboard: boolean = false;

  private reportHubKeyboard(): void {
    if (!this.reportingKeyboard || !Number.isFinite(this.keyboardSample)) { return; }
    this.onHubKeyboard(Math.max(0, this.keyboardSample));
  }

  // A switch from either the page or the sheet must not wait for another tick.
  private syncVisibleTab(): void {
    if (this.currentTab === HubTab.ACCOUNTS) {
      this.accountsUi = this.ui;
    } else if (this.currentTab === HubTab.PROXY) {
      this.proxyUi = this.ui;
    } else if (this.currentTab === HubTab.ADVANCED) {
      this.advancedUi = this.ui;
    }
  }

  aboutToAppear(): void {
    this.reportingKeyboard = true;
    this.reportHubKeyboard();
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator !== null) {
      this.unsub = coordinator.subscribe((snap: AppUiSnapshot): void => {
        this.ui = snap;
        this.syncVisibleTab();
      });
    }
  }

  aboutToDisappear(): void {
    this.reportingKeyboard = false;
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
  }

  @Builder
  private renderAccountsTab() {
    AccountTabHost({
      ui: this.accountsUi,
      isDark: this.isDark,
      coordinator: this.coordinator,
      onEditFingerprint: (profileId: string): void => {
        this.onEditFingerprint(profileId);
      },
      onOpenSelfTest: (): void => {
        this.onNavCommand(WebNavCommand.OPEN_FP_TEST);
      },
      onCloseHub: (): void => {
        this.onClose();
      }
    })
  }

  @Builder
  private renderProxyTab() {
    ProxyTabHost({
      ui: this.proxyUi,
      isDark: this.isDark,
      coordinator: this.coordinator,
      onManageSubscriptions: (): void => {
        this.onManageSubscriptions();
      }
    })
  }

  @Builder
  private renderAdvancedTab() {
    AdvancedTabHost({
      ui: this.advancedUi,
      isDark: this.isDark,
      coordinator: this.coordinator
    })
  }

  build() {
    ControlHubSheet({
      activeProfile: this.ui.activeProfile,
      proxySnapshot: this.ui.proxySnapshot,
      webLoadState: this.webLoadState,
      // P0-UI-1: the hub header must show the strict chain state.
      chainConfigured: this.ui.chainConfig.enabled,
      isDark: this.isDark,
      currentTab: this.currentTab,
      surfaceWidthVp: this.surfaceWidthVp,
      // GitHub Release update checker: the hub renders the version chip,
      // inline banner and expanded card from this live state.
      updateState: this.ui.updateState,
      onCheckAppUpdate: (): void => {
        this.coordinator?.checkForAppUpdate(true);
      },
      onDismissAppUpdate: (tagName: string): void => {
        this.coordinator?.dismissAppUpdate(tagName);
      },
      onOpenUpdateUrl: (url: string): void => {
        this.coordinator?.openAppUpdateUrl(url);
      },
      onNavCommand: (command: WebNavCommand): void => {
        this.onNavCommand(command);
      },
      onToggleProxy: (enable: boolean): void => {
        this.coordinator?.toggleProxy(enable);
      },
      onOpenIncognito: (): void => {
        this.onClose();
        this.coordinator?.openIncognitoSession();
      },
      onClose: (): void => {
        this.onClose();
      },
      // Arrow wrappers keep `this === ControlHubModalHost` inside the tab
      // bodies (never ControlHubSheet), so this.ui / this.coordinator are
      // always defined and always reactive.
      accountsTabBuilder: (): void => {
        this.renderAccountsTab();
      },
      proxyTabBuilder: (): void => {
        this.renderProxyTab();
      },
      advancedTabBuilder: (): void => {
        this.renderAdvancedTab();
      }
    })
  }
}

/** Editable mobile-US fingerprint sheet host. */
@Component
export struct FingerprintSheetHost {
  @State private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop @Watch('profileChanged') profileId: string = '';
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;
  onDone: () => void = (): void => {
  };
  onSelfTest: () => void = (): void => {
  };

  private unsub: (() => void) | null = null;
  private disposed: boolean = true;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator !== null) {
      this.unsub = coordinator.subscribe((snap: AppUiSnapshot): void => {
        if (!this.disposed) { this.ui = snap; }
      });
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
  }

  private profileChanged(): void {
    this.lifecycleEpoch++;
  }

  private finishEdit(epoch: number, profileId: string): void {
    if (!this.disposed && epoch === this.lifecycleEpoch && profileId === this.profileId) {
      this.onDone();
    }
  }

  private resolvedProfile(): MuseAccountProfile {
    for (let i = 0; i < this.ui.profiles.length; i++) {
      if (this.ui.profiles[i].id === this.profileId) {
        return this.ui.profiles[i];
      }
    }
    return this.ui.activeProfile;
  }

  build() {
    FingerprintDetailSheet({
      profile: this.resolvedProfile(),
      presets: US_MOBILE_DEVICE_PRESETS,
      isDark: this.isDark,
      onSave: (updated: MobileUsFingerprint): void => {
        if (this.disposed) { return; }
        const coordinator: AppCoordinator | null = this.coordinator;
        if (coordinator === null) {
          this.onDone();
          return;
        }
        const epoch: number = this.lifecycleEpoch;
        const profileId: string = this.profileId;
        // Settle this edit only while its original sheet and target are current.
        coordinator.saveEditedFingerprint(profileId, updated)
          .then((): void => {
            this.finishEdit(epoch, profileId);
          }, (): void => {
            this.finishEdit(epoch, profileId);
          });
      },
      onRandomize: (): void => {
        if (this.disposed) { return; }
        const coordinator: AppCoordinator | null = this.coordinator;
        if (coordinator === null) {
          this.onDone();
          return;
        }
        const epoch: number = this.lifecycleEpoch;
        const profileId: string = this.profileId;
        coordinator.regenerateFingerprint(profileId)
          .then((): void => {
            this.finishEdit(epoch, profileId);
          }, (): void => {
            this.finishEdit(epoch, profileId);
          });
      },
      onOpenSelfTest: (): void => {
        this.onDone();
        this.onSelfTest();
      },
      onCancel: (): void => {
        this.onDone();
      }
    })
  }
}

/** Multi-subscription manager sheet host. */
@Component
export struct SubscriptionSheetHost {
  @State private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  coordinator: AppCoordinator | null = null;
  onClose: () => void = (): void => {
  };

  private unsub: (() => void) | null = null;

  aboutToAppear(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator !== null) {
      this.unsub = coordinator.subscribe((snap: AppUiSnapshot): void => {
        this.ui = snap;
      });
    }
  }

  aboutToDisappear(): void {
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
  }

  build() {
    SubscriptionSheet({
      subscriptions: this.ui.subscriptions,
      activeSubscriptionId: this.ui.proxySnapshot.activeSubscriptionId,
      // CHAINED (live or saved) = pool membership sheet; otherwise a strict
      // single-subscription picker. The enabled ids drive the per-card toggles.
      isChainedMode: this.ui.proxySnapshot.mode === ProxyMode.CHAINED
        || this.ui.chainConfig.enabled,
      enabledSubscriptionIds: this.ui.enabledSubscriptionIds,
      onRefreshSubscription: async (id: string): Promise<void> => {
        if (this.coordinator === null) { throw new Error('服务未初始化'); }
        await this.coordinator.refreshSubscription(id);
      },
      onActivateSubscription: (id: string): void => {
        this.coordinator?.activateSubscription(id);
      },
      onDeleteSubscription: (id: string): void => {
        this.coordinator?.deleteSubscription(id);
      },
      onToggleSubscriptionEnabled: (id: string, enabled: boolean): void => {
        // Fire-and-forget is safe: AppCoordinator catches and toasts internally.
        this.coordinator?.setSubscriptionEnabled(id, enabled);
      },
      onAddSubscription: (name: string, url: string, pastePayload: string, replaceId: string): Promise<string> => {
        return this.coordinator !== null
          ? this.coordinator.addSubscription(name, url.length > 0 ? url : pastePayload,
            url.length === 0, replaceId)
          : Promise.resolve('服务未初始化');
      },
      onClose: (): void => {
        this.onClose();
      }
    })
  }
}

/** OAuth popup sheet host (inherits the active account's mobile-US identity). */
@Component
export struct OAuthSheetHost {
  @Prop fingerprint: MobileUsFingerprint = buildDefaultAppUiSnapshot().activeProfile.fingerprint;
  @Prop isIncognito: boolean = false;
  @Prop isDark: boolean = false;
  @Prop popupUrl: string = '';
  @Prop stayInApp: boolean = false;
  /** True for plain links: the sheet loads popupUrl itself on attach. */
  @Prop loadUrlOnAttach: boolean = false;
  /** Fingerprint + WebRTC-shield scripts so OAuth never sees the real device. */
  @Prop documentStartScripts: Array<ScriptItem> = [];
  /** Fail-closed gate: no OAuth request may leave before the exit is ready. */
  @Prop proxyGateReady: boolean = false;
  /** Accept-Language for OAuth requests — matches the active profile. */
  @Prop acceptLanguage: string = 'en-US,en;q=0.9';
  /** Plain (non-@Prop) so the EXACT controller reference reaches the Web. */
  popupController: webview.WebviewController = new webview.WebviewController();
  onDownloadControllerReady: (controller: webview.WebviewController) => void =
    (controller: webview.WebviewController): void => {};
  onClose: () => void = (): void => {
  };

  build() {
    WebOAuthSheet({
      popupController: this.popupController,
      popupUrl: this.popupUrl,
      stayInApp: this.stayInApp,
      loadUrlOnAttach: this.loadUrlOnAttach,
      accountUserAgent: this.fingerprint.userAgent,
      userAgentMetadata: buildArkWebUserAgentMetadata(this.fingerprint),
      isIncognito: this.isIncognito,
      isDark: this.isDark,
      acceptLanguage: this.acceptLanguage,
      documentStartScripts: this.documentStartScripts,
      proxyGateReady: this.proxyGateReady,
      onSheetWebAttached: (controller: webview.WebviewController): void => {
        this.onDownloadControllerReady(controller);
      },
      onRequestClose: (): void => {
        this.onClose();
      }
    })
  }
}

/** Long-press context menu host. */
@Component
export struct ContextMenuHost {
  @Prop kind: ContextMenuKind = ContextMenuKind.NONE;
  @Prop copyText: string = '';
  @Prop navigateUrl: string = '';
  @Prop saveImageUrl: string = '';
  /** Live Mihomo mixed port (0 while the proxy is not RUNNING). */
  @Prop proxyPort: number = 0;
  /** Fail closed: while true, an unavailable proxy refuses the image save. */
  @Prop proxyRequired: boolean = true;
  /** Coordinator snapshot of the process-owned WebEgressGate. */
  @Prop proxyGateReady: boolean = false;
  @Prop isDark: boolean = false;
  menuResult: WebContextMenuResult | null = null;
  hostContext: common.UIAbilityContext | null = null;
  onNavigate: (url: string) => void = (url: string): void => {
  };
  onSaved: (ok: boolean) => void = (ok: boolean): void => {
  };
  /** The menu view finished an action and closed its native result. */
  onDismiss: () => void = (): void => {
  };

  build() {
    WebContextMenuView({
      kind: this.kind,
      copyText: this.copyText,
      navigateUrl: this.navigateUrl,
      saveImageUrl: this.saveImageUrl,
      proxyPort: this.proxyPort,
      proxyRequired: this.proxyRequired,
      proxyGateReady: this.proxyGateReady,
      isDark: this.isDark,
      menuResult: this.menuResult,
      hostContext: this.hostContext,
      onNavigate: (url: string): void => {
        this.onNavigate(url);
      },
      onSaved: (ok: boolean): void => {
        this.onSaved(ok);
      },
      onDismiss: (): void => {
        this.onDismiss();
      }
    })
  }
}

/** Popup visibility payload for bindPopup onStateChange. */
interface PopupVisibilityEvent {
  isVisible: boolean;
}

/**
 * P2-APP-11: true when a window.open target needs its opener left bound:
 * empty / about:blank windows (the opener script writes the document) and
 * genuine OAuth/SSO hosts. Matching is EXACT host or dot-boundary suffix, so
 * `accounts.google.com.evil.com` / `github.com.evil.com` can never keep an
 * opener; the bare `oauth` substring only counts on a MUSE host's path.
 * Plain http(s) article links return false — the host releases the opener
 * with setWebController(null) and the in-app browser sheet loads the URL
 * itself, which can never deadlock OnWindowNew.
 */
export function isOAuthPopupUrl(rawUrl: string): boolean {
  return isOAuthPopupTarget(rawUrl);
}

function emptyMenuActions(): ContextMenuActions {
  const actions: ContextMenuActions = { copyText: '', navigateUrl: '', saveImageUrl: '' };
  return actions;
}

function buildEmptyWebLoadState(): WebLoadState {
  const state: WebLoadState = {
    currentUrl: '', title: '', progress: 0, isLoading: false,
    canGoBack: false, canGoForward: false, hasError: false, errorDescription: ''
  };
  return state;
}

/**
 * Web host panel: owns the keyed MuseWebHost plus its per-session overlays
 * (OAuth popup sheet, long-press context menu, download confirm dialog).
 * The page only supplies the snapshot, nav ticks and a load-state callback.
 */
@Component
export struct MuseWebHostPanel {
  @Prop @Watch('onUiChanged') ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop @Watch('onDarkModeChanged') isDark: boolean = false;
  @Prop topInsetVp: number = 0;
  @Prop bottomInsetVp: number = 0;
  @Prop navCommandTick: number = 0;
  @Prop pendingNavCommand: WebNavCommand = WebNavCommand.RELOAD;
  @Prop @Watch('onCloseOverlayTick') closeOverlayTick: number = 0;
  coordinator: AppCoordinator | null = null;
  onLoadStateChange: (state: WebLoadState) => void = (state: WebLoadState): void => {
  };
  onWebSheetChange: (open: boolean) => void = (open: boolean): void => {};
  onOverlayChange: (open: boolean) => void = (open: boolean): void => {
  };
  /** Gate overlay "代理设置": opens the Control Hub on its PROXY tab. */
  onOpenProxySettings: () => void = (): void => {
  };

  @State private oauthVisible: boolean = false;
  @State private oauthUrl: string = '';
  /** True when the sheet must load oauthUrl itself (plain external link). */
  @State private oauthLoadOnAttach: boolean = false;
  /** Keyed remount token: every popup/link gets a fresh sheet + controller. */
  @State private oauthKey: string = '';
  @State private menuVisible: boolean = false;
  @State private menuKind: ContextMenuKind = ContextMenuKind.NONE;
  @State private menuActions: ContextMenuActions = emptyMenuActions();
  /**
   * Touch anchor (vp, relative to the web-host surface) of the current
   * long-press. The 1×1 popup anchor Stack is positioned here so the menu
   * opens under the user's finger instead of the surface's top-left corner.
   */
  @State private menuAnchorX: number = 0;
  @State private menuAnchorY: number = 0;

  private oauthController: webview.WebviewController = new webview.WebviewController();
  private menuResult: WebContextMenuResult | null = null;
  private downloadDialog: CustomDialogController | null = null;
  private downloadDialogOpen: boolean = false;
  /** Iter 39: the initial isDark assignment is not a theme transition. */
  private themeSeen: boolean = false;
  private disposed: boolean = false;
  private popupSessionKey: string = '';
  private popupSequence: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.themeSeen = true;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.onCloseOverlayTick();
    this.closeContextMenu();
  }

  /**
   * Iter 39 theme boundary: AppStorage IS_DARK_MODE changed. The coordinator
   * bumps the active profile's Blankless epoch, clears every cached frame and
   * bumps the transition tick, so the web host cancels any in-flight enable.
   */
  private onDarkModeChanged(): void {
    if (!this.themeSeen) {
      this.themeSeen = true;
      return;
    }
    // Defer one microtask: the coordinator publishes a fresh snapshot, and
    // doing that synchronously inside a @Watch during the parent render would
    // re-enter the state update. The web host already invalidates its own
    // Blankless generation synchronously in its isDark watch, so privacy is
    // enforced immediately; only the persisted epoch/tick update is deferred.
    Promise.resolve().then((): void => {
      if (this.coordinator !== null) {
        this.coordinator.noteBlanklessThemeChanged();
      }
    });
  }

  private hostContext(): common.UIAbilityContext | null {
    try {
      const context = this.getUIContext().getHostContext();
      return context === undefined ? null : context as common.UIAbilityContext;
    } catch (err) {
      return null;
    }
  }

  private onUiChanged(): void {
    const session: string = this.ui.activeProfile.id + ':' + this.ui.webMountKey;
    if (this.oauthVisible && (session !== this.popupSessionKey || isSwitchStageActive(this.ui.switchProgress.stage) ||
      !this.ui.proxyGateReady || !WebEgressGate.isOpen() || WebEgressGate.isWaitingForRoute())) {
      this.onCloseOverlayTick();
    }
    if (this.ui.downloadState.visible && !this.downloadDialogOpen) {
      this.openDownloadDialog();
    } else if (!this.ui.downloadState.visible && this.downloadDialogOpen) {
      this.closeDownloadDialog();
    }
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast(systemToastOptions(message, 2000));
    } catch (err) {
      // Best-effort feedback only.
    }
  }

  private handleFileSelector(event: OnShowFileSelectorEvent): boolean {
    const context: common.UIAbilityContext | null = this.hostContext();
    return context !== null && handleShowFileSelector(event, context);
  }

  private onCloseOverlayTick(): void {
    if (this.oauthVisible) {
      this.oauthVisible = false;
      try { this.oauthController.stop(); } catch (err) { appLogger.warn('ShellPanels', 'popup controller already detached'); }
    }
    this.popupSessionKey = '';
    if (this.menuVisible) {
      this.closeContextMenu();
    }
    this.onOverlayChange(false);
  }

  private handleWindowNew(targetUrl: string, isUserTrigger: boolean, handler: ControllerHandler): void {
    try {
      const blank: boolean = targetUrl === '' || targetUrl === 'about:blank';
      if (this.disposed || this.oauthVisible || !this.ui.initialized || isSwitchStageActive(this.ui.switchProgress.stage) ||
        !this.ui.proxyGateReady || !WebEgressGate.isOpen() || WebEgressGate.isWaitingForRoute() || (!blank &&
        (extractWebUrlHost(targetUrl).length === 0 ||
        evaluateWebViewLoadIntercept(targetUrl).action !== SchemeActionKind.ALLOW_IN_WEB))) {
        handler.setWebController(null);
        return;
      }
    } catch (err) {
      try { handler.setWebController(null); } catch (releaseErr) { }
      return;
    }
    this.onCloseOverlayTick();
    this.popupSessionKey = this.ui.activeProfile.id + ':' + this.ui.webMountKey;
    this.popupSequence++;
    const controller: webview.WebviewController = new webview.WebviewController();
    const needsOpener: boolean = isOAuthPopupUrl(targetUrl);
    if (!needsOpener && extractWebUrlHost(targetUrl).length > 0) {
      // Plain article/external link (target="_blank"): finish the handler
      // FIRST so Chromium's OnWindowNew wait is released immediately — the
      // main renderer can never block. The in-app sheet then loads the URL
      // itself through a freshly attached controller.
      try { handler.setWebController(null); } catch (err) { }
      this.oauthController = controller;
      this.oauthUrl = targetUrl;
      this.oauthLoadOnAttach = true;
      this.oauthKey = 'inapp_' + Date.now().toString() + '_' + this.popupSequence.toString();
      this.oauthVisible = true;
      this.onOverlayChange(true);
      return;
    }
    // True OAuth popup (Google / Apple / Meta / GitHub) or about:blank:
    // the window needs window.opener, so bind the EXACT controller
    // reference (never a @Prop-decorated copy) BEFORE flipping visible —
    // otherwise the sheet's <Web> can mount while Chromium is still waiting
    // inside OnWindowNew, which deadlocks the renderer.
    this.oauthController = controller;
    this.oauthUrl = targetUrl;
    this.oauthLoadOnAttach = false;
    this.oauthKey = 'oauth_' + Date.now().toString() + '_' + this.popupSequence.toString();
    // P2-APP-11: a dead/abandoned renderer can throw here. Never let that
    // leave a half-open sheet or a dangling handler — release the handler and
    // close the sheet instead.
    try {
      handler.setWebController(controller);
    } catch (err) {
      try {
        handler.setWebController(null);
      } catch (releaseErr) {
        // The handler is already gone; nothing left to release.
      }
      this.oauthVisible = false;
      this.oauthKey = '';
      this.onOverlayChange(false);
      return;
    }
    this.oauthVisible = true;
    this.onOverlayChange(true);
  }

  /**
   * Converts one raw context-menu coordinate (px) to vp, clamped cleanly:
   * non-finite / negative values collapse to 0 so a hostile or degenerate
   * event can never position the anchor off-surface.
   */
  private menuAnchorVp(rawPx: number): number {
    if (!isFinite(rawPx) || rawPx <= 0) {
      return 0;
    }
    try {
      const vp: number = this.getUIContext().px2vp(rawPx);
      return isFinite(vp) && vp > 0 ? vp : 0;
    } catch (err) {
      return 0;
    }
  }

  private handleContextMenu(event: OnContextMenuShowEvent): boolean {
    const kind: ContextMenuKind = classifyContextMenu(event.param);
    if (kind === ContextMenuKind.NONE) {
      return false;
    }
    // P2-4: anchor the menu at the ACTUAL touch point (px → vp). Without
    // this the hidden 1×1 popup anchor sat at the surface top-left, so every
    // custom menu opened pinned at `(0, 1)`.
    let anchorX: number = 0;
    let anchorY: number = 0;
    try {
      anchorX = this.menuAnchorVp(event.param.x());
      anchorY = this.menuAnchorVp(event.param.y());
    } catch (err) {
      anchorX = 0;
      anchorY = 0;
    }
    this.menuAnchorX = anchorX;
    this.menuAnchorY = anchorY;
    this.menuKind = kind;
    this.menuActions = buildContextMenuActions(event.param, kind);
    this.menuResult = event.result;
    this.menuVisible = true;
    this.onOverlayChange(true);
    return true;
  }

  private closeContextMenu(): void {
    const result: WebContextMenuResult | null = this.menuResult;
    this.menuResult = null;
    this.menuVisible = false;
    this.onOverlayChange(false);
    if (result !== null) {
      try {
        result.closeContextMenu();
      } catch (err) {
        // Already closed by the web engine.
      }
    }
  }

  /**
   * P2-14: a menu action (拷贝, 打开, 保存图片…) finished. The menu view closes
   * the native result itself, so only the shell state is cleared here: the
   * popup hides and the page's overlay flag drops, and the next Back press
   * goes to the page instead of a menu that already looks closed.
   */
  private onContextMenuActionDone(): void {
    this.menuResult = null;
    this.menuVisible = false;
    this.onOverlayChange(false);
  }

  private openDownloadDialog(): void {
    this.downloadDialog = new CustomDialogController({
      builder: DownloadConfirmDialog({
        readState: (): DownloadTaskUiState | null => this.coordinator?.getDownloadState() ?? null,
        onResolve: (save: boolean): void => {
          if (!this.downloadDialogOpen) { return; }
          this.closeDownloadDialog();
          this.coordinator?.resolveDownloadDialog(save);
        },
        onOpen: (): void => {
          if (!this.downloadDialogOpen) { return; }
          this.closeDownloadDialog();
          this.coordinator?.openCompletedDownload();
        }
      }),
      autoCancel: false,
      onWillDismiss: (action: DismissDialogAction): void => {
        this.onDownloadDialogWillDismiss(action);
      },
      customStyle: true
    });
    this.downloadDialogOpen = true;
    this.downloadDialog.open();
  }

  /**
   * P1-1: system Back on the download dialog. With onWillDismiss registered
   * ArkUI no longer closes the dialog by itself, so Back resolves the session
   * exactly like 关闭 / 取消下载: the shell flag resets (a later download can
   * open its dialog again) and the coordinator hides its state and cancels or
   * releases the transfer. Without this, Back closed only the view and left
   * `downloadDialogOpen` and `downloadState.visible` stuck at true.
   * Other reasons keep the dialog open; only its buttons and Back resolve it.
   */
  private onDownloadDialogWillDismiss(action: DismissDialogAction): void {
    if (action.reason !== DismissReason.PRESS_BACK) {
      return;
    }
    if (!this.downloadDialogOpen) {
      // Already resolved by a button; let the closing view go.
      try {
        action.dismiss();
      } catch (err) {
        // The dialog is already gone.
      }
      return;
    }
    this.closeDownloadDialog();
    this.coordinator?.resolveDownloadDialog(false);
  }

  private closeDownloadDialog(): void {
    this.downloadDialogOpen = false;
    const dialog: CustomDialogController | null = this.downloadDialog;
    this.downloadDialog = null;
    if (dialog !== null) {
      try {
        dialog.close();
      } catch (err) {
        // The window may have already torn down the dialog during unmount.
      }
    }
  }

  @Builder
  private oauthSheetBuilder() {
    // Keyed ForEach: each popup/link opens a FRESH OAuthSheetHost + <Web>,
    // so a second link never reuses a controller whose sheet has closed.
    ForEach([this.oauthKey], (sheetKey: string) => {
      OAuthSheetHost({
        fingerprint: this.ui.activeProfile.fingerprint,
        isIncognito: this.ui.activeProfile.isIncognito,
        isDark: this.isDark,
        popupUrl: this.oauthUrl,
        loadUrlOnAttach: this.oauthLoadOnAttach,
        popupController: this.oauthController,
        // audit-2 P2-12: OAuth requests carry the profile's Accept-Language.
        acceptLanguage: this.ui.activeProfile.fingerprint.acceptLanguage,
        documentStartScripts: this.ui.documentStartScripts,
        proxyGateReady: this.ui.proxyGateReady,
        onDownloadControllerReady: (controller: webview.WebviewController): void => {
          this.coordinator?.attachDownloadPopup(controller);
        },
        onClose: (): void => {
          this.oauthVisible = false;
          this.onOverlayChange(false);
        }
      })
    }, (sheetKey: string) => sheetKey)
  }

  @Builder
  private contextMenuBuilder() {
    ContextMenuHost({
      kind: this.menuKind,
      copyText: this.menuActions.copyText,
      navigateUrl: this.menuActions.navigateUrl,
      saveImageUrl: this.menuActions.saveImageUrl,
      // P0-1 live wiring: only a RUNNING kernel has a usable mixed port; the
      // save then goes through 127.0.0.1:<port> instead of a direct socket.
      proxyPort: this.ui.proxySnapshot.state === ProxyRuntimeState.RUNNING
        ? this.ui.proxySnapshot.mixedPort : 0,
      proxyRequired: this.ui.proxyRequired,
      proxyGateReady: this.ui.proxyGateReady,
      isDark: this.isDark,
      menuResult: this.menuResult,
      hostContext: this.hostContext(),
      onNavigate: (url: string): void => {
        this.coordinator?.loadUrl(url);
      },
      onSaved: (ok: boolean): void => {
        this.toast(ok ? '图片已保存到相册' : '图片保存失败');
      },
      onDismiss: (): void => {
        this.onContextMenuActionDone();
      }
    })
  }

  /**
   * Root web-host surface: the dark page tone and the light card white both
   * come from the shared palette (dark bgPage #111317 / light bgCard #FFFFFF),
   * so the white web content blends into the shell in both modes.
   */
  private shellSurfaceColor(): string {
    const palette: Palette = getPalette(this.isDark);
    return this.isDark ? palette.bgPage : palette.bgCard;
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      ForEach([this.ui.webMountKey], (mountKey: string) => {
        MuseWebHost({
          profileId: this.ui.activeProfile.id,
          hostMountKey: mountKey,
          isIncognito: this.ui.activeProfile.isIncognito,
          isDark: this.isDark,
          fingerprint: this.ui.activeProfile.fingerprint,
          initialUrl: this.ui.activeProfile.lastUrl.length > 0
            ? this.ui.activeProfile.lastUrl : MUSE_HOME_URL,
          documentStartScripts: this.ui.documentStartScripts,
          onWebDownloadStart: (url: string): void => {
            this.coordinator?.noteWebDownloadStart(url);
          },
          proxyGateReady: this.ui.proxyGateReady,
          // Iter 39: Blankless perceived loading, strictly scoped to this
          // profile's epoch + fingerprint/locale visual revision. The shared
          // startup timeline lets the host mark dispatch/begin/FCP/page-end.
          blanklessEnabled: true,
          blanklessSessionEpoch: this.ui.blanklessSessionEpoch,
          blanklessVisualRevision: this.ui.activeProfile.fingerprint.fingerprintHash
            + ':' + this.ui.activeProfile.fingerprint.locale,
          blanklessTransitionTick: this.ui.blanklessTransitionTick,
          startupTimeline: this.coordinator !== null
            ? this.coordinator.getStartupTimeline() : null,
          proxyGateStatusText: this.ui.proxyGateStatusText,
          proxyGateError: this.ui.proxyGateError,
          // Iter 40B: a mid-load pipelined route switch (dead remembered
          // route → verified replacement) lets a still-stuck initial load
          // reload immediately instead of waiting out the 15 s timeout.
          pipelinedSwitchTick: this.ui.proxySnapshot.pipelinedSwitchTick !== undefined
            ? this.ui.proxySnapshot.pipelinedSwitchTick : 0,
          onRetryProxyGate: (): void => {
            this.coordinator?.retryProxyGate();
          },
          hasReservedNavigation: (): boolean => this.coordinator?.hasReservedWebNavigation() === true,
          onNavigationReady: (): void => { this.coordinator?.resumeWebNavigation(); },
          onOpenProxySettings: (): void => {
            this.onOpenProxySettings();
          },
          topInsetVp: this.topInsetVp,
          bottomInsetVp: this.bottomInsetVp,
          navCommandTick: this.navCommandTick,
          pendingNavCommand: this.pendingNavCommand,
          onControllerReady: (controller: webview.WebviewController, navigate: (url: string) => boolean,
            resumeInitialLoad: () => void, deferNotificationKeyboard: () => void): void => {
            this.coordinator?.attachController(controller, mountKey, navigate, resumeInitialLoad, deferNotificationKeyboard);
          },
          onLoadStateChange: (state: WebLoadState): void => {
            this.onLoadStateChange(state);
            this.coordinator?.noteWebLoadState(state);
          },
          onWebSheetChange: (open: boolean): void => {
            if (mountKey === this.ui.webMountKey) {
              this.onWebSheetChange(open);
            }
          },
          onShowFileSelectorCallback: (event: OnShowFileSelectorEvent): boolean =>
            this.handleFileSelector(event),
          onPermissionRequestCallback: (event: OnPermissionRequestEvent): void => {
            this.coordinator?.handlePermissionRequest(event);
          },
          onWindowNewCallback: (targetUrl: string, isUserTrigger: boolean,
            handler: ControllerHandler): void => this.handleWindowNew(targetUrl, isUserTrigger, handler),
          onContextMenuShowCallback: (event: OnContextMenuShowEvent): boolean =>
            this.handleContextMenu(event),
          onTitleChange: (title: string, scope: NotificationHostScope): void => {
            this.coordinator?.handleTitleChange(title, scope);
          },
          onWebNotificationCallback: (title: string, body: string, tag: string,
            scope: NotificationHostScope): void => {
            this.coordinator?.handleWebNotification(title, body, tag, scope);
          },
          // Live bridge capability probes + cancel sink: the page shim reports
          // the REAL native permission/foreground state and can withdraw a
          // tagged notification via `new Notification(...).close()`.
          isNotificationEnabledProvider: (): boolean =>
            this.coordinator !== null ? this.coordinator.isNotificationEnabled() : true,
          isAppForegroundProvider: (): boolean =>
            this.coordinator !== null ? this.coordinator.isAppForegroundForBridge() : true,
          onWebNotificationCancel: (tag: string, scope: NotificationHostScope): void => {
            this.coordinator?.handleWebNotificationCancel(tag, scope);
          }
        })
      }, (mountKey: string) => mountKey)

      Stack() {
      }
      .width(1)
      .height(1)
      .opacity(0)
      // CRITICAL: pass the @Builder reference itself (not an arrow wrapper).
      // A plain closure loses the builder's binding and the sheet never
      // renders, which made in-app browser links from the 动态 feed dead.
      .bindSheet($$this.oauthVisible, this.oauthSheetBuilder, {
        height: SheetSize.LARGE,
        showClose: false,
        dragBar: true,
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        backgroundColor: this.isDark ? '#171717' : '#FFFFFF',
        radius: SHEET_RADIUS,
        onDisappear: (): void => {
          this.oauthVisible = false;
          this.onOverlayChange(false);
        }
      })

      Stack() {
      }
      .width(1)
      .height(1)
      .opacity(0)
      // P2-4: the invisible popup anchor rides the long-press touch point, so
      // the custom menu opens under the finger rather than the top-left.
      .position({ x: this.menuAnchorX, y: this.menuAnchorY })
      .bindPopup(this.menuVisible, {
        builder: this.contextMenuBuilder,
        placement: Placement.Bottom,
        popupColor: Color.Transparent,
        enableArrow: false,
        onStateChange: (event: PopupVisibilityEvent): void => {
          if (!event.isVisible) {
            this.closeContextMenu();
          }
        }
      })
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.TopStart)
    .backgroundColor(this.shellSurfaceColor())
  }
}

import { router, promptAction } from '@kit.ArkUI';
import { BookSource, SearchBook, BookListRule, SearchRule, ExploreRule, BookInfoRule, TocRule, ContentRule } from '../model/data/Book';
import { AppDatabase, BookSourceImportBatchResult } from '../model/data/AppDatabase';
import { HttpClient, HttpResponse } from '../core/http/HttpClient';
import { RawHttpTextClient } from '../core/http/RawHttpTextClient';
import { SearchCoordinator, SearchProgress, SearchSourceResult } from '../core/book/SearchCoordinator';
import { syncSystemBars } from '../utils/SystemBars';
import { SearchExploreSettingsStore } from '../utils/SearchExploreSettingsStore';
import { ImmersiveBackButton } from '../components/ImmersiveBackButton';
import { AdaptiveSwitch } from '../components/AdaptiveSwitch';
import { BookSourceStageRuntimeHost } from '../components/BookSourceStageRuntimeHost';
import { WebBookFetchRuntimeHost } from '../components/WebBookFetchRuntimeHost';
import picker from '@ohos.file.picker';
import fs from '@ohos.file.fs';
import { util } from '@kit.ArkTS';
import { ThemeRuntime } from '../theme/ThemeRuntime';
import { AppBackgroundLayer } from '../components/AppBackgroundLayer';
import { VerificationSupport } from '../core/http/VerificationSupport';
import { CookieStore } from '../core/http/CookieStore';
import { TlsTrustStore } from '../core/http/TlsTrustStore';
import { BookSourceGroupStore } from '../utils/BookSourceGroupStore';
import { RuleSubscriptionStore, RULE_SUB_TYPE_BOOK_SOURCE } from '../utils/RuleSubscriptionStore';
import { BookSourceCheckOptions, BookSourceCheckOptionsStore } from '../utils/BookSourceCheckOptionsStore';
import { BookSourceCheckReport, BookSourceCheckReportStore } from '../utils/BookSourceCheckReportStore';
import { BookSourceDomainCheck } from '../core/book/BookSourceDomainCheck';
import { ResponsiveManagerListLayout } from '../utils/ResponsiveManagerListLayout';
import { SystemDialogSession } from '../utils/SystemDialogSession';
import deviceInfo from '@ohos.deviceInfo';
import { HdsListItem, HdsSwipeActionOptions } from '@kit.UIDesignKit';
import { SelectMenuMaterialModifier } from '../components/SelectMenuMaterialModifier';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import { VirtualListScrollbar } from '../utils/VirtualListScrollbar';
import { WebRuntimeAvailability } from '../utils/WebRuntimeAvailability';
import { common, WantAgent, wantAgent } from '@kit.AbilityKit';
import { request } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import commonEventManager from '@ohos.commonEventManager';
import { BookSourceLoginItem, BookSourceScriptRunner } from '../core/book/BookSourceScriptRunner';
import { BookSourceLoginWebRuntime, LoginCookieOperation, LoginRuntimeStep } from '../core/book/BookSourceLoginWebRuntime';
import { BookSourceLoginCrypto } from '../core/book/BookSourceLoginCrypto';
import { BookSourceExecutionJournal } from '../core/book/BookSourceExecutionJournal';
import {
  BookSourceRuntimeRouter,
  SourceRuntimeDecision,
  SourceRuntimeStage
} from '../core/book/BookSourceRuntimeRouter';
import { AnalyzeUrl } from '../core/rule/AnalyzeUrl';
import { ExploreResultCache } from '../utils/ExploreResultCache';
import {
  ExploreReadingValidationProgress,
  ExploreReadingValidationResult,
  ExploreReadingValidator
} from '../core/book/ExploreReadingValidator';
import { HdsFeedback } from '../utils/HdsFeedback';

const BOOK_SOURCE_IMPORT_FILE_LIMIT_BYTES = 25 * 1024 * 1024;
const BOOK_SOURCE_IMPORT_TIMEOUT_MS = 20000;
// 大书源包（5-10MB）弱网传输预算：连接仍 20s 快速失败，读取/下载等待放宽到 60s。
const BOOK_SOURCE_IMPORT_TRANSFER_TIMEOUT_MS = 60000;
const BOOK_SOURCE_WEB_IMPORT_RETRY_COUNT = 3;
const BOOK_SOURCE_CHECK_KEYWORD = '斗破苍穹';
const BOOK_SOURCE_CHECK_CANCEL_EVENT: string = 'com.legado.harmony.action.BOOK_SOURCE_CHECK_CANCEL';
const BOOK_SOURCE_CHECK_NOTIFICATION_INTERVAL_MS: number = 1000;
const BOOK_SOURCE_CHECK_NOTIFICATION_ID: number = 2701;

class BookSourceListDataSource implements IDataSource {
  private sources: BookSource[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number { return this.sources.length; }
  getData(index: number): BookSource { return this.sources[index]; }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index = this.listeners.indexOf(listener);
    if (index >= 0) this.listeners.splice(index, 1);
  }

  replace(sources: BookSource[], force: boolean = false): void {
    if (!force && this.sources.length === sources.length &&
      this.sources.every((source: BookSource, index: number) => source === sources[index])) return;
    this.sources = [...sources];
    for (const listener of this.listeners) listener.onDataReloaded();
  }
}

/**
 * 导入预览列表的数据源。
 * 导入包动辄上千条，ForEach 会把每一行都建成真实节点（2595 行 ≈ 2 万节点），
 * 主线程要几百毫秒到数秒才能建完，所以这里必须走 LazyForEach 按需构建。
 */
class ImportPreviewListDataSource implements IDataSource {
  private sources: BookSource[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number { return this.sources.length; }
  getData(index: number): BookSource { return this.sources[index]; }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index = this.listeners.indexOf(listener);
    if (index >= 0) this.listeners.splice(index, 1);
  }

  replace(sources: BookSource[]): void {
    this.sources = sources;
    for (const listener of this.listeners) listener.onDataReloaded();
  }
}

class BookSourceCheckUiUpdate {
  bookSourceUrl: string = '';
  validationStatus: number = BookSource.VALIDATION_UNCHECKED;
  detail: string = '';
}

/** 域名探测并发度。串行探测时每个失联源要吃满 15s 连接超时，几百个源能把校验拖到小时级；
 *  32 路在飞远低于搜索链路 128 的 HTTP 上限，失联源成批并行超时，整体耗时从 O(N×超时) 降到 O(N/32×超时)。 */
const BOOK_SOURCE_DOMAIN_PROBE_CONCURRENCY: number = 32;

/** 域名探测轮次的共享游标/计数：多个 worker 按下标取活，完成后累加进度。 */
class BookSourceDomainProbeState {
  total: number = 0;
  nextIndex: number = 0;
  done: number = 0;
  reachable: BookSource[] = [];
}

@Entry
@Component
struct BookSourcePage {
  @StorageLink('appDarkMode') appDarkMode: boolean = false;
  @StorageLink('themeRevision') themeRevision: number = 0;
  @StorageLink('appLightAccentColor') appLightAccentColor: string = '#007DFF';
  @StorageLink('appDarkAccentColor') appDarkAccentColor: string = '#4E9BFF';
  @StorageLink('appLightButtonColor') appLightButtonColor: string = '#007DFF';
  @StorageLink('appDarkButtonColor') appDarkButtonColor: string = '#3F8CFF';
  @StorageProp('statusBarHeight') statusBarHeight: number = 0;
  @StorageProp('navBarHeight') navBarHeight: number = 0;
  @StorageLink('pendingBookSourceImportNonce') @Watch('onPendingBookSourceImportChanged')
  pendingBookSourceImportNonce: number = 0;
  @StorageLink('bookSourceCheckOpenNonce') @Watch('onBookSourceCheckOpenRequested')
  bookSourceCheckOpenNonce: number = 0;
  @State allSources: BookSource[] = [];
  @State sources: BookSource[] = [];
  @State visibleSources: BookSource[] = [];
  private sourceListDataSource: BookSourceListDataSource = new BookSourceListDataSource();
  @State sourceListViewportHeight: number = 0;
  @State sourceFirstVisibleIndex: number = 0;
  @State sourceVisibleItemCount: number = 1;
  @State sourceScrollbarDragging: boolean = false;
  @State sourceScrollbarDragOffset: number = 0;
  @State sourceGroups: string[] = [];
  @State isLoading: boolean = false;
  @State searchText: string = '';
  /** 已选中的分组；空数组表示「全部」。支持多选，`__ungrouped__` 表示未分组。 */
  @State activeSourceGroups: string[] = [];
  private sourceFilterDialogSession: SystemDialogSession = new SystemDialogSession();
  private importSourceSelectionDialogSession: SystemDialogSession = new SystemDialogSession();
  private sourceDeleteDialogSession: SystemDialogSession = new SystemDialogSession();
  private renameSourceGroupDialogSession: SystemDialogSession = new SystemDialogSession();
  private deleteSourceGroupDialogSession: SystemDialogSession = new SystemDialogSession();
  private addSourceGroupDialogSession: SystemDialogSession = new SystemDialogSession();
  private sourceGroupManagerDialogSession: SystemDialogSession = new SystemDialogSession();
  private deleteSelectedSourceGroupsDialogSession: SystemDialogSession = new SystemDialogSession();
  @State @Watch('onSystemDialogFlagChanged') showSourceFilterDialog: boolean = false;
  @State sourceEnabledFilter: string = 'all';
  @State sourceExplorePageFilter: string = 'all';
  @State sourceExploreEnabledFilter: string = 'all';
  @State sourceLoginFilter: string = 'all';
  @State sourceValidationFilter: string = 'all';
  @State sourceSortMode: string = 'custom';
  @State showAddDialog: boolean = false;
  @State showImportUrlDialog: boolean = false;
  @State @Watch('onSystemDialogFlagChanged') showImportSourceSelectionDialog: boolean = false;
  @State pendingImportSources: BookSource[] = [];
  @State selectedImportSourceUrls: string[] = [];
  /** 导入预览的搜索词；支持 `group:分组名` 前缀，与 Android 的筛选语法一致。 */
  @State importPreviewKeyword: string = '';
  /** 过滤后的预览行（LazyForEach 的数据源），随搜索词变化重建。 */
  private importPreviewListDataSource: ImportPreviewListDataSource = new ImportPreviewListDataSource();
  /**
   * 每个待导入书源的判定结果（新增/更新/已有），在打开弹窗与改搜索词时算一次。
   * 之前是每渲染一行都去 allSources 里线性找一遍，上千条导入会把主线程卡死。
   */
  private importPreviewStateByUrl: Map<string, string> = new Map<string, string>();
  @State importPreviewNewCount: number = 0;
  @State importPreviewUpdateCount: number = 0;
  @State importPreviewExistingCount: number = 0;
  // URL 导入队列：导入进行中允许继续录入，依次自动处理，不阻塞批量导入。
  @State pendingImportUrls: string[] = [];
  // 当前正在通过 URL 导入的地址：用于拦截同一地址的重复提交。
  private currentImportUrl: string = '';
  @State selectionMode: boolean = false;
  @State selectedSourceUrls: string[] = [];
  @State showBatchDeleteDialog: boolean = false;
  @State showGroupDialog: boolean = false;
  @State showMoreActionDialog: boolean = false;
  @State showSourceActionDialog: boolean = false;
  @State showSourceLoginUiDialog: boolean = false;
  @State sourceLoginItems: BookSourceLoginItem[] = [];
  @State isExecutingLoginAction: boolean = false;
  @State loginRuntimeActive: boolean = false;
  @State @Watch('onSystemDialogFlagChanged') showSourceDeleteDialog: boolean = false;
  @State showSourceGroupToolsMenu: boolean = false;
  @State showSourceGroupActionMenu: boolean = false;
  @State @Watch('onSystemDialogFlagChanged') showRenameSourceGroupDialog: boolean = false;
  @State @Watch('onSystemDialogFlagChanged') showDeleteSourceGroupDialog: boolean = false;
  @State @Watch('onSystemDialogFlagChanged') showAddSourceGroupDialog: boolean = false;
  @State @Watch('onSystemDialogFlagChanged') showSourceGroupManagerDialog: boolean = false;
  @State @Watch('onSystemDialogFlagChanged') showDeleteSelectedSourceGroupsDialog: boolean = false;
  @State selectedManagedSourceGroups: string[] = [];
  @State pendingSourceGroup: string = '';
  @State renameSourceGroupInput: string = '';
  @State newSourceGroupInput: string = '';
  @State actionSourceUrl: string = '';
  @State actionSourceDetail: BookSource | null = null;
  @State contextMenuX: number = 16;
  @State contextMenuY: number = 96;
  @State contextViewportWidth: number = 360;
  @State contextViewportHeight: number = 720;
  @State groupNameInput: string = '';
  @State groupActionSourceUrl: string = '';
  @State draggingSourceUrl: string = '';
  @State importUrl: string = '';
  @State isImporting: boolean = false;
  @State isBatchOperating: boolean = false;
  @State batchOperationText: string = '正在操作书源...';
  @State showCheckDialog: boolean = false;
  @State showCheckOptionsDialog: boolean = false;
  @State isCheckingSources: boolean = false;
  @State checkDone: number = 0;
  @State checkTotal: number = 0;
  @State checkOkCount: number = 0;
  @State checkFailedCount: number = 0;
  @State checkNoResultCount: number = 0;
  @State checkNeedVerificationCount: number = 0;
  @State checkTemporaryErrorCount: number = 0;
  @State checkBadUrls: string[] = [];
  @State checkResultDetails: string[] = [];
  @State checkTlsTrustHosts: string[] = [];
  @State checkTlsRetrySourceUrls: string[] = [];
  @State checkStatus: string = '';
  @State checkInvalidAction: string = 'none';
  @State checkValidationMode: string = 'search';
  /** 校验配置（环节开关 + 超时）持久化在 BookSourceCheckOptionsStore，这里是当前快照。 */
  @State checkOptions: BookSourceCheckOptions = new BookSourceCheckOptions();
  /** 已落盘的历史校验收据，按 URL 索引后给列表项做「上次为什么失败」提示。 */
  @State checkReportList: BookSourceCheckReport[] = [];
  @State showCheckReportDialog: boolean = false;
  /** 校验详情弹窗对应的书源；与 actionSourceUrl 解耦，因为关闭操作菜单时会清空后者。 */
  @State checkReportSourceUrl: string = '';
  @State checkAutoHandledCount: number = 0;
  @State checkBackgroundMode: boolean = false;
  @State webImportActive: boolean = false;
  private sourceListScroller: Scroller = new Scroller();
  private sourceScrollbarPointerAnchor: number = 0;
  private sourceScrollbarPendingIndex: number = -1;
  private sourceScrollbarUpdateTimer: number = -1;
  private hasShownOnce: boolean = false;
  private sourceOrderSaving: boolean = false;
  private checkCoordinator: SearchCoordinator | null = null;
  private checkExploreValidator: ExploreReadingValidator | null = null;
  private checkTaskSerial: number = 0;
  private checkNotificationLastAt: number = 0;
  private checkBackgroundRunning: boolean = false;
  private checkCancelAgent: WantAgent | null = null;
  private checkCancelSubscriber: commonEventManager.CommonEventSubscriber | null = null;
  private checkUiUpdates: BookSourceCheckUiUpdate[] = [];
  /** 本轮校验产生、尚未落盘的收据；结束时一次性 upsert。 */
  private pendingCheckReports: BookSourceCheckReport[] = [];
  private checkUiFlushTimer: number = -1;
  private searchDebounceTimer: number = -1;
  private pageVisible: boolean = true;
  private selectedSourceUrlsSnapshot: string[] = [];
  private selectedSourceUrlLookup: Set<string> = new Set<string>();
  private sourceSelectionAreas: Map<string, number[]> = new Map<string, number[]>();
  private sourceDragVisited: Set<string> = new Set<string>();
  private sourceDragSelectValue: boolean = true;
  private sourceSelectionDragging: boolean = false;
  private sourceSelectionLastX: number = 0;
  private sourceSelectionLastY: number = 0;
  private sourceSelectionAutoScrollId: number = -1;
  private sourceSelectionAutoDirection: number = 0;
  private sourceSelectionViewportTop: number = 0;
  private sourceSelectionViewportBottom: number = 0;
  private sourceSelectionSuppressClickUntil: number = 0;
  private webImportController: webview.WebviewController = new webview.WebviewController();
  private webImportTargetUrl: string = '';
  private webImportStarted: boolean = false;
  private webImportResolve: ((value: string) => void) | null = null;
  private webImportReject: ((reason: Error) => void) | null = null;
  private webImportTimeoutId: number = -1;
  private webImportDownloadDelegate: webview.WebDownloadDelegate | null = null;
  private webImportDownloadItem: webview.WebDownloadItem | null = null;
  private webImportDownloadPath: string = '';
  private loginRuntimeController: webview.WebviewController = new webview.WebviewController();
  private loginRuntimeSource: BookSource | null = null;
  private loginRuntimeBaseSource: BookSource | null = null;
  private loginRuntimeAction: string = '';
  private loginRuntimeJournal: BookSourceExecutionJournal = new BookSourceExecutionJournal();
  private loginRuntimeDecision: SourceRuntimeDecision | null = null;
  private loginRuntimeCookies: Record<string, string> = {};
  private loginRuntimeCookieUrls: string[] = [];
  private loginRuntimeRequestCount: number = 0;
  private loginRuntimeFixedNow: number = 0;
  private loginRuntimeRandomSeed: number = 1;
  private loginRuntimeCookieSnapshots: Record<string, string> = {};
  private loginRuntimeAwaitingBrowser: boolean = false;
  private loginRuntimeBrowserToken: string = '';
  private loginRuntimeBrowserUrl: string = '';
  private loginRuntimeStepRunning: boolean = false;
  private loginRuntimeReady: boolean = false;
  private loginRuntimeResolve: ((value: LoginRuntimeStep) => void) | null = null;
  private loginRuntimeReject: ((reason: Error) => void) | null = null;
  private loginRuntimeTimeoutId: number = -1;
  private loginRuntimeWebViewPageResolve: (() => void) | null = null;
  private pendingOpenLoginSourceUrl: string = '';
  private pendingOpenLoginHandled: boolean = false;

  aboutToAppear() {
    this.syncBars();
    this.checkOptions = BookSourceCheckOptionsStore.current();
    this.checkValidationMode = this.checkOptions.mode;
    this.checkInvalidAction = this.checkOptions.mode === 'exploreReading' ? 'none' : this.checkOptions.invalidAction;
    this.loadCheckReports();
    const params = router.getParams() as Record<string, string>;
    this.pendingOpenLoginSourceUrl = params ? String(params['openLoginSourceUrl'] || '').trim() : '';
    this.pendingOpenLoginHandled = false;
    this.loadSources().then(() => {
      return this.openPendingReaderSourceLogin();
    }).catch((error: Error) => {
      console.warn('从阅读页打开书源登录失败:', error);
    });
    this.handlePendingBookSourceImport();
    this.ensureBookSourceCheckCancelSubscriber();
    this.resumeLoginRuntimeBrowserAwait();
  }

  aboutToDisappear(): void {
    this.stopSourceSelectionAutoScroll();
    if (this.searchDebounceTimer >= 0) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = -1;
    }
    this.finishWebImport('', '网页取数已取消');
    if (!this.loginRuntimeAwaitingBrowser) {
      this.finishLoginRuntime(null, '登录动作已取消');
    }
    if (!this.isCheckingSources) {
      this.releaseBookSourceCheckCancelSubscriber();
    }
  }

  onPendingBookSourceImportChanged(): void {
    this.handlePendingBookSourceImport();
  }

  onBookSourceCheckOpenRequested(): void {
    if (this.isCheckingSources || this.checkBackgroundMode) {
      this.showCheckDialog = true;
    }
  }

  onPageShow(): void {
    this.pageVisible = true;
    this.syncBars();
    this.resumeLoginRuntimeBrowserAwait();
    this.handlePendingBookSourceImport();
    if (!this.hasShownOnce) {
      this.hasShownOnce = true;
      return;
    }
    this.refreshSources();
  }

  onPageHide(): void {
    this.stopSourceSelectionAutoScroll();
    this.pageVisible = false;
    if (!this.isCheckingSources) {
      this.releaseBookSourceCheckCancelSubscriber();
    }
  }

  async refreshSources(): Promise<void> {
    await this.loadSources();
  }

  async loadSources() {
    this.isLoading = true;
    try {
      const db = AppDatabase.getInstance();
      await db.initWithContext(getContext(this));
      this.allSources = await db.getBookSourceSummaries();
      this.sourceGroups = await BookSourceGroupStore.load(getContext(this), this.sourceGroupsFromSources());
      this.ensureActiveSourceGroup();
      this.applySourceFilters();
    } catch (e) {
      console.error('加载书源失败:', e);
    } finally {
      this.isLoading = false;
    }
  }

  loadCheckReports(): void {
    BookSourceCheckReportStore.load(getContext(this)).then((reports: BookSourceCheckReport[]) => {
      this.checkReportList = reports;
    }).catch((error: Error) => {
      console.warn('加载书源校验收据失败:', error);
    });
  }

  /** 上次校验留下的失败原因；通过或未校验时返回空串，避免列表噪音。 */
  lastCheckMessage(bookSourceUrl: string): string {
    if (!bookSourceUrl) {
      return '';
    }
    for (const report of this.checkReportList) {
      if (report.bookSourceUrl === bookSourceUrl) {
        return report.status === BookSource.VALIDATION_PASSED ||
          report.status === BookSource.VALIDATION_UNCHECKED ? '' : report.message;
      }
    }
    return '';
  }

  lastCheckTime(bookSourceUrl: string): number {
    for (const report of this.checkReportList) {
      if (report.bookSourceUrl === bookSourceUrl) {
        return report.checkedAt;
      }
    }
    return 0;
  }

  formatCheckReportTime(timestamp: number): string {
    if (!timestamp || timestamp <= 0) {
      return '';
    }
    const date = new Date(timestamp);
    const pad = (value: number): string => value < 10 ? `0${value}` : `${value}`;
    return `${date.getMonth() + 1}月${date.getDate()}日 ${pad(date.getHours())}:${pad(date.getMinutes())}`;
  }

  checkReportFor(bookSourceUrl: string): BookSourceCheckReport | null {
    if (!bookSourceUrl) {
      return null;
    }
    for (const report of this.checkReportList) {
      if (report.bookSourceUrl === bookSourceUrl) {
        return report;
      }
    }
    return null;
  }

  checkReportSourceName(): string {
    const url = this.checkReportSourceUrl;
    for (const source of this.allSources) {
      if (source.bookSourceUrl === url) {
        return source.bookSourceName || url;
      }
    }
    return url;
  }

  openCheckReportDialog(): void {
    const targetUrl = this.actionSourceUrl;
    const report = this.checkReportFor(targetUrl);
    this.closeSourceActions();
    if (!report) {
      HdsFeedback.showToast('暂无校验记录');
      return;
    }
    this.checkReportSourceUrl = targetUrl;
    this.showCheckReportDialog = true;
  }

  closeCheckReportDialog(): void {
    this.showCheckReportDialog = false;
    this.checkReportSourceUrl = '';
  }

  async openPendingReaderSourceLogin(): Promise<void> {
    if (this.pendingOpenLoginHandled || !this.pendingOpenLoginSourceUrl) return;
    this.pendingOpenLoginHandled = true;
    const sourceUrl = this.pendingOpenLoginSourceUrl;
    this.pendingOpenLoginSourceUrl = '';
    const source = await AppDatabase.getInstance().getBookSource(sourceUrl);
    if (!source || !this.sourceNeedsLogin(source)) {
      HdsFeedback.showToast('未找到可用的书源登录配置');
      return;
    }
    this.actionSourceUrl = source.bookSourceUrl;
    this.actionSourceDetail = source;
    await this.openActionSourceLogin();
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      AppBackgroundLayer()
      WebBookFetchRuntimeHost()
      Column() {
        Column() {
          Row() {
            TextInput({ placeholder: '搜索书源', text: this.searchText })
              .layoutWeight(1)
              .height(40)
              .borderRadius(20)
              .backgroundColor(this.glassInputColor())
              .border({ width: ThemeRuntime.glassBorderWidth(), color: this.glassBorderColor() })
              .shadow({ radius: ThemeRuntime.glassShadowRadius(), color: this.glassShadowColor(), offsetX: ThemeRuntime.glassShadowOffsetX(), offsetY: ThemeRuntime.glassShadowOffsetY() })
              .fontColor(this.primaryTextColor())
              .placeholderColor(this.placeholderTextColor())
              .padding({ left: 16, right: 16 })
              .onChange((value: string) => {
                this.searchText = value;
                this.scheduleSourceSearch();
              })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })

          if (!this.selectionMode) {
            this.sourceGroupBar()
          }

          if (this.selectionMode) {
            Row() {
              Text(this.isAllSelected() ? '☑' : '☐')
                .fontSize(20)
                .fontColor(this.accentColor())
                .width(28)
                .textAlign(TextAlign.Center)
                .onClick(() => {
                  if (this.isBatchOperating) {
                    return;
                  }
                  this.toggleAllSources();
                })

              Text(`已选择 ${this.selectedSourceUrls.length}/${this.allSources.length}`)
                .fontSize(14)
                .fontColor(this.secondaryTextColor())
                .margin({ left: 8 })
                .layoutWeight(1)

              Text(this.isAllSelected() ? '取消全选' : '全选')
                .fontSize(14)
                .fontColor(this.isBatchOperating ? this.subTextColor() : this.accentColor())
                .onClick(() => {
                  if (this.isBatchOperating) {
                    return;
                  }
                  this.toggleAllSources();
                })
            }
            .width('100%')
            .height(42)
            .padding({ left: 16, right: 16 })
          }
        }
        .width('100%')
        .backgroundColor(ThemeRuntime.topBarColor(this.appDarkMode))
        .backdropBlur(ThemeRuntime.topBarBlur())
        .zIndex(2)

        if (this.isLoading) {
          Column() {
            LoadingProgress()
              .width(40)
              .height(40)
            Text('加载中...')
              .fontSize(14)
              .fontColor(this.subTextColor())
              .margin({ top: 8 })
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
        } else if (this.sources.length === 0) {
          Column() {
            Text(this.emptySourceTitle())
              .fontSize(16)
              .fontColor(this.subTextColor())
            Text(this.emptySourceDescription())
              .fontSize(14)
              .fontColor(this.subTextColor())
              .margin({ top: 8 })
            if (this.emptySourceActionLabel()) {
              Button(this.emptySourceActionLabel(), { type: ButtonType.Normal })
                .height(40)
                .borderRadius(20)
                .padding({ left: 22, right: 22 })
                .margin({ top: 18 })
                .backgroundColor(this.buttonColor())
                .fontColor('#FFFFFF')
                .onClick(() => this.runEmptySourceAction())
            }
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
        } else {
          Stack({ alignContent: Alignment.TopEnd }) {
            List({ space: 8, scroller: this.sourceListScroller }) {
            ForEach(this.sourceListSpacerKeys(), (_spacerKey: string) => {
              ListItem() {
                Row()
                  .height(this.sourceListTopInset())
                  .hitTestBehavior(HitTestMode.None)
              }
            }, (spacerKey: string) => spacerKey)

            LazyForEach(this.currentSourceListDataSource(), (source: BookSource) => {
              if (deviceInfo.sdkApiVersion >= 26) {
                HdsListItem({
                  customItemBuilder: () => {
                    this.sourceSwipeCard(source)
                  },
                  swipeActionOptions: this.sourceSwipeActions(source)
                })
              }
              if (deviceInfo.sdkApiVersion < 26) {
              ListItem() {
                Row() {
                  if (this.selectionMode) {
                    this.sourceSelectionSafeArea(source)
                  }

                  if (!this.selectionMode) {
                    Stack({ alignContent: Alignment.Center }) {
                      Text('☰')
                        .fontSize(18)
                        .fontColor(this.subTextColor())
                    }
                    .width(52)
                    .height(56)
                    .margin({ left: -8, right: 4 })
                    .hitTestBehavior(HitTestMode.Transparent)
                    .accessibilityText(`长按拖动排序：${source.bookSourceName}`)
                  }

                  Column() {
                    Row() {
                      Text(source.bookSourceName)
                        .fontSize(16)
                        .fontWeight(FontWeight.Bold)
                        .fontColor(this.primaryTextColor())
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)

                      if (source.isPinned) {
                        this.sourceStatusIcon($r('sys.symbol.pin'), this.accentColor(), '已置顶')
                      }
                      if (this.isSourceAtBottom(source)) {
                        this.sourceOrderStatusBadge('尾', '已置尾')
                      }

                      if (source.bookSourceGroup) {
                        Text(source.bookSourceGroup)
                          .fontSize(11)
                          .fontColor(this.accentColor())
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ maxWidth: 72 })
                          .padding({ left: 7, right: 7, top: 3, bottom: 3 })
                          .backgroundColor(this.inputColor())
                          .borderRadius(4)
                          .margin({ left: 6 })
                      }

                      if (this.sourceNeedsLogin(source)) {
                        this.sourceLoginStatusBadge(
                          this.sourceLoggedIn(source) ? this.successColor() : this.dangerColor(),
                          this.sourceLoggedIn(source) ? '已登录' : '未登录')
                      }
                      if (source.isLocked) {
                        this.sourceStatusIcon($r('sys.symbol.lock'), this.accentColor(), '已锁定')
                      }
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    Row({ space: 7 }) {
                      this.sourceValidationStatusBadge(source.validationStatus)
                      Text(source.bookSourceUrl)
                        .fontSize(12)
                        .fontColor(this.subTextColor())
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                    }
                    .width('100%')
                    .margin({ top: 4 })
                    .alignItems(VerticalAlign.Center)

                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)
                  .gesture(
                    LongPressGesture({ repeat: false })
                      .onAction((event: GestureEvent) => {
                        if (!this.selectionMode && !this.isBatchOperating) {
                          this.openSourceActions(source, event);
                        }
                      })
                  )

                  if (this.selectionMode) {
                    Column() {
                      Text(source.enabled ? '已启用' : '已禁用')
                        .fontSize(12)
                        .fontColor(source.enabled ? this.successColor() : this.subTextColor())
                      Text(source.enabledExplore ? '发现已启用' : '发现已禁用')
                        .fontSize(12)
                        .fontColor(source.enabledExplore ? this.successColor() : this.subTextColor())
                        .margin({ top: 4 })
                    }
                    .alignItems(HorizontalAlign.End)
                  }
                }
                .width('100%')
                .padding(12)
                .backgroundColor(this.glassCardColor())
                .borderRadius(8)
                .border({ width: ThemeRuntime.glassBorderWidth(), color: this.glassBorderColor() })
                .shadow({ radius: ThemeRuntime.glassShadowRadius(), color: this.glassShadowColor(), offsetX: ThemeRuntime.glassShadowOffsetX(), offsetY: ThemeRuntime.glassShadowOffsetY() })
                .opacity(source.enabled ? 1 : 0.62)
                .onClick(() => {
                  if (this.isBatchOperating) {
                    return;
                  }
                  if (this.selectionMode) {
                    if (Date.now() < this.sourceSelectionSuppressClickUntil) return;
                    this.toggleSourceSelected(source.bookSourceUrl);
                  }
                })
              }
              .width('100%')
              .borderRadius(8)
              .clip(true)
              .onAreaChange((_oldValue: Area, area: Area) => {
                if (this.selectionMode) this.rememberSourceSelectionArea(source.bookSourceUrl, area);
              })
              .swipeAction(this.selectionMode || source.isLocked ? {} : {
                end: {
                  builder: () => {
                    this.sourceFallbackSwipeActions(source)
                  },
                  actionAreaDistance: 128,
                  onAction: () => {
                    if (!this.selectionMode && !this.isBatchOperating) this.deleteSourceFromSwipe(source);
                  }
                },
                edgeEffect: SwipeEdgeEffect.Spring
              })
              }
            }, (source: BookSource) => this.sourceListItemKey(source))

            ForEach(this.sourceListSpacerKeys(), (_spacerKey: string) => {
              ListItem() {
                Row()
                  .height(this.sourceListBottomInset())
                  .hitTestBehavior(HitTestMode.None)
              }
            }, (spacerKey: string) => `${spacerKey}_bottom`)
            }
            .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
            .width('100%')
            .height('100%')
            .padding({ left: 16, right: 16 })
            .lanes(ResponsiveManagerListLayout.laneCount(this.contextViewportWidth),
              ResponsiveManagerListLayout.gutter(this.contextViewportWidth))
            .scrollBar(BarState.Off)
            .cachedCount(8)
            .clip(true)
            .onScrollIndex((start: number, end: number) => {
              // 顶部 spacer 按列数占满一整行，源条目索引 = ListItem 索引 - 列数（单列时退化为 -1）。
              this.sourceFirstVisibleIndex = Math.max(0, start - this.sourceListLaneCount());
              this.sourceVisibleItemCount = Math.max(1, end - start + 1);
            })
            .onItemDragStart((_event: ItemDragInfo, itemIndex: number) => {
              const sourceIndex = itemIndex - this.sourceListLaneCount();
              this.draggingSourceUrl = !this.selectionMode && sourceIndex >= 0 &&
                sourceIndex < this.visibleSources.length ? this.visibleSources[sourceIndex].bookSourceUrl : '';
              return this.sourceDragPreview;
            })
            .onItemDrop((_event: ItemDragInfo, itemIndex: number, insertIndex: number, isSuccess: boolean) => {
              if (isSuccess && this.draggingSourceUrl) {
                const laneCount = this.sourceListLaneCount();
                this.moveVisibleSourceTo(itemIndex - laneCount, Math.max(0, insertIndex - laneCount));
              }
              this.draggingSourceUrl = '';
            })

            this.sourceVirtualScrollbar()
          }
          .width('100%')
          .layoutWeight(1)
          .margin({ top: -this.sourceListTopInset() })
          .zIndex(0)
          .onAreaChange((_oldValue: Area, newValue: Area) => {
            this.sourceListViewportHeight = Number(newValue.height);
            this.sourceSelectionViewportTop = Number(newValue.globalPosition.y);
            this.sourceSelectionViewportBottom = this.sourceSelectionViewportTop + Number(newValue.height);
          })
        }

        if (this.selectionMode) {
          Row() {
            Button('启用')
              .layoutWeight(1)
              .height(42)
              .enabled(this.selectedSourceUrls.length > 0 && !this.isBatchOperating)
              .backgroundColor(this.buttonColor())
              .fontColor('#FFFFFF')
              .onClick(() => {
                this.batchSetEnabled(true);
              })

            Button('禁用')
              .layoutWeight(1)
              .height(42)
              .margin({ left: 8 })
              .enabled(this.selectedSourceUrls.length > 0 && !this.isBatchOperating)
              .backgroundColor(this.inputColor())
              .fontColor(this.primaryTextColor())
              .onClick(() => {
                this.batchSetEnabled(false);
              })

            Button('分组')
              .layoutWeight(1)
              .height(42)
              .margin({ left: 8 })
              .enabled(this.selectedSourceUrls.length > 0 && !this.isBatchOperating)
              .backgroundColor(this.inputColor())
              .fontColor(this.primaryTextColor())
              .onClick(() => {
                this.groupNameInput = this.commonSelectedGroupName();
                this.showGroupDialog = true;
              })

            Button('更多')
              .layoutWeight(1)
              .height(42)
              .margin({ left: 8 })
              .enabled(this.selectedSourceUrls.length > 0 && !this.isBatchOperating)
              .backgroundColor(this.inputColor())
              .fontColor(this.primaryTextColor())
              .onClick(() => {
                this.showMoreActionDialog = true;
              })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 10, bottom: 12 })
          .backgroundColor(this.glassCardColor())
          .border({ width: ThemeRuntime.glassBorderWidth(), color: this.glassBorderColor() })
        }
      }
      .width('100%')
      .height('100%')
      .padding({ top: 56 + this.statusBarHeight })
      .backgroundColor(this.pageColorBehind())

      this.bookSourceTitleBar()

      if (!this.selectionMode && !this.showAddDialog && !this.isImporting && !this.isBatchOperating) {
        this.addSourceFloatingButton()
      }

      if (this.showAddDialog) {
        this.addSourceDropdown()
      }

      if (this.showImportUrlDialog) {
        Column() {
          Column() {
            Text('从URL导入')
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.primaryTextColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 16 })

            TextInput({ placeholder: '请输入书源URL', text: this.importUrl })
              .width('100%')
              .height(48)
              .borderRadius(8)
              .backgroundColor(this.inputColor())
              .fontColor(this.primaryTextColor())
              .placeholderColor(this.placeholderTextColor())
              .padding({ left: 12, right: 12 })
              .margin({ bottom: 16 })
              .onChange((value: string) => {
                this.importUrl = value;
              })

            if (this.isImporting) {
              Row() {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color(this.accentColor())

                Text(this.importUrlStatusText())
                  .fontSize(12)
                  .fontColor(this.subTextColor())
                  .margin({ left: 8 })
              }
              .width('100%')
              .margin({ bottom: 14 })
            }

            Row() {
              Button('取消')
                .width('45%')
                .height(44)
                .backgroundColor(this.inputColor())
                .fontColor(this.primaryTextColor())
                .onClick(() => {
                  this.showImportUrlDialog = false;
                  this.importUrl = '';
                })

              Button(this.importConfirmButtonLabel())
                .width('45%')
                .height(44)
                .backgroundColor(this.buttonColor())
                .fontColor('#FFFFFF')
                .onClick(() => {
                  this.importFromUrl();
                })
            }
            .width('100%')
            .justifyContent(FlexAlign.SpaceBetween)
          }
          .width('90%')
          .padding(24)
          .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
          .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
          .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
          .border({ width: ThemeRuntime.glassBorderWidth('overlay'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
          .shadow({ radius: ThemeRuntime.glassShadowRadius('overlay'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'overlay'), offsetX: ThemeRuntime.glassShadowOffsetX('overlay'), offsetY: ThemeRuntime.glassShadowOffsetY('overlay') })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.scrimColor())
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.showImportUrlDialog = false;
        })
      }


      if (this.showBatchDeleteDialog) {
        Column() {
          Column() {
            Text('确认删除')
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.primaryTextColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 12 })

            Text(`确定删除已选择的 ${this.selectedSourceUrls.length} 个书源吗？删除后不可恢复。`)
              .fontSize(15)
              .fontColor(this.secondaryTextColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 20 })

            Row() {
              Button('取消')
                .width('45%')
                .height(44)
                .backgroundColor(this.inputColor())
                .fontColor(this.primaryTextColor())
                .onClick(() => {
                  this.showBatchDeleteDialog = false;
                })

              Button('删除')
                .width('45%')
                .height(44)
                .backgroundColor(this.dangerColor())
                .onClick(() => {
                  this.showBatchDeleteDialog = false;
                  this.batchDeleteSelectedSources();
                })
            }
            .width('100%')
            .justifyContent(FlexAlign.SpaceBetween)
          }
          .width('85%')
          .padding(24)
          .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
          .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
          .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
          .border({ width: ThemeRuntime.glassBorderWidth('overlay'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
          .shadow({ radius: ThemeRuntime.glassShadowRadius('overlay'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'overlay'), offsetX: ThemeRuntime.glassShadowOffsetX('overlay'), offsetY: ThemeRuntime.glassShadowOffsetY('overlay') })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.scrimColor())
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.showBatchDeleteDialog = false;
        })
      }

      if (this.showGroupDialog) {
        Column() {
          Column() {
            Text('设置书源分组')
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.primaryTextColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 12 })

            Text(this.groupActionSourceUrl ? `书源：${this.actionGroupingSourceName()}` :
              `已选择 ${this.selectedSourceUrls.length} 个书源`)
              .fontSize(13)
              .fontColor(this.subTextColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 14 })

            TextInput({ placeholder: '输入新分组名称，留空为未分组', text: this.groupNameInput })
              .width('100%')
              .height(44)
              .borderRadius(8)
              .backgroundColor(this.inputColor())
              .fontColor(this.primaryTextColor())
              .placeholderColor(this.placeholderTextColor())
              .padding({ left: 12, right: 12 })
              .onChange((value: string) => {
                this.groupNameInput = value;
              })

            if (this.getSourceGroups().length > 0) {
              Scroll() {
                Flex({ wrap: FlexWrap.Wrap }) {
                  ForEach(this.getSourceGroups(), (group: string) => {
                    Text(group)
                      .fontSize(13)
                      .fontColor(this.secondaryTextColor())
                      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                      .backgroundColor(this.inputColor())
                      .borderRadius(14)
                      .margin({ right: 8, top: 10 })
                      .onClick(() => {
                        this.groupNameInput = group;
                      })
                  })
                }
                .width('100%')
              }
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
              .width('100%')
              .constraintSize({ maxHeight: 240 })
              .scrollBar(BarState.Auto)
            }

            Row() {
              Button('取消')
                .width('45%')
                .height(44)
                .backgroundColor(this.inputColor())
                .fontColor(this.primaryTextColor())
                .onClick(() => {
                  this.closeSourceGroupDialog();
                })

              Button('保存')
                .width('45%')
                .height(44)
                .backgroundColor(this.buttonColor())
                .fontColor('#FFFFFF')
                .onClick(() => {
                  this.applySelectedSourceGroup();
                })
            }
            .width('100%')
            .justifyContent(FlexAlign.SpaceBetween)
            .margin({ top: 18 })
          }
          .width('88%')
          .constraintSize({ maxHeight: '78%' })
          .padding(24)
          .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
          .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
          .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
          .border({ width: ThemeRuntime.glassBorderWidth('overlay'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
          .shadow({ radius: ThemeRuntime.glassShadowRadius('overlay'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'overlay'), offsetX: ThemeRuntime.glassShadowOffsetX('overlay'), offsetY: ThemeRuntime.glassShadowOffsetY('overlay') })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.scrimColor())
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.closeSourceGroupDialog();
        })
      }

      if (this.showMoreActionDialog) {
        this.batchMorePopupMenu()
      }

      if (this.showSourceGroupActionMenu) {
        this.sourceGroupActionMenu()
      }

      if (this.showSourceGroupToolsMenu) {
        this.sourceGroupToolsMenu()
      }







      if (this.showCheckOptionsDialog) {
        this.checkOptionsDialog()
      }

      if (this.showSourceActionDialog) {
        this.sourceActionDialog()
      }

      if (this.showSourceLoginUiDialog) {
        this.sourceLoginUiDialog()
      }

      if (this.showCheckReportDialog) {
        this.checkReportDialog()
      }


      if (this.showCheckDialog) {
        Column() {
          Column() {
            Text(this.isCheckingSources ? '正在校验书源' : '校验完成')
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.primaryTextColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 12 })

            if (this.isCheckingSources) {
              LoadingProgress()
                .width(42)
                .height(42)
                .color(this.accentColor())
                .margin({ bottom: 12 })
            }

            Text(this.checkDialogStatusText())
              .fontSize(14)
              .fontColor(this.secondaryTextColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 12 })

            Progress({ value: this.checkDone, total: Math.max(this.checkTotal, 1), type: ProgressType.Linear })
              .width('100%')
              .height(8)
              .color(this.buttonColor())
              .backgroundColor(this.inputColor())
              .margin({ bottom: 12 })

            Text(`${this.checkDone}/${this.checkTotal}`)
              .fontSize(13)
              .fontColor(this.subTextColor())
              .margin({ bottom: this.isCheckingSources ? 0 : 12 })

            if (this.isCheckingSources) {
              Row({ space: 10 }) {
                Button('取消', { type: ButtonType.Normal })
                  .layoutWeight(1)
                  .height(42)
                  .borderRadius(10)
                  .fontSize(13)
                  .backgroundColor(this.inputColor())
                  .fontColor(this.primaryTextColor())
                  .onClick(() => {
                    this.cancelBookSourceCheck(true);
                  })

                Button('后台', { type: ButtonType.Normal })
                  .layoutWeight(1)
                  .height(42)
                  .borderRadius(10)
                  .fontSize(13)
                  .backgroundColor(this.buttonColor())
                  .fontColor('#FFFFFF')
                  .onClick(() => {
                    this.continueBookSourceCheckInBackground();
                  })
              }
              .width('100%')
              .margin({ top: 16 })
            }

            if (!this.isCheckingSources) {
              if (this.checkResultDetails.length > 0) {
                Scroll() {
                  Column() {
                    ForEach(this.checkResultDetails, (name: string, index: number) => {
                      Text(name)
                        .fontSize(13)
                        .fontColor(this.subTextColor())
                        .width('100%')
                        .maxLines(2)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .margin({ bottom: index === this.checkResultDetails.length - 1 ? 0 : 6 })
                    }, (name: string, index: number) => `${index}-${name}`)
                  }
                  .width('100%')
                  .alignItems(HorizontalAlign.Start)
                }
                .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
                .width('100%')
                .height(Math.min(this.checkResultDetails.length * 40 + 20, 160))
                .padding(10)
                .backgroundColor(this.inputColor())
                .borderRadius(8)
                .margin({ bottom: 16 })
                .scrollBar(BarState.Auto)
              }

              if (this.checkTlsTrustHosts.length > 0) {
                Button(`信任证书并重试（${this.checkTlsTrustHosts.length} 个主机）`, { type: ButtonType.Normal })
                  .width('100%')
                  .height(42)
                  .borderRadius(10)
                  .fontSize(13)
                  .backgroundColor(this.warningColor())
                  .fontColor('#FFFFFF')
                  .margin({ bottom: 10 })
                  .onClick(() => {
                    this.trustCheckCertificateHostsAndRetry();
                  })
              }

              Row({ space: 8 }) {
                if (this.checkInvalidAction === 'none') {
                  Button('禁用失败项', { type: ButtonType.Normal })
                    .layoutWeight(1)
                    .height(42)
                    .borderRadius(10)
                    .fontSize(11)
                    .enabled(this.checkBadUrls.length > 0 && !this.isBatchOperating)
                    .backgroundColor(this.checkBadUrls.length > 0 && !this.isBatchOperating ? this.warningColor() : this.inputColor())
                    .fontColor(this.checkBadUrls.length > 0 && !this.isBatchOperating ? '#FFFFFF' : this.subTextColor())
                    .onClick(() => {
                      this.disableFailedCheckedSources();
                    })

                  Button('删除失败项', { type: ButtonType.Normal })
                    .layoutWeight(1)
                    .height(42)
                    .borderRadius(10)
                    .fontSize(11)
                    .enabled(this.checkBadUrls.length > 0 && !this.isBatchOperating)
                    .backgroundColor(this.checkBadUrls.length > 0 && !this.isBatchOperating ? this.dangerColor() : this.inputColor())
                    .fontColor(this.checkBadUrls.length > 0 && !this.isBatchOperating ? '#FFFFFF' : this.subTextColor())
                    .onClick(() => {
                      this.deleteFailedCheckedSources();
                    })
                }

                Button('关闭', { type: ButtonType.Normal })
                  .layoutWeight(1)
                  .height(42)
                  .borderRadius(10)
                  .fontSize(11)
                  .backgroundColor(this.inputColor())
                  .fontColor(this.primaryTextColor())
                  .onClick(() => {
                    this.showCheckDialog = false;
                  })
              }
              .width('100%')
              .justifyContent(FlexAlign.SpaceBetween)
            }
          }
          .width('88%')
          .constraintSize({ maxHeight: '78%' })
          .padding(24)
          .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
          .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
          .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
          .border({ width: ThemeRuntime.glassBorderWidth('overlay'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
          .shadow({ radius: ThemeRuntime.glassShadowRadius('overlay'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'overlay'), offsetX: ThemeRuntime.glassShadowOffsetX('overlay'), offsetY: ThemeRuntime.glassShadowOffsetY('overlay') })
          .alignItems(HorizontalAlign.Center)
          .onClick(() => {
          })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.scrimColor())
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          if (!this.isCheckingSources) {
            this.showCheckDialog = false;
          }
        })
      }

      if (this.webImportActive && WebRuntimeAvailability.isAvailable()) {
        Web({ src: 'about:blank', controller: this.webImportController })
          .width(1)
          .height(1)
          .opacity(0.01)
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .mixedMode(MixedMode.All)
          .onControllerAttached(() => {
            this.startWebImportDownload();
          })
      }

      // Full source-rule scripts need a host owned by this visible route. The host can rebuild
      // itself between large user libraries without depending on the hidden home page lifecycle.
      BookSourceStageRuntimeHost()

      // Keep one JS runtime mounted for the lifetime of this page. Creating a new
      // controller for every click can fire onControllerAttached before about:blank
      // is ready, leaving runJavaScript pending forever on some Harmony devices.
      // Gate the mount: without ArkWeb capability constructing this node throws
      // "undefined is not callable" and blanks the whole source-manager page.
      if (WebRuntimeAvailability.isAvailable()) {
        Web({ src: 'about:blank', controller: this.loginRuntimeController })
          .width(1)
          .height(1)
          .opacity(0.01)
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .onPageBegin(() => {
            this.loginRuntimeReady = false;
          })
          .onPageEnd(() => {
            this.loginRuntimeReady = true;
            const pageResolve = this.loginRuntimeWebViewPageResolve;
            this.loginRuntimeWebViewPageResolve = null;
            if (pageResolve) pageResolve();
            this.continueLoginRuntime();
          })
      }

      // URL 弹窗打开时不盖全屏遮罩：导入状态显示在弹窗内，允许继续录入 URL 排队批量导入。
      if (this.isImporting && !this.showImportUrlDialog) {
        Column() {
          Column() {
            LoadingProgress()
              .width(46)
              .height(46)
              .color(this.accentColor())

            Text('正在导入书源...')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.primaryTextColor())
              .margin({ top: 14 })

            Text('请稍候')
              .fontSize(13)
              .fontColor(this.subTextColor())
              .margin({ top: 6 })
          }
          .width(180)
          .padding({ left: 24, right: 24, top: 26, bottom: 24 })
          .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
          .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
          .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
          .border({ width: ThemeRuntime.glassBorderWidth('overlay'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
          .shadow({ radius: ThemeRuntime.glassShadowRadius('overlay'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'overlay'), offsetX: ThemeRuntime.glassShadowOffsetX('overlay'), offsetY: ThemeRuntime.glassShadowOffsetY('overlay') })
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.scrimColor())
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
        })
      }

      if (this.isBatchOperating) {
        Column() {
          Column() {
            LoadingProgress()
              .width(46)
              .height(46)
              .color(this.accentColor())

            Text(this.batchOperationText)
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.primaryTextColor())
              .margin({ top: 14 })

            Text('请稍候')
              .fontSize(13)
              .fontColor(this.subTextColor())
              .margin({ top: 6 })
          }
          .width(190)
          .padding({ left: 24, right: 24, top: 26, bottom: 24 })
          .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
          .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
          .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
          .border({ width: ThemeRuntime.glassBorderWidth('overlay'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
          .shadow({ radius: ThemeRuntime.glassShadowRadius('overlay'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'overlay'), offsetX: ThemeRuntime.glassShadowOffsetX('overlay'), offsetY: ThemeRuntime.glassShadowOffsetY('overlay') })
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.scrimColor())
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.pageColorBehind())
    .onAreaChange((_oldValue: Area, newValue: Area) => this.updateContextViewport(newValue))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  @Builder
  bookSourceTitleBar() {
    Row() {
      ImmersiveBackButton({ iconColor: this.primaryTextColor(), darkMode: this.appDarkMode,
        buttonSize: 40, containerWidth: 56, materialScale: 0.83, compactLayout: true,
        onBack: () => router.back() })

      Text('书源管理')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.primaryTextColor())
        .layoutWeight(1)

      if (!this.selectionMode) {
        Stack({ alignContent: Alignment.Center }) {
          Column({ space: 3 }) {
            Row()
              .width(20)
              .height(2)
              .borderRadius(1)
              .backgroundColor(this.hasActiveSourceFilters() ? this.accentColor() : this.primaryTextColor())
            Row()
              .width(14)
              .height(2)
              .borderRadius(1)
              .backgroundColor(this.hasActiveSourceFilters() ? this.accentColor() : this.primaryTextColor())
            Row()
              .width(8)
              .height(2)
              .borderRadius(1)
              .backgroundColor(this.hasActiveSourceFilters() ? this.accentColor() : this.primaryTextColor())
          }
          .alignItems(HorizontalAlign.Center)
          if (this.hasActiveSourceFilters()) {
            Circle()
              .width(7)
              .height(7)
              .fill(this.accentColor())
              .position({ x: 27, y: 7 })
          }
        }
        .width(40)
        .height(40)
        .accessibilityText(this.hasActiveSourceFilters() ?
          `筛选，已启用 ${this.activeSourceFilterCount()} 项` : '筛选书源')
        .onClick(() => {
          this.openSourceFilterDialog();
        })

        Text('校验')
          .fontSize(15)
          .fontColor(this.isCheckingSources ? this.subTextColor() : this.primaryTextColor())
          .width(44)
          .height(40)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.openCheckOptions();
          })
      }

      Text(this.selectionMode ? '取消' : '选择')
        .fontSize(15)
        .fontColor(this.isBatchOperating ? this.subTextColor() : this.primaryTextColor())
        .width(44)
        .height(40)
        .textAlign(TextAlign.Center)
        .margin({ left: this.selectionMode ? 0 : 4 })
        .onClick(() => {
          if (this.isBatchOperating) return;
          if (this.selectionMode) {
            this.exitSelectionMode();
          } else {
            this.enterSelectionMode();
          }
        })
    }
    .width('100%')
    .height(56 + this.statusBarHeight)
    .padding({ right: 16, top: this.statusBarHeight })
    .backgroundColor(ThemeRuntime.topBarColor(this.appDarkMode))
    .backdropBlur(ThemeRuntime.topBarBlur())
    .alignItems(VerticalAlign.Center)
    .position({ x: 0, y: 0 })
  }

  @Builder
  addSourceFloatingButton() {
    Button({ type: ButtonType.Circle, stateEffect: true }) {
      SymbolGlyph($r('sys.symbol.plus'))
        .fontSize(25)
        .fontColor([this.accentColor()])
    }
    .width(52)
    .height(52)
    .margin({ right: 22, bottom: this.navBarHeight + 22 })
    .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, this.cardColor(), 'button'))
    .backdropBlur(ThemeRuntime.glassBlur('button', 12))
    .border({ width: ThemeRuntime.glassBorderWidth('button'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'button') })
    .shadow({ radius: ThemeRuntime.glassShadowRadius('button'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'button'), offsetX: ThemeRuntime.glassShadowOffsetX('button'), offsetY: ThemeRuntime.glassShadowOffsetY('button') })
    .accessibilityText('新增书源')
    .onClick(() => {
      this.showAddDialog = true;
    })
  }

  @Builder
  addSourceDropdown() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      Column()
        .width('100%')
        .height('100%')
        .onClick(() => {
          this.showAddDialog = false;
        })

      Column() {
        this.popupActionItem($r('sys.symbol.plus'), '新建书源', this.primaryTextColor(), () => {
          this.showAddDialog = false;
          router.pushUrl({
            url: 'pages/BookSourceEdit',
            params: { bookSourceUrl: '' }
          });
        })
        this.popupActionItem($r('sys.symbol.arrow_right_up_and_square'), '从 URL 导入', this.primaryTextColor(), () => {
          this.showAddDialog = false;
          this.showImportUrlDialog = true;
        })
        this.popupActionItem($r('sys.symbol.arrow_clockwise'), '规则订阅', this.primaryTextColor(), () => {
          this.showAddDialog = false;
          router.pushUrl({ url: 'pages/RuleSubscription' });
        })
        this.popupActionItem($r('sys.symbol.download'), '从文件导入', this.primaryTextColor(), () => {
          this.showAddDialog = false;
          this.importFromFile();
        }, false)
      }
      .width(188)
      .padding({ left: 6, right: 6, top: 6, bottom: 6 })
      .backgroundColor(ThemeRuntime.glassPanelColor(this.appDarkMode, '', 'panel'))
      .borderRadius(ThemeRuntime.glassCornerRadius(16, 'panel'))
      .backdropBlur(ThemeRuntime.glassBlur('panel', 22))
      .border({ width: ThemeRuntime.glassBorderWidth('panel'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'panel') })
      .shadow({ radius: ThemeRuntime.glassShadowRadius('panel'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'panel'), offsetX: ThemeRuntime.glassShadowOffsetX('panel'), offsetY: ThemeRuntime.glassShadowOffsetY('panel') })
      .margin({ right: 22, bottom: this.navBarHeight + 82 })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  batchMorePopupMenu() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width('100%')
        .height('100%')
        .onClick(() => {
          this.showMoreActionDialog = false;
        })

      Column() {
        Text(`已选择 ${this.selectedSourceUrls.length} 个书源`)
          .fontSize(12)
          .fontColor(this.subTextColor())
          .width('100%')
          .height(34)
          .padding({ left: 12, right: 12 })
          .textAlign(TextAlign.Start)

        this.popupActionItem($r('sys.symbol.checkmark_shield'), '校验所选', this.primaryTextColor(), () => {
          this.showMoreActionDialog = false;
          this.checkSelectedSources();
        })
        this.popupActionItem($r('sys.symbol.checkmark_circle'), '启用发现', this.primaryTextColor(), () => {
          this.showMoreActionDialog = false;
          this.batchSetExploreEnabled(true);
        })
        this.popupActionItem($r('sys.symbol.minus_circle'), '禁用发现', this.primaryTextColor(), () => {
          this.showMoreActionDialog = false;
          this.batchSetExploreEnabled(false);
        })
        this.popupActionItem($r('sys.symbol.lock'), '锁定', this.primaryTextColor(), () => {
          this.showMoreActionDialog = false;
          this.batchSetLocked(true);
        })
        this.popupActionItem($r('sys.symbol.lock_open'), '解锁', this.primaryTextColor(), () => {
          this.showMoreActionDialog = false;
          this.batchSetLocked(false);
        })
        this.popupActionItem($r('sys.symbol.download'), '导出 JSON', this.primaryTextColor(), () => {
          this.showMoreActionDialog = false;
          this.exportSelectedSources();
        })
        this.popupActionItem($r('sys.symbol.trash'), '删除', this.dangerColor(), () => {
          this.showMoreActionDialog = false;
          this.showBatchDeleteDialog = true;
        }, false)
      }
      .width(188)
      .padding({ left: 6, right: 6, top: 4, bottom: 6 })
      .backgroundColor(ThemeRuntime.glassPanelColor(this.appDarkMode, '', 'panel'))
      .borderRadius(ThemeRuntime.glassCornerRadius(16, 'panel'))
      .backdropBlur(ThemeRuntime.glassBlur('panel', 22))
      .border({ width: ThemeRuntime.glassBorderWidth('panel'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'panel') })
      .shadow({ radius: ThemeRuntime.glassShadowRadius('panel'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'panel'), offsetX: ThemeRuntime.glassShadowOffsetX('panel'), offsetY: ThemeRuntime.glassShadowOffsetY('panel') })
      .position({ x: '100%', y: '100%' })
      .translate({ x: -200, y: -(378 + Math.max(this.navBarHeight, 8)) })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  popupActionItem(icon: Resource, label: string, color: string, action: () => void,
    showDivider: boolean = true) {
    Column() {
      Row({ space: 10 }) {
        SymbolGlyph(icon)
          .fontSize(19)
          .fontColor([color])
          .width(24)
        Text(label)
          .fontSize(15)
          .fontColor(color)
          .layoutWeight(1)
      }
      .width('100%')
      .height(44)
      .padding({ left: 10, right: 10 })

      if (showDivider) {
        Divider()
          .strokeWidth(0.5)
          .color(ThemeRuntime.glassBorderColor(this.appDarkMode))
          .margin({ left: 44, right: 8 })
      }
    }
    .width('100%')
    .onClick(action)
  }

  @Builder
  sourceFilterDialogContent() {
    Column({ space: 14 }) {
      Row() {
        Text('筛选书源')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.primaryTextColor())
          .layoutWeight(1)
        Text(`当前 ${this.sources.length}/${this.allSources.length}`)
          .fontSize(12)
          .fontColor(this.subTextColor())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      this.sourceSortFilterRow()
      this.sourceFilterRow('书源状态', 'enabled', '已启用', '未启用')
      this.sourceValidationFilterRow()
      this.sourceFilterRow('发现页面', 'explorePage', '有发现页', '无发现页')
      this.sourceFilterRow('发现状态', 'exploreEnabled', '已启用', '未启用')
      this.sourceFilterRow('登录要求', 'login', '需要登录', '无需登录')

      Row({ space: 10 }) {
        Button('重置', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .enabled(this.hasActiveSourceFilters())
          .backgroundColor(this.inputColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => this.resetSourceFilters())
        Button('完成', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.buttonColor())
          .fontColor('#FFFFFF')
          .onClick(() => this.showSourceFilterDialog = false)
      }
      .width('100%')
      .margin({ top: 4 })
    }    .constraintSize({ maxWidth: 540 })
    .padding(22)
  }


  @Builder
  sourceSortFilterRow() {
    Row({ space: 10 }) {
      Text('排序')
        .fontSize(14)
        .fontColor(this.primaryTextColor())
        .width(66)
      Row({ space: 6 }) {
        this.sourceSortChoice('custom', '默认')
        this.sourceSortChoice('latest', '最新在前')
        this.sourceSortChoice('oldest', '最旧在前')
        this.sourceSortChoice('name', '名称排序')
      }
      .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  sourceSortChoice(value: string, label: string) {
    Text(label)
      .fontSize(12)
      .fontColor(this.sourceSortMode === value ? this.onAccentColor() : this.secondaryTextColor())
      .layoutWeight(1)
      .height(34)
      .textAlign(TextAlign.Center)
      .maxLines(1)
      .backgroundColor(this.sourceSortMode === value ? this.accentColor() : this.inputColor())
      .borderRadius(9)
      .onClick(() => {
        this.sourceSortMode = value;
        this.applySourceFilters();
      })
  }

  @Builder
  sourceFilterRow(label: string, filterKey: string, yesLabel: string, noLabel: string) {
    Row({ space: 10 }) {
      Text(label)
        .fontSize(14)
        .fontColor(this.primaryTextColor())
        .width(66)
      Row({ space: 6 }) {
        this.sourceFilterChoice(filterKey, 'all', '不限')
        this.sourceFilterChoice(filterKey, 'yes', yesLabel)
        this.sourceFilterChoice(filterKey, 'no', noLabel)
      }
      .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  sourceValidationFilterRow() {
    Row({ space: 10 }) {
      Text('校验状态')
        .fontSize(14)
        .fontColor(this.primaryTextColor())
        .width(66)
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
        this.sourceValidationFilterChoice('all', '不限')
        this.sourceValidationFilterChoice('unchecked', '未校验')
        this.sourceValidationFilterChoice('passed', '通过')
        this.sourceValidationFilterChoice('failed', '失败')
        this.sourceValidationFilterChoice('noResults', '无结果')
        this.sourceValidationFilterChoice('needsVerification', '需要验证')
        this.sourceValidationFilterChoice('temporaryError', '暂时异常')
      }
      .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  sourceValidationFilterChoice(value: string, label: string) {
    Text(label)
      .fontSize(12)
      .fontColor(this.sourceValidationFilter === value ? this.onAccentColor() : this.secondaryTextColor())
      .width('32%')
      .height(34)
      .margin({ bottom: 6 })
      .textAlign(TextAlign.Center)
      .maxLines(1)
      .backgroundColor(this.sourceValidationFilter === value ? this.accentColor() : this.inputColor())
      .borderRadius(9)
      .onClick(() => this.setSourceFilterValue('validation', value))
  }

  @Builder
  sourceFilterChoice(filterKey: string, value: string, label: string) {
    Text(label)
      .fontSize(12)
      .fontColor(this.sourceFilterValue(filterKey) === value ? this.onAccentColor() : this.secondaryTextColor())
      .layoutWeight(1)
      .height(34)
      .textAlign(TextAlign.Center)
      .maxLines(1)
      .backgroundColor(this.sourceFilterValue(filterKey) === value ? this.accentColor() : this.inputColor())
      .borderRadius(9)
      .onClick(() => this.setSourceFilterValue(filterKey, value))
  }

  @Builder
  checkOptionsDialog() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.appDarkMode ? '#38000000' : '#14FFFFFF')
        .backdropBlur(ThemeRuntime.glassBlur('menu', 10))
        .onClick(() => {
          this.showCheckOptionsDialog = false;
        })

      Column({ space: 12 }) {
        Text('校验设置')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.primaryTextColor())
          .width('100%')

        Text(this.checkValidationMode === 'exploreReading' ?
          '逐源运行发现、详情、目录与首个非付费章节。登录、验证、VIP 或付费内容只会提示用户处理。' :
          '只有明确的请求或规则错误会标记为失败并参与自动处理；无结果、需要验证和暂时异常不会被禁用或删除。')
          .fontSize(13)
          .fontColor(this.secondaryTextColor())
          .width('100%')

        Row({ space: 8 }) {
          this.checkModeOption('search', '搜索能力')
          this.checkModeOption('exploreReading', '发现/阅读链路')
        }
        .width('100%')

        if (this.checkValidationMode === 'search') {
          Text('校验环节')
            .fontSize(13)
            .fontColor(this.secondaryTextColor())
            .width('100%')
          Flex({ wrap: FlexWrap.Wrap }) {
            this.checkStageToggle('checkDomain', '域名')
            this.checkStageToggle('checkSearch', '搜索')
          }
          .width('100%')
        } else {
          Text('校验环节')
            .fontSize(13)
            .fontColor(this.secondaryTextColor())
            .width('100%')
          Flex({ wrap: FlexWrap.Wrap }) {
            this.checkStageToggle('checkDomain', '域名')
            this.checkStageToggle('checkDiscovery', '发现')
            this.checkStageToggle('checkInfo', '详情')
            this.checkStageToggle('checkCategory', '目录')
            this.checkStageToggle('checkContent', '正文')
          }
          .width('100%')
          Text('关闭上一环节后其下游会自动关闭')
            .fontSize(11)
            .fontColor(this.subTextColor())
            .width('100%')
        }

        Row({ space: 10 }) {
          Text('超时')
            .fontSize(13)
            .fontColor(this.primaryTextColor())
            .width(48)
          TextInput({ text: `${this.checkOptions.timeoutSeconds}` })
            .layoutWeight(1)
            .height(40)
            .type(InputType.Number)
            .borderRadius(9)
            .backgroundColor(this.inputColor())
            .fontColor(this.primaryTextColor())
            .onChange((value: string) => {
              const parsed = Number(value);
              if (!Number.isNaN(parsed) && parsed > 0) {
                this.checkOptions.timeoutSeconds = Math.round(parsed);
              }
            })
          Text('秒/每源')
            .fontSize(12)
            .fontColor(this.subTextColor())
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.checkValidationMode === 'search') {
          this.checkActionOption('仅校验', '记录各类校验状态，校验完成后再手动处理', 'none')
          this.checkActionOption('自动禁用', '仅禁用明确失败的书源，可稍后重新启用', 'disable')
          this.checkActionOption('自动删除', '仅删除明确失败的书源，此操作不可恢复', 'delete', true)
        }

        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(42)
            .backgroundColor(this.inputColor())
            .fontColor(this.primaryTextColor())
            .onClick(() => {
              this.showCheckOptionsDialog = false;
            })

          Button('开始校验')
            .layoutWeight(1)
            .height(42)
            .backgroundColor(this.checkValidationMode === 'search' && this.checkInvalidAction === 'delete' ?
              this.dangerColor() : this.buttonColor())
            .fontColor('#FFFFFF')
            .onClick(() => {
              this.persistCheckOptions();
              this.startCheckEnabledSources(this.checkValidationMode === 'exploreReading' ?
                'none' : this.checkInvalidAction);
            })
        }
        .width('100%')
        .margin({ top: 4 })
      }
      .width('calc(100% - 24vp)')
      .constraintSize({ maxWidth: 380, maxHeight: '82%' })
      .padding(18)
      .backgroundColor(ThemeRuntime.glassPanelColor(this.appDarkMode, '', 'panel'))
      .borderRadius(ThemeRuntime.glassCornerRadius(14, 'panel'))
      .backdropBlur(ThemeRuntime.glassBlur('panel', 22))
      .border({ width: ThemeRuntime.glassBorderWidth('panel'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'panel') })
      .shadow({ radius: ThemeRuntime.glassShadowRadius('panel'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'panel'), offsetX: ThemeRuntime.glassShadowOffsetX('panel'), offsetY: ThemeRuntime.glassShadowOffsetY('panel') })
      .margin({ top: this.statusBarHeight + 62, right: 12 })
      .onClick(() => {
      })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  checkModeOption(value: string, label: string) {
    Text(label)
      .fontSize(13)
      .fontColor(this.checkValidationMode === value ? '#FFFFFF' : this.primaryTextColor())
      .layoutWeight(1)
      .height(38)
      .textAlign(TextAlign.Center)
      .borderRadius(10)
      .backgroundColor(this.checkValidationMode === value ? this.buttonColor() : this.inputColor())
      .onClick(() => {
        this.checkValidationMode = value;
        this.checkOptions.mode = value;
        if (value === 'exploreReading') {
          this.checkInvalidAction = 'none';
          this.checkOptions.invalidAction = 'none';
        }
      })
  }

  @Builder
  checkStageToggle(key: string, label: string) {
    Text(label)
      .fontSize(12)
      .fontColor(this.isCheckStageEnabled(key) ? this.onAccentColor() : this.secondaryTextColor())
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .margin({ right: 8, top: 6 })
      .borderRadius(9)
      .backgroundColor(this.isCheckStageEnabled(key) ? this.accentColor() : this.inputColor())
      .onClick(() => {
        this.toggleCheckStage(key);
      })
  }

  @Builder
  checkActionOption(title: string, description: string, action: string, danger: boolean = false) {
    Row() {
      Text(this.checkInvalidAction === action ? '●' : '○')
        .fontSize(20)
        .fontColor(this.checkInvalidAction === action ?
          (danger ? this.dangerColor() : this.accentColor()) : this.subTextColor())
        .width(28)

      Column() {
        Text(title)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(danger ? this.dangerColor() : this.primaryTextColor())
        Text(description)
          .fontSize(12)
          .fontColor(this.subTextColor())
          .margin({ top: 3 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .borderRadius(9)
    .backgroundColor(this.checkInvalidAction === action ? this.inputColor() : this.cardColor())
    .border({
      width: this.checkInvalidAction === action ? 1 : 0.5,
      color: this.checkInvalidAction === action ? (danger ? this.dangerColor() : this.accentColor()) : this.glassBorderColor()
    })
    .onClick(() => {
      this.checkInvalidAction = action;
    })
  }

  isCheckStageEnabled(key: string): boolean {
    if (key === 'checkDomain') return this.checkOptions.checkDomain;
    if (key === 'checkSearch') return this.checkOptions.checkSearch;
    if (key === 'checkDiscovery') return this.checkOptions.checkDiscovery;
    if (key === 'checkInfo') return this.checkOptions.checkInfo;
    if (key === 'checkCategory') return this.checkOptions.checkCategory;
    if (key === 'checkContent') return this.checkOptions.checkContent;
    return false;
  }

  toggleCheckStage(key: string): void {
    const next = !this.isCheckStageEnabled(key);
    if (key === 'checkDomain') this.checkOptions.checkDomain = next;
    else if (key === 'checkSearch') this.checkOptions.checkSearch = next;
    else if (key === 'checkDiscovery') this.checkOptions.checkDiscovery = next;
    else if (key === 'checkInfo') this.checkOptions.checkInfo = next;
    else if (key === 'checkCategory') this.checkOptions.checkCategory = next;
    else if (key === 'checkContent') this.checkOptions.checkContent = next;
    this.applyCheckStageChain();
  }

  /**
   * 环节依赖链：发现 → 详情 → 目录 → 正文逐级依赖，关掉上游则下游无从校验，跟着关。
   * 与 BookSourceCheckOptionsStore 里的规则保持一致，因为界面上要立刻反映联动结果。
   */
  applyCheckStageChain(): void {
    if (!this.checkOptions.checkDiscovery) this.checkOptions.checkInfo = false;
    if (!this.checkOptions.checkInfo) this.checkOptions.checkCategory = false;
    if (!this.checkOptions.checkCategory) this.checkOptions.checkContent = false;
  }

  persistCheckOptions(): void {
    this.applyCheckStageChain();
    this.checkOptions.mode = this.checkValidationMode;
    this.checkOptions.invalidAction = this.checkValidationMode === 'exploreReading' ? 'none' : this.checkInvalidAction;
    this.checkOptions.timeoutSeconds = BookSourceCheckOptionsStore.normalizeTimeout(this.checkOptions.timeoutSeconds);
    BookSourceCheckOptionsStore.save(getContext(this), this.checkOptions).catch((error: Error) => {
      console.warn('保存书源校验配置失败:', error);
    });
  }

  @Builder
  sourceActionDialog() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.appDarkMode ? '#52000000' : '#26FFFFFF')
        .backdropBlur(ThemeRuntime.glassBlur('popover', 18))
        .onClick(() => this.closeSourceActions())
      Column() {
        this.contextActionItem($r('sys.symbol.magnifyingglass'), '搜索', this.primaryTextColor(),
          () => this.openActionSourceSearch())
        if (this.actionSourceNeedsLogin()) {
          this.contextActionItem($r('sys.symbol.arrow_right_up_and_square'),
            this.actionSourceLoggedIn() ? '重新登录' : '登录',
            this.primaryTextColor(), () => this.openActionSourceLogin())
        }
        this.contextActionItem($r('sys.symbol.checkmark_shield'), '校验', this.primaryTextColor(),
          () => this.checkActionSource())
        if (this.lastCheckMessage(this.actionSourceUrl)) {
          this.contextActionItem($r('sys.symbol.info_circle'), '校验详情', this.primaryTextColor(),
            () => this.openCheckReportDialog())
        }
        this.contextActionItem($r('sys.symbol.gearshape'), '调试', this.primaryTextColor(),
          () => this.openActionSourceDebug())
        if (this.actionSourceTlsTrusted()) {
          this.contextActionItem($r('sys.symbol.checkmark_shield'), '取消证书信任', this.warningColor(),
            () => this.revokeActionSourceTlsTrust())
        }
        this.contextActionItem($r('sys.symbol.pin'), this.actionSourcePinned() ? '取消置顶' : '置顶',
          this.primaryTextColor(), () => this.toggleActionSourcePinned())
        this.contextActionItem($r('sys.symbol.chevron_down'), '置底', this.primaryTextColor(),
          () => this.moveActionSourceToBottom())
        this.contextActionItem($r('sys.symbol.lock'), this.actionSourceLocked() ? '解锁' : '锁定',
          this.primaryTextColor(), () => this.toggleActionSourceLocked())
        if (!this.actionSourceLocked()) {
          this.contextActionItem($r('sys.symbol.folder'), '分组', this.primaryTextColor(),
            () => this.openActionSourceGroup())
          this.contextActionItem($r('sys.symbol.square_and_pencil'), '修改', this.primaryTextColor(),
            () => this.openActionSourceEdit())
          this.contextActionItem(this.actionSourceEnabled() ? $r('sys.symbol.minus_circle') :
            $r('sys.symbol.checkmark_circle'), this.actionSourceEnabled() ? '禁用' : '启用', this.primaryTextColor(),
            () => this.toggleActionSourceEnabled())
        }
        this.contextActionItem($r('sys.symbol.list_bullet'), '多选', this.primaryTextColor(),
          () => this.enterActionSourceSelection())
        if (!this.actionSourceLocked()) {
          this.contextActionItem($r('sys.symbol.trash'), '删除', this.dangerColor(), () => {
              this.showSourceActionDialog = false;
              this.openSourceDeleteDialog();
            })
        }
      }
      .width(158)
      .padding({ top: 6, bottom: 6 })
      .backgroundColor(ThemeRuntime.glassPanelColor(this.appDarkMode, '', 'panel'))
      .borderRadius(ThemeRuntime.glassCornerRadius(14, 'panel'))
      .backdropBlur(ThemeRuntime.glassBlur('panel', 22))
      .border({ width: ThemeRuntime.glassBorderWidth('panel'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'panel') })
      .shadow({ radius: ThemeRuntime.glassShadowRadius('panel'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'panel'), offsetX: ThemeRuntime.glassShadowOffsetX('panel'), offsetY: ThemeRuntime.glassShadowOffsetY('panel') })
      .position({
        x: this.contextMenuLeft(158),
        y: this.contextMenuTop(this.sourceActionMenuHeight())
      })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  sourceLoginUiDialog() {
    Column() {
      Column() {
        Text(`${this.actionSourceName()} · 登录与接口`)
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.primaryTextColor())
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ bottom: 12 })

        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.sourceLoginItems, (item: BookSourceLoginItem, index: number) => {
              if (this.isSourceLoginInput(item)) {
                Column({ space: 4 }) {
                  Text(item.name)
                    .fontSize(12)
                    .fontColor(this.subTextColor())
                    .width('100%')
                  Row({ space: 8 }) {
                    TextInput({ text: item.value, placeholder: item.placeholder || item.name })
                      .type(item.type.toLowerCase() === 'password' ? InputType.Password : InputType.Normal)
                      .layoutWeight(1)
                      .height(42)
                      .borderRadius(8)
                      .backgroundColor(this.inputColor())
                      .fontColor(this.primaryTextColor())
                      .placeholderColor(this.placeholderTextColor())
                      .padding({ left: 12, right: 12 })
                      .enabled(!this.isExecutingLoginAction)
                      .onChange((value: string) => {
                        this.updateSourceLoginInput(index, value);
                      })
                    if (item.action) {
                      Button(this.isExecutingLoginAction ? '执行中' : '执行', { type: ButtonType.Normal })
                        .width(68)
                        .height(42)
                        .fontSize(13)
                        .fontColor(this.primaryTextColor())
                        .backgroundColor(this.inputColor())
                        .enabled(!this.isExecutingLoginAction)
                        .onClick(() => {
                          this.executeSourceLoginAction(item);
                        })
                    }
                  }
                  .width('100%')
                }
                .width('100%')
              } else if (this.isSourceLoginToggle(item)) {
                Row({ space: 12 }) {
                  Column({ space: 3 }) {
                    Text(this.sourceLoginItemDisplayName(item))
                      .fontSize(14)
                      .fontColor(this.primaryTextColor())
                      .width('100%')
                    Text(this.sourceLoginToggleOn(item) ? '已开启' : '已关闭')
                      .fontSize(11)
                      .fontColor(this.sourceLoginToggleOn(item) ? this.accentColor() : this.subTextColor())
                      .width('100%')
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)

                  AdaptiveSwitch({
                    isOn: this.sourceLoginToggleOn(item),
                    switchEnabled: !this.isExecutingLoginAction,
                    selectedColor: this.accentColor(),
                    onChange: (isOn: boolean) => {
                      this.updateSourceLoginToggle(index, isOn);
                    }
                  })
                }
                .width('100%')
                .height(48)
                .padding({ left: 12, right: 12 })
                .borderRadius(8)
                .backgroundColor(this.inputColor())
              } else if (this.isSourceLoginSelect(item)) {
                Row({ space: 12 }) {
                  Text(this.sourceLoginItemDisplayName(item))
                    .fontSize(14)
                    .fontColor(this.primaryTextColor())
                    .layoutWeight(1)
                    .maxLines(2)
                  Select(this.sourceLoginSelectOptions(item))
                    .selected(this.sourceLoginSelectIndex(item))
                    .value(this.sourceLoginChoiceValue(item))
                    .fontColor(this.primaryTextColor())
                    .selectedOptionFontColor(this.accentColor())
                    .backgroundColor(this.cardColor())
                    .divider(null)
                    .menuBackgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode))
                    .menuBackgroundBlurStyle(BlurStyle.NONE)
                    .attributeModifier(new SelectMenuMaterialModifier())
                    .enabled(!this.isExecutingLoginAction)
                    .onSelect((selectedIndex: number) => {
                      this.updateSourceLoginSelect(index, selectedIndex);
                    })
                }
                .width('100%')
                .height(48)
                .padding({ left: 12, right: 8 })
                .borderRadius(8)
                .backgroundColor(this.inputColor())
              } else {
                Button(this.isExecutingLoginAction && item.action ? `执行中 · ${item.name}` :
                  this.sourceLoginButtonLabel(item),
                  { type: ButtonType.Normal })
                  .width('100%')
                  .height(40)
                  .fontSize(14)
                  .fontColor(item.action ? this.primaryTextColor() : this.subTextColor())
                  .backgroundColor(item.action ? this.inputColor() : this.cardColor())
                  .enabled(!!item.action && !this.isExecutingLoginAction)
                  .onClick(() => {
                    this.executeSourceLoginAction(item);
                  })
              }
            }, (item: BookSourceLoginItem, index: number) => this.sourceLoginItemRenderKey(item, index))
          }
          .width('100%')
        }
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .width('100%')
        .constraintSize({ maxHeight: 430 })
        .scrollBar(BarState.Auto)

        if (this.sourceLoginSupportsConfirmAction(this.actionSourceDetail)) {
          Button(this.isExecutingLoginAction ? '登录中...' : '确认登录', { type: ButtonType.Normal })
            .width('100%')
            .height(42)
            .margin({ top: 8 })
            .fontSize(14)
            .fontColor(this.onAccentColor())
            .backgroundColor(this.accentColor())
            .enabled(!this.isExecutingLoginAction)
            .onClick(() => {
              this.confirmSourceLoginInputs();
            })
        }

        Button('关闭')
          .width('100%')
          .height(42)
          .margin({ top: 8 })
          .backgroundColor(this.buttonColor())
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.saveSourceLoginInputs();
            this.showSourceLoginUiDialog = false;
            this.sourceLoginItems = [];
            this.actionSourceUrl = '';
            this.actionSourceDetail = null;
          })
      }
      .width('90%')
      .padding(22)
      .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
      .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
      .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
      .border({ width: ThemeRuntime.glassBorderWidth('overlay'),
        color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.scrimColor())
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  checkReportDialog() {
    Column() {
      Column({ space: 10 }) {
        Text('校验详情')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.primaryTextColor())
          .width('100%')
          .textAlign(TextAlign.Center)

        Text(this.checkReportSourceName())
          .fontSize(13)
          .fontColor(this.secondaryTextColor())
          .width('100%')
          .textAlign(TextAlign.Center)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.checkReportFor(this.checkReportSourceUrl)) {
          Row({ space: 8 }) {
            this.sourceValidationStatusBadge(this.checkReportFor(this.checkReportSourceUrl)!.status)
            Text(this.checkReportFor(this.checkReportSourceUrl)!.status === BookSource.VALIDATION_PASSED ?
              '校验通过，无需处理' : '存在待处理问题')
              .fontSize(12)
              .fontColor(this.secondaryTextColor())
              .layoutWeight(1)
          }
          .width('100%')

          Text(this.formatCheckReportTime(this.checkReportFor(this.checkReportSourceUrl)!.checkedAt))
            .fontSize(11)
            .fontColor(this.subTextColor())
            .width('100%')
            .textAlign(TextAlign.End)

          Scroll() {
            Text(this.checkReportFor(this.checkReportSourceUrl)!.message || '没有记录到具体原因')
              .fontSize(13)
              .fontColor(this.primaryTextColor())
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .width('100%')
          .constraintSize({ maxHeight: 260 })
          .scrollBar(BarState.Auto)
          .padding(12)
          .borderRadius(10)
          .backgroundColor(this.inputColor())
        }

        Row({ space: 10 }) {
          Button('重新校验', { type: ButtonType.Normal })
            .layoutWeight(1)
            .height(42)
            .borderRadius(10)
            .fontSize(14)
            .backgroundColor(this.inputColor())
            .fontColor(this.primaryTextColor())
            .onClick(() => {
              const url = this.checkReportSourceUrl;
              this.closeCheckReportDialog();
              this.recheckSourceByUrl(url);
            })

          Button('关闭', { type: ButtonType.Normal })
            .layoutWeight(1)
            .height(42)
            .borderRadius(10)
            .fontSize(14)
            .backgroundColor(this.buttonColor())
            .fontColor('#FFFFFF')
            .onClick(() => this.closeCheckReportDialog())
        }
        .width('100%')
        .margin({ top: 4 })
      }
      .width('90%')
      .padding(22)
      .backgroundColor(ThemeRuntime.dropdownPanelColor(this.appDarkMode, '', 'overlay'))
      .borderRadius(ThemeRuntime.glassCornerRadius(16, 'overlay'))
      .backdropBlur(ThemeRuntime.glassBlur('overlay', 28))
      .border({ width: ThemeRuntime.glassBorderWidth('overlay'),
        color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'overlay') })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.scrimColor())
    .justifyContent(FlexAlign.Center)
  }

  async recheckSourceByUrl(bookSourceUrl: string): Promise<void> {
    if (this.isCheckingSources) {
      HdsFeedback.showToast('正在校验中');
      return;
    }
    const source = await AppDatabase.getInstance().getBookSource(bookSourceUrl);
    if (!source) {
      HdsFeedback.showToast('书源不存在');
      return;
    }
    await this.startCheckSources([source], 'none');
  }

  @Builder
  contextActionItem(icon: Resource, label: string, color: string, action: () => void) {
    Row({ space: 10 }) {
      SymbolGlyph(icon)
        .fontSize(18)
        .fontColor([color])
        .width(24)
      Text(label)
        .fontSize(15)
        .fontColor(color)
        .layoutWeight(1)
    }
    .width('100%')
    .height(44)
    .padding({ left: 12, right: 12 })
    .alignItems(VerticalAlign.Center)
    .onClick(action)
  }

  @Builder
  sourceOrderStatusBadge(label: string, accessibilityLabel: string) {
    Text(label)
      .fontSize(11)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.accentColor())
      .width(24)
      .height(24)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.inputColor())
      .borderRadius(12)
      .margin({ left: 6 })
      .accessibilityText(accessibilityLabel)
  }

  @Builder
  sourceStatusIcon(icon: Resource, color: string, accessibilityLabel: string) {
    Stack({ alignContent: Alignment.Center }) {
      SymbolGlyph(icon)
        .fontSize(16)
        .fontColor([color])
    }
    .width(24)
    .height(24)
    .borderRadius(12)
    .backgroundColor(this.inputColor())
    .margin({ left: 6 })
    .accessibilityText(accessibilityLabel)
  }

  @Builder
  sourceLoginStatusBadge(color: string, accessibilityLabel: string) {
    Text('登')
      .fontSize(11)
      .fontWeight(FontWeight.Medium)
      .fontColor(color)
      .width(24)
      .height(24)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.inputColor())
      .borderRadius(12)
      .margin({ left: 6 })
      .accessibilityText(accessibilityLabel)
  }

  @Builder
  sourceValidationStatusBadge(validationStatus: number) {
    Text(this.sourceValidationStatusLabel(validationStatus))
      .fontSize(10)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.sourceValidationStatusColor(validationStatus))
      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
      .backgroundColor(this.inputColor())
      .borderRadius(4)
      .maxLines(1)
      .accessibilityText(this.sourceValidationStatusLabel(validationStatus))
  }

  sourceValidationStatusLabel(validationStatus: number): string {
    if (validationStatus === BookSource.VALIDATION_PASSED) return '通过';
    if (validationStatus === BookSource.VALIDATION_FAILED) return '失败';
    if (validationStatus === BookSource.VALIDATION_NO_RESULTS) return '无结果';
    if (validationStatus === BookSource.VALIDATION_NEEDS_VERIFICATION) return '需要验证';
    if (validationStatus === BookSource.VALIDATION_TEMPORARY_ERROR) return '暂时异常';
    if (validationStatus === BookSource.VALIDATION_RATE_LIMITED) return '限流等待';
    return '未校验';
  }

  sourceValidationStatusColor(validationStatus: number): string {
    if (validationStatus === BookSource.VALIDATION_PASSED) return this.successColor();
    if (validationStatus === BookSource.VALIDATION_FAILED) return this.dangerColor();
    // 无结果与临时错误同属"没拿到书但源未必坏"，共用警示色，靠徽章文字区分。
    if (validationStatus === BookSource.VALIDATION_NO_RESULTS) return this.warningColor();
    // 需要验证是"要用户操作"而非出错，用强调色。
    if (validationStatus === BookSource.VALIDATION_NEEDS_VERIFICATION) return this.accentColor();
    if (validationStatus === BookSource.VALIDATION_TEMPORARY_ERROR) return this.warningColor();
    // 限流等待同样是"源未必坏、稍后可用"，沿用警示色，靠徽章文字区分。
    if (validationStatus === BookSource.VALIDATION_RATE_LIMITED) return this.warningColor();
    return this.subTextColor();
  }

  @Builder
  sourceDisableSwipeAction(source: BookSource) {
    Column({ space: 4 }) {
      SymbolGlyph(source.enabled ? $r('sys.symbol.minus_circle') : $r('sys.symbol.checkmark_circle'))
        .fontSize(22)
        .fontColor(['#FFFFFF'])
      Text(source.enabled ? '禁用' : '启用')
        .fontSize(11)
        .fontColor('#FFFFFF')
    }
    .width(64)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.buttonColor())
    .onClick(() => {
      if (!this.selectionMode && !this.isBatchOperating) this.toggleSourceEnabled(source);
    })
  }

  @Builder
  sourceSwipeCard(source: BookSource) {
    Row() {
      if (this.selectionMode) {
        this.sourceSelectionSafeArea(source)
      }
      if (!this.selectionMode) {
        Stack({ alignContent: Alignment.Center }) {
          Text('☰')
            .fontSize(18)
            .fontColor(this.subTextColor())
        }
        .width(52)
        .height(56)
        .margin({ left: -8, right: 4 })
        .hitTestBehavior(HitTestMode.Transparent)
        .accessibilityText(`长按拖动排序：${source.bookSourceName}`)
      }
      Column() {
        Row() {
          Text(source.bookSourceName)
            .fontSize(16).fontWeight(FontWeight.Bold)
            .fontColor(this.primaryTextColor())
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (source.isPinned) this.sourceStatusIcon($r('sys.symbol.pin'), this.accentColor(), '已置顶')
          if (source.isLocked) this.sourceStatusIcon($r('sys.symbol.lock'), this.accentColor(), '已锁定')
          if (source.bookSourceGroup) {
            Text(source.bookSourceGroup).fontSize(11).fontColor(this.accentColor())
              .constraintSize({ maxWidth: 72 }).padding({ left: 7, right: 7, top: 3, bottom: 3 })
              .backgroundColor(this.inputColor()).borderRadius(4).margin({ left: 6 })
          }
          if (this.sourceNeedsLogin(source)) {
            this.sourceLoginStatusBadge(this.sourceLoggedIn(source) ? this.successColor() : this.dangerColor(), this.sourceLoggedIn(source) ? '已登录' : '未登录')
          }
        }.width('100%')
        Row({ space: 7 }) {
          this.sourceValidationStatusBadge(source.validationStatus)
          Text(source.bookSourceUrl)
            .fontSize(12).fontColor(this.subTextColor())
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }.width('100%').margin({ top: 4 })
        if (this.lastCheckMessage(source.bookSourceUrl)) {
          Text(this.lastCheckMessage(source.bookSourceUrl))
            .fontSize(11)
            .fontColor(this.sourceValidationStatusColor(source.validationStatus))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ top: 3 })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .gesture(LongPressGesture({ repeat: false }).onAction((event: GestureEvent) => {
        if (!this.selectionMode && !this.isBatchOperating) this.openSourceActions(source, event)
      }))
      Column() {
        Text(source.enabled ? '已启用' : '已禁用').fontSize(12)
          .fontColor(source.enabled ? this.successColor() : this.subTextColor())
        Text(source.enabledExplore ? '发现已启用' : '发现已禁用').fontSize(12)
          .fontColor(source.enabledExplore ? this.successColor() : this.subTextColor()).margin({ top: 4 })
      }.alignItems(HorizontalAlign.End)
    }
    .width('100%')
    .padding(12)
    .backgroundColor(this.glassCardColor())
    .borderRadius(8)
    .opacity(source.enabled ? 1 : 0.62)
    .onClick(() => {
      if (this.isBatchOperating) return;
      if (this.selectionMode) {
        this.toggleSourceSelected(source.bookSourceUrl)
      } else {
        this.openSourceActions(source)
      }
    })
  }

  private sourceSwipeActions(source: BookSource): HdsSwipeActionOptions {
    if (this.selectionMode || source.isLocked) return { icons: [] };
    return { icons: [
      { icon: new SymbolGlyphModifier(source.enabled ? $r('sys.symbol.minus_circle') : $r('sys.symbol.checkmark_circle')), backgroundColor: this.buttonColor(), iconOptions: { accessibilityText: source.enabled ? '禁用书源' : '启用书源' }, onAction: () => this.toggleSourceEnabled(source) },
      { icon: new SymbolGlyphModifier($r('sys.symbol.trash')), backgroundColor: ThemeRuntime.dangerColor(this.appDarkMode), iconOptions: { accessibilityText: '删除书源' }, onAction: () => this.deleteSourceFromSwipe(source) }
    ] };
  }

  @Builder
  sourceFallbackSwipeActions(source: BookSource) {
    Row() {
      this.sourceDisableSwipeAction(source)
      this.sourceDeleteSwipeAction(source)
    }
    .height('100%')
  }

  @Builder
  sourceDeleteSwipeAction(source: BookSource) {
    Column({ space: 4 }) {
      SymbolGlyph($r('sys.symbol.trash'))
        .fontSize(22)
        .fontColor(['#FFFFFF'])
      Text('删除')
        .fontSize(11)
        .fontColor('#FFFFFF')
    }
    .width(64)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(ThemeRuntime.dangerColor(this.appDarkMode))
    .onClick(() => {
      if (!this.selectionMode && !this.isBatchOperating) this.deleteSourceFromSwipe(source);
    })
  }

  @Builder
  sourceDeleteDialogContent() {
    Column() {
      Text('删除书源')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.primaryTextColor())
        .width('100%')
        .textAlign(TextAlign.Center)

      Text(`确定删除“${this.actionSourceName()}”吗？删除后不可恢复。`)
        .fontSize(14)
        .fontColor(this.secondaryTextColor())
        .width('100%')
        .textAlign(TextAlign.Center)
        .margin({ top: 12, bottom: 20 })

      Row({ space: 10 }) {
        Button('取消')
          .layoutWeight(1)
          .height(44)
          .backgroundColor(this.inputColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => {
            this.showSourceDeleteDialog = false;
            this.actionSourceUrl = '';
          })

        Button('删除')
          .layoutWeight(1)
          .height(44)
          .backgroundColor(this.dangerColor())
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.deleteActionSource();
          })
      }
      .width('100%')
    }    .padding(22)
  }


  @Builder
  sourceDragPreview() {
    Row() {
      Text('☰')
        .fontSize(18)
        .fontColor(this.subTextColor())
        .width(28)
        .textAlign(TextAlign.Center)
        .margin({ right: 8 })
      Column() {
        Text(this.draggingSourceName())
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.primaryTextColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.draggingSourceUrl)
          .fontSize(12)
          .fontColor(this.subTextColor())
          .margin({ top: 4 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width(280)
    .padding(12)
    .borderRadius(8)
    .backgroundColor(this.cardColor())
    .shadow({ radius: 12, color: this.appDarkMode ? '#66000000' : '#22000000', offsetX: 0, offsetY: 4 })
  }

  @Builder
  sourceVirtualScrollbar() {
    if (this.sourceShouldShowVirtualScrollbar()) {
      Stack({ alignContent: Alignment.TopEnd }) {
        Column()
          .width(3)
          .height(this.sourceScrollbarViewportHeight())
          .borderRadius(2)
          .backgroundColor(this.appDarkMode ? '#18FFFFFF' : '#14000000')
          .margin({ right: 3 })
          .hitTestBehavior(HitTestMode.None)
        Column()
          .width(this.sourceScrollbarDragging ? 6 : 4)
          .height(this.sourceScrollbarThumbLength())
          .borderRadius(3)
          .backgroundColor(this.appDarkMode ? '#BFD5D8DE' : '#A87A6F63')
          .margin({ right: 2 })
          .translate({ y: this.sourceDisplayedScrollbarThumbOffset() })
          .hitTestBehavior(HitTestMode.None)
      }
      .width(24)
      .height(this.sourceScrollbarViewportHeight())
      .translate({ y: this.sourceListTopInset() })
      .zIndex(10)
      .gesture(
        GestureGroup(GestureMode.Exclusive,
          PanGesture({ direction: PanDirection.Vertical, distance: 1 })
            .onActionStart((event: GestureEvent) => this.beginSourceScrollbarDrag(event))
            .onActionUpdate((event: GestureEvent) => this.updateSourceScrollbarDrag(event))
            .onActionEnd((event: GestureEvent) => this.endSourceScrollbarDrag(event))
            .onActionCancel(() => this.cancelSourceScrollbarDrag()),
          TapGesture().onAction((event: GestureEvent) => this.jumpSourceScrollbarToPointer(event))
        )
      )
    }
  }

  sourceShouldShowVirtualScrollbar(): boolean {
    return this.sourceScrollbarViewportHeight() > 0 && this.sources.length > this.sourceVisibleItemCount;
  }

  sourceScrollbarViewportHeight(): number {
    return Math.max(0, this.sourceListViewportHeight - this.sourceListTopInset());
  }

  sourceScrollbarThumbLength(): number {
    return VirtualListScrollbar.thumbLength(this.sourceScrollbarViewportHeight(),
      this.sources.length, this.sourceVisibleItemCount);
  }

  sourceScrollbarThumbOffset(): number {
    return VirtualListScrollbar.thumbOffset(this.sourceScrollbarViewportHeight(),
      this.sourceScrollbarThumbLength(), this.sources.length,
      this.sourceFirstVisibleIndex, this.sourceVisibleItemCount);
  }

  sourceDisplayedScrollbarThumbOffset(): number {
    return this.sourceScrollbarDragging ? this.sourceScrollbarDragOffset : this.sourceScrollbarThumbOffset();
  }

  sourceScrollbarPointerY(event: GestureEvent): number {
    const finger = event.fingerList.length > 0 ? event.fingerList[0] : undefined;
    return finger ? finger.localY : 0;
  }

  beginSourceScrollbarDrag(event: GestureEvent): void {
    const thumbLength = this.sourceScrollbarThumbLength();
    const currentOffset = this.sourceScrollbarThumbOffset();
    const pointerY = this.sourceScrollbarPointerY(event);
    this.sourceScrollbarDragging = true;
    this.sourceScrollbarDragOffset = currentOffset;
    if (pointerY >= currentOffset && pointerY <= currentOffset + thumbLength) {
      this.sourceScrollbarPointerAnchor = pointerY - currentOffset;
    } else {
      this.sourceScrollbarPointerAnchor = thumbLength / 2;
      this.updateSourceScrollbarFromPointer(pointerY);
    }
  }

  updateSourceScrollbarDrag(event: GestureEvent): void {
    if (!this.sourceScrollbarDragging) return;
    this.updateSourceScrollbarFromPointer(this.sourceScrollbarPointerY(event));
  }

  endSourceScrollbarDrag(event: GestureEvent): void {
    if (!this.sourceScrollbarDragging) return;
    this.updateSourceScrollbarFromPointer(this.sourceScrollbarPointerY(event));
    this.sourceScrollbarDragging = false;
  }

  cancelSourceScrollbarDrag(): void {
    this.sourceScrollbarDragging = false;
  }

  jumpSourceScrollbarToPointer(event: GestureEvent): void {
    this.sourceScrollbarPointerAnchor = this.sourceScrollbarThumbLength() / 2;
    this.updateSourceScrollbarFromPointer(this.sourceScrollbarPointerY(event));
  }

  updateSourceScrollbarFromPointer(pointerY: number): void {
    const thumbLength = this.sourceScrollbarThumbLength();
    const viewportHeight = this.sourceScrollbarViewportHeight();
    const offset = VirtualListScrollbar.clampThumbOffset(viewportHeight, thumbLength,
      pointerY - this.sourceScrollbarPointerAnchor);
    this.sourceScrollbarDragOffset = offset;
    const targetIndex = VirtualListScrollbar.firstVisibleIndex(viewportHeight, thumbLength,
      this.sources.length, this.sourceVisibleItemCount, offset);
    this.sourceFirstVisibleIndex = targetIndex;
    this.queueSourceScrollbarTarget(targetIndex);
  }

  queueSourceScrollbarTarget(targetIndex: number): void {
    this.sourceScrollbarPendingIndex = targetIndex;
    if (this.sourceScrollbarUpdateTimer >= 0) return;
    this.sourceScrollbarUpdateTimer = setTimeout(() => {
      this.sourceScrollbarUpdateTimer = -1;
      const pending = this.sourceScrollbarPendingIndex;
      this.sourceScrollbarPendingIndex = -1;
      if (pending < 0 || this.sources.length === 0) return;
      const target = Math.max(0, Math.min(pending, this.sources.length - 1));
      try {
        // 顶部 spacer 按列数占满一整行，源条目索引与 ListItem 索引相差一个列数。
        this.sourceListScroller.scrollToIndex(target + this.sourceListLaneCount(), false, ScrollAlign.START);
      } catch (e) {
        console.warn('拖动书源滚动条定位失败:', e);
      }
    }, 16);
  }

  sourceListTopInset(): number {
    return 56 + this.statusBarHeight + 98;
  }

  // 列表底部避让：右下角悬浮新增按钮（52 高，底边距 navBarHeight+22）必须完整让出，
  // 否则最后一条卡片被按钮盖住，左滑露出的操作键无法点按。
  sourceListBottomInset(): number {
    return Math.max(20, this.navBarHeight + 88);
  }

  // List.lanes 的列数。多列时一行放多个 ListItem，顶部/底部避让 spacer 必须按列数占满整行，
  // 否则第一行卡片会钻到悬浮头部下面、最后一行卡片会缺少底部避让而被裁切。
  sourceListLaneCount(): number {
    return ResponsiveManagerListLayout.laneCount(this.contextViewportWidth);
  }

  sourceListSpacerKeys(): string[] {
    const laneCount = this.sourceListLaneCount();
    const keys: string[] = [];
    for (let i = 0; i < laneCount; i++) {
      keys.push(`source_list_spacer_${i}`);
    }
    return keys;
  }

  /** 导入预览的过滤结果；空搜索词时返回全部待导入书源。 */
  previewImportSources(): BookSource[] {
    const keyword = this.importPreviewKeyword.trim().toLowerCase();
    if (!keyword) {
      return this.pendingImportSources;
    }
    const groupPrefix = 'group:';
    const isGroupQuery = keyword.startsWith(groupPrefix);
    const groupKeyword = isGroupQuery ? keyword.substring(groupPrefix.length).trim() : '';
    return this.pendingImportSources.filter((source: BookSource) => {
      if (isGroupQuery) {
        return this.sourceGroupNamesOf(source)
          .some((group: string) => group.toLowerCase().includes(groupKeyword));
      }
      const searchable = `${source.bookSourceName || ''}\n${source.bookSourceUrl || ''}\n` +
        `${source.bookSourceGroup || ''}\n${source.bookSourceComment || ''}`;
      return searchable.toLowerCase().includes(keyword);
    });
  }

  /**
   * 重算导入预览：一次遍历得出每条的状态与三个计数，再灌进 LazyForEach 数据源。
   * 旧实现是「每行都去 allSources 里线性查找」，2595 条导入包直接把主线程卡到 appfreeze。
   */
  rebuildImportPreview(): void {
    const localUpdateTimeByUrl = new Map<string, number>();
    for (const item of this.allSources) {
      localUpdateTimeByUrl.set(item.bookSourceUrl, item.lastUpdateTime || 0);
    }
    const stateByUrl = new Map<string, string>();
    let newCount = 0;
    let updateCount = 0;
    let existingCount = 0;
    for (const source of this.pendingImportSources) {
      const localUpdateTime = localUpdateTimeByUrl.get(source.bookSourceUrl);
      if (localUpdateTime === undefined) {
        stateByUrl.set(source.bookSourceUrl, '新增');
        newCount++;
      } else if (localUpdateTime < (source.lastUpdateTime || 0)) {
        stateByUrl.set(source.bookSourceUrl, '更新');
        updateCount++;
      } else {
        stateByUrl.set(source.bookSourceUrl, '已有');
        existingCount++;
      }
    }
    this.importPreviewStateByUrl = stateByUrl;
    this.importPreviewNewCount = newCount;
    this.importPreviewUpdateCount = updateCount;
    this.importPreviewExistingCount = existingCount;
    this.importPreviewListDataSource.replace(this.previewImportSources());
  }

  /** 导入或更新判定：本地没有=新增，本地更旧=更新，否则视为已是最新。 */
  importPreviewState(source: BookSource): string {
    const cached = this.importPreviewStateByUrl.get(source.bookSourceUrl);
    if (cached) return cached;
    const local = this.allSources.find((item: BookSource) =>
      item.bookSourceUrl === source.bookSourceUrl);
    if (!local) {
      return '新增';
    }
    if ((local.lastUpdateTime || 0) < (source.lastUpdateTime || 0)) {
      return '更新';
    }
    return '已有';
  }

  importPreviewStateColor(state: string): string {
    if (state === '新增') return this.successColor();
    if (state === '更新') return this.accentColor();
    return this.subTextColor();
  }

  toggleVisibleImportSources(selected: boolean): void {
    const visible = this.previewImportSources().map((source: BookSource) => source.bookSourceUrl);
    const visibleSet = new Set<string>(visible);
    if (selected) {
      const merged = this.selectedImportSourceUrls.slice();
      const mergedSet = new Set<string>(merged);
      for (const url of visible) {
        if (!mergedSet.has(url)) {
          mergedSet.add(url);
          merged.push(url);
        }
      }
      this.selectedImportSourceUrls = merged;
      return;
    }
    this.selectedImportSourceUrls = this.selectedImportSourceUrls
      .filter((url: string) => !visibleSet.has(url));
  }

  areVisibleImportSourcesSelected(): boolean {
    const visible = this.previewImportSources();
    if (visible.length === 0) return false;
    const selectedSet = new Set<string>(this.selectedImportSourceUrls);
    return visible.every((source: BookSource) => selectedSet.has(source.bookSourceUrl));
  }

  @Builder
  importSourceSelectionDialogContent() {
    Column({ space: 12 }) {
      Text('选择要导入的书源')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.primaryTextColor())
        .width('100%')
        .textAlign(TextAlign.Center)

      Text(`共 ${this.pendingImportSources.length} 个书源，已选择 ${this.selectedImportSourceUrls.length} 个`)
        .fontSize(13)
        .fontColor(this.secondaryTextColor())
        .width('100%')
        .textAlign(TextAlign.Center)

      Row({ space: 12 }) {
        Text(`新增 ${this.importPreviewNewCount}`)
          .fontSize(11).fontColor(this.successColor())
        Text(`更新 ${this.importPreviewUpdateCount}`)
          .fontSize(11).fontColor(this.accentColor())
        Text(`已有 ${this.importPreviewExistingCount}`)
          .fontSize(11).fontColor(this.subTextColor())
        Blank()
      }
      .width('100%')

      TextInput({ placeholder: '搜索名称、链接或分组（group:分组）', text: this.importPreviewKeyword })
        .width('100%')
        .height(40)
        .borderRadius(8)
        .backgroundColor(this.inputColor())
        .fontColor(this.primaryTextColor())
        .placeholderColor(this.placeholderTextColor())
        .padding({ left: 12, right: 12 })
        .onChange((value: string) => {
          if (this.importPreviewKeyword === value) return;
          this.importPreviewKeyword = value;
          this.importPreviewListDataSource.replace(this.previewImportSources());
        })

      Row() {
        Toggle({ type: ToggleType.Checkbox, isOn: this.areVisibleImportSourcesSelected() })
          .selectedColor(this.buttonColor())
          .onChange((isOn: boolean) => {
            // ArkUI may invoke onChange again while the controlled `isOn`
            // value is being refreshed. Only handle a genuine user change;
            // otherwise a single-item toggle could clear every selection.
            if (isOn !== this.areVisibleImportSourcesSelected()) {
              this.toggleVisibleImportSources(isOn);
            }
          })
        Text(this.areVisibleImportSourcesSelected() ? '取消全选' : '全选')
          .fontSize(14)
          .fontColor(this.accentColor())
          .margin({ left: 8 })
        Blank().layoutWeight(1)
      }
      .width('100%')

      if (this.importPreviewListDataSource.totalCount() === 0) {
        Text('没有匹配的书源')
          .fontSize(13)
          .fontColor(this.subTextColor())
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 24, bottom: 24 })
      } else {
        List({ space: 6 }) {
          LazyForEach(this.importPreviewListDataSource, (source: BookSource) => {
            ListItem() {
              Row() {
                Toggle({ type: ToggleType.Checkbox, isOn: this.isImportSourceSelected(source) })
                  .selectedColor(this.buttonColor())
                  .onChange((isOn: boolean) => {
                    // Ignore callbacks caused by the controlled value being
                    // re-rendered after another checkbox changes.
                    if (isOn !== this.isImportSourceSelected(source)) {
                      this.setImportSourceSelected(source, isOn);
                    }
                  })
                Column() {
                  Row({ space: 6 }) {
                    Text(source.bookSourceName || '未命名书源')
                      .fontSize(15)
                      .fontColor(this.primaryTextColor())
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    Text(this.importPreviewState(source))
                      .fontSize(10)
                      .fontColor(this.importPreviewStateColor(this.importPreviewState(source)))
                      .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                      .borderRadius(6)
                      .border({ width: 1, color: this.importPreviewStateColor(this.importPreviewState(source)) })
                  }
                  .width('100%')
                  Text(source.bookSourceUrl || '')
                    .fontSize(11)
                    .fontColor(this.subTextColor())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .margin({ left: 8 })
              }
              .width('100%')
              .padding({ left: 6, right: 6, top: 8, bottom: 8 })
              .borderRadius(10)
              .backgroundColor(this.inputColor())
            }
          }, (source: BookSource) => source.bookSourceUrl)
        }
        .width('100%')
        .constraintSize({ maxHeight: 320 })
        .scrollBar(BarState.Auto)
        .cachedCount(8)
      }

      Row({ space: 10 }) {
        Button('取消', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.glassCardColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => this.cancelImportSourceSelection())
        Button('导入所选', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .enabled(this.selectedImportSourceUrls.length > 0 && !this.isImporting)
          .backgroundColor(this.buttonColor())
          .fontColor('#FFFFFF')
          .onClick(() => this.confirmImportSourceSelection())
      }
      .width('100%')
    }    .constraintSize({ maxWidth: 520 })
    .padding(22)
  }

  @Builder
  sourceGroupBar() {
    Scroll() {
      Row({ space: 8 }) {
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.more'))
            .fontSize(18)
            .fontColor([this.primaryTextColor()])
        }
          .width(32)
          .height(32)
          .borderRadius(16)
          .backgroundColor(this.glassCardColor())
          .border({ width: ThemeRuntime.glassBorderWidth(), color: this.glassBorderColor() })
          .onClick((event: ClickEvent) => {
            this.contextMenuX = event.windowX;
            this.contextMenuY = event.windowY;
            this.showSourceGroupToolsMenu = true;
          })
        this.sourceGroupChip('全部', '__all__')
        ForEach(this.getSourceGroups(), (group: string) => {
          this.sourceGroupChip(group, group, true)
        }, (group: string) => group)
        this.sourceGroupChip('未分组', '__ungrouped__')
        Text('＋')
          .fontSize(20)
          .fontColor(this.accentColor())
          .width(34)
          .height(34)
          .textAlign(TextAlign.Center)
          .borderRadius(17)
          .backgroundColor(this.glassCardColor())
          .border({ width: ThemeRuntime.glassBorderWidth(), color: this.glassBorderColor() })
          .onClick(() => {
            this.newSourceGroupInput = '';
            this.openAddSourceGroupDialog();
          })
      }
      .padding({ left: 16, right: 16, bottom: 8 })
      .constraintSize({ minWidth: '100%' })
      .justifyContent(FlexAlign.Start)
    }
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
    .width('100%')
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .zIndex(2)
  }

  @Builder
  sourceGroupToolsMenu() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        .onClick(() => {
          this.showSourceGroupToolsMenu = false;
        })

      Column() {
        this.contextActionItem($r('sys.symbol.list_bullet'), '分组管理', this.primaryTextColor(), () => {
          this.showSourceGroupToolsMenu = false;
          this.selectedManagedSourceGroups = [];
          this.openSourceGroupManagerDialog();
        })
        this.contextActionItem($r('sys.symbol.trash'), '清除空分组', this.primaryTextColor(), () => {
          this.showSourceGroupToolsMenu = false;
          this.clearEmptySourceGroups();
        })
        this.contextActionItem($r('sys.symbol.plus'), '新建分组', this.primaryTextColor(), () => {
          this.showSourceGroupToolsMenu = false;
          this.newSourceGroupInput = '';
          this.openAddSourceGroupDialog();
        })
      }
      .width(166)
      .padding({ top: 6, bottom: 6 })
      .backgroundColor(ThemeRuntime.glassPanelColor(this.appDarkMode, '', 'panel'))
      .borderRadius(ThemeRuntime.glassCornerRadius(14, 'panel'))
      .backdropBlur(ThemeRuntime.glassBlur('panel', 22))
      .border({ width: ThemeRuntime.glassBorderWidth('panel'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'panel') })
      .shadow({ radius: ThemeRuntime.glassShadowRadius('panel'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'panel'), offsetX: ThemeRuntime.glassShadowOffsetX('panel'), offsetY: ThemeRuntime.glassShadowOffsetY('panel') })
      .position({ x: this.contextMenuLeft(166), y: this.contextMenuTop(144) })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  sourceGroupManagerDialogContent() {
    Column() {
      Row() {
        Text('分组管理')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.primaryTextColor())
          .layoutWeight(1)
        Text('新建')
          .fontSize(14)
          .fontColor(this.accentColor())
          .padding({ left: 10, right: 2, top: 8, bottom: 8 })
          .onClick(() => {
            this.newSourceGroupInput = '';
            this.openAddSourceGroupDialog();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.getSourceGroups().length === 0) {
        Column({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.folder'))
            .fontSize(30)
            .fontColor([this.subTextColor()])
          Text('暂无书源分组')
            .fontSize(14)
            .fontColor(this.subTextColor())
          Text('在分组栏长按分组可管理，新建分组后可为书源设置分组')
            .fontSize(12)
            .fontColor(this.subTextColor())
          Button('新建分组', { type: ButtonType.Normal })
            .height(36)
            .borderRadius(18)
            .padding({ left: 18, right: 18 })
            .backgroundColor(this.buttonColor())
            .fontColor('#FFFFFF')
            .onClick(() => {
              this.newSourceGroupInput = '';
              this.openAddSourceGroupDialog();
            })
        }
        .width('100%')
        .constraintSize({ minHeight: 150 })
        .justifyContent(FlexAlign.Center)
      } else {
        Row() {
          Toggle({ type: ToggleType.Checkbox, isOn: this.areAllManagedSourceGroupsSelected() })
            .selectedColor(this.buttonColor())
            .onChange((isOn: boolean) => this.selectAllManagedSourceGroups(isOn))
          Text(this.areAllManagedSourceGroupsSelected() ? '取消全选' : '全选')
            .fontSize(13)
            .fontColor(this.secondaryTextColor())
            .margin({ left: 8 })
            .layoutWeight(1)
          Text(`已选 ${this.selectedManagedSourceGroups.length} 项`)
            .fontSize(12)
            .fontColor(this.subTextColor())
        }
        .width('100%')
        .height(40)
        .padding({ left: 4, right: 4 })

        Scroll() {
          Column({ space: 6 }) {
            ForEach(this.getSourceGroups(), (group: string) => {
              Row() {
                Toggle({ type: ToggleType.Checkbox, isOn: this.isManagedSourceGroupSelected(group) })
                  .selectedColor(this.buttonColor())
                  .onChange((isOn: boolean) => this.setManagedSourceGroupSelected(group, isOn))
                Column() {
                  Text(group)
                    .fontSize(15)
                    .fontColor(this.primaryTextColor())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(`${this.sourceGroupCount(group)} 个书源`)
                    .fontSize(11)
                    .fontColor(this.subTextColor())
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .margin({ left: 8 })
                .alignItems(HorizontalAlign.Start)
                Text('编辑')
                  .fontSize(13)
                  .fontColor(this.accentColor())
                  .height(36)
                  .padding({ left: 9, right: 9 })
                  .textAlign(TextAlign.Center)
                  .onClick(() => this.openManagedSourceGroupRename(group))
                Text('删除')
                  .fontSize(13)
                  .fontColor(this.dangerColor())
                  .height(36)
                  .padding({ left: 9, right: 4 })
                  .textAlign(TextAlign.Center)
                  .onClick(() => this.openManagedSourceGroupDelete(group))
              }
              .width('100%')
              .height(56)
              .padding({ left: 8, right: 8 })
              .borderRadius(9)
              .backgroundColor(this.inputColor())
            }, (group: string) => group)
          }
          .width('100%')
        }
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .width('100%')
        .constraintSize({ maxHeight: 360 })
        .scrollBar(BarState.Auto)
      }

      Row({ space: 10 }) {
        Button('关闭', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.glassCardColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => {
            this.showSourceGroupManagerDialog = false;
            this.selectedManagedSourceGroups = [];
          })
        Button('删除所选', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .enabled(this.selectedManagedSourceGroups.length > 0 && !this.isBatchOperating)
          .backgroundColor(this.dangerColor())
          .fontColor('#FFFFFF')
          .onClick(() => this.openDeleteSelectedSourceGroupsDialog())
      }
      .width('100%')
      .margin({ top: 16 })
    }    .constraintSize({ maxWidth: 520 })
    .padding(22)
  }


  @Builder
  sourceGroupChip(label: string, groupKey: string, editable: boolean = false) {
    Text(label)
      .fontSize(13)
      .fontColor(this.isSourceGroupSelected(groupKey) ? this.onAccentColor() : this.primaryTextColor())
      .maxLines(1)
      .padding({ left: 13, right: 13, top: 7, bottom: 7 })
      .borderRadius(16)
      .backgroundColor(this.isSourceGroupSelected(groupKey) ? this.accentColor() : this.glassCardColor())
      .border({ width: this.isSourceGroupSelected(groupKey) ? 0 : 1, color: this.glassBorderColor() })
      .onClick(() => {
        this.toggleSourceGroup(groupKey);
      })
      .gesture(
        LongPressGesture({ repeat: false })
          .onAction((event: GestureEvent) => {
            if (editable) {
              this.openSourceGroupActions(groupKey, event);
            }
          })
      )
  }

  @Builder
  sourceGroupActionMenu() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.appDarkMode ? '#52000000' : '#26FFFFFF')
        .backdropBlur(ThemeRuntime.glassBlur('popover', 18))
        .onClick(() => this.closeSourceGroupActions())

      Column() {
        this.contextActionItem($r('sys.symbol.square_and_pencil'), '重命名', this.primaryTextColor(), () => {
            this.renameSourceGroupInput = this.pendingSourceGroup;
            this.showSourceGroupActionMenu = false;
            this.openRenameSourceGroupDialog();
          })
        this.contextActionItem($r('sys.symbol.trash'), '删除', this.dangerColor(), () => {
            this.showSourceGroupActionMenu = false;
            this.openDeleteSourceGroupDialog();
          })
      }
      .width(148)
      .padding({ top: 6, bottom: 6 })
      .backgroundColor(ThemeRuntime.glassPanelColor(this.appDarkMode, '', 'panel'))
      .borderRadius(ThemeRuntime.glassCornerRadius(14, 'panel'))
      .backdropBlur(ThemeRuntime.glassBlur('panel', 22))
      .border({ width: ThemeRuntime.glassBorderWidth('panel'), color: ThemeRuntime.glassBorderColor(this.appDarkMode, 'panel') })
      .shadow({ radius: ThemeRuntime.glassShadowRadius('panel'), color: ThemeRuntime.glassShadowColor(this.appDarkMode, 'panel'), offsetX: ThemeRuntime.glassShadowOffsetX('panel'), offsetY: ThemeRuntime.glassShadowOffsetY('panel') })
      .position({ x: this.contextMenuLeft(148), y: this.contextMenuTop(100) })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  addSourceGroupDialogContent() {
    Column({ space: 16 }) {
      Text('新增书源分组')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.primaryTextColor())

      TextInput({ placeholder: '输入分组名称', text: this.newSourceGroupInput })
        .width('100%')
        .height(42)
        .backgroundColor(this.inputColor())
        .fontColor(this.primaryTextColor())
        .borderRadius(10)
        .onChange((value: string) => this.newSourceGroupInput = value)

      Row({ space: 12 }) {
        Button('取消', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.glassCardColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => this.closeAddSourceGroupDialog())
        Button('新增', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.buttonColor())
          .fontColor('#FFFFFF')
          .enabled(!!this.newSourceGroupInput.trim() && !this.isBatchOperating)
          .onClick(() => this.addSourceGroup())
      }
      .width('100%')
    }    .padding(22)
  }


  @Builder
  renameSourceGroupDialogContent() {
    Column({ space: 16 }) {
      Text('重命名书源分组')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.primaryTextColor())

      TextInput({ placeholder: '输入分组名称', text: this.renameSourceGroupInput })
        .width('100%')
        .height(42)
        .backgroundColor(this.inputColor())
        .fontColor(this.primaryTextColor())
        .borderRadius(10)
        .onChange((value: string) => this.renameSourceGroupInput = value)

      Row({ space: 12 }) {
        Button('取消', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.glassCardColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => this.closeRenameSourceGroupDialog())
        Button('保存', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.buttonColor())
          .fontColor('#FFFFFF')
          .enabled(!!this.renameSourceGroupInput.trim() && !this.isBatchOperating)
          .onClick(() => this.renameSourceGroup())
      }
      .width('100%')
    }    .padding(22)
  }


  @Builder
  deleteSourceGroupDialogContent() {
    Column({ space: 16 }) {
      Text('删除书源分组')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.primaryTextColor())
      Text(`删除“${this.pendingSourceGroup}”后，分组内书源将移到未分组，书源本身不会删除。`)
        .fontSize(14)
        .fontColor(this.secondaryTextColor())
        .textAlign(TextAlign.Center)
      Row({ space: 12 }) {
        Button('取消', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.glassCardColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => this.closeDeleteSourceGroupDialog())
        Button('删除', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.dangerColor())
          .fontColor('#FFFFFF')
          .enabled(!this.isBatchOperating)
          .onClick(() => this.deleteSourceGroup())
      }
      .width('100%')
    }    .padding(22)
  }


  @Builder
  deleteSelectedSourceGroupsDialogContent() {
    Column({ space: 16 }) {
      Text('删除所选分组')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.primaryTextColor())
      Text(`确定删除所选 ${this.selectedManagedSourceGroups.length} 个分组吗？分组内书源将移到未分组。`)
        .fontSize(14)
        .fontColor(this.secondaryTextColor())
        .textAlign(TextAlign.Center)
      Row({ space: 12 }) {
        Button('取消', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.glassCardColor())
          .fontColor(this.primaryTextColor())
          .onClick(() => this.showDeleteSelectedSourceGroupsDialog = false)
        Button('删除', { type: ButtonType.Normal })
          .layoutWeight(1)
          .height(42)
          .borderRadius(10)
          .backgroundColor(this.dangerColor())
          .fontColor('#FFFFFF')
          .enabled(this.selectedManagedSourceGroups.length > 0 && !this.isBatchOperating)
          .onClick(() => this.deleteSelectedSourceGroups())
      }
      .width('100%')
    }    .padding(22)
  }


  onSystemDialogFlagChanged(): void {
    if (!this.showSourceFilterDialog) this.sourceFilterDialogSession.close(this.getUIContext());
    if (!this.showImportSourceSelectionDialog) this.importSourceSelectionDialogSession.close(this.getUIContext());
    if (!this.showSourceDeleteDialog) this.sourceDeleteDialogSession.close(this.getUIContext());
    if (!this.showRenameSourceGroupDialog) this.renameSourceGroupDialogSession.close(this.getUIContext());
    if (!this.showDeleteSourceGroupDialog) this.deleteSourceGroupDialogSession.close(this.getUIContext());
    if (!this.showAddSourceGroupDialog) this.addSourceGroupDialogSession.close(this.getUIContext());
    if (!this.showSourceGroupManagerDialog) this.sourceGroupManagerDialogSession.close(this.getUIContext());
    if (!this.showDeleteSelectedSourceGroupsDialog) this.deleteSelectedSourceGroupsDialogSession.close(this.getUIContext());
  }

  openSourceFilterDialog(): void {
    this.showSourceFilterDialog = true;
    this.sourceFilterDialogSession.open(this.getUIContext(), (): void => {
      this.sourceFilterDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示筛选书源弹窗失败:'
    });
  }

  openImportSourceSelectionDialog(): void {
    this.importPreviewKeyword = '';
    // 判定结果与计数在这里一次算完，弹窗内每行直接查表，避免上千行的重复全表扫描。
    this.rebuildImportPreview();
    this.showImportSourceSelectionDialog = true;
    this.importSourceSelectionDialogSession.open(this.getUIContext(), (): void => {
      this.importSourceSelectionDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示导入选择弹窗失败:'
    });
  }

  openSourceDeleteDialog(): void {
    this.showSourceDeleteDialog = true;
    this.sourceDeleteDialogSession.open(this.getUIContext(), (): void => {
      this.sourceDeleteDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示删除书源弹窗失败:'
    });
  }

  openRenameSourceGroupDialog(): void {
    this.showRenameSourceGroupDialog = true;
    this.renameSourceGroupDialogSession.open(this.getUIContext(), (): void => {
      this.renameSourceGroupDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示重命名分组弹窗失败:'
    });
  }

  openDeleteSourceGroupDialog(): void {
    this.showDeleteSourceGroupDialog = true;
    this.deleteSourceGroupDialogSession.open(this.getUIContext(), (): void => {
      this.deleteSourceGroupDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示删除分组弹窗失败:'
    });
  }

  openAddSourceGroupDialog(): void {
    this.showAddSourceGroupDialog = true;
    this.addSourceGroupDialogSession.open(this.getUIContext(), (): void => {
      this.addSourceGroupDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示新增分组弹窗失败:'
    });
  }

  openSourceGroupManagerDialog(): void {
    this.showSourceGroupManagerDialog = true;
    this.sourceGroupManagerDialogSession.open(this.getUIContext(), (): void => {
      this.sourceGroupManagerDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示分组管理弹窗失败:'
    });
  }

  openDeleteSelectedSourceGroupsDialog(): void {
    this.showDeleteSelectedSourceGroupsDialog = true;
    this.deleteSelectedSourceGroupsDialogSession.open(this.getUIContext(), (): void => {
      this.deleteSelectedSourceGroupsDialogContent();
    }, {
      autoCancel: true,
      maskColor: this.appDarkMode ? '#99000000' : '#33000000',
      warnTag: '显示删除所选分组弹窗失败:'
    });
  }

  syncBars(): void {
    syncSystemBars(getContext(this), this.appDarkMode, this.pageColor());
  }

  pageColor(): string {
    return ThemeRuntime.pageColor(this.appDarkMode);
  }

  // 背景铺到全部页面时，页面底色改为半透明，让底层的主题背景图透出来。
  pageColorBehind(): string {
    return ThemeRuntime.pageColorBehind(this.appDarkMode);
  }

  cardColor(): string {
    return ThemeRuntime.cardColorBehind(this.appDarkMode);
  }

  glassCardColor(): string {
    return this.cardColor();
  }

  inputColor(): string {
    return ThemeRuntime.inputColor(this.appDarkMode);
  }

  glassInputColor(): string {
    return this.cardColor();
  }

  glassBorderColor(): string {
    return this.appDarkMode ? '#262A31' : '#FFFFFF';
  }

  glassShadowColor(): string {
    return '#00000000';
  }

  primaryTextColor(): string {
    return ThemeRuntime.primaryTextColor(this.appDarkMode);
  }

  secondaryTextColor(): string {
    return ThemeRuntime.subTextColor(this.appDarkMode);
  }

  subTextColor(): string {
    return ThemeRuntime.subTextColor(this.appDarkMode);
  }
  /** 删除/错误等危险操作的语义色：跟随主题，浅色/深色分别取值。 */
  dangerColor(): string {
    return ThemeRuntime.dangerColor(this.appDarkMode);
  }

  /** 成功/生效态语义色（已启用、已登录、校验通过）。 */
  successColor(): string {
    return ThemeRuntime.successColor(this.appDarkMode);
  }

  /** 警示/待确认态语义色（临时错误、待重试）。 */
  warningColor(): string {
    return ThemeRuntime.warningColor(this.appDarkMode);
  }

  placeholderTextColor(): string {
    return ThemeRuntime.subTextColor(this.appDarkMode);
  }

  accentColor(): string {
    return ThemeRuntime.accentColor(this.appDarkMode);
  }

  /** 强调色背景上的可读文字色：深色模式浅强调色时返回深色文字。 */
  onAccentColor(): string {
    return ThemeRuntime.onAccentTextColor(this.appDarkMode);
  }

  /** 全屏模态遮罩：统一浅色/深色的半透明黑色。 */
  scrimColor(): string {
    return ThemeRuntime.scrimColor(this.appDarkMode);
  }

  buttonColor(): string {
    return ThemeRuntime.buttonColor(this.appDarkMode);
  }

  searchSources(): void {
    this.applySourceFilters();
  }

  scheduleSourceSearch(): void {
    if (this.searchDebounceTimer >= 0) {
      clearTimeout(this.searchDebounceTimer);
    }
    this.searchDebounceTimer = setTimeout(() => {
      this.searchDebounceTimer = -1;
      this.searchSources();
    }, 200);
  }

  rememberSourceSelectionArea(sourceUrl: string, area: Area): void {
    const position = area.globalPosition;
    this.sourceSelectionAreas.set(sourceUrl, [Number(position.x), Number(position.y),
      Number(position.x) + Number(area.width), Number(position.y) + Number(area.height)]);
  }

  @Builder
  sourceSelectionSafeArea(source: BookSource) {
    Stack({ alignContent: Alignment.Center }) {
      Toggle({ type: ToggleType.Checkbox, isOn: this.isSourceSelected(source.bookSourceUrl) })
        .selectedColor(this.buttonColor())
        .hitTestBehavior(HitTestMode.None)
    }
    .width(56)
    .height(64)
    .margin({ left: -10, right: 2 })
    .priorityGesture(
      GestureGroup(GestureMode.Exclusive,
        PanGesture({ direction: PanDirection.Vertical, distance: 2 })
          .onActionStart((event: GestureEvent) => this.beginSourceSlideSelection(event))
          .onActionUpdate((event: GestureEvent) => this.updateSourceSlideSelection(event))
          .onActionEnd(() => this.endSourceSlideSelection())
          .onActionCancel(() => this.endSourceSlideSelection()),
        TapGesture().onAction(() => {
          if (!this.isBatchOperating) {
            this.sourceSelectionSuppressClickUntil = Date.now() + 240;
            this.toggleSourceSelected(source.bookSourceUrl);
          }
        })
      ),
      GestureMask.IgnoreInternal
    )
  }

  beginSourceSlideSelection(event: GestureEvent): void {
    if (!this.selectionMode || this.isBatchOperating) return;
    this.sourceDragVisited.clear();
    const sourceUrl = this.sourceAtGesture(event);
    if (!sourceUrl) return;
    this.sourceSelectionDragging = true;
    this.captureSourceSelectionPoint(event);
    this.sourceDragSelectValue = !this.isSourceSelected(sourceUrl);
    this.applySourceSlideSelection(sourceUrl);
    this.updateSourceSelectionAutoScroll();
  }

  updateSourceSlideSelection(event: GestureEvent): void {
    if (!this.selectionMode || this.isBatchOperating) return;
    this.captureSourceSelectionPoint(event);
    this.applySourceSlideSelection(this.sourceAtGesture(event));
    this.updateSourceSelectionAutoScroll();
  }

  endSourceSlideSelection(): void {
    this.sourceSelectionSuppressClickUntil = Date.now() + 240;
    this.sourceSelectionDragging = false;
    this.sourceDragVisited.clear();
    this.stopSourceSelectionAutoScroll();
  }

  sourceAtGesture(event: GestureEvent): string {
    const finger = event.fingerList.length > 0 ? event.fingerList[0] : undefined;
    if (!finger) return '';
    return this.sourceAtPoint(finger.globalX, finger.globalY);
  }

  sourceAtPoint(globalX: number, globalY: number): string {
    for (const source of this.visibleSources) {
      const area = this.sourceSelectionAreas.get(source.bookSourceUrl);
      if (area && globalX >= area[0] && globalX <= area[2] &&
        globalY >= area[1] && globalY <= area[3]) return source.bookSourceUrl;
    }
    return '';
  }

  applySourceSlideSelection(sourceUrl: string): void {
    if (!sourceUrl || this.sourceDragVisited.has(sourceUrl)) return;
    this.sourceDragVisited.add(sourceUrl);
    this.setSourceSelected(sourceUrl, this.sourceDragSelectValue);
  }

  captureSourceSelectionPoint(event: GestureEvent): void {
    const finger = event.fingerList.length > 0 ? event.fingerList[0] : undefined;
    if (!finger) return;
    this.sourceSelectionLastX = finger.globalX;
    this.sourceSelectionLastY = finger.globalY;
  }

  updateSourceSelectionAutoScroll(): void {
    if (!this.sourceSelectionDragging || this.sourceSelectionViewportBottom <= this.sourceSelectionViewportTop) {
      this.stopSourceSelectionAutoScroll();
      return;
    }
    const edgeSize = 72;
    let direction = 0;
    if (this.sourceSelectionLastY <= this.sourceSelectionViewportTop + edgeSize) direction = -1;
    if (this.sourceSelectionLastY >= this.sourceSelectionViewportBottom - edgeSize) direction = 1;
    if (direction === this.sourceSelectionAutoDirection && this.sourceSelectionAutoScrollId >= 0) return;
    this.stopSourceSelectionAutoScroll();
    if (direction === 0 || this.sourceSelectionReachedBoundary(direction)) return;
    this.sourceSelectionAutoDirection = direction;
    this.sourceSelectionAutoScrollId = setInterval(() => {
      if (!this.sourceSelectionDragging || this.sourceSelectionReachedBoundary(direction)) {
        this.stopSourceSelectionAutoScroll();
        return;
      }
      this.sourceListScroller.scrollBy(0, direction * 12);
      setTimeout(() => {
        if (!this.sourceSelectionDragging) return;
        this.applySourceSlideSelection(this.sourceAtPoint(
          this.sourceSelectionLastX, this.sourceSelectionLastY));
      }, 0);
    }, 24);
  }

  sourceSelectionReachedBoundary(direction: number): boolean {
    if (direction < 0) return this.sourceFirstVisibleIndex <= 0;
    return this.visibleSources.length >= this.sources.length &&
      this.sourceFirstVisibleIndex + this.sourceVisibleItemCount >= this.visibleSources.length;
  }

  stopSourceSelectionAutoScroll(): void {
    if (this.sourceSelectionAutoScrollId >= 0) {
      clearInterval(this.sourceSelectionAutoScrollId);
      this.sourceSelectionAutoScrollId = -1;
    }
    this.sourceSelectionAutoDirection = 0;
  }

  /** `__all__` 表示「全部分组」，即清空多选。 */
  isSourceGroupSelected(groupKey: string): boolean {
    if (groupKey === '__all__') {
      return this.activeSourceGroups.length === 0;
    }
    return this.activeSourceGroups.includes(groupKey);
  }

  /**
   * 点 chip = 切换该分组是否参与筛选（多选取并集）。
   * 「全部」不是普通分组：点它总是回到全选状态；在其他分组上再点一次也会退化为全选，
   * 免得一个不剩的分组多选等于空列表。
   */
  toggleSourceGroup(groupKey: string): void {
    if (groupKey === '__all__') {
      if (this.activeSourceGroups.length === 0) {
        return;
      }
      this.activeSourceGroups = [];
      this.applySourceFilters();
      return;
    }
    let next: string[];
    if (this.activeSourceGroups.includes(groupKey)) {
      next = this.activeSourceGroups.filter((group: string) => group !== groupKey);
    } else {
      next = this.activeSourceGroups.concat([groupKey]);
    }
    this.activeSourceGroups = next;
    this.applySourceFilters();
  }

  /** 只选一个分组（保留旧单选语义，给「跳到某分组」这类调用点用）。 */
  selectSourceGroup(groupKey: string): void {
    const next = groupKey === '__all__' ? [] : [groupKey];
    if (this.activeSourceGroups.length === next.length &&
      next.every((group: string) => this.activeSourceGroups.includes(group))) {
      return;
    }
    this.activeSourceGroups = next;
    this.applySourceFilters();
  }

  openSourceGroupActions(group: string, event?: GestureEvent): void {
    const finger = event && event.fingerList.length > 0 ? event.fingerList[0] : undefined;
    if (finger) {
      this.contextMenuX = finger.globalX;
      this.contextMenuY = finger.globalY;
    }
    this.pendingSourceGroup = group;
    this.showSourceGroupActionMenu = true;
  }

  closeSourceGroupActions(): void {
    this.showSourceGroupActionMenu = false;
    this.pendingSourceGroup = '';
  }

  closeRenameSourceGroupDialog(): void {
    this.showRenameSourceGroupDialog = false;
    this.renameSourceGroupInput = '';
    this.pendingSourceGroup = '';
  }

  closeDeleteSourceGroupDialog(): void {
    this.showDeleteSourceGroupDialog = false;
    this.pendingSourceGroup = '';
  }

  closeAddSourceGroupDialog(): void {
    this.showAddSourceGroupDialog = false;
    this.newSourceGroupInput = '';
  }

  sourceGroupCount(group: string): number {
    return this.allSources.filter((source: BookSource) =>
      (source.bookSourceGroup || '').trim() === group).length;
  }

  isManagedSourceGroupSelected(group: string): boolean {
    return this.selectedManagedSourceGroups.includes(group);
  }

  setManagedSourceGroupSelected(group: string, selected: boolean): void {
    if (selected) {
      if (!this.isManagedSourceGroupSelected(group)) {
        this.selectedManagedSourceGroups = this.selectedManagedSourceGroups.concat([group]);
      }
      return;
    }
    this.selectedManagedSourceGroups = this.selectedManagedSourceGroups.filter((item: string) => item !== group);
  }

  areAllManagedSourceGroupsSelected(): boolean {
    const groups = this.getSourceGroups();
    return groups.length > 0 && this.selectedManagedSourceGroups.length === groups.length;
  }

  selectAllManagedSourceGroups(selected: boolean): void {
    this.selectedManagedSourceGroups = selected ? this.getSourceGroups() : [];
  }

  openManagedSourceGroupRename(group: string): void {
    this.pendingSourceGroup = group;
    this.renameSourceGroupInput = group;
    this.openRenameSourceGroupDialog();
  }

  openManagedSourceGroupDelete(group: string): void {
    this.pendingSourceGroup = group;
    this.openDeleteSourceGroupDialog();
  }

  async addSourceGroup(): Promise<void> {
    const groupName = this.newSourceGroupInput.trim();
    if (!groupName || this.isBatchOperating) {
      return;
    }
    if (this.getSourceGroups().includes(groupName)) {
      HdsFeedback.showToast('分组名称已存在');
      return;
    }
    this.isBatchOperating = true;
    try {
      this.sourceGroups = await BookSourceGroupStore.add(getContext(this), groupName, this.sourceGroups);
      this.selectSourceGroup(groupName);
      this.closeAddSourceGroupDialog();
      HdsFeedback.showToast('书源分组已新增');
    } catch (e) {
      console.error('新增书源分组失败:', e);
      HdsFeedback.showToast('新增分组失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async deleteSelectedSourceGroups(): Promise<void> {
    const groupsToDelete = this.selectedManagedSourceGroups.filter((group: string) =>
      this.getSourceGroups().includes(group));
    if (groupsToDelete.length === 0 || this.isBatchOperating) return;
    this.isBatchOperating = true;
    this.batchOperationText = '正在删除书源分组...';
    try {
      const db = AppDatabase.getInstance();
      for (const source of this.allSources) {
        if (groupsToDelete.includes((source.bookSourceGroup || '').trim())) {
          source.bookSourceGroup = '';
          await db.updateBookSourceGroupMembership(source.bookSourceUrl, '');
        }
      }
      let groups = this.sourceGroups;
      for (const group of groupsToDelete) {
        groups = await BookSourceGroupStore.remove(getContext(this), group, groups);
      }
      this.sourceGroups = groups;
      if (groupsToDelete.some((group: string) => this.activeSourceGroups.includes(group))) {
        this.activeSourceGroups = this.activeSourceGroups
          .filter((group: string) => !groupsToDelete.includes(group));
      }
      this.selectedManagedSourceGroups = [];
      this.showDeleteSelectedSourceGroupsDialog = false;
      await this.loadSources();
      HdsFeedback.showToast(`已删除 ${groupsToDelete.length} 个分组`);
    } catch (e) {
      console.error('批量删除书源分组失败:', e);
      HdsFeedback.showToast('删除分组失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async reconcileSourceGroups(): Promise<void> {
    try {
      this.sourceGroups = await BookSourceGroupStore.load(getContext(this), this.sourceGroupsFromSources());
      this.ensureActiveSourceGroup();
      this.applySourceFilters();
    } catch (e) {
      console.warn('清理空书源分组失败:', e);
    }
  }

  async clearEmptySourceGroups(): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    this.isBatchOperating = true;
    this.batchOperationText = '正在清除空分组...';
    try {
      // 书源导入、分组修改或删除后，内存中的 allSources 可能尚未完成同步。
      // 清理前重新读取数据库，避免把仍在使用的分组误判为空，或漏掉刚产生的空分组。
      const db = AppDatabase.getInstance();
      await db.initWithContext(getContext(this));
      this.allSources = await db.getBookSourceSummaries();
      this.sourceGroups = await BookSourceGroupStore.load(
        getContext(this), this.sourceGroupsFromSources());
      this.ensureActiveSourceGroup();
      this.applySourceFilters();

      const occupiedGroups = this.sourceGroupsFromSources();
      const emptyGroups = this.getSourceGroups().filter((group: string) => !occupiedGroups.includes(group));
      if (emptyGroups.length === 0) {
        HdsFeedback.showToast('没有空分组');
        return;
      }

      let groups = this.sourceGroups;
      for (const group of emptyGroups) {
        groups = await BookSourceGroupStore.remove(getContext(this), group, groups);
      }
      this.sourceGroups = groups;
      this.ensureActiveSourceGroup();
      this.applySourceFilters();
      HdsFeedback.showToast(`已清除 ${emptyGroups.length} 个空分组`);
    } catch (e) {
      console.error('清除空书源分组失败:', e);
      HdsFeedback.showToast('清除空分组失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async renameSourceGroup(): Promise<void> {
    const oldName = this.pendingSourceGroup;
    const newName = this.renameSourceGroupInput.trim();
    if (!oldName || !newName || this.isBatchOperating) {
      return;
    }
    if (oldName === newName) {
      this.closeRenameSourceGroupDialog();
      return;
    }
    if (this.getSourceGroups().includes(newName)) {
      HdsFeedback.showToast('分组名称已存在');
      return;
    }

    this.isBatchOperating = true;
    this.batchOperationText = '正在重命名书源分组...';
    try {
      const db = AppDatabase.getInstance();
      const groupedSources = this.allSources.filter((source: BookSource) =>
        (source.bookSourceGroup || '').trim() === oldName);
      for (const source of groupedSources) {
        source.bookSourceGroup = newName;
        await db.updateBookSourceGroupMembership(source.bookSourceUrl, newName);
      }
      this.sourceGroups = await BookSourceGroupStore.rename(
        getContext(this), oldName, newName, this.sourceGroups);
      this.selectedManagedSourceGroups = this.selectedManagedSourceGroups.map((group: string) =>
        group === oldName ? newName : group);
      if (this.activeSourceGroups.includes(oldName)) {
        this.activeSourceGroups = this.activeSourceGroups.map((group: string) =>
          group === oldName ? newName : group);
      }
      this.showRenameSourceGroupDialog = false;
      this.renameSourceGroupInput = '';
      this.pendingSourceGroup = '';
      await this.loadSources();
      HdsFeedback.showToast('书源分组已重命名');
    } catch (e) {
      console.error('重命名书源分组失败:', e);
      HdsFeedback.showToast('重命名失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async deleteSourceGroup(): Promise<void> {
    const groupName = this.pendingSourceGroup;
    if (!groupName || this.isBatchOperating) {
      return;
    }
    this.isBatchOperating = true;
    this.batchOperationText = '正在删除书源分组...';
    try {
      const db = AppDatabase.getInstance();
      const groupedSources = this.allSources.filter((source: BookSource) =>
        (source.bookSourceGroup || '').trim() === groupName);
      for (const source of groupedSources) {
        source.bookSourceGroup = '';
        await db.updateBookSourceGroupMembership(source.bookSourceUrl, '');
      }
      this.sourceGroups = await BookSourceGroupStore.remove(getContext(this), groupName, this.sourceGroups);
      this.selectedManagedSourceGroups = this.selectedManagedSourceGroups.filter((group: string) =>
        group !== groupName);
      if (this.activeSourceGroups.includes(groupName)) {
        this.activeSourceGroups = this.activeSourceGroups
          .filter((group: string) => group !== groupName);
      }
      this.showDeleteSourceGroupDialog = false;
      this.pendingSourceGroup = '';
      await this.loadSources();
      HdsFeedback.showToast('分组已删除，书源已移到未分组');
    } catch (e) {
      console.error('删除书源分组失败:', e);
      HdsFeedback.showToast('删除分组失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  draggingSourceName(): string {
    const source = this.allSources.find((item: BookSource) => item.bookSourceUrl === this.draggingSourceUrl);
    return source ? (source.bookSourceName || '未命名书源') : '';
  }

  async moveVisibleSourceTo(from: number, to: number): Promise<void> {
    if (this.isBatchOperating || this.sourceOrderSaving || from < 0 ||
      from >= this.visibleSources.length || this.sources.length < 2) {
      return;
    }
    const draggedUrl = this.draggingSourceUrl || this.visibleSources[from].bookSourceUrl;
    const sourceIndex = this.sources.findIndex((source: BookSource) => source.bookSourceUrl === draggedUrl);
    if (sourceIndex < 0) return;
    const targetIndex = Math.max(0, Math.min(to, this.sources.length - 1));
    if (sourceIndex === targetIndex) return;

    const reordered = this.sources.slice();
    const moved = reordered.splice(sourceIndex, 1)[0];
    reordered.splice(targetIndex, 0, moved);

    const filteredUrls = new Set<string>(this.sources.map((source: BookSource) => source.bookSourceUrl));
    const nextAllSources = this.allSources.slice();
    let orderedIndex = 0;
    for (let index = 0; index < nextAllSources.length; index++) {
      if (filteredUrls.has(nextAllSources[index].bookSourceUrl)) {
        nextAllSources[index] = reordered[orderedIndex++];
      }
    }
    await this.applyAndPersistSourceOrder(nextAllSources, '排序已保存');
  }

  async applyAndPersistSourceOrder(nextSources: BookSource[], successMessage: string = ''): Promise<void> {
    if (this.isBatchOperating || this.sourceOrderSaving || nextSources.length === 0) return;
    const orderedSources = nextSources.filter((source: BookSource) => source.isPinned)
      .concat(nextSources.filter((source: BookSource) => !source.isPinned));
    const previousSources = this.allSources.slice();
    const restoreFirstIndex = this.sourceFirstVisibleIndex;
    const restoreVisibleCount = this.sourceVisibleItemCount;
    for (let index = 0; index < orderedSources.length; index++) {
      orderedSources[index].customOrder = index;
    }
    // Publish the drop result before touching the database. Waiting for the write first leaves LazyForEach on
    // its old order and makes a successful drag look as if it was ignored.
    this.allSources = [...orderedSources];
    this.applySourceFilters();
    this.restoreSourceListViewport(restoreFirstIndex, restoreVisibleCount);
    this.sourceOrderSaving = true;
    try {
      await AppDatabase.getInstance().updateBookSourceOrders(
        orderedSources.map((source: BookSource) => source.bookSourceUrl));
      const revision = AppStorage.get<number>('bookSourceOrderRevision') || 0;
      AppStorage.setOrCreate('bookSourceOrderRevision', revision + 1);
      if (successMessage) HdsFeedback.showToast(successMessage);
    } catch (e) {
      console.error('保存书源排序失败:', e);
      HdsFeedback.showToast('保存排序失败');
      for (let index = 0; index < previousSources.length; index++) {
        previousSources[index].customOrder = index;
      }
      this.allSources = [...previousSources];
      this.applySourceFilters();
      this.restoreSourceListViewport(restoreFirstIndex, restoreVisibleCount);
    } finally {
      this.sourceOrderSaving = false;
    }
  }

  restoreSourceListViewport(firstIndex: number, visibleCount: number): void {
    if (this.sources.length === 0) return;
    const targetIndex = Math.max(0, Math.min(firstIndex, this.sources.length - 1));
    this.visibleSources = this.sources;
    this.sourceFirstVisibleIndex = targetIndex;
    this.sourceVisibleItemCount = Math.max(1, visibleCount);
    setTimeout(() => {
      if (targetIndex < this.visibleSources.length) {
        this.sourceListScroller.scrollToIndex(targetIndex + this.sourceListLaneCount(), false, ScrollAlign.START);
      }
    }, 0);
  }

  reapplySourceFiltersPreservingViewport(): void {
    const restoreFirstIndex = this.sourceFirstVisibleIndex;
    const restoreVisibleCount = this.sourceVisibleItemCount;
    this.applySourceFilters();
    this.restoreSourceListViewport(restoreFirstIndex, restoreVisibleCount);
  }

  sourceFilterValue(filterKey: string): string {
    switch (filterKey) {
      case 'enabled': return this.sourceEnabledFilter;
      case 'explorePage': return this.sourceExplorePageFilter;
      case 'exploreEnabled': return this.sourceExploreEnabledFilter;
      case 'login': return this.sourceLoginFilter;
      case 'validation': return this.sourceValidationFilter;
      default: return 'all';
    }
  }

  setSourceFilterValue(filterKey: string, value: string): void {
    if (filterKey === 'validation') {
      const allowed = ['unchecked', 'passed', 'failed', 'noResults', 'needsVerification', 'temporaryError'];
      this.sourceValidationFilter = allowed.includes(value) ? value : 'all';
      this.applySourceFilters();
      return;
    }
    const normalized = value === 'yes' || value === 'no' ? value : 'all';
    switch (filterKey) {
      case 'enabled': this.sourceEnabledFilter = normalized; break;
      case 'explorePage': this.sourceExplorePageFilter = normalized; break;
      case 'exploreEnabled': this.sourceExploreEnabledFilter = normalized; break;
      case 'login': this.sourceLoginFilter = normalized; break;
      default: return;
    }
    this.applySourceFilters();
  }

  resetSourceFilters(): void {
    this.sourceSortMode = 'custom';
    this.sourceEnabledFilter = 'all';
    this.sourceExplorePageFilter = 'all';
    this.sourceExploreEnabledFilter = 'all';
    this.sourceLoginFilter = 'all';
    this.sourceValidationFilter = 'all';
    this.applySourceFilters();
  }

  activeSourceFilterCount(): number {
    let count = 0;
    if (this.sourceSortMode !== 'custom') count++;
    if (this.sourceEnabledFilter !== 'all') count++;
    if (this.sourceExplorePageFilter !== 'all') count++;
    if (this.sourceExploreEnabledFilter !== 'all') count++;
    if (this.sourceLoginFilter !== 'all') count++;
    if (this.sourceValidationFilter !== 'all') count++;
    return count;
  }

  hasActiveSourceFilters(): boolean {
    return this.activeSourceFilterCount() > 0;
  }

  sourceHasExplorePage(source: BookSource): boolean {
    // 列表摘要由 SQL 预先算好标记（0/1）；-1 表示这份 BookSource 没走列表查询（详情/编辑/导入），按原文判断。
    if (source.hasExploreFlag >= 0) return source.hasExploreFlag === 1;
    return !!String(source.exploreUrl || '').trim();
  }

  isSourceAtBottom(source: BookSource): boolean {
    return this.allSources.length > 1 &&
      this.allSources[this.allSources.length - 1].bookSourceUrl === source.bookSourceUrl;
  }

  applySourceFilters(): void {
    const keyword = this.searchText.trim().toLowerCase();
    let filtered: BookSource[] = this.allSources;
    const selectedGroups = this.activeSourceGroups;
    if (selectedGroups.length > 0) {
      // 书源可以属于多个分组（bookSourceGroup 是逗号分隔串），所以命中任一选中分组即保留。
      filtered = filtered.filter((source: BookSource) => {
        const groups = this.sourceGroupNamesOf(source);
        for (const selected of selectedGroups) {
          if (selected === '__ungrouped__') {
            if (groups.length === 0) return true;
            continue;
          }
          if (groups.includes(selected)) return true;
        }
        return false;
      });
    }
    if (this.sourceEnabledFilter !== 'all') {
      const expected = this.sourceEnabledFilter === 'yes';
      filtered = filtered.filter((source: BookSource) => source.enabled === expected);
    }
    if (this.sourceExplorePageFilter !== 'all') {
      const expected = this.sourceExplorePageFilter === 'yes';
      filtered = filtered.filter((source: BookSource) => this.sourceHasExplorePage(source) === expected);
    }
    if (this.sourceExploreEnabledFilter !== 'all') {
      const expected = this.sourceExploreEnabledFilter === 'yes';
      filtered = filtered.filter((source: BookSource) => source.enabledExplore === expected);
    }
    if (this.sourceLoginFilter !== 'all') {
      const expected = this.sourceLoginFilter === 'yes';
      filtered = filtered.filter((source: BookSource) => this.sourceNeedsLogin(source) === expected);
    }
    if (this.sourceValidationFilter !== 'all') {
      const expected = this.sourceValidationStatusForFilter(this.sourceValidationFilter);
      filtered = filtered.filter((source: BookSource) => source.validationStatus === expected);
    }
    if (keyword) {
      filtered = filtered.filter((source: BookSource) => {
        const searchable = `${source.bookSourceName || ''}\n${source.bookSourceUrl || ''}\n${source.bookSourceGroup || ''}`;
        return searchable.toLowerCase().includes(keyword);
      });
    }
    this.sources = this.sortFilteredSources(filtered);
    this.visibleSources = this.sources;
    this.sourceListDataSource.replace(this.visibleSources, true);
    this.sourceFirstVisibleIndex = 0;
    this.sourceVisibleItemCount = 1;
    this.pruneSelectedSources();
  }

  sortFilteredSources(filtered: BookSource[]): BookSource[] {
    if (this.sourceSortMode === 'custom') return filtered.slice();
    const bottomUrl = this.allSources.length > 0 ?
      this.allSources[this.allSources.length - 1].bookSourceUrl : '';
    return filtered.slice().sort((left: BookSource, right: BookSource): number => {
      if (left.isPinned !== right.isPinned) return left.isPinned ? -1 : 1;
      if (!left.isPinned && left.bookSourceUrl === bottomUrl) return 1;
      if (!right.isPinned && right.bookSourceUrl === bottomUrl) return -1;
      if (this.sourceSortMode === 'name') {
        return (left.bookSourceName || '').localeCompare(right.bookSourceName || '');
      }
      const timeDiff = (left.lastUpdateTime || 0) - (right.lastUpdateTime || 0);
      if (timeDiff !== 0) return this.sourceSortMode === 'oldest' ? timeDiff : -timeDiff;
      return left.customOrder - right.customOrder;
    });
  }

  sourceValidationStatusForFilter(value: string): number {
    if (value === 'passed') return BookSource.VALIDATION_PASSED;
    if (value === 'failed') return BookSource.VALIDATION_FAILED;
    if (value === 'noResults') return BookSource.VALIDATION_NO_RESULTS;
    if (value === 'needsVerification') return BookSource.VALIDATION_NEEDS_VERIFICATION;
    if (value === 'temporaryError') return BookSource.VALIDATION_TEMPORARY_ERROR;
    return BookSource.VALIDATION_UNCHECKED;
  }

  currentSourceListDataSource(): BookSourceListDataSource {
    return this.sourceListDataSource;
  }

  ensureActiveSourceGroup(): void {
    if (this.activeSourceGroups.length === 0) {
      return;
    }
    const available = this.getSourceGroups();
    const kept = this.activeSourceGroups.filter((group: string) =>
      group === '__ungrouped__' || available.includes(group));
    if (kept.length !== this.activeSourceGroups.length) {
      this.activeSourceGroups = kept;
    }
  }

  emptySourceTitle(): string {
    if (this.searchText.trim()) {
      return '未找到匹配书源';
    }
    if (this.hasActiveSourceFilters()) {
      return '筛选条件下暂无书源';
    }
    if (this.activeSourceGroups.length > 0) {
      return '当前分组暂无书源';
    }
    return '暂无书源';
  }

  emptySourceDescription(): string {
    if (this.searchText.trim()) {
      return '请尝试其他关键词';
    }
    if (this.hasActiveSourceFilters()) {
      return '请调整或重置筛选条件';
    }
    if (this.activeSourceGroups.length > 0) {
      return '可切换其他分组查看';
    }
    return '点击右下角"+"添加书源';
  }

  emptySourceActionLabel(): string {
    if (this.searchText.trim()) {
      return '清除搜索';
    }
    if (this.hasActiveSourceFilters()) {
      return '清除筛选';
    }
    if (this.activeSourceGroups.length > 0) {
      return '查看全部分组';
    }
    return '添加书源';
  }

  runEmptySourceAction(): void {
    if (this.searchText.trim()) {
      this.searchText = '';
      this.searchSources();
      return;
    }
    if (this.hasActiveSourceFilters()) {
      this.resetSourceFilters();
      return;
    }
    if (this.activeSourceGroups.length > 0) {
      this.selectSourceGroup('__all__');
      return;
    }
    this.showAddDialog = true;
  }

  sourceNeedsLogin(source: BookSource): boolean {
    // 列表摘要已由 SQL 算好标记（含「声明了登录地址」和「规则文本里提到登录」两种来源）；
    // -1 表示不是列表查询来的对象，按下面的原文逻辑判断。
    if (source.needsLoginFlag >= 0) return source.needsLoginFlag === 1;
    const loginUrl = String(source.loginUrl || '').trim();
    const loginUi = String(source.loginUi || '').trim();
    const loginCheckJs = String(source.loginCheckJs || '').trim();
    const loginHeader = String(source.loginHeader || '').trim();
    if (loginUrl || loginUi || loginCheckJs || loginHeader) {
      return true;
    }
    const rules = `${source.jsLib || ''}\n${source.searchUrl || ''}\n${source.exploreUrl || ''}\n` +
      `${source.bookInfoRule?.init || ''}\n${source.tocRule?.chapterList || ''}\n${source.contentRule?.content || ''}`;
    return /loginCheck|loginUrl|loginUi|book-source-login|请先登[录陆]|需要登[录陆]|账号登[录陆]|网页登录|登[录陆]后/i.test(rules);
  }

  sourceLoggedIn(source: BookSource): boolean {
    if (!this.sourceNeedsLogin(source)) {
      return false;
    }
    if (String(source.loginHeader || '').trim()) {
      return true;
    }
    const loginUrl = VerificationSupport.resolveBookSourceLoginUrl(source);
    const urls = [
      String(source.loginUrl || '').trim(),
      loginUrl,
      this.sourceUrlOrigin(loginUrl),
      String(source.bookSourceUrl || '').trim(),
      this.sourceUrlOrigin(String(source.bookSourceUrl || '').trim())
    ];
    for (const url of urls) {
      if (url && this.hasLoginCookie(CookieStore.getCookie(url))) {
        return true;
      }
    }
    return false;
  }

  hasLoginCookie(cookie: string): boolean {
    return VerificationSupport.hasEffectiveLoginCookie(cookie);
  }

  sourceUrlOrigin(url: string): string {
    const match = (url || '').match(/^(https?:\/\/[^/]+)/i);
    return match && match[1] ? match[1] : '';
  }

  async openSourceActions(source: BookSource, event?: GestureEvent): Promise<void> {
    const finger = event && event.fingerList.length > 0 ? event.fingerList[0] : undefined;
    if (finger) {
      this.contextMenuX = finger.globalX;
      this.contextMenuY = finger.globalY;
    }
    this.actionSourceUrl = source.bookSourceUrl;
    this.actionSourceDetail = null;
    this.showSourceDeleteDialog = false;
    this.showSourceActionDialog = true;
    const detail = await AppDatabase.getInstance().getBookSource(source.bookSourceUrl);
    if (this.actionSourceUrl === source.bookSourceUrl) {
      this.actionSourceDetail = detail;
    }
  }

  updateContextViewport(area: Area): void {
    const width = Number(area.width);
    const height = Number(area.height);
    if (Number.isFinite(width) && width > 0) this.contextViewportWidth = width;
    if (Number.isFinite(height) && height > 0) this.contextViewportHeight = height;
  }

  contextMenuLeft(menuWidth: number): number {
    return Math.max(12, Math.min(this.contextMenuX - 18, this.contextViewportWidth - menuWidth - 12));
  }

  contextMenuTop(menuHeight: number): number {
    const below = this.contextMenuY + 12;
    if (below + menuHeight <= this.contextViewportHeight - 12) return below;
    return Math.max(this.statusBarHeight + 8, this.contextMenuY - menuHeight - 12);
  }

  closeSourceActions(): void {
    this.showSourceActionDialog = false;
    this.actionSourceUrl = '';
    this.actionSourceDetail = null;
  }

  enterActionSourceSelection(): void {
    const sourceUrl = this.actionSourceUrl;
    if (!sourceUrl) {
      return;
    }
    this.showSourceActionDialog = false;
    this.actionSourceUrl = '';
    this.actionSourceDetail = null;
    this.showAddDialog = false;
    this.showMoreActionDialog = false;
    this.selectionMode = true;
    this.selectedSourceUrls = [sourceUrl];
  }

  actionSource(): BookSource | null {
    if (this.actionSourceDetail && this.actionSourceDetail.bookSourceUrl === this.actionSourceUrl) {
      return this.actionSourceDetail;
    }
    return this.sources.find((source: BookSource) => source.bookSourceUrl === this.actionSourceUrl) || null;
  }

  actionSourceName(): string {
    const source = this.actionSource();
    return source ? (source.bookSourceName || source.bookSourceUrl) : '当前书源';
  }

  actionSourceNeedsLogin(): boolean {
    const source = this.actionSource();
    return source ? this.sourceNeedsLogin(source) : false;
  }

  actionSourceLoggedIn(): boolean {
    const source = this.actionSource();
    return source ? this.sourceLoggedIn(source) : false;
  }

  actionSourceEnabled(): boolean {
    const source = this.actionSource();
    return source ? source.enabled : false;
  }

  actionSourceLocked(): boolean {
    const source = this.actionSource();
    return source ? source.isLocked : false;
  }

  actionSourcePinned(): boolean {
    const source = this.actionSource();
    return source ? source.isPinned : false;
  }

  actionSourceTlsTrusted(): boolean {
    const source = this.actionSource();
    return source ? TlsTrustStore.isTrustedUrl(source.bookSourceUrl) : false;
  }

  sourceActionMenuHeight(): number {
    const trustHeight = this.actionSourceTlsTrusted() ? 44 : 0;
    const debugHeight = 44;
    // 有历史校验收据时多一项「校验详情」。
    const reportHeight = this.lastCheckMessage(this.actionSourceUrl) ? 44 : 0;
    if (this.actionSourceLocked()) {
      return (this.actionSourceNeedsLogin() ? 320 : 276) + trustHeight + debugHeight + reportHeight;
    }
    return (this.actionSourceNeedsLogin() ? 496 : 452) + trustHeight + debugHeight + reportHeight;
  }

  async revokeActionSourceTlsTrust(): Promise<void> {
    const source = this.actionSource();
    if (!source) return;
    const host = TlsTrustStore.hostFromUrl(source.bookSourceUrl);
    this.closeSourceActions();
    if (!host) return;
    try {
      await TlsTrustStore.revokeHost(getContext(this) as common.UIAbilityContext, host);
      HdsFeedback.showToast(`已恢复 ${host} 的严格证书校验`);
    } catch (e) {
      console.error('取消证书信任失败:', e);
      HdsFeedback.showToast('取消证书信任失败');
    }
  }

  async toggleActionSourcePinned(): Promise<void> {
    const source = this.actionSource();
    if (!source || this.isBatchOperating) return;
    const sourceUrl = source.bookSourceUrl;
    const pinned = !source.isPinned;
    this.closeSourceActions();
    const currentIndex = this.allSources.findIndex((item: BookSource) => item.bookSourceUrl === sourceUrl);
    if (currentIndex < 0) return;
    const next = this.allSources.slice();
    const moved = next.splice(currentIndex, 1)[0];
    moved.isPinned = pinned;
    await AppDatabase.getInstance().setBookSourcePinned(sourceUrl, pinned);
    if (pinned) {
      next.unshift(moved);
    } else {
      const pinnedCount = next.filter((item: BookSource) => item.isPinned).length;
      next.splice(pinnedCount, 0, moved);
    }
    await this.applyAndPersistSourceOrder(next, pinned ? '书源已置顶' : '已取消置顶');
  }

  async moveActionSourceToBottom(): Promise<void> {
    const source = this.actionSource();
    if (!source || this.isBatchOperating) return;
    const sourceUrl = source.bookSourceUrl;
    this.closeSourceActions();
    const currentIndex = this.allSources.findIndex((item: BookSource) => item.bookSourceUrl === sourceUrl);
    if (currentIndex < 0) return;
    const next = this.allSources.slice();
    const moved = next.splice(currentIndex, 1)[0];
    moved.isPinned = false;
    await AppDatabase.getInstance().setBookSourcePinned(sourceUrl, false);
    next.push(moved);
    await this.applyAndPersistSourceOrder(next, '书源已置底');
  }

  openActionSourceGroup(): void {
    const source = this.actionSource();
    if (!source) return;
    if (source.isLocked) {
      this.closeSourceActions();
      HdsFeedback.showToast('请先解锁书源');
      return;
    }
    const sourceUrl = source.bookSourceUrl;
    const groupName = source.bookSourceGroup || '';
    this.closeSourceActions();
    this.groupActionSourceUrl = sourceUrl;
    this.groupNameInput = groupName;
    this.showGroupDialog = true;
  }

  async toggleActionSourceLocked(): Promise<void> {
    const source = this.actionSource();
    if (!source || this.isBatchOperating) return;
    const locked = !source.isLocked;
    await AppDatabase.getInstance().setBookSourceLocked(source.bookSourceUrl, locked);
    source.isLocked = locked;
    this.closeSourceActions();
    await this.loadSources();
    HdsFeedback.showToast(locked ? '书源已锁定' : '书源已解锁');
  }

  openActionSourceSearch(): void {
    const source = this.actionSource();
    if (!source) {
      this.closeSourceActions();
      HdsFeedback.showToast('书源不存在');
      return;
    }
    const nonce = AppStorage.get<number>('singleSourceSearchNonce') || 0;
    AppStorage.setOrCreate('singleSourceSearchUrl', source.bookSourceUrl);
    AppStorage.setOrCreate('singleSourceSearchName', source.bookSourceName || source.bookSourceUrl);
    AppStorage.setOrCreate('singleSourceSearchNonce', nonce + 1);
    this.closeSourceActions();
    router.back();
  }

  async openActionSourceLogin(): Promise<void> {
    const summary = this.actionSource();
    if (!summary) {
      return;
    }
    const source = await AppDatabase.getInstance().getBookSource(summary.bookSourceUrl);
    if (!source || !this.sourceNeedsLogin(source)) {
      HdsFeedback.showToast('书源不存在');
      return;
    }
    this.showSourceActionDialog = false;
    const dynamicLoginUi = BookSourceScriptRunner.dynamicLoginUiScript(source);
    let loginItems: BookSourceLoginItem[] = [];
    try {
      loginItems = await this.resolveSourceLoginItems(source);
    } catch (error) {
      this.actionSourceUrl = '';
      HdsFeedback.showToast(`登录界面脚本执行失败：${this.importErrorMessage(error as Object)}`);
      return;
    }
    if (loginItems.length > 0) {
      const loginInfo = BookSourceLoginWebRuntime.parseRecord(source.loginInfo);
      let compatibilityValueSeeded = false;
      for (const item of loginItems) {
        const compatibilityDefault = this.sourceLoginCompatibilityDefault(source, item);
        if (compatibilityDefault && loginInfo[item.name] === undefined) {
          loginInfo[item.name] = compatibilityDefault;
          compatibilityValueSeeded = true;
        }
        if ((this.isSourceLoginInput(item) || this.isSourceLoginChoice(item)) &&
          loginInfo[item.name] !== undefined) {
          item.value = loginInfo[item.name];
        } else if (this.isSourceLoginChoice(item) && !item.value) {
          item.value = item.defaultValue || (item.chars.length > 0 ? item.chars[0] : '');
        }
      }
      this.hydrateSourceLoginItemStates(source, loginItems);
      this.actionSourceDetail = source;
      this.sourceLoginItems = loginItems;
      if (compatibilityValueSeeded) {
        source.loginInfo = BookSourceLoginWebRuntime.mergeRecord(source.loginInfo, loginInfo);
        await AppDatabase.getInstance().updateBookSourceLoginRuntime(source.bookSourceUrl,
          source.variable, source.loginHeader, source.loginInfo);
      }
      this.showSourceLoginUiDialog = true;
      return;
    }
    if (dynamicLoginUi) {
      this.actionSourceUrl = '';
      HdsFeedback.showToast('登录界面脚本未返回有效控件，请检查书源 loginUi 配置');
      return;
    }
    const loginEntryUrl = VerificationSupport.resolveBookSourceLoginUrl(source) ||
      VerificationSupport.pickVerificationUrl(source, source.bookSourceUrl);
    if (!loginEntryUrl || !/^https?:\/\//i.test(loginEntryUrl)) {
      this.actionSourceUrl = '';
      HdsFeedback.showToast('未找到可用的网页登录地址，请检查书源登录配置');
      return;
    }
    this.openSourceLoginBrowser(source, loginEntryUrl, `${source.bookSourceName || '书源'} 登录`, true);
  }

  async resolveSourceLoginItems(source: BookSource): Promise<BookSourceLoginItem[]> {
    const dynamicScript = BookSourceScriptRunner.dynamicLoginUiScript(source);
    if (!dynamicScript) return BookSourceScriptRunner.loginItems(source);
    const staticItems = BookSourceScriptRunner.loginItems(source);
    if (staticItems.length > 0) return staticItems;
    const result = await this.runSourceLoginAction(source, dynamicScript);
    if (result.errorMessage) throw new Error(result.errorMessage);
    return BookSourceScriptRunner.parseLoginItems(result.resultValue);
  }

  sourceLoginCompatibilityDefault(source: BookSource, item: BookSourceLoginItem): string {
    // Login values and API credentials must come from the user/imported source. The application
    // never supplies a service-specific default credential.
    return '';
  }

  async executeSourceLoginAction(item: BookSourceLoginItem): Promise<void> {
    const currentSource = this.actionSourceDetail;
    if (!currentSource || !item.action || this.isExecutingLoginAction) return;
    if (BookSourceRuntimeRouter.isDirectUrlAction(item.action)) {
      this.showSourceLoginUiDialog = false;
      this.sourceLoginItems = [];
      this.openSourceLoginBrowser(currentSource, item.action.trim(),
        `${currentSource.bookSourceName || '书源'} · ${item.name}`, /(?:登录|login)/i.test(item.name));
      return;
    }
    this.isExecutingLoginAction = true;
    this.syncSourceLoginInfo(currentSource);
    try {
      let source = currentSource;
      const persistedSource = await AppDatabase.getInstance().getBookSource(currentSource.bookSourceUrl);
      if (persistedSource) {
        const inputValues = BookSourceLoginWebRuntime.parseRecord(currentSource.loginInfo);
        persistedSource.loginInfo = BookSourceLoginWebRuntime.mergeRecord(persistedSource.loginInfo, inputValues);
        source = persistedSource;
        this.actionSourceDetail = source;
      }
      const previousVariable = source.variable || '';
      const result = await this.runSourceLoginAction(source, item.action);
      if (result.errorMessage) throw new Error(result.errorMessage);
      source.variable = result.variable;
      source.loginHeader = result.loginHeader;
      source.loginInfo = result.loginInfo;
      await AppDatabase.getInstance().updateBookSourceLoginRuntime(source.bookSourceUrl,
        source.variable, source.loginHeader, source.loginInfo);
      if (this.shouldInvalidateExploreAfterLoginAction(item, result)) {
        await this.invalidateRuntimeExplore(source);
      }
      if (result.refreshLoginRequested) {
        const refreshedItems = await this.resolveSourceLoginItems(source);
        this.sourceLoginItems = refreshedItems;
        this.refreshSourceLoginItemsFromRuntime(source);
      }
      this.hydrateSourceLoginItemStates(source, this.sourceLoginItems, result.toastMessage, item.name);
      this.sourceLoginItems = this.sourceLoginItems.slice();
      this.markSourceLoginCompleted(item, result);
      if (result.toastMessage) {
        HdsFeedback.showToast(result.toastMessage.trim() || '操作成功');
      } else if (result.variable !== previousVariable && result.variable.trim()) {
        HdsFeedback.showToast(/token/i.test(`${item.name}\n${item.action}`) ? 'Token 已获取并保存到书源变量' : '书源变量已更新');
      } else if (result.logMessage) {
        HdsFeedback.showToast(result.logMessage.trim());
      } else if (!result.requestedSearchKeyword && !result.refreshExploreRequested &&
        !result.requestedUrl && !result.requestedHtml) {
        HdsFeedback.showToast('操作已执行，书源没有返回提示信息');
      }
      if (result.requestedSearchKeyword) {
        this.openRuntimeSourceSearch(source, result.requestedSearchKeyword);
        return;
      }
      if (result.refreshExploreRequested) {
        await this.refreshRuntimeExplore(source);
        return;
      }
      if (result.requestedUrl || result.requestedHtml) {
        this.showSourceLoginUiDialog = false;
        this.sourceLoginItems = [];
        const isLogin = /(?:登录|login)/i.test(item.name) ||
          /\/login(?:\.html)?(?:[?#]|$)/i.test(result.requestedUrl);
        this.openSourceLoginBrowser(source, result.requestedUrl || 'about:blank',
          result.requestedTitle || `${source.bookSourceName || '书源'} · ${item.name}`, isLogin,
          '', result.requestedHtml, result.requestedInjectJs);
        return;
      }
      this.actionSourceDetail = source;
      if (this.sourceLoginItems.length > 0) {
        this.refreshSourceLoginItemsFromRuntime(source);
        this.showSourceLoginUiDialog = true;
      }
    } catch (error) {
      console.error('[SourceLoginRuntime] action failed:', currentSource.bookSourceName, item.name,
        this.importErrorMessage(error as Object));
      const missing = BookSourceRuntimeRouter.missingCapabilityMessage(this.loginRuntimeDecision);
      HdsFeedback.showToast(`登录动作失败：${this.importErrorMessage(error as Object)}${missing ? `\n${missing}` : ''}`);
    } finally {
      this.isExecutingLoginAction = false;
    }
  }

  isSourceLoginInput(item: BookSourceLoginItem): boolean {
    const type = (item.type || '').toLowerCase();
    return type === 'text' || type === 'password' || type === 'email' || type === 'number' || type === 'input';
  }

  isSourceLoginToggle(item: BookSourceLoginItem): boolean {
    return (item.type || '').toLowerCase() === 'toggle';
  }

  isSourceLoginSelect(item: BookSourceLoginItem): boolean {
    return (item.type || '').toLowerCase() === 'select';
  }

  isSourceLoginChoice(item: BookSourceLoginItem): boolean {
    return this.isSourceLoginToggle(item) || this.isSourceLoginSelect(item);
  }

  sourceLoginItemDisplayName(item: BookSourceLoginItem): string {
    const viewName = (item.viewName || '').trim().replace(/^(['"])(.*)\1$/, '$2').trim();
    return viewName || item.name;
  }

  sourceLoginChoiceValue(item: BookSourceLoginItem): string {
    return (item.value || item.defaultValue || (item.chars.length > 0 ? item.chars[0] : '')).trim();
  }

  sourceLoginToggleOn(item: BookSourceLoginItem): boolean {
    const value = this.sourceLoginChoiceValue(item);
    if (item.chars.length > 1) return value === item.chars[1];
    return /^(?:true|1|on|yes|enabled|enable|开启|已开启|✅)$/i.test(value);
  }

  sourceLoginSelectOptions(item: BookSourceLoginItem): SelectOption[] {
    const options: SelectOption[] = [];
    for (const value of item.chars) options.push({ value: value });
    if (options.length === 0) options.push({ value: this.sourceLoginChoiceValue(item) || '未设置' });
    return options;
  }

  sourceLoginSelectIndex(item: BookSourceLoginItem): number {
    const index = item.chars.indexOf(this.sourceLoginChoiceValue(item));
    return index >= 0 ? index : 0;
  }

  sourceLoginButtonLabel(item: BookSourceLoginItem): string {
    return item.status ? `${item.name} · ${item.status}` : item.name;
  }

  sourceLoginItemRenderKey(item: BookSourceLoginItem, index: number): string {
    let renderState = '';
    if (this.isSourceLoginChoice(item)) {
      renderState = this.sourceLoginChoiceValue(item);
    } else if (!this.isSourceLoginInput(item)) {
      renderState = item.status || '';
    }
    return `${index}_${item.name}_${item.type}_${item.action}_${renderState}`;
  }

  updateSourceLoginToggle(index: number, isOn: boolean): void {
    if (index < 0 || index >= this.sourceLoginItems.length) return;
    const item = this.sourceLoginItems[index];
    const offValue = item.chars.length > 0 ? item.chars[0] : 'false';
    const onValue = item.chars.length > 1 ? item.chars[1] : 'true';
    this.updateSourceLoginChoice(index, isOn ? onValue : offValue);
  }

  updateSourceLoginSelect(index: number, selectedIndex: number): void {
    if (index < 0 || index >= this.sourceLoginItems.length) return;
    const item = this.sourceLoginItems[index];
    if (selectedIndex < 0 || selectedIndex >= item.chars.length) return;
    this.updateSourceLoginChoice(index, item.chars[selectedIndex]);
  }

  updateSourceLoginChoice(index: number, value: string): void {
    if (index < 0 || index >= this.sourceLoginItems.length) return;
    const items = this.sourceLoginItems.slice();
    const copy = this.copySourceLoginItem(items[index]);
    copy.value = value;
    items[index] = copy;
    this.sourceLoginItems = items;
    const source = this.actionSourceDetail;
    if (!source) return;
    this.syncSourceLoginInfo(source);
    AppDatabase.getInstance().updateBookSourceLoginRuntime(source.bookSourceUrl,
      source.variable, source.loginHeader, source.loginInfo).catch((error: Object): void => {
      console.warn('保存书源登录选项失败:', error);
    });
    if (copy.action) this.executeSourceLoginAction(copy);
  }

  copySourceLoginItem(item: BookSourceLoginItem): BookSourceLoginItem {
    const copy = new BookSourceLoginItem();
    copy.name = item.name;
    copy.type = item.type;
    copy.action = item.action;
    copy.value = item.value;
    copy.placeholder = item.placeholder;
    copy.viewName = item.viewName;
    copy.chars = item.chars.slice();
    copy.defaultValue = item.defaultValue;
    copy.status = item.status;
    return copy;
  }

  markSourceLoginCompleted(item: BookSourceLoginItem, result: LoginRuntimeStep): void {
    if (!/(?:登录|login)/i.test(`${item.name}\n${item.action}`)) return;
    const message = result.toastMessage || '';
    if (result.errorMessage || /(?:失败|错误|未登录|请先|请输入)/.test(message)) return;
    const operations = BookSourceLoginWebRuntime.parseCookieOperations(result.cookieOperations);
    const hasLoginCookie = operations.some((operation: LoginCookieOperation): boolean =>
      operation.operation === 'set' && operation.value.includes('='));
    if (!(result.loginHeader || '').trim() && !hasLoginCookie && !/(?:成功|欢迎回来|已登录)/.test(message)) return;
    AppStorage.setOrCreate('pendingVerificationUrl', '');
    AppStorage.setOrCreate('pendingVerificationTitle', '');
    AppStorage.setOrCreate('verificationCompletedAt', Date.now());
  }

  updateSourceLoginInput(index: number, value: string): void {
    if (index < 0 || index >= this.sourceLoginItems.length) return;
    const items = this.sourceLoginItems.slice();
    const copy = this.copySourceLoginItem(items[index]);
    copy.value = value;
    items[index] = copy;
    this.sourceLoginItems = items;
  }

  /**
   * A loginUi with only input fields has no action button; Android Legado runs the loginUrl
   * script's `login()` function when the user confirms the dialog. Mirror that: show a confirm
   * button only when the source's loginUrl JavaScript actually defines `login`.
   */
  sourceLoginSupportsConfirmAction(source: BookSource | null): boolean {
    if (!source) return false;
    const hasInput = this.sourceLoginItems.some((item: BookSourceLoginItem): boolean =>
      this.isSourceLoginInput(item) || this.isSourceLoginChoice(item));
    if (!hasInput) return false;
    const js = `${source.loginUrl || ''}`;
    return /\bfunction\s+login\s*\(/.test(js) || /\blogin\s*=\s*function\b/.test(js);
  }

  async confirmSourceLoginInputs(): Promise<void> {
    const source = this.actionSourceDetail;
    if (!source || this.isExecutingLoginAction) return;
    this.syncSourceLoginInfo(source);
    const item = new BookSourceLoginItem();
    item.name = '登录';
    item.type = 'button';
    item.action = `if(typeof login==='function'){login();}'';`;
    await this.executeSourceLoginAction(item);
  }

  syncSourceLoginInfo(source: BookSource): void {
    const values = BookSourceLoginWebRuntime.parseRecord(source.loginInfo);
    for (const item of this.sourceLoginItems) {
      if ((this.isSourceLoginInput(item) || this.isSourceLoginChoice(item)) && item.name) {
        values[item.name] = item.value || item.defaultValue || '';
      }
    }
    source.loginInfo = BookSourceLoginWebRuntime.mergeRecord(source.loginInfo, values);
  }

  refreshSourceLoginItemsFromRuntime(source: BookSource): void {
    const values = BookSourceLoginWebRuntime.parseRecord(source.loginInfo);
    const items = this.sourceLoginItems.slice();
    for (let index = 0; index < items.length; index++) {
      const item = items[index];
      if ((!this.isSourceLoginInput(item) && !this.isSourceLoginChoice(item)) ||
        values[item.name] === undefined) continue;
      const copy = this.copySourceLoginItem(item);
      copy.value = values[item.name];
      items[index] = copy;
    }
    this.sourceLoginItems = items;
  }

  hydrateSourceLoginItemStates(source: BookSource, items: BookSourceLoginItem[],
    toastMessage: string = '', targetName: string = ''): void {
    const states: Record<string, string> = {};
    this.appendSourceLoginStateValues(states, BookSourceLoginWebRuntime.parseRecord(source.loginInfo), '', 0);
    this.appendSourceLoginStateValues(states, BookSourceLoginWebRuntime.runtimeState(source.loginInfo), '', 0);
    this.appendSourceLoginVariableValues(states, source.variable || '');
    const toastStatus = this.sourceLoginStatusFromToast(toastMessage);
    for (const item of items) {
      if (this.isSourceLoginChoice(item) || this.isSourceLoginInput(item)) continue;
      item.status = this.sourceLoginStoredButtonStatus(item, states);
      if (!item.status && source.variable.trim().length > 60 &&
        /(?:邀请码.*注册|注册.*token)/i.test(item.name)) item.status = '已获取';
      if (toastStatus && targetName && item.name === targetName && !item.status) item.status = toastStatus;
    }
  }

  appendSourceLoginVariableValues(states: Record<string, string>, raw: string): void {
    const value = (raw || '').trim();
    if (!value) return;
    try {
      const parsed = JSON.parse(value) as Object;
      this.appendSourceLoginStateValues(states, parsed, 'variable', 0);
    } catch (_) {
      const parts = value.split(/&&|[&;,\n]/);
      for (const part of parts) {
        const match = part.match(/^\s*([^=:]+)\s*[=:]\s*(.*?)\s*$/);
        if (!match) continue;
        const key = this.normalizeSourceLoginStateKey(match[1]);
        if (key) states[key] = match[2] || '';
      }
    }
  }

  appendSourceLoginStateValues(states: Record<string, string>, value: Object,
    parentKey: string, depth: number): void {
    if (depth > 6 || value === null || value === undefined) return;
    if (Array.isArray(value)) {
      const values = value as Object[];
      for (const item of values) this.appendSourceLoginStateValues(states, item, parentKey, depth + 1);
      return;
    }
    if (typeof value !== 'object') {
      const normalized = this.normalizeSourceLoginStateKey(parentKey);
      if (normalized) states[normalized] = String(value);
      return;
    }
    const record = value as Record<string, Object>;
    const recordKeys = Object.keys(record);
    for (const key of recordKeys) {
      const childKey = parentKey ? `${parentKey}.${key}` : key;
      const child = record[key];
      if (child !== null && child !== undefined && typeof child === 'object') {
        this.appendSourceLoginStateValues(states, child, childKey, depth + 1);
      } else {
        const normalized = this.normalizeSourceLoginStateKey(childKey);
        if (normalized) states[normalized] = String(child === null || child === undefined ? '' : child);
        const shortKey = this.normalizeSourceLoginStateKey(key);
        if (shortKey) states[shortKey] = String(child === null || child === undefined ? '' : child);
      }
    }
  }

  normalizeSourceLoginStateKey(value: string): string {
    return (value || '').toLowerCase().replace(/[\s\p{P}\p{S}]/gu, '');
  }

  sourceLoginStoredButtonStatus(item: BookSourceLoginItem, states: Record<string, string>): string {
    const name = this.normalizeSourceLoginStateKey(item.name);
    const action = (item.action || '').toLowerCase();
    const choiceStatus = this.sourceLoginStoredChoiceStatus(action, states);
    if (choiceStatus) return choiceStatus;
    const switchLike = name.includes('开关') || name.includes('同步') || name.includes('显示') ||
      name.includes('简介') || name.includes('网络模式') ||
      /toggle|switch|paracomment|closeimg|set_info|ste\s*\(/i.test(action);
    if (!switchLike) return '';
    const aliases: string[] = [];
    if (name.includes('段评')) aliases.push('段评开关', 'yunpara', 'fqpara', 'paras');
    if (name.includes('图片')) aliases.push('显示图片', '图片开关', 'closeimg', 'close_img');
    if (name.includes('简介')) aliases.push('完整简介', '简介开关', 'info');
    if (name.includes('同步')) aliases.push('同步书架', 'booksync', 'book_sync');
    if (name.includes('目录')) aliases.push('目录显示来源', '目录显示来源开关');
    if (name.includes('网络')) aliases.push('网络模式');
    if (name.includes('下载')) aliases.push('fqdown', 'txt下载开关');
    const switchArgument = action.match(/\b(?:switchsetting|toggle|switch)\s*\(\s*(['"])(.*?)\1/i);
    if (switchArgument && switchArgument[2]) aliases.push(switchArgument[2]);
    aliases.push(item.name.replace(/开关/g, ''), item.name);
    for (const alias of aliases) {
      const normalizedAlias = this.normalizeSourceLoginStateKey(alias);
      if (!normalizedAlias) continue;
      const stateKeys = Object.keys(states);
      for (const key of stateKeys) {
        if (key !== normalizedAlias && !key.endsWith(normalizedAlias) && !normalizedAlias.endsWith(key)) continue;
        return this.sourceLoginStatusLabel(states[key], key.includes('closeimg'));
      }
    }
    return '';
  }

  sourceLoginStoredChoiceStatus(action: string, states: Record<string, string>): string {
    let stateKey = '';
    let expectedValue = '';
    let match = action.match(/\bsettype\s*\(\s*(['"])(.*?)\1/i);
    if (match && match[2] !== undefined) {
      stateKey = 'type';
      expectedValue = match[2];
    } else {
      match = action.match(/\bsetorder\s*\(\s*(['"]?)([^,'"\s)]+)\1/i);
      if (match && match[2] !== undefined) {
        stateKey = 'order';
        expectedValue = match[2];
      } else {
        match = action.match(/\bsetgender\s*\(\s*(['"]?)([^,'"\s)]+)\1/i);
        if (match && match[2] !== undefined) {
          stateKey = 'gender';
          expectedValue = match[2];
        } else {
          match = action.match(/\bsource\.put\s*\(\s*(['"])(.*?)\1\s*,\s*(['"]?)([^,'"\s)]+)\3/i);
          if (match && match[2] !== undefined && match[4] !== undefined) {
            stateKey = match[2];
            expectedValue = match[4];
          }
        }
      }
    }
    const normalizedKey = this.normalizeSourceLoginStateKey(stateKey);
    if (!normalizedKey || states[normalizedKey] === undefined) return '';
    const stored = String(states[normalizedKey] || '').trim().toLowerCase();
    const expected = String(expectedValue || '').trim().toLowerCase();
    return stored === expected ? '已选' : '';
  }

  sourceLoginStatusLabel(value: string, inverted: boolean = false): string {
    const normalized = (value || '').trim().toLowerCase();
    let enabled = false;
    let recognized = true;
    if (/^(?:true|1|on|yes|enabled|enable|开启|已开启|✅)$/.test(normalized)) enabled = true;
    else if (/^(?:false|0|off|no|disabled|disable|关闭|已关闭|❌)$/.test(normalized)) enabled = false;
    else recognized = false;
    if (recognized) {
      if (inverted) enabled = !enabled;
      return enabled ? '已开启' : '已关闭';
    }
    if (!normalized || normalized === 'undefined' || normalized === 'null') return '';
    return value.length > 16 ? '' : value;
  }

  sourceLoginStatusFromToast(message: string): string {
    const text = (message || '').replace(/\s+/g, '');
    if (!text) return '';
    if (/已关闭|❌.*关闭|不显示|已精简|停止同步/.test(text)) return '已关闭';
    if (/已开启|✅.*开启|显示文中图片|已恢复.*简介|自动同步/.test(text)) return '已开启';
    const mode = text.match(/(?:切换为|设置[^为]*为)[：:\s]*([^，。\n]{1,12})(?:模式)?/);
    return mode ? mode[1].replace(/模式$/, '').trim() : '';
  }

  openRuntimeSourceSearch(source: BookSource, keyword: string): void {
    const value = (keyword || '').trim();
    if (!value) return;
    const nonce = AppStorage.get<number>('singleSourceSearchNonce') || 0;
    AppStorage.setOrCreate('singleSourceSearchUrl', source.bookSourceUrl);
    AppStorage.setOrCreate('singleSourceSearchName', source.bookSourceName || source.bookSourceUrl);
    AppStorage.setOrCreate('singleSourceSearchKeyword', value);
    AppStorage.setOrCreate('singleSourceSearchNonce', nonce + 1);
    this.showSourceLoginUiDialog = false;
    this.sourceLoginItems = [];
    router.back();
  }

  async refreshRuntimeExplore(source: BookSource): Promise<void> {
    await this.invalidateRuntimeExplore(source);
    this.showSourceLoginUiDialog = false;
    this.sourceLoginItems = [];
    router.back();
  }

  shouldInvalidateExploreAfterLoginAction(item: BookSourceLoginItem, result: LoginRuntimeStep): boolean {
    const action = `${item.name}\n${item.action}`;
    if (!/(?:登[录陆]|退出|注销|令牌|token)/i.test(action)) return false;
    const outcome = `${result.resultValue || ''}\n${result.toastMessage || ''}`.trim();
    if (/失败|无效|未登[录陆]|请先|错误|异常/i.test(outcome)) return false;
    return /^(?:true|1)(?:\s|$)/i.test(outcome) ||
      /登[录陆]成功|令牌已生效|已退出|已注销|已清除.*(?:登录|令牌|凭证|状态)/i.test(outcome);
  }

  async invalidateRuntimeExplore(source: BookSource): Promise<void> {
    try {
      await ExploreResultCache.clearSource(getContext(this), source.bookSourceUrl);
    } catch (error) {
      console.warn('清理发现缓存失败，将继续请求刷新:', error);
    }
    const nonce = AppStorage.get<number>('bookSourceExploreRefreshNonce') || 0;
    AppStorage.setOrCreate('bookSourceExploreRefreshSourceUrl', source.bookSourceUrl);
    AppStorage.setOrCreate('exploreSourceUrl', source.bookSourceUrl);
    AppStorage.setOrCreate('bookSourceExploreRefreshNonce', nonce + 1);
  }

  saveSourceLoginInputs(): void {
    const source = this.actionSourceDetail;
    if (!source) return;
    this.syncSourceLoginInfo(source);
    AppDatabase.getInstance().updateBookSourceLoginRuntime(source.bookSourceUrl,
      source.variable, source.loginHeader, source.loginInfo).catch((error: Object): void => {
      console.warn('保存书源登录输入失败:', error);
    });
  }

  runSourceLoginAction(source: BookSource, action: string): Promise<LoginRuntimeStep> {
    if (this.loginRuntimeResolve || this.loginRuntimeReject) {
      return Promise.reject(new Error('已有登录动作正在执行'));
    }
    const decision = BookSourceRuntimeRouter.decide(SourceRuntimeStage.LOGIN,
      `${source.jsLib || ''}\n${source.loginUrl || ''}\n${action || ''}`);
    this.loginRuntimeDecision = decision;
    if (decision.capabilities.usesUnmanagedNetwork) {
      return Promise.reject(new Error('登录脚本包含未受执行日志保护的浏览器网络请求，请改用 java.ajax'));
    }
    this.loginRuntimeSource = source;
    this.loginRuntimeBaseSource = this.copyBookSourceRuntime(source);
    this.loginRuntimeAction = action;
    this.loginRuntimeJournal.reset();
    this.loginRuntimeCookies = {};
    this.loginRuntimeCookieUrls = [];
    this.loginRuntimeRequestCount = 0;
    this.loginRuntimeFixedNow = Date.now();
    this.loginRuntimeRandomSeed = Math.max(1, Math.floor(Math.random() * 0x7fffffff));
    this.loginRuntimeCookieSnapshots = {};
    this.loginRuntimeAwaitingBrowser = false;
    this.loginRuntimeBrowserToken = '';
    this.loginRuntimeBrowserUrl = '';
    this.loginRuntimeStepRunning = false;
    return new Promise<LoginRuntimeStep>((resolve, reject) => {
      this.loginRuntimeResolve = resolve;
      this.loginRuntimeReject = reject;
      this.loginRuntimeActive = true;
      this.armLoginRuntimeTimeout();
      if (this.loginRuntimeReady) this.continueLoginRuntime();
    });
  }

  armLoginRuntimeTimeout(): void {
    if (this.loginRuntimeTimeoutId >= 0) clearTimeout(this.loginRuntimeTimeoutId);
    this.loginRuntimeTimeoutId = setTimeout(() => {
      const message = this.loginRuntimeReady ? '登录脚本执行超时' : '登录脚本运行环境未就绪';
      this.finishLoginRuntime(null, message);
    }, 60000);
  }

  continueLoginRuntime(): void {
    if (!this.loginRuntimeActive || this.loginRuntimeStepRunning || !this.loginRuntimeSource) return;
    this.loginRuntimeStepRunning = true;
    this.executeLoginRuntimeStep().catch((error: Object): void => {
      this.finishLoginRuntime(null, this.importErrorMessage(error));
    });
  }

  async executeLoginRuntimeStep(): Promise<void> {
    const source = this.loginRuntimeSource;
    const baseSource = this.loginRuntimeBaseSource;
    if (!source || !baseSource || !this.loginRuntimeActive) return;
    const script = BookSourceLoginWebRuntime.buildScript(baseSource, this.loginRuntimeAction,
      this.loginRuntimeJournal.responses, this.loginRuntimeCookies,
      this.loginRuntimeFixedNow, this.loginRuntimeRandomSeed,
      this.loginRuntimeJournal.appliedOperations('cookie'));
    const raw = await this.runLoginRuntimeScript(script);
    const step = BookSourceLoginWebRuntime.parseResult(raw);
    this.applyLoginCookieOperations(step.cookieOperations);
    if (step.pendingCrypto) {
      const responseKey = `crypto:${step.pendingCrypto}`;
      if (!this.loginRuntimeJournal.hasResponse(responseKey)) {
        const response = await BookSourceLoginCrypto.execute(step.pendingCrypto);
        if (!this.loginRuntimeActive) return;
        this.loginRuntimeJournal.recordResponse(responseKey, response);
      }
      this.loginRuntimeStepRunning = false;
      this.continueLoginRuntime();
      return;
    }
    if (step.pendingCookie) {
      this.snapshotLoginRuntimeCookie(step.pendingCookie);
      this.loginRuntimeCookies[step.pendingCookie] = CookieStore.getCookie(step.pendingCookie);
      if (!this.loginRuntimeCookieUrls.includes(step.pendingCookie)) {
        this.loginRuntimeCookieUrls.push(step.pendingCookie);
      }
      this.loginRuntimeStepRunning = false;
      this.continueLoginRuntime();
      return;
    }
    if (step.pendingWebView) {
      const responseKey = `webview:${step.pendingWebView}`;
      if (!this.loginRuntimeJournal.hasResponse(responseKey)) {
        const response = await this.evaluateLoginRuntimeWebView(step.pendingWebView);
        if (!this.loginRuntimeActive) return;
        this.loginRuntimeJournal.recordResponse(responseKey, response);
      }
      this.loginRuntimeReady = false;
      try {
        this.loginRuntimeController.loadUrl('about:blank');
      } catch (_) {}
      this.loginRuntimeStepRunning = false;
      return;
    }
    if (step.pendingAjax) {
      if (this.loginRuntimeJournal.hasResponse(step.pendingAjax)) {
        this.loginRuntimeStepRunning = false;
        this.continueLoginRuntime();
        return;
      }
      this.loginRuntimeRequestCount++;
      if (this.loginRuntimeRequestCount > 12) {
        this.finishLoginRuntime(null, '登录脚本网络请求次数过多');
        return;
      }
      if (!this.loginRuntimeJournal.markRequestStarted(step.pendingAjax)) {
        this.finishLoginRuntime(null, '登录脚本重复请求未完成，已停止以避免重复提交');
        return;
      }
      const requestSource = this.copyBookSourceRuntime(baseSource);
      requestSource.variable = step.variable;
      requestSource.loginHeader = step.loginHeader;
      requestSource.loginInfo = step.loginInfo;
      this.snapshotLoginRuntimeRequestCookie(step.pendingAjax);
      const response = await this.fetchLoginRuntimeRequest(requestSource, step.pendingAjax);
      if (!this.loginRuntimeActive) return;
      if (!response.success && response.statusCode === 521) {
        this.finishLoginRuntime(null, '接口请求失败（HTTP 521）：服务端源站当前离线，请稍后重试');
        return;
      }
      if (!response.success && !response.body) {
        this.finishLoginRuntime(null, response.error || `HTTP ${response.statusCode}`);
        return;
      }
      this.loginRuntimeJournal.recordResponse(step.pendingAjax, response.body || '');
      for (const key of this.loginRuntimeCookieUrls) {
        this.loginRuntimeCookies[key] = CookieStore.getCookie(key);
      }
      this.loginRuntimeStepRunning = false;
      this.continueLoginRuntime();
      return;
    }
    if (step.pendingBrowserAwait) {
      this.suspendLoginRuntimeForBrowser(step);
      return;
    }
    if (step.errorMessage) {
      this.finishLoginRuntime(step, step.errorMessage);
      return;
    }
    this.finishLoginRuntime(step);
  }

  copyBookSourceRuntime(source: BookSource): BookSource {
    const copy = new BookSource();
    copy.bookSourceUrl = source.bookSourceUrl;
    copy.bookSourceName = source.bookSourceName;
    copy.bookSourceType = source.bookSourceType;
    copy.bookSourceGroup = source.bookSourceGroup;
    copy.bookSourceComment = source.bookSourceComment;
    copy.loginUrl = source.loginUrl;
    copy.loginUi = source.loginUi;
    copy.loginCheckJs = source.loginCheckJs;
    copy.loginHeader = source.loginHeader;
    copy.loginInfo = source.loginInfo;
    copy.rawSourceJson = source.rawSourceJson;
    copy.bookUrlPattern = source.bookUrlPattern;
    copy.searchUrl = source.searchUrl;
    copy.exploreUrl = source.exploreUrl;
    copy.jsLib = source.jsLib;
    copy.header = source.header;
    copy.bookListRule = source.bookListRule;
    copy.searchRule = source.searchRule;
    copy.exploreRule = source.exploreRule;
    copy.bookInfoRule = source.bookInfoRule;
    copy.tocRule = source.tocRule;
    copy.contentRule = source.contentRule;
    copy.variableComment = source.variableComment;
    copy.variable = source.variable;
    copy.lastUpdateTime = source.lastUpdateTime;
    copy.respondTime = source.respondTime;
    copy.customOrder = source.customOrder;
    copy.customButton = source.customButton;
    copy.eventListener = source.eventListener;
    copy.isPinned = source.isPinned;
    copy.enabled = source.enabled;
    copy.enabledExplore = source.enabledExplore;
    copy.isLocked = source.isLocked;
    copy.validationStatus = source.validationStatus;
    copy.weight = source.weight;
    copy.concurrentRate = source.concurrentRate;
    copy.enabledCookieJar = source.enabledCookieJar;
    return copy;
  }

  runLoginRuntimeScript(script: string): Promise<string> {
    return new Promise<string>((resolve, reject) => {
      let completed = false;
      const timeoutId = setTimeout(() => {
        if (completed) return;
        completed = true;
        this.loginRuntimeReady = false;
        try {
          this.loginRuntimeController.loadUrl('about:blank');
        } catch (_) {}
        reject(new Error('登录脚本引擎响应超时'));
      }, 15000);
      this.loginRuntimeController.runJavaScript(script)
        .then((result: string): void => {
          if (completed) return;
          completed = true;
          clearTimeout(timeoutId);
          resolve(result);
        })
        .catch((error: Object): void => {
          if (completed) return;
          completed = true;
          clearTimeout(timeoutId);
          reject(error);
        });
    });
  }

  async evaluateLoginRuntimeWebView(rawRequest: string): Promise<string> {
    let url = '';
    let script = '';
    try {
      const request = JSON.parse(rawRequest || '{}') as Record<string, Object>;
      url = String(request['url'] || '');
      script = String(request['script'] || '');
    } catch (_) {}
    if (!/^https?:\/\//i.test(url)) throw new Error('java.webView 地址无效');
    await new Promise<void>((resolve, reject) => {
      let completed = false;
      const timer = setTimeout(() => {
        if (completed) return;
        completed = true;
        this.loginRuntimeWebViewPageResolve = null;
        reject(new Error('java.webView 页面加载超时'));
      }, 20000);
      this.loginRuntimeWebViewPageResolve = (): void => {
        if (completed) return;
        completed = true;
        clearTimeout(timer);
        resolve();
      };
      this.loginRuntimeReady = false;
      try {
        this.loginRuntimeController.loadUrl(url);
      } catch (error) {
        completed = true;
        clearTimeout(timer);
        this.loginRuntimeWebViewPageResolve = null;
        reject(error as Error);
      }
    });
    const raw = await this.loginRuntimeController.runJavaScript(script || 'document.documentElement.outerHTML');
    const value = String(raw || '');
    if (value.startsWith('"') && value.endsWith('"')) {
      try {
        return String(JSON.parse(value) || '');
      } catch (_) {}
    }
    return value;
  }

  fetchLoginRuntimeRequest(source: BookSource, requestUrl: string): Promise<HttpResponse> {
    const client = new HttpClient(15000);
    return new Promise<HttpResponse>((resolve) => {
      let completed = false;
      const timeoutId = setTimeout(() => {
        if (completed) return;
        completed = true;
        client.cancelAll();
        resolve({
          url: requestUrl,
          statusCode: 0,
          headers: {},
          body: '',
          success: false,
          error: '登录请求超时，请检查网络或切换书源线路'
        });
      }, 20000);
      new AnalyzeUrl(source, client).fetch(requestUrl)
        .then((response: HttpResponse): void => {
          if (completed) return;
          completed = true;
          clearTimeout(timeoutId);
          if ((response.body || '').length > 8 * 1024 * 1024) {
            resolve({
              url: response.url,
              statusCode: response.statusCode,
              headers: response.headers,
              body: '',
              success: false,
              error: '登录响应过大'
            });
            return;
          }
          resolve(response);
        })
        .catch((error: Object): void => {
          if (completed) return;
          completed = true;
          clearTimeout(timeoutId);
          resolve({
            url: requestUrl,
            statusCode: 0,
            headers: {},
            body: '',
            success: false,
            error: this.importErrorMessage(error)
          });
        });
    });
  }

  applyLoginCookieOperations(raw: string): void {
    const operations: LoginCookieOperation[] = BookSourceLoginWebRuntime.parseCookieOperations(raw);
    for (const operation of operations) {
      const payload = `${operation.operation}\n${operation.url}\n${operation.name}\n${operation.value}`;
      if (!this.loginRuntimeJournal.markOperationApplied('cookie', payload)) continue;
      this.snapshotLoginRuntimeCookie(operation.url);
      if (operation.operation === 'set') {
        CookieStore.setCookies(operation.url, operation.value);
      } else if (operation.operation === 'replace') {
        CookieStore.replaceCookies(operation.url, operation.value);
      } else if (operation.operation === 'remove') {
        CookieStore.removeCookie(operation.url, operation.name || undefined);
      }
      this.loginRuntimeCookies[operation.url] = CookieStore.getCookie(operation.url);
      if (!this.loginRuntimeCookieUrls.includes(operation.url)) {
        this.loginRuntimeCookieUrls.push(operation.url);
      }
    }
    if (operations.length > 0) CookieStore.saveAsync();
  }

  snapshotLoginRuntimeCookie(url: string): void {
    const key = (url || '').trim();
    if (!key || this.loginRuntimeCookieSnapshots[key] !== undefined) return;
    this.loginRuntimeCookieSnapshots[key] = CookieStore.getCookie(key);
  }

  snapshotLoginRuntimeRequestCookie(requestUrl: string): void {
    const match = (requestUrl || '').match(/^https?:\/\/[^\s,]+/i);
    if (!match || !match[0]) return;
    const url = match[0];
    this.snapshotLoginRuntimeCookie(url);
    if (!this.loginRuntimeCookieUrls.includes(url)) this.loginRuntimeCookieUrls.push(url);
    const origin = url.match(/^(https?:\/\/[^/?#]+)/i);
    if (origin && origin[1] && !this.loginRuntimeCookieUrls.includes(origin[1])) {
      this.snapshotLoginRuntimeCookie(origin[1]);
      this.loginRuntimeCookieUrls.push(origin[1]);
    }
  }

  rollbackLoginRuntimeCookies(): void {
    const urls = Object.keys(this.loginRuntimeCookieSnapshots);
    for (const url of urls) {
      CookieStore.removeCookie(url);
      const snapshot = this.loginRuntimeCookieSnapshots[url] || '';
      if (snapshot) CookieStore.setCookies(url, snapshot);
    }
    CookieStore.saveSync();
  }

  suspendLoginRuntimeForBrowser(step: LoginRuntimeStep): void {
    const source = this.loginRuntimeSource;
    if (!source || !step.pendingBrowserAwait) {
      this.finishLoginRuntime(null, '浏览器等待参数无效');
      return;
    }
    if (this.loginRuntimeTimeoutId >= 0) clearTimeout(this.loginRuntimeTimeoutId);
    this.loginRuntimeTimeoutId = -1;
    const token = `${Date.now()}_${Math.floor(Math.random() * 1000000000)}`;
    this.loginRuntimeAwaitingBrowser = true;
    this.loginRuntimeBrowserToken = token;
    this.loginRuntimeBrowserUrl = step.pendingBrowserAwait;
    this.loginRuntimeStepRunning = false;
    AppStorage.setOrCreate('bookSourceBrowserAwaitResultToken', '');
    AppStorage.setOrCreate('bookSourceBrowserAwaitResultBody', '');
    AppStorage.setOrCreate('bookSourceBrowserAwaitResultError', '');
    this.showSourceLoginUiDialog = false;
    this.openSourceLoginBrowser(source, step.pendingBrowserAwait,
      step.pendingBrowserTitle || `${source.bookSourceName || '书源'} 网页操作`, false, token);
  }

  resumeLoginRuntimeBrowserAwait(): void {
    if (!this.loginRuntimeAwaitingBrowser || !this.loginRuntimeBrowserToken || !this.loginRuntimeActive) return;
    const resultToken = AppStorage.get<string>('bookSourceBrowserAwaitResultToken') || '';
    if (resultToken !== this.loginRuntimeBrowserToken) return;
    const body = AppStorage.get<string>('bookSourceBrowserAwaitResultBody') || '';
    const error = AppStorage.get<string>('bookSourceBrowserAwaitResultError') || '';
    AppStorage.setOrCreate('bookSourceBrowserAwaitResultToken', '');
    AppStorage.setOrCreate('bookSourceBrowserAwaitResultBody', '');
    AppStorage.setOrCreate('bookSourceBrowserAwaitResultError', '');
    const browserUrl = this.loginRuntimeBrowserUrl;
    this.loginRuntimeAwaitingBrowser = false;
    this.loginRuntimeBrowserToken = '';
    this.loginRuntimeBrowserUrl = '';
    if (error) {
      this.finishLoginRuntime(null, error);
      return;
    }
    // startBrowserAwait() resumes through deterministic script replay. Refresh every Cookie URL
    // observed before suspension so the resumed pass sees credentials created by the browser,
    // instead of the deliberately cleared pre-login snapshot.
    for (const url of this.loginRuntimeCookieUrls) {
      this.loginRuntimeCookies[url] = CookieStore.getCookie(url);
    }
    if (browserUrl) {
      this.loginRuntimeCookies[browserUrl] = CookieStore.getCookie(browserUrl);
      if (!this.loginRuntimeCookieUrls.includes(browserUrl)) this.loginRuntimeCookieUrls.push(browserUrl);
    }
    this.loginRuntimeJournal.recordResponse(`browser:${browserUrl}`, body);
    this.loginRuntimeStepRunning = false;
    this.armLoginRuntimeTimeout();
    this.continueLoginRuntime();
  }

  finishLoginRuntime(result: LoginRuntimeStep | null, errorMessage: string = ''): void {
    if (!this.loginRuntimeResolve && !this.loginRuntimeReject) return;
    const failed = !!errorMessage || !!result?.errorMessage;
    if (failed) this.rollbackLoginRuntimeCookies();
    if (this.loginRuntimeTimeoutId >= 0) clearTimeout(this.loginRuntimeTimeoutId);
    const resolve = this.loginRuntimeResolve;
    const reject = this.loginRuntimeReject;
    this.loginRuntimeResolve = null;
    this.loginRuntimeReject = null;
    this.loginRuntimeTimeoutId = -1;
    this.loginRuntimeSource = null;
    this.loginRuntimeBaseSource = null;
    this.loginRuntimeAction = '';
    this.loginRuntimeCookies = {};
    this.loginRuntimeCookieUrls = [];
    this.loginRuntimeRequestCount = 0;
    this.loginRuntimeFixedNow = 0;
    this.loginRuntimeRandomSeed = 1;
    this.loginRuntimeCookieSnapshots = {};
    this.loginRuntimeAwaitingBrowser = false;
    this.loginRuntimeBrowserToken = '';
    this.loginRuntimeBrowserUrl = '';
    this.loginRuntimeStepRunning = false;
    this.loginRuntimeActive = false;
    this.loginRuntimeJournal.reset();
    if (errorMessage || result?.errorMessage) {
      if (reject) reject(new Error(errorMessage || result?.errorMessage || '登录动作失败'));
    } else if (result && resolve) {
      resolve(result);
    }
  }

  openSourceLoginBrowser(source: BookSource, url: string, title: string, requireLoginCookie: boolean,
    awaitToken: string = '', html: string = '', injectJs: string = ''): void {
    if (/^https?:\/\//i.test(url || '')) VerificationSupport.requestVerification(url, title, source);
    let payloadToken = '';
    // java.showBrowser(url, null, preloadJs) may carry no HTML at all. The preload script is the
    // only channel through which token-based web login pages can hand credentials back (they are
    // not cookie sessions), so it must survive even without a payload document.
    if (html || injectJs) {
      payloadToken = `${Date.now()}_${Math.floor(Math.random() * 1000000000)}`;
      AppStorage.setOrCreate('bookSourceBrowserPayloadToken', payloadToken);
      AppStorage.setOrCreate('bookSourceBrowserPayloadHtml', html);
      AppStorage.setOrCreate('bookSourceBrowserPayloadBaseUrl', url || 'about:blank');
      AppStorage.setOrCreate('bookSourceBrowserPayloadInjectJs', injectJs || '');
    }
    this.actionSourceUrl = '';
    router.pushUrl({
      url: 'pages/VerifyWeb',
      params: {
        url: url,
        title: title,
        requireLoginCookie: requireLoginCookie ? 'true' : 'false',
        bookSourceBrowserAwaitToken: awaitToken,
        bookSourceBrowserPayloadToken: payloadToken,
        bookSourceVariable: source.variable || ''
      }
    });
  }

  openActionSourceEdit(): void {
    const source = this.actionSource();
    if (!source) {
      return;
    }
    if (source.isLocked) {
      this.closeSourceActions();
      HdsFeedback.showToast('请先解锁书源');
      return;
    }
    this.closeSourceActions();
    router.pushUrl({
      url: 'pages/BookSourceEdit',
      params: { bookSourceUrl: source.bookSourceUrl }
    });
  }

  openActionSourceDebug(): void {
    const source = this.actionSource();
    if (!source) {
      this.closeSourceActions();
      HdsFeedback.showToast('书源不存在');
      return;
    }
    this.closeSourceActions();
    router.pushUrl({
      url: 'pages/BookSourceDebug',
      params: { bookSourceUrl: source.bookSourceUrl }
    });
  }

  async toggleActionSourceEnabled(): Promise<void> {
    const source = this.actionSource();
    if (!source) {
      return;
    }
    this.closeSourceActions();
    await this.toggleSourceEnabled(source);
  }

  async toggleSourceEnabled(source: BookSource): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    if (source.isLocked) {
      HdsFeedback.showToast('锁定的书源不能修改');
      return;
    }
    const enabled = !source.enabled;
    source.enabled = enabled;
    await this.updateSource(source);
    this.allSources = this.allSources.map((item: BookSource) =>
      item.bookSourceUrl === source.bookSourceUrl ? source : item);
    this.reapplySourceFiltersPreservingViewport();
    HdsFeedback.showToast(enabled ? '书源已启用' : '书源已禁用');
  }

  async deleteSourceFromSwipe(source: BookSource): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    if (source.isLocked) {
      HdsFeedback.showToast('锁定的书源不能删除');
      return;
    }
    // 滑动删除与长按菜单共用同一二次确认弹窗，避免误触直接删除。
    this.actionSourceUrl = source.bookSourceUrl;
    this.openSourceDeleteDialog();
  }

  async deleteActionSource(): Promise<void> {
    const source = this.actionSource();
    if (!source || this.isBatchOperating) {
      return;
    }
    if (source.isLocked) {
      this.showSourceDeleteDialog = false;
      HdsFeedback.showToast('锁定的书源不能删除');
      return;
    }
    this.showSourceDeleteDialog = false;
    this.isBatchOperating = true;
    this.batchOperationText = '正在删除书源...';
    try {
      const db = AppDatabase.getInstance();
      await db.deleteBookSource(source.bookSourceUrl);
      this.sources = this.sources.filter((item: BookSource) => item.bookSourceUrl !== source.bookSourceUrl);
      this.allSources = this.allSources.filter((item: BookSource) => item.bookSourceUrl !== source.bookSourceUrl);
      this.visibleSources = this.visibleSources.filter((item: BookSource) => item.bookSourceUrl !== source.bookSourceUrl);
      this.selectedSourceUrls = this.selectedSourceUrls.filter((url: string) => url !== source.bookSourceUrl);
      this.actionSourceUrl = '';
      await this.reconcileSourceGroups();
      HdsFeedback.showToast('书源已删除');
    } catch (e) {
      console.error('删除书源失败:', e);
      HdsFeedback.showToast('删除书源失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  enterSelectionMode(): void {
    this.showAddDialog = false;
    this.selectionMode = true;
    this.selectedSourceUrls = [];
  }

  exitSelectionMode(): void {
    this.stopSourceSelectionAutoScroll();
    this.selectionMode = false;
    this.selectedSourceUrls = [];
    this.showBatchDeleteDialog = false;
    this.showMoreActionDialog = false;
  }

  sourceListItemKey(source: BookSource): string {
    const loginStatus = this.sourceNeedsLogin(source) ? (this.sourceLoggedIn(source) ? 'logged' : 'unlogged') : 'none';
    const positionStatus = `${source.isPinned ? 'pinned' : 'normal'}_${this.isSourceAtBottom(source) ? 'bottom' : 'middle'}`;
    return `${source.bookSourceUrl}_${source.bookSourceGroup || ''}_${source.enabled ? '1' : '0'}_${source.enabledExplore ? '1' : '0'}_${source.isLocked ? 'locked' : 'unlocked'}_${source.validationStatus}_${source.bookSourceName || ''}_${loginStatus}_${positionStatus}`;
  }

  isSourceSelected(bookSourceUrl: string): boolean {
    return this.getSelectedSourceUrlLookup().has(bookSourceUrl);
  }

  getSelectedSourceUrlLookup(): Set<string> {
    if (this.selectedSourceUrlsSnapshot !== this.selectedSourceUrls) {
      this.selectedSourceUrlsSnapshot = this.selectedSourceUrls;
      this.selectedSourceUrlLookup = new Set<string>(this.selectedSourceUrls);
    }
    return this.selectedSourceUrlLookup;
  }

  setSourceSelected(bookSourceUrl: string, selected: boolean): void {
    if (selected) {
      if (!this.isSourceSelected(bookSourceUrl)) {
        this.selectedSourceUrls = this.selectedSourceUrls.concat([bookSourceUrl]);
      }
      return;
    }
    this.selectedSourceUrls = this.selectedSourceUrls.filter((url: string) => url !== bookSourceUrl);
  }

  toggleSourceSelected(bookSourceUrl: string): void {
    this.setSourceSelected(bookSourceUrl, !this.isSourceSelected(bookSourceUrl));
  }

  isAllSelected(): boolean {
    if (this.sources.length === 0) return false;
    const selected = this.getSelectedSourceUrlLookup();
    return this.sources.every((source: BookSource) => selected.has(source.bookSourceUrl));
  }

  selectAllSources(): void {
    const selected = new Set<string>(this.selectedSourceUrls);
    for (const source of this.sources) {
      selected.add(source.bookSourceUrl);
    }
    this.selectedSourceUrls = Array.from(selected.values());
  }

  toggleAllSources(): void {
    if (this.isAllSelected()) {
      const filteredUrls = new Set<string>(this.sources.map((source: BookSource) => source.bookSourceUrl));
      this.selectedSourceUrls = this.selectedSourceUrls.filter((url: string) => !filteredUrls.has(url));
      return;
    }
    this.selectAllSources();
  }

  pruneSelectedSources(): void {
    if (this.selectedSourceUrls.length === 0) {
      return;
    }
    const existingUrls = new Set<string>(this.allSources.map((source: BookSource) => source.bookSourceUrl));
    this.selectedSourceUrls = this.selectedSourceUrls.filter((url: string) => existingUrls.has(url));
  }

  getSelectedSources(): BookSource[] {
    const selected = this.getSelectedSourceUrlLookup();
    return this.allSources.filter((source: BookSource) => selected.has(source.bookSourceUrl));
  }

  getSelectedMutableSources(): BookSource[] {
    return this.getSelectedSources().filter((source: BookSource) => !source.isLocked);
  }

  getSourceGroups(): string[] {
    return [...this.sourceGroups].sort((a: string, b: string) => a.localeCompare(b));
  }

  sourceGroupsFromSources(): string[] {
    const groups: string[] = [];
    for (const source of this.allSources) {
      for (const group of this.sourceGroupNamesOf(source)) {
        if (!groups.includes(group)) {
          groups.push(group);
        }
      }
    }
    return groups.sort((a: string, b: string) => a.localeCompare(b));
  }

  /** 拆开逗号分隔的多分组字段，去空去重。 */
  sourceGroupNamesOf(source: BookSource): string[] {
    const raw = (source.bookSourceGroup || '').trim();
    if (!raw) {
      return [];
    }
    const groups: string[] = [];
    for (const part of raw.split(',')) {
      const name = part.trim();
      if (name && !groups.includes(name)) {
        groups.push(name);
      }
    }
    return groups;
  }

  commonSelectedGroupName(): string {
    const selected = this.getSelectedSources();
    if (selected.length === 0) {
      return '';
    }
    const first = selected[0].bookSourceGroup || '';
    for (const source of selected) {
      if ((source.bookSourceGroup || '') !== first) {
        return '';
      }
    }
    return first;
  }

  groupingSources(): BookSource[] {
    if (this.groupActionSourceUrl) {
      const source = this.allSources.find((item: BookSource) =>
        item.bookSourceUrl === this.groupActionSourceUrl);
      return source ? [source] : [];
    }
    return this.getSelectedSources();
  }

  mutableGroupingSources(): BookSource[] {
    return this.groupingSources().filter((source: BookSource) => !source.isLocked);
  }

  actionGroupingSourceName(): string {
    const source = this.groupingSources()[0];
    return source ? (source.bookSourceName || source.bookSourceUrl) : '当前书源';
  }

  closeSourceGroupDialog(): void {
    this.showGroupDialog = false;
    this.groupActionSourceUrl = '';
  }

  async applySelectedSourceGroup(): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    const selectedSources = this.mutableGroupingSources();
    if (selectedSources.length === 0) {
      HdsFeedback.showToast('所选书源均已锁定');
      return;
    }

    const groupName = this.groupNameInput.trim();
    const isNewUserGroup = !!groupName && !this.getSourceGroups().includes(groupName);
    this.isBatchOperating = true;
    this.batchOperationText = '正在设置分组...';
    try {
      const db = AppDatabase.getInstance();
      for (const source of selectedSources) {
        source.bookSourceGroup = groupName;
        await db.updateBookSourceListFields(source.bookSourceUrl, { bookSourceGroup: groupName });
      }
      if (groupName) {
        this.sourceGroups = await BookSourceGroupStore.add(
          getContext(this), groupName, this.sourceGroups, isNewUserGroup);
      }
      this.sources = this.sources.map((source: BookSource) => {
        if (this.isSourceSelected(source.bookSourceUrl) && !source.isLocked) {
          source.bookSourceGroup = groupName;
        }
        return source;
      });
      this.ensureActiveSourceGroup();
      this.applySourceFilters();
      this.closeSourceGroupDialog();
      HdsFeedback.showToast(groupName ? `已加入分组：${groupName}` : '已移出分组');
    } catch (e) {
      console.error('设置书源分组失败:', e);
      HdsFeedback.showToast('设置分组失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async batchSetEnabled(enabled: boolean): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    const selectedSources = this.getSelectedMutableSources();
    if (selectedSources.length === 0) {
      HdsFeedback.showToast('所选书源均已锁定');
      return;
    }

    this.isBatchOperating = true;
    this.batchOperationText = enabled ? '正在启用书源...' : '正在禁用书源...';
    try {
      const db = AppDatabase.getInstance();
      for (const source of selectedSources) {
        source.enabled = enabled;
        await db.updateBookSourceListFields(source.bookSourceUrl, { enabled: enabled ? 1 : 0 });
      }
      this.reapplySourceFiltersPreservingViewport();
      HdsFeedback.showToast(`已${enabled ? '启用' : '禁用'} ${selectedSources.length} 个书源`);
    } catch (e) {
      console.error('批量更新书源失败:', e);
      HdsFeedback.showToast('批量操作失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async batchSetExploreEnabled(enabled: boolean): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    const selectedSources = this.getSelectedMutableSources();
    if (selectedSources.length === 0) {
      HdsFeedback.showToast('所选书源均已锁定');
      return;
    }

    this.isBatchOperating = true;
    this.batchOperationText = enabled ? '正在启用发现...' : '正在禁用发现...';
    try {
      const db = AppDatabase.getInstance();
      for (const source of selectedSources) {
        source.enabledExplore = enabled;
        await db.updateBookSourceListFields(source.bookSourceUrl, { enabledExplore: enabled ? 1 : 0 });
      }
      this.reapplySourceFiltersPreservingViewport();
      HdsFeedback.showToast(`已${enabled ? '启用' : '禁用'} ${selectedSources.length} 个书源的发现`);
    } catch (e) {
      console.error('批量更新发现状态失败:', e);
      HdsFeedback.showToast('批量操作失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async batchSetLocked(locked: boolean): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    const selectedSources = this.getSelectedSources()
      .filter((source: BookSource) => source.isLocked !== locked);
    if (selectedSources.length === 0) {
      HdsFeedback.showToast(locked ? '所选书源均已锁定' : '所选书源均已解锁');
      return;
    }

    this.isBatchOperating = true;
    this.batchOperationText = locked ? '正在锁定书源...' : '正在解锁书源...';
    try {
      const db = AppDatabase.getInstance();
      for (const source of selectedSources) {
        await db.setBookSourceLocked(source.bookSourceUrl, locked);
        source.isLocked = locked;
      }
      this.reapplySourceFiltersPreservingViewport();
      HdsFeedback.showToast(`已${locked ? '锁定' : '解锁'} ${selectedSources.length} 个书源`);
    } catch (e) {
      console.error(`批量${locked ? '锁定' : '解锁'}书源失败:`, e);
      await this.loadSources();
      HdsFeedback.showToast(`批量${locked ? '锁定' : '解锁'}失败`);
    } finally {
      this.isBatchOperating = false;
    }
  }

  async batchDeleteSelectedSources(): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    const selectedUrls = this.getSelectedMutableSources().map((source: BookSource) => source.bookSourceUrl);
    if (selectedUrls.length === 0) {
      HdsFeedback.showToast('所选书源均已锁定');
      return;
    }

    this.isBatchOperating = true;
    this.batchOperationText = '正在删除书源...';
    try {
      const db = AppDatabase.getInstance();
      for (const url of selectedUrls) {
        await db.deleteBookSource(url);
      }
      this.selectedSourceUrls = [];
      await this.loadSources();
      this.selectionMode = false;
      HdsFeedback.showToast(`已删除 ${selectedUrls.length} 个书源`);
    } catch (e) {
      console.error('批量删除书源失败:', e);
      HdsFeedback.showToast('批量删除失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async updateSource(source: BookSource) {
    try {
      const db = AppDatabase.getInstance();
      await db.updateBookSourceListFields(source.bookSourceUrl, {
        bookSourceGroup: source.bookSourceGroup || '',
        enabled: source.enabled ? 1 : 0,
        enabledExplore: source.enabledExplore ? 1 : 0
      });
    } catch (e) {
      console.error('更新书源失败:', e);
    }
  }

  openCheckOptions(): void {
    if (this.selectionMode) {
      return;
    }
    if (this.isCheckingSources) {
      HdsFeedback.showToast('正在校验中');
      return;
    }
    this.showCheckOptionsDialog = true;
  }

  async startCheckEnabledSources(action: string = 'none'): Promise<void> {
    if (this.selectionMode) {
      return;
    }
    if (this.isCheckingSources) {
      HdsFeedback.showToast('正在校验中');
      return;
    }

    this.checkInvalidAction = action === 'disable' || action === 'delete' ? action : 'none';
    this.showCheckOptionsDialog = false;

    const db = AppDatabase.getInstance();
    const enabledSources = await db.getEnabledBookSources();
    if (enabledSources.length === 0) {
      HdsFeedback.showToast('暂无启用书源');
      return;
    }

    await this.startCheckSources(enabledSources, action);
  }

  async checkActionSource(): Promise<void> {
    const summary = this.actionSource();
    this.closeSourceActions();
    if (!summary) {
      HdsFeedback.showToast('书源不存在');
      return;
    }
    if (this.isCheckingSources) {
      HdsFeedback.showToast('正在校验中');
      return;
    }
    const source = await AppDatabase.getInstance().getBookSource(summary.bookSourceUrl);
    if (!source) {
      HdsFeedback.showToast('书源不存在');
      return;
    }
    await this.startCheckSources([source], 'none');
  }

  async checkSelectedSources(): Promise<void> {
    if (this.isCheckingSources) {
      HdsFeedback.showToast('正在校验中');
      return;
    }
    const selectedUrls = new Set<string>(this.selectedSourceUrls);
    if (selectedUrls.size === 0) {
      HdsFeedback.showToast('请先选择书源');
      return;
    }

    try {
      const allSources = await AppDatabase.getInstance().getAllBookSources();
      const targetSources = allSources.filter((source: BookSource) => selectedUrls.has(source.bookSourceUrl));
      if (targetSources.length === 0) {
        HdsFeedback.showToast('所选书源不存在');
        return;
      }
      await this.startCheckSources(targetSources, 'none');
    } catch (e) {
      console.error('加载所选书源失败:', e);
      HdsFeedback.showToast('加载所选书源失败');
    }
  }

  async startCheckSources(targetSources: BookSource[], action: string = 'none'): Promise<void> {
    if (targetSources.length === 0) {
      return;
    }

    const taskSerial = ++this.checkTaskSerial;
    const validationMode = this.checkValidationMode;
    this.checkInvalidAction = validationMode === 'search' && (action === 'disable' || action === 'delete') ?
      action : 'none';
    this.showCheckOptionsDialog = false;
    this.showCheckDialog = true;
    this.isCheckingSources = true;
    this.checkBackgroundMode = false;
    this.checkDone = 0;
    this.checkTotal = targetSources.length;
    this.checkOkCount = 0;
    this.checkFailedCount = 0;
    this.checkNoResultCount = 0;
    this.checkNeedVerificationCount = 0;
    this.checkTemporaryErrorCount = 0;
    this.checkBadUrls = [];
    this.checkResultDetails = [];
    this.checkTlsTrustHosts = [];
    this.checkTlsRetrySourceUrls = [];
    this.resetCheckedSourceUiUpdates();
    this.checkAutoHandledCount = 0;
    this.checkStatus = validationMode === 'exploreReading' ?
      `准备检查 ${targetSources.length} 个书源的发现/阅读链路` : `准备校验 ${targetSources.length} 个书源`;
    this.checkNotificationLastAt = 0;
    this.checkCancelAgent = null;
    this.pendingCheckReports = [];
    await this.ensureBookSourceCheckCancelSubscriber();
    if (taskSerial !== this.checkTaskSerial || !this.isCheckingSources) {
      return;
    }

    try {
      // 域名检查先行：连不上站点的书源没必要再跑规则，直接把结论写进收据并计入暂时异常。
      let checkTargets = targetSources;
      if (this.checkOptions.checkDomain) {
        checkTargets = await this.probeDomainsForCheck(targetSources, taskSerial);
        if (taskSerial !== this.checkTaskSerial || !this.isCheckingSources) {
          return;
        }
        if (checkTargets.length === 0) {
          this.finishCheckRun(targetSources.length);
          return;
        }
      }
      // 单个环节都不查时只保留域名结论，避免跑一轮什么都测不到的校验。
      const wantSearch = validationMode === 'search' ? this.checkOptions.checkSearch : true;
      const wantDeep = validationMode === 'exploreReading' || wantSearch;
      if (!wantDeep) {
        this.finishCheckRun(targetSources.length);
        return;
      }

      if (validationMode === 'exploreReading') {
        const validator = new ExploreReadingValidator();
        this.checkExploreValidator = validator;
        await validator.validateSources(checkTargets, (progress: ExploreReadingValidationProgress): void => {
          if (taskSerial !== this.checkTaskSerial || !this.isCheckingSources) {
            return;
          }
          this.checkDone = progress.done;
          this.checkTotal = progress.total;
          this.checkStatus = `${progress.sourceName} · ${progress.stage}（${progress.done}/${progress.total}）`;
          if (this.checkBackgroundMode) {
            this.publishBookSourceCheckProgress(false).catch((e: Error) => {
              console.warn('更新书源发现/阅读校验通知失败:', e);
            });
          }
        }, async (source: BookSource, result: ExploreReadingValidationResult): Promise<void> => {
          if (taskSerial !== this.checkTaskSerial || !this.isCheckingSources) return;
          await this.handleExploreReadingCompletion(source, result);
        });
      } else {
        const coordinator = new SearchCoordinator(SearchExploreSettingsStore.getSearchConcurrency());
        this.checkCoordinator = coordinator;
        await coordinator.search(BOOK_SOURCE_CHECK_KEYWORD, (progress: SearchProgress) => {
          if (taskSerial !== this.checkTaskSerial || !this.isCheckingSources) {
            return;
          }
          this.checkDone = progress.done;
          this.checkTotal = progress.total;
          this.checkStatus = this.formatCheckProgressStatus(progress);
          if (this.checkBackgroundMode) {
            this.publishBookSourceCheckProgress(false).catch((e: Error) => {
              console.warn('更新书源校验通知失败:', e);
            });
          }
        }, {
          onSourceComplete: async (source: BookSource, result: SearchSourceResult) => {
            if (taskSerial !== this.checkTaskSerial || !this.isCheckingSources) {
              return;
            }
            await this.handleCheckedSourceCompletion(source, result);
          },
          targetSources: checkTargets,
          validationOnly: true,
          validationTimeoutMs: this.checkOptions.timeoutSeconds * 1000
        });
      }

      if (taskSerial !== this.checkTaskSerial) {
        return;
      }
      this.flushCheckedSourceUiUpdates();
      this.checkDone = targetSources.length;
      this.checkTotal = targetSources.length;
      this.checkStatus = this.checkResultText();
    } catch (e) {
      if (taskSerial !== this.checkTaskSerial) {
        return;
      }
      console.error('校验书源失败:', e);
      this.checkStatus = '校验失败，请稍后重试';
      HdsFeedback.showToast('校验失败');
    } finally {
      if (taskSerial !== this.checkTaskSerial) {
        return;
      }
      this.flushCheckedSourceUiUpdates();
      const finishedInBackground = this.checkBackgroundMode;
      this.checkCoordinator = null;
      this.checkExploreValidator = null;
      this.isCheckingSources = false;
      await this.flushCheckReports();
      if (this.checkInvalidAction !== 'none') {
        await this.loadSources();
      }
      if (finishedInBackground) {
        await this.publishBookSourceCheckNotification('书源校验完成', this.checkResultText(), false);
      }
      this.checkBackgroundMode = false;
      await this.stopBookSourceCheckBackgroundRunning();
      if (!this.pageVisible) {
        this.releaseBookSourceCheckCancelSubscriber();
      }
    }
  }

  cancelBookSourceCheck(showToast: boolean): void {
    if (!this.isCheckingSources) {
      return;
    }
    const wasBackground = this.checkBackgroundMode;
    this.checkTaskSerial++;
    if (this.checkCoordinator) {
      this.checkCoordinator.cancel();
      this.checkCoordinator = null;
    }
    if (this.checkExploreValidator) {
      this.checkExploreValidator.cancel();
      this.checkExploreValidator = null;
    }
    this.flushCheckedSourceUiUpdates();
    this.isCheckingSources = false;
    this.checkBackgroundMode = false;
    this.checkStatus = `校验已取消（${this.checkDone}/${this.checkTotal}）`;
    if (showToast) {
      HdsFeedback.showToast('已停止书源校验');
    }
    if (this.checkInvalidAction !== 'none') {
      this.loadSources().catch((e: Error) => {
        console.warn('取消校验后刷新书源失败:', e);
      });
    }
    if (wasBackground) {
      this.publishBookSourceCheckNotification('书源校验已取消', this.bookSourceCheckProgressText(), false)
        .catch((e: Error) => {
          console.warn('更新书源校验取消通知失败:', e);
        });
    }
    this.flushCheckReports().catch((e: Error) => {
      console.warn('保存已取消校验的收据失败:', e);
    });
    this.stopBookSourceCheckBackgroundRunning().catch((e: Error) => {
      console.warn('停止书源校验后台任务失败:', e);
    });
    if (!this.pageVisible) {
      this.releaseBookSourceCheckCancelSubscriber();
    }
  }

  async continueBookSourceCheckInBackground(): Promise<void> {
    if (!this.isCheckingSources) {
      return;
    }
    this.checkBackgroundMode = true;
    this.showCheckDialog = false;
    HdsFeedback.showToast('书源校验将在后台继续，可在通知栏取消');
    await this.startBookSourceCheckBackgroundRunning();
    await this.requestBookSourceCheckNotificationEnabled();
    if (this.isCheckingSources && this.checkBackgroundMode) {
      await this.publishBookSourceCheckProgress(true);
    }
  }

  bookSourceCheckProgressText(): string {
    const total = Math.max(0, this.checkTotal);
    if (total === 0) {
      return '正在准备校验书源（0%）';
    }
    const done = Math.max(0, Math.min(this.checkDone, total));
    const percent = Math.floor((done / total) * 100);
    return `已校验 ${done}/${total}（${percent}%）`;
  }

  async publishBookSourceCheckProgress(force: boolean): Promise<void> {
    const now = Date.now();
    if (!force && now - this.checkNotificationLastAt < BOOK_SOURCE_CHECK_NOTIFICATION_INTERVAL_MS) {
      return;
    }
    this.checkNotificationLastAt = now;
    await this.publishBookSourceCheckNotification(
      this.checkStatus || '书源校验后台进行中',
      this.bookSourceCheckProgressText(),
      true
    );
  }

  async publishBookSourceCheckNotification(text: string, additionalText: string, ongoing: boolean): Promise<void> {
    try {
      const request: notificationManager.NotificationRequest = {
        id: BOOK_SOURCE_CHECK_NOTIFICATION_ID,
        label: 'book_source_check',
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        isOngoing: ongoing,
        tapDismissed: false,
        isAlertOnce: true,
        wantAgent: await this.getBookSourceCheckOpenWantAgent(),
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: '书源校验',
            text: text,
            additionalText: additionalText
          }
        }
      };
      if (ongoing) {
        request.actionButtons = [{
          title: '取消',
          wantAgent: await this.getBookSourceCheckCancelWantAgent()
        }];
      } else {
        request.autoDeletedTime = Date.now() + 5000;
      }
      await notificationManager.publish(request);
    } catch (e) {
      console.warn('发布书源校验通知失败:', e);
    }
  }

  async requestBookSourceCheckNotificationEnabled(): Promise<void> {
    try {
      if (await notificationManager.isNotificationEnabled()) {
        return;
      }
      await notificationManager.requestEnableNotification(getContext(this) as common.UIAbilityContext);
    } catch (e) {
      console.warn('请求书源校验通知权限失败:', e);
    }
  }

  async getBookSourceCheckOpenWantAgent(): Promise<WantAgent> {
    const context = getContext(this) as common.UIAbilityContext;
    return await wantAgent.getWantAgent({
      wants: [{
        bundleName: context.abilityInfo.bundleName,
        abilityName: 'EntryAbility',
        parameters: {
          bookSourceCheckAction: 'open'
        }
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 2702,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    });
  }

  async getBookSourceCheckCancelWantAgent(): Promise<WantAgent> {
    if (this.checkCancelAgent) {
      return this.checkCancelAgent;
    }
    this.checkCancelAgent = await wantAgent.getWantAgent({
      wants: [{
        action: BOOK_SOURCE_CHECK_CANCEL_EVENT
      }],
      actionType: wantAgent.OperationType.SEND_COMMON_EVENT,
      requestCode: 2703,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    });
    return this.checkCancelAgent;
  }

  async ensureBookSourceCheckCancelSubscriber(): Promise<void> {
    if (this.checkCancelSubscriber) {
      return;
    }
    try {
      const subscriber = await commonEventManager.createSubscriber({
        events: [BOOK_SOURCE_CHECK_CANCEL_EVENT]
      });
      this.checkCancelSubscriber = subscriber;
      commonEventManager.subscribe(subscriber,
        (error: Error | null, _data: commonEventManager.CommonEventData) => {
          if (error) {
            console.warn('接收书源校验取消事件失败:', error);
            return;
          }
          this.cancelBookSourceCheck(false);
        });
    } catch (e) {
      console.warn('注册书源校验取消事件失败:', e);
    }
  }

  releaseBookSourceCheckCancelSubscriber(): void {
    if (!this.checkCancelSubscriber) {
      return;
    }
    const subscriber = this.checkCancelSubscriber;
    this.checkCancelSubscriber = null;
    commonEventManager.unsubscribe(subscriber, (error: Error | null) => {
      if (error) {
        console.warn('注销书源校验取消事件失败:', error);
      }
    });
  }

  async startBookSourceCheckBackgroundRunning(): Promise<void> {
    if (this.checkBackgroundRunning) {
      return;
    }
    try {
      const agent = await this.getBookSourceCheckOpenWantAgent();
      await backgroundTaskManager.startBackgroundRunning(getContext(this), ['dataTransfer'], agent);
      this.checkBackgroundRunning = true;
    } catch (e) {
      console.warn('启动书源校验后台任务失败:', e);
    }
  }

  async stopBookSourceCheckBackgroundRunning(): Promise<void> {
    if (!this.checkBackgroundRunning) {
      return;
    }
    this.checkBackgroundRunning = false;
    try {
      await backgroundTaskManager.stopBackgroundRunning(getContext(this));
    } catch (e) {
      console.warn('停止书源校验后台任务失败:', e);
    }
  }

  async handleExploreReadingCompletion(source: BookSource, result: ExploreReadingValidationResult): Promise<void> {
    const compatibleResult: SearchSourceResult = {
      books: [],
      validationStatus: result.validationStatus,
      reason: result.reason
    };
    await this.handleCheckedSourceCompletion(source, compatibleResult, true);
  }

  async handleCheckedSourceCompletion(source: BookSource, result: SearchSourceResult,
    includePassedDetail: boolean = false): Promise<void> {
    source.validationStatus = result.validationStatus;
    this.recordCertificateTrustCandidate(source, result.reason || '');
    try {
      await AppDatabase.getInstance().updateBookSourceValidationStatus(
        source.bookSourceUrl, source.validationStatus);
    } catch (e) {
      console.error('保存书源校验状态失败:', source.bookSourceName, e);
    }
    // 失败原因落盘：弹窗关掉、页面重进后仍能看到上次为什么失败。
    this.queueCheckReport(source.bookSourceUrl, source.validationStatus, result.reason || '');
    let detail = '';
    if (source.validationStatus !== BookSource.VALIDATION_PASSED || includePassedDetail) {
      const sourceName = source.bookSourceName || source.bookSourceUrl;
      detail = result.reason ?
        `${sourceName}：${this.sourceValidationStatusLabel(source.validationStatus)}（${result.reason}）` :
        `${sourceName}：${this.sourceValidationStatusLabel(source.validationStatus)}`;
    }
    this.queueCheckedSourceUiUpdate(source.bookSourceUrl, source.validationStatus, detail);
    if (source.validationStatus === BookSource.VALIDATION_PASSED) {
      this.checkOkCount++;
      return;
    }
    if (source.validationStatus === BookSource.VALIDATION_FAILED) {
      this.checkFailedCount++;
    } else if (source.validationStatus === BookSource.VALIDATION_NO_RESULTS) {
      this.checkNoResultCount++;
    } else if (source.validationStatus === BookSource.VALIDATION_NEEDS_VERIFICATION) {
      this.checkNeedVerificationCount++;
    } else if (source.validationStatus === BookSource.VALIDATION_TEMPORARY_ERROR ||
      source.validationStatus === BookSource.VALIDATION_RATE_LIMITED) {
      // 限流等待与暂时异常同属"源未必坏、稍后可用"，汇总到同一计数，徽章文字仍区分。
      this.checkTemporaryErrorCount++;
    }
    if (source.validationStatus !== BookSource.VALIDATION_FAILED) {
      return;
    }
    if (!this.checkBadUrls.includes(source.bookSourceUrl)) {
      this.checkBadUrls = [...this.checkBadUrls, source.bookSourceUrl];
    }
    if (this.checkInvalidAction === 'none') {
      return;
    }
    if (source.isLocked) {
      return;
    }

    try {
      const db = AppDatabase.getInstance();
      if (this.checkInvalidAction === 'disable') {
        source.enabled = false;
        source.lastUpdateTime = Date.now();
        await db.updateBookSource(source);
        this.sources = this.sources.map((item: BookSource) =>
          item.bookSourceUrl === source.bookSourceUrl ? source : item);
      } else if (this.checkInvalidAction === 'delete') {
        await db.deleteBookSource(source.bookSourceUrl);
        this.sources = this.sources.filter((item: BookSource) => item.bookSourceUrl !== source.bookSourceUrl);
        this.allSources = this.allSources.filter((item: BookSource) => item.bookSourceUrl !== source.bookSourceUrl);
        this.visibleSources = this.visibleSources.filter(
          (item: BookSource) => item.bookSourceUrl !== source.bookSourceUrl);
      }
      this.checkAutoHandledCount++;
    } catch (e) {
      console.error(`自动${this.checkInvalidAction === 'delete' ? '删除' : '禁用'}无效书源失败:`, e);
    }
  }

  queueCheckedSourceUiUpdate(bookSourceUrl: string, validationStatus: number, detail: string): void {
    const update = new BookSourceCheckUiUpdate();
    update.bookSourceUrl = bookSourceUrl;
    update.validationStatus = validationStatus;
    update.detail = detail;
    this.checkUiUpdates.push(update);
    if (this.checkUiFlushTimer >= 0) return;
    this.checkUiFlushTimer = setTimeout(() => this.flushCheckedSourceUiUpdates(), 300);
  }

  resetCheckedSourceUiUpdates(): void {
    if (this.checkUiFlushTimer >= 0) clearTimeout(this.checkUiFlushTimer);
    this.checkUiFlushTimer = -1;
    this.checkUiUpdates = [];
  }

  flushCheckedSourceUiUpdates(): void {
    if (this.checkUiFlushTimer >= 0) clearTimeout(this.checkUiFlushTimer);
    this.checkUiFlushTimer = -1;
    if (this.checkUiUpdates.length === 0) return;
    const updates = this.checkUiUpdates;
    this.checkUiUpdates = [];
    const statusByUrl = new Map<string, number>();
    const details: string[] = [];
    for (const update of updates) {
      statusByUrl.set(update.bookSourceUrl, update.validationStatus);
      if (update.detail) details.push(update.detail);
    }
    this.allSources = this.allSources.map((item: BookSource) => {
      const status = statusByUrl.get(item.bookSourceUrl);
      if (status === undefined) return item;
      item.validationStatus = status;
      return item;
    });
    if (details.length > 0) {
      this.checkResultDetails = this.checkResultDetails.concat(details);
    }
    if (this.sourceValidationFilter !== 'all') {
      this.applySourceFilters();
      this.sourceListDataSource.replace(this.visibleSources, true);
      return;
    }
    this.sources = this.sources.map((item: BookSource) => {
      const status = statusByUrl.get(item.bookSourceUrl);
      if (status !== undefined) item.validationStatus = status;
      return item;
    });
    this.visibleSources = this.visibleSources.map((item: BookSource) => {
      const status = statusByUrl.get(item.bookSourceUrl);
      if (status !== undefined) item.validationStatus = status;
      return item;
    });
    this.sourceListDataSource.replace(this.visibleSources, true);
  }

  checkSummaryText(): string {
    return `已校验 ${this.checkTotal} 个书源${this.checkAutoActionSummary()}`;
  }

  checkDialogStatusText(): string {
    if (this.isCheckingSources) return this.checkStatus || '准备中...';
    if (/^校验(?:失败|已取消)/.test(this.checkStatus || '')) return this.checkStatus;
    return this.checkResultText();
  }

  recordCertificateTrustCandidate(source: BookSource, reason: string): void {
    if (!TlsTrustStore.isRemoteValidationSupported()) return;
    const host = TlsTrustStore.certificateErrorHost(reason, source.bookSourceUrl);
    if (!host || TlsTrustStore.isTrustedHost(host)) return;
    if (!this.checkTlsTrustHosts.includes(host)) {
      this.checkTlsTrustHosts = [...this.checkTlsTrustHosts, host];
    }
    if (!this.checkTlsRetrySourceUrls.includes(source.bookSourceUrl)) {
      this.checkTlsRetrySourceUrls = [...this.checkTlsRetrySourceUrls, source.bookSourceUrl];
    }
  }

  async trustCheckCertificateHostsAndRetry(): Promise<void> {
    if (this.isCheckingSources || this.checkTlsTrustHosts.length === 0) return;
    const hosts = [...this.checkTlsTrustHosts];
    const retryUrls = new Set<string>(this.checkTlsRetrySourceUrls);
    const confirmation = await promptAction.showDialog({
      title: '信任证书风险提示',
      message: `系统无法验证以下主机的身份：\n${hosts.join('\n')}\n\n` +
        '继续后，仅在本设备上对这些精确主机跳过证书校验。连接可能被冒充或监听；只有在你确认书源和网络可信时才继续。',
      buttons: [
        { text: '保持安全', color: this.subTextColor() },
        { text: '信任并重试', color: this.warningColor() }
      ]
    });
    if (confirmation.index !== 1) return;
    try {
      await TlsTrustStore.trustHosts(getContext(this) as common.UIAbilityContext, hosts);
      const allSources = await AppDatabase.getInstance().getAllBookSources();
      const retrySources = allSources.filter((source: BookSource) => retryUrls.has(source.bookSourceUrl));
      if (retrySources.length === 0) {
        HdsFeedback.showToast('已保存证书信任，但原书源已不存在');
        this.checkTlsTrustHosts = [];
        this.checkTlsRetrySourceUrls = [];
        return;
      }
      HdsFeedback.showToast(`已仅信任 ${hosts.length} 个主机，正在重新校验`);
      await this.startCheckSources(retrySources, 'none');
    } catch (e) {
      console.error('保存证书信任失败:', e);
      HdsFeedback.showToast('保存证书信任失败');
    }
  }

  queueCheckReport(bookSourceUrl: string, status: number, message: string): void {
    if (!bookSourceUrl) {
      return;
    }
    const report = new BookSourceCheckReport();
    report.bookSourceUrl = bookSourceUrl;
    report.status = status;
    report.message = (message || '').trim();
    report.checkedAt = Date.now();
    this.pendingCheckReports = this.pendingCheckReports.concat([report]);
  }

  async flushCheckReports(): Promise<void> {
    if (this.pendingCheckReports.length === 0) {
      return;
    }
    const pending = this.pendingCheckReports;
    this.pendingCheckReports = [];
    try {
      await BookSourceCheckReportStore.upsertMany(getContext(this), pending);
      this.checkReportList = await BookSourceCheckReportStore.load(getContext(this), true);
    } catch (e) {
      console.warn('保存书源校验收据失败:', e);
    }
  }

  /**
   * 域名探测。不可达的书源直接记「暂时异常」并移出后续规则校验队列，
   * 避免明显是站点挂了的情况下还逐条跑搜索/发现规则浪费时间。
   * 按 BOOK_SOURCE_DOMAIN_PROBE_CONCURRENCY 路并发执行；取消（taskSerial 变更）后 worker
   * 在当前探测结束即退出，剩余未探测的书源不再发起请求。
   */
  async probeDomainsForCheck(targetSources: BookSource[], taskSerial: number): Promise<BookSource[]> {
    const state = new BookSourceDomainProbeState();
    state.total = targetSources.length;
    if (state.total === 0) {
      return state.reachable;
    }
    const timeoutMs = Math.min(20000, this.checkOptions.timeoutSeconds * 1000);
    const workerCount = Math.max(1, Math.min(BOOK_SOURCE_DOMAIN_PROBE_CONCURRENCY, state.total));
    const workers: Promise<void>[] = [];
    for (let i = 0; i < workerCount; i++) {
      workers.push(this.probeDomainWorkerForCheck(targetSources, state, timeoutMs, taskSerial));
    }
    await Promise.all(workers);
    return state.reachable;
  }

  private async probeDomainWorkerForCheck(targetSources: BookSource[], state: BookSourceDomainProbeState,
    timeoutMs: number, taskSerial: number): Promise<void> {
    while (taskSerial === this.checkTaskSerial && this.isCheckingSources) {
      const index = state.nextIndex;
      state.nextIndex = index + 1;
      if (index >= state.total) {
        return;
      }
      const source = targetSources[index];
      const probe = await BookSourceDomainCheck.probe(source, timeoutMs);
      if (taskSerial !== this.checkTaskSerial || !this.isCheckingSources) {
        return;
      }
      state.done = state.done + 1;
      this.checkStatus = `检查域名 ${state.done}/${state.total}：${source.bookSourceName || source.bookSourceUrl}`;
      if (probe.ok) {
        state.reachable.push(source);
        continue;
      }
      source.validationStatus = BookSource.VALIDATION_TEMPORARY_ERROR;
      this.checkTemporaryErrorCount++;
      this.queueCheckReport(source.bookSourceUrl, BookSource.VALIDATION_TEMPORARY_ERROR, probe.message);
      this.queueCheckedSourceUiUpdate(source.bookSourceUrl, BookSource.VALIDATION_TEMPORARY_ERROR,
        `${source.bookSourceName || source.bookSourceUrl}：暂时异常（${probe.message}）`);
    }
  }

  /** 所有环节都没得跑时的收尾：把进度补满并落盘已产出的收据。 */
  finishCheckRun(total: number): void {
    this.flushCheckedSourceUiUpdates();
    this.checkDone = total;
    this.checkTotal = total;
    this.checkStatus = this.checkResultText();
  }

  formatCheckProgressStatus(progress: SearchProgress): string {
    const verifyText = progress.needVerification ? '；有书源需要网页验证' : '';
    return `已校验 ${progress.done}/${progress.total}${this.checkAutoActionSummary()}${verifyText}`;
  }

  checkAutoActionSummary(): string {
    if (this.checkInvalidAction === 'disable') {
      return `，已自动禁用 ${this.checkAutoHandledCount} 个`;
    }
    if (this.checkInvalidAction === 'delete') {
      return `，已自动删除 ${this.checkAutoHandledCount} 个`;
    }
    return '';
  }

  checkResultText(): string {
    if (this.checkTotal === 0) {
      return '没有需要校验的书源';
    }
    return `通过 ${this.checkOkCount}，失败 ${this.checkFailedCount}，无结果 ${this.checkNoResultCount}，` +
      `需要验证 ${this.checkNeedVerificationCount}，暂时异常 ${this.checkTemporaryErrorCount}` +
      this.checkAutoActionSummary();
  }

  async disableFailedCheckedSources(): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    const lockedUrls = new Set(this.allSources.filter((source: BookSource) => source.isLocked)
      .map((source: BookSource) => source.bookSourceUrl));
    const failedUrls = this.checkBadUrls.filter((url: string) => !lockedUrls.has(url));
    if (failedUrls.length === 0) {
      HdsFeedback.showToast('明确失败的书源均已锁定，未执行禁用');
      return;
    }

    this.isBatchOperating = true;
    this.batchOperationText = '正在禁用书源...';
    try {
      const db = AppDatabase.getInstance();
      for (const url of failedUrls) {
        const source = await db.getBookSource(url);
        if (source) {
          source.enabled = false;
          source.lastUpdateTime = Date.now();
          await db.updateBookSource(source);
        }
      }
      const disabledCount = failedUrls.length;
      this.showCheckDialog = false;
      await this.loadSources();
      HdsFeedback.showToast(`已禁用 ${disabledCount} 个明确失败的书源`);
    } catch (e) {
      console.error('禁用异常书源失败:', e);
      HdsFeedback.showToast('禁用失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async deleteFailedCheckedSources(): Promise<void> {
    if (this.isBatchOperating) {
      return;
    }
    const lockedUrls = new Set(this.allSources.filter((source: BookSource) => source.isLocked)
      .map((source: BookSource) => source.bookSourceUrl));
    const failedUrls = this.checkBadUrls.filter((url: string) => !lockedUrls.has(url));
    if (failedUrls.length === 0) {
      HdsFeedback.showToast('明确失败的书源均已锁定，未执行删除');
      return;
    }

    this.isBatchOperating = true;
    this.batchOperationText = '正在删除书源...';
    try {
      const db = AppDatabase.getInstance();
      for (const url of failedUrls) {
        await db.deleteBookSource(url);
      }
      this.checkBadUrls = [];
      this.showCheckDialog = false;
      await this.loadSources();
      HdsFeedback.showToast(`已删除 ${failedUrls.length} 个明确失败的书源`);
    } catch (e) {
      console.error('删除异常书源失败:', e);
      HdsFeedback.showToast('删除失败');
    } finally {
      this.isBatchOperating = false;
    }
  }

  async importFromFile() {
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.fileSuffixFilters = ['JSON|.json', '文本|.txt'];
      const pickerResult: Array<string> = await new picker.DocumentViewPicker().select(options);

      if (!pickerResult || pickerResult.length === 0) {
        return;
      }

      this.isImporting = true;
      const content = await this.readTextFile(pickerResult[0]);
      if (!content.trim()) {
        HdsFeedback.showToast('文件内容为空');
        return;
      }
      await this.importSourcesFromJson(content);
    } catch (e) {
      console.error('从文件导入失败:', e);
      const errMsg = this.importErrorMessage(e as Object);
      HdsFeedback.showToast(`导入失败: ${errMsg}`);
    } finally {
      this.isImporting = false;
    }
  }

  async handlePendingBookSourceImport(): Promise<void> {
    if (this.isImporting) return;
    const uri = AppStorage.get<string>('pendingBookSourceImportUri') || '';
    const onlineUrl = AppStorage.get<string>('pendingBookSourceImportUrl') || '';
    if (!uri && !onlineUrl) return;
    AppStorage.setOrCreate('pendingBookSourceImportUri', '');
    AppStorage.setOrCreate('pendingBookSourceImportUrl', '');
    this.isImporting = true;
    try {
      const content = onlineUrl ? await this.fetchImportUrlBody(onlineUrl) : await this.readTextFile(uri);
      if (!content.trim()) {
        HdsFeedback.showToast('文件内容为空');
        return;
      }
      await this.importSourcesFromJson(content);
      if (onlineUrl) {
        await this.recordSubscriptionUrl(onlineUrl);
      }
    } catch (e) {
      console.error('打开 JSON 书源文件失败:', e);
      const message = this.importErrorMessage(e as Object);
      HdsFeedback.showToast(`导入失败: ${message}`);
    } finally {
      this.isImporting = false;
      if (AppStorage.get<string>('pendingBookSourceImportUri') ||
        AppStorage.get<string>('pendingBookSourceImportUrl')) {
        this.handlePendingBookSourceImport();
      }
    }
  }

  async exportSelectedSources(): Promise<void> {
    if (this.selectedSourceUrls.length === 0 || this.isBatchOperating) {
      HdsFeedback.showToast('请先选择书源');
      return;
    }
    const selectedLookup = this.getSelectedSourceUrlLookup();
    const selectedSummaries = this.sources.filter((source: BookSource) =>
      selectedLookup.has(source.bookSourceUrl));
    if (selectedSummaries.length === 0) {
      HdsFeedback.showToast('未找到可导出的书源');
      return;
    }

    let file: fs.File | null = null;
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [`legado_book_sources_${this.exportTimestamp()}.json`];
      options.fileSuffixChoices = ['JSON 文件|.json'];
      const result = await new picker.DocumentViewPicker(getContext(this)).save(options);
      if (!result || result.length === 0) {
        return;
      }

      this.isBatchOperating = true;
      this.batchOperationText = '正在导出书源...';
      const selected: BookSource[] = [];
      const db = AppDatabase.getInstance();
      for (const summary of selectedSummaries) {
        const source = await db.getBookSource(summary.bookSourceUrl);
        if (source) selected.push(source);
      }
      const exported = selected.map((source: BookSource): Object => this.bookSourceExportObject(source));
      const json = JSON.stringify(exported, null, 2);
      const bytes = new util.TextEncoder().encodeInto(json);
      file = await fs.open(result[0], fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      await fs.write(file.fd, bytes.buffer, { offset: 0, length: bytes.byteLength });
      await fs.close(file);
      file = null;
      HdsFeedback.showToast(`已导出 ${selected.length} 个书源`);
    } catch (e) {
      console.error('导出书源失败:', e);
      const message = e instanceof Error ? e.message : String(e);
      HdsFeedback.showToast(`导出失败: ${message}`);
    } finally {
      if (file) {
        try {
          await fs.close(file);
        } catch (_) {
        }
      }
      this.isBatchOperating = false;
      this.batchOperationText = '正在操作书源...';
    }
  }

  exportTimestamp(): string {
    const date = new Date();
    const pad = (value: number): string => value < 10 ? `0${value}` : `${value}`;
    return `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}_` +
      `${pad(date.getHours())}${pad(date.getMinutes())}`;
  }

  bookSourceExportObject(source: BookSource): Object {
    let result: Record<string, Object> = {};
    try {
      const parsed = JSON.parse(source.rawSourceJson || '{}') as Object;
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        result = parsed as Record<string, Object>;
      }
    } catch (_) {}
    result['bookSourceUrl'] = source.bookSourceUrl;
    result['bookSourceName'] = source.bookSourceName;
    result['bookSourceType'] = source.bookSourceType;
    result['bookSourceGroup'] = source.bookSourceGroup;
    result['bookSourceComment'] = source.bookSourceComment;
    result['bookUrlPattern'] = source.bookUrlPattern;
    result['customOrder'] = source.customOrder;
    result['enabled'] = source.enabled;
    result['enabledExplore'] = source.enabledExplore;
    result['enabledCookieJar'] = source.enabledCookieJar;
    result['jsLib'] = source.jsLib;
    result['header'] = source.header;
    result['loginUrl'] = source.loginUrl;
    result['loginUi'] = source.loginUi;
    result['loginCheckJs'] = source.loginCheckJs;
    result['searchUrl'] = source.searchUrl;
    result['exploreUrl'] = source.exploreUrl;
    result['ruleSearch'] = this.mergeRuleForExport(result['ruleSearch'], source.searchRule);
    result['ruleExplore'] = this.mergeRuleForExport(result['ruleExplore'], source.exploreRule);
    result['ruleBookInfo'] = this.mergeRuleForExport(result['ruleBookInfo'], source.bookInfoRule);
    result['ruleToc'] = this.mergeRuleForExport(result['ruleToc'], source.tocRule);
    result['ruleContent'] = this.mergeRuleForExport(result['ruleContent'], source.contentRule);
    result['variableComment'] = source.variableComment;
    result['lastUpdateTime'] = source.lastUpdateTime;
    result['respondTime'] = source.respondTime;
    result['weight'] = source.weight;
    result['concurrentRate'] = source.concurrentRate;
    result['customButton'] = source.customButton;
    result['eventListener'] = source.eventListener;
    if (source.isPinned || result['isPinned'] !== undefined) result['isPinned'] = source.isPinned;
    if (source.isLocked || result['isLocked'] !== undefined) result['isLocked'] = source.isLocked;
    return result;
  }

  mergeRuleForExport(rawRule: Object | undefined, storedRule: Object): Object {
    const merged: Record<string, Object> = {};
    if (rawRule && typeof rawRule === 'object' && !Array.isArray(rawRule)) {
      const rawRecord = rawRule as Record<string, Object>;
      for (const key of Object.keys(rawRecord)) merged[key] = rawRecord[key];
    }
    const stored = JSON.parse(JSON.stringify(storedRule || {})) as Record<string, Object>;
    for (const key of Object.keys(stored)) merged[key] = stored[key];
    return merged;
  }

  async readTextFile(filePath: string): Promise<string> {
    let file: fs.File | null = null;
    try {
      const stat = await fs.stat(filePath);
      if (stat.size <= 0) {
        return '';
      }
      if (stat.size > BOOK_SOURCE_IMPORT_FILE_LIMIT_BYTES) {
        throw new Error('文件过大，请选择 25MB 以内的书源文件');
      }

      file = await fs.open(filePath, fs.OpenMode.READ_ONLY);
      const buffer = new ArrayBuffer(stat.size);
      await fs.read(file.fd, buffer, { offset: 0, length: stat.size });
      const text = util.TextDecoder.create('utf-8').decodeWithStream(new Uint8Array(buffer), { stream: false });
      return this.stripJsonBom(text);
    } finally {
      if (file) {
        await fs.close(file);
      }
    }
  }

  importConfirmButtonLabel(): string {
    return this.isImporting ? '加入队列' : '导入';
  }

  importUrlStatusText(): string {
    if (this.pendingImportUrls.length > 0) {
      return `正在导入，队列中还有 ${this.pendingImportUrls.length} 个`;
    }
    return '正在导入，可继续输入URL排队';
  }

  async importFromUrl() {
    this.hideKeyboard();
    const url = this.importUrl.trim();
    if (!url) {
      HdsFeedback.showToast('请输入URL');
      return;
    }
    this.importUrl = '';
    // 同一地址去重：正在导入或已在队列中时直接拒绝，避免重复导入同一书源。
    if (this.currentImportUrl === url) {
      HdsFeedback.showToast('该URL正在导入中，无需重复导入');
      return;
    }
    if (this.pendingImportUrls.includes(url)) {
      HdsFeedback.showToast('该URL已在导入队列中，无需重复添加');
      return;
    }
    // 导入进行中不阻塞录入：新 URL 入队，当前导入落定后自动依次处理。
    if (this.isImporting) {
      this.pendingImportUrls = this.pendingImportUrls.concat([url]);
      HdsFeedback.showToast(`已加入导入队列（第 ${this.pendingImportUrls.length} 个）`);
      return;
    }
    this.runQueuedUrlImport(url);
  }

  private async runQueuedUrlImport(url: string): Promise<void> {
    this.isImporting = true;
    this.currentImportUrl = url;
    try {
      const content = await this.fetchImportUrlBody(url);
      await this.importSourcesFromJson(content);
      await this.recordSubscriptionUrl(url);
    } catch (e) {
      console.error('从URL导入失败:', e);
      const errMsg = this.importErrorMessage(e as Object);
      HdsFeedback.showToast(`导入失败: ${errMsg}`);
    } finally {
      this.isImporting = false;
      this.currentImportUrl = '';
      // 多书源时 importSourcesFromJson 会打开选择弹窗：等确认/取消后再推进队列，
      // 避免下一个 URL 的待选列表覆盖当前弹窗里的 pendingImportSources。
      if (!this.showImportSourceSelectionDialog) {
        this.drainImportUrlQueue();
      }
    }
  }

  private drainImportUrlQueue(): void {
    if (this.isImporting || this.pendingImportUrls.length === 0) return;
    const next = this.pendingImportUrls[0];
    this.pendingImportUrls = this.pendingImportUrls.slice(1);
    this.runQueuedUrlImport(next);
  }

  async fetchImportUrlBody(url: string): Promise<string> {
    let lastError = '';
    let webFallbackError = '';
    const candidates = this.importUrlCandidates(url);
    // 候选里的镜像主机各不相同：并发发起、首个有效书源 JSON 胜出。
    // 串行逐个等 20s 超时会把死镜像的 URL 导入拖到分钟级；上限 6 防止异常输入生成过多候选。
    const directCandidates = candidates.slice(0, Math.min(candidates.length, 6));
    if (directCandidates.length > 0) {
      try {
        return await this.raceDirectImportCandidates(directCandidates);
      } catch (directError) {
        lastError = this.importErrorMessage(directError as Object);
      }
    }

    const plainHttpUrl = candidates.find((candidate: string) => /^http:\/\//i.test(candidate));
    if (plainHttpUrl) {
      try {
        const body = await RawHttpTextClient.get(plainHttpUrl, BOOK_SOURCE_IMPORT_FILE_LIMIT_BYTES,
          BOOK_SOURCE_IMPORT_TRANSFER_TIMEOUT_MS);
        if (this.isValidBookSourceJson(body)) return this.stripJsonBom(body);
        lastError = `${this.importUrlHost(plainHttpUrl)}: TCP兜底响应不是有效书源JSON`;
      } catch (tcpError) {
        lastError = `${this.importUrlHost(plainHttpUrl)}: ${this.importErrorMessage(tcpError as Object)}`;
      }
    }

    const webCandidates = candidates.length > 0 ? candidates : [url];
    for (let attempt = 0; attempt < BOOK_SOURCE_WEB_IMPORT_RETRY_COUNT; attempt++) {
      const webRequestUrl = webCandidates[attempt % webCandidates.length];
      try {
        const body = await this.fetchImportUrlViaWeb(webRequestUrl);
        if (this.isValidBookSourceJson(body)) return this.stripJsonBom(body);
        webFallbackError = '网页取数失败: 浏览器下载内容不是有效书源JSON';
        lastError = `${this.importUrlHost(webRequestUrl)}: ${webFallbackError}`;
      } catch (webError) {
        webFallbackError = `网页取数失败: ${this.importErrorMessage(webError as Object)}`;
        lastError = `${this.importUrlHost(webRequestUrl)}: ${webFallbackError}`;
      }
      if (attempt + 1 < BOOK_SOURCE_WEB_IMPORT_RETRY_COUNT) {
        await new Promise<void>((resolve) => setTimeout(resolve, (attempt + 1) * 350));
      }
    }

    for (const requestUrl of candidates) {
      try {
        const body = await this.fetchImportUrlViaDownload(requestUrl);
        if (this.isValidBookSourceJson(body)) return this.stripJsonBom(body);
        lastError = `${this.importUrlHost(requestUrl)}: 下载内容不是有效书源JSON`;
      } catch (downloadError) {
        const downloadMessage = this.importErrorMessage(downloadError as Object);
        const combinedMessage = webFallbackError ? `${webFallbackError}；${downloadMessage}` : downloadMessage;
        lastError = `${this.importUrlHost(requestUrl)}: ${combinedMessage}`;
      }
    }
    throw new Error(lastError || '获取书源失败');
  }

  /** 并发请求所有直接候选，首个返回有效书源 JSON 的胜出；全部失败时抛出聚合原因。 */
  raceDirectImportCandidates(candidates: string[]): Promise<string> {
    return new Promise<string>((resolve, reject) => {
      let remaining = candidates.length;
      const failures: string[] = [];
      for (const requestUrl of candidates) {
        new HttpClient(BOOK_SOURCE_IMPORT_TIMEOUT_MS).execute({
          url: requestUrl,
          method: 'GET',
          headers: {
            'Accept': 'application/json,text/plain,*/*'
          },
          connectTimeout: BOOK_SOURCE_IMPORT_TIMEOUT_MS,
          readTimeout: BOOK_SOURCE_IMPORT_TRANSFER_TIMEOUT_MS,
          maxResponseBytes: BOOK_SOURCE_IMPORT_FILE_LIMIT_BYTES
        }).then((response: HttpResponse): void => {
          if (this.isValidBookSourceJson(response.body)) {
            resolve(this.stripJsonBom(response.body));
            return;
          }
          const reason = response.success ? '响应内容不是有效书源JSON' :
            (response.error || `HTTP ${response.statusCode}`);
          throw new Error(reason);
        }).catch((error: Object): void => {
          failures.push(`${this.importUrlHost(requestUrl)}: ${this.importErrorMessage(error)}`);
          remaining--;
          if (remaining === 0) {
            reject(new Error(failures.join('；')));
          }
        });
      }
    });
  }

  fetchImportUrlViaWeb(url: string): Promise<string> {
    const origin = this.importUrlOrigin(url);
    if (!origin) return Promise.reject(new Error('网页取数仅支持 HTTP/HTTPS 地址'));
    if (!WebRuntimeAvailability.isAvailable()) {
      // 宿主不会挂载（见 build 中的门控），立即失败而不是等下载超时。
      return Promise.reject(new Error('当前设备不支持网页组件，无法通过浏览器取数'));
    }
    if (this.webImportResolve || this.webImportReject) {
      return Promise.reject(new Error('已有网页取数任务正在运行'));
    }
    this.webImportController = new webview.WebviewController();
    this.webImportTargetUrl = url;
    this.webImportStarted = false;
    return new Promise<string>((resolve, reject) => {
      this.webImportResolve = resolve;
      this.webImportReject = reject;
      this.webImportTimeoutId = setTimeout(() => {
        this.finishWebImport('', '浏览器内核下载超时');
      }, BOOK_SOURCE_IMPORT_TIMEOUT_MS);
      this.webImportActive = true;
    });
  }

  startWebImportDownload(): void {
    if (!this.webImportActive || this.webImportStarted || !this.webImportTargetUrl) return;
    this.webImportStarted = true;
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const suffix = `${Date.now()}_${Math.floor(Math.random() * 1000000)}`;
      this.webImportDownloadPath = `${context.cacheDir}/book_source_web_import_${suffix}.json`;
      const delegate = new webview.WebDownloadDelegate();
      delegate.onBeforeDownload((item: webview.WebDownloadItem): void => {
        if (!this.webImportActive) {
          try {
            item.cancel();
          } catch (_) {
          }
          return;
        }
        this.webImportDownloadItem = item;
        const totalBytes = item.getTotalBytes();
        if (totalBytes > BOOK_SOURCE_IMPORT_FILE_LIMIT_BYTES) {
          this.finishWebImport('', '浏览器下载文件过大，请使用 25MB 以内的书源文件');
          return;
        }
        try {
          item.start(this.webImportDownloadPath);
        } catch (startError) {
          this.finishWebImport('', `浏览器下载启动失败: ${this.importErrorMessage(startError as Object)}`);
        }
      });
      delegate.onDownloadFinish((item: webview.WebDownloadItem): void => {
        if (!this.webImportActive) return;
        const filePath = item.getFullPath() || this.webImportDownloadPath;
        this.readTextFile(filePath)
          .then((body: string): void => {
            this.finishWebImport(body);
          })
          .catch((readError: Object): void => {
            this.finishWebImport('', `读取浏览器下载文件失败: ${this.importErrorMessage(readError)}`);
          });
      });
      delegate.onDownloadFailed((item: webview.WebDownloadItem): void => {
        if (!this.webImportActive) return;
        this.finishWebImport('', `浏览器内核下载失败 (${item.getLastErrorCode()})`);
      });
      this.webImportDownloadDelegate = delegate;
      this.webImportController.setDownloadDelegate(delegate);
      // Navigate like a normal browser address-bar request. The server's attachment
      // response then naturally enters WebDownloadDelegate.
      this.webImportController.loadUrl(this.webImportTargetUrl);
    } catch (error) {
      this.finishWebImport('', `浏览器内核下载启动失败: ${this.importErrorMessage(error as Object)}`);
    }
  }

  finishWebImport(body: string = '', errorMessage: string = ''): void {
    if (!this.webImportResolve && !this.webImportReject) return;
    if (this.webImportTimeoutId >= 0) clearTimeout(this.webImportTimeoutId);
    if (errorMessage && this.webImportDownloadItem) {
      try {
        this.webImportDownloadItem.cancel();
      } catch (_) {
      }
    }
    const resolve = this.webImportResolve;
    const reject = this.webImportReject;
    const downloadPath = this.webImportDownloadPath;
    this.webImportResolve = null;
    this.webImportReject = null;
    this.webImportTimeoutId = -1;
    this.webImportStarted = false;
    this.webImportTargetUrl = '';
    this.webImportDownloadDelegate = null;
    this.webImportDownloadItem = null;
    this.webImportDownloadPath = '';
    this.webImportActive = false;
    if (downloadPath) {
      try {
        fs.unlinkSync(downloadPath);
      } catch (_) {
      }
    }
    if (errorMessage) {
      if (reject) reject(new Error(errorMessage));
    } else if (resolve) {
      resolve(body);
    }
  }

  async fetchImportUrlViaDownload(url: string): Promise<string> {
    const context = getContext(this) as common.UIAbilityContext;
    const suffix = `${Date.now()}_${Math.floor(Math.random() * 1000000)}`;
    const filePath = `${context.cacheDir}/book_source_import_${suffix}.json`;
    let task: request.DownloadTask | null = null;
    try {
      task = await request.downloadFile(context, {
        url: url,
        header: {
          'Accept': 'application/json,text/plain,*/*',
          'User-Agent': 'Mozilla/5.0 (Linux; HarmonyOS; Mobile) AppleWebKit/537.36 Safari/537.36'
        },
        enableMetered: true,
        enableRoaming: true,
        filePath: filePath,
        background: false,
        title: '导入书源'
      });
      await this.waitForImportDownload(task);
      return await this.readTextFile(filePath);
    } finally {
      if (task) {
        try {
          await task.delete();
        } catch (_) {
        }
      }
      try {
        fs.unlinkSync(filePath);
      } catch (_) {
      }
    }
  }

  waitForImportDownload(task: request.DownloadTask): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      let settled = false;
      const finish = (errorMessage: string = ''): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timeoutId);
        try {
          task.off('complete', onComplete);
          task.off('fail', onFail);
        } catch (_) {
        }
        if (errorMessage) reject(new Error(errorMessage));
        else resolve();
      };
      const onComplete = (): void => finish();
      const onFail = (errorCode: number): void => finish(this.downloadServiceErrorMessage(errorCode));
      const timeoutId = setTimeout(() => finish('下载服务超时'), BOOK_SOURCE_IMPORT_TRANSFER_TIMEOUT_MS);
      try {
        task.on('complete', onComplete);
        task.on('fail', onFail);
      } catch (subscribeError) {
        finish(this.importErrorMessage(subscribeError as Object));
        return;
      }
      task.query().then((info: request.DownloadInfo): void => {
        if (info.status === request.SESSION_SUCCESSFUL) finish();
        else if (info.status === request.SESSION_FAILED) finish(this.downloadServiceErrorMessage(info.failedReason));
      }).catch((queryError: Object): void => {
        if (!settled) console.warn('查询书源下载状态失败:', queryError);
      });
    });
  }

  downloadServiceErrorMessage(errorCode: number): string {
    if (errorCode === 8) return '下载服务未知错误 (8)';
    return `下载服务失败 (${errorCode})`;
  }

  importUrlCandidates(url: string): string[] {
    const raw = (url || '').trim();
    if (!raw) return [];
    const candidates: string[] = [raw];
    if (/^http:\/\//i.test(raw)) {
      const secure = `https://${raw.substring('http://'.length)}`;
      if (!candidates.includes(secure)) candidates.push(secure);
    }
    // jsdelivr 主站在部分网络下 SSL 握手被直接重置，官方提供 fastly/gcore/testingcf
    // 镜像主机，路径与内容完全一致，逐一回退才能导入 gh 仓库托管的共享书源。
    const jsdelivr = raw.match(/^https?:\/\/(?:cdn|fastly|gcore|testingcf)\.jsdelivr\.net(\/.*)$/i);
    if (jsdelivr) {
      for (const host of ['fastly.jsdelivr.net', 'gcore.jsdelivr.net', 'testingcf.jsdelivr.net']) {
        const mirror = `https://${host}${jsdelivr[1]}`;
        if (!candidates.includes(mirror)) candidates.push(mirror);
      }
    }
    return candidates;
  }

  importUrlHost(url: string): string {
    const match = (url || '').match(/^https?:\/\/([^/?#]+)/i);
    return match ? match[1] : '书源地址';
  }

  importUrlOrigin(url: string): string {
    const match = (url || '').match(/^(https?:\/\/[^/?#]+)/i);
    return match ? match[1] : '';
  }

  /**
   * 返回 JSON 正文第一个非 BOM、非空白字符的下标。
   * 只扫描前缀、不做任何字符串切片：书源包动辄十几 MB，
   * `replace(/^\s+/)` 这种写法即使不匹配也会被当成整串处理，主线程上直接丢帧秒级。
   */
  private jsonContentStart(body: string): number {
    let index = 0;
    const length = body.length;
    while (index < length) {
      const code = body.charCodeAt(index);
      if (code === 0xFEFF || code === 0x20 || code === 0x0A || code === 0x0D || code === 0x09) {
        index++;
        continue;
      }
      break;
    }
    return index;
  }

  looksLikeBookSourceJson(body: string): boolean {
    if (!body) return false;
    const start = this.jsonContentStart(body);
    if (start >= body.length) return false;
    const lead = body.charAt(start);
    return lead === '[' || lead === '{';
  }

  /** 去掉前导 BOM；没有 BOM 时原样返回，避免对十几 MB 的字符串做整串复制。 */
  stripJsonBom(body: string): string {
    if (!body) return '';
    return body.charCodeAt(0) === 0xFEFF ? body.substring(1) : body;
  }

  /**
   * 只做结构上的粗筛，不做完整 JSON.parse。
   * 书源包动辄十几 MB（2000+ 条），这里再整包 parse 一次等于把峰值内存和 GC 压力翻倍，
   * 大包在主线程上就会被判 THREAD_BLOCK / appfreeze。
   * 真正的合法性由 parseImportedSourcesFromJson 里那次唯一的一次 parse 来判定。
   */
  isValidBookSourceJson(body: string): boolean {
    return this.looksLikeBookSourceJson(body);
  }

  hideKeyboard(): void {
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (_) {
    }
  }

  importErrorMessage(error: Object): string {
    if (error instanceof Error && this.isReadableErrorText(error.message)) return error.message;
    if (typeof error === 'string' && this.isReadableErrorText(error as string)) return error as string;
    if (error && typeof error === 'object') {
      const record = error as Record<string, Object>;
      const rawMessage = record['message'] || record['msg'] || record['reason'];
      let message = typeof rawMessage === 'string' ? (rawMessage as string).trim() : '';
      if (!this.isReadableErrorText(message) && rawMessage && typeof rawMessage === 'object') {
        const nested = rawMessage as Record<string, Object>;
        message = String(nested['message'] || nested['msg'] || nested['reason'] || '').trim();
      }
      const code = String(record['code'] || record['errorCode'] || '').trim();
      if (this.isReadableErrorText(message)) return code ? `${message} (${code})` : message;
      try {
        const json = JSON.stringify(error);
        if (json && json !== '{}') return json;
      } catch (_) {
      }
    }
    const fallback = String(error || '').trim();
    return this.isReadableErrorText(fallback) ? fallback : '未知错误';
  }

  isReadableErrorText(value: string): boolean {
    const text = (value || '').trim().toLowerCase();
    return !!text && !text.includes('[object object]') && text !== 'object object' && text !== '{}';
  }

  parseImportedSourcesFromJson(json: string): BookSource[] {
    const parsed: Object = JSON.parse(json);
    let items: Record<string, Object>[] = [];
    if (Array.isArray(parsed)) {
      items = parsed as Record<string, Object>[];
    } else if (typeof parsed === 'object') {
      const obj = parsed as Record<string, Object>;
      if (Array.isArray(obj['value'])) {
        items = obj['value'] as Record<string, Object>[];
      } else if (obj['bookSourceUrl']) {
        items = [obj];
      }
    }
    const sources: BookSource[] = [];
    const indexByUrl = new Map<string, number>();
    for (const item of items) {
      const source = this.parseBookSource(item);
      if (source.bookSourceUrl) {
        const existingIndex = indexByUrl.get(source.bookSourceUrl);
        if (existingIndex !== undefined) {
          sources[existingIndex] = source;
        } else {
          indexByUrl.set(source.bookSourceUrl, sources.length);
          sources.push(source);
        }
      }
    }
    return sources;
  }

  async importSourcesFromJson(json: string) {
    try {
      console.log('开始解析JSON，长度:', json.length);
      const sources = this.parseImportedSourcesFromJson(json);
      console.log('解析到书源数量:', sources.length);

      if (sources.length === 0) {
        HdsFeedback.showToast('未找到有效的书源');
        return;
      }

      // Multiple sources require an explicit choice so a large import does not
      // unexpectedly add every source to the local database.
      if (sources.length > 1) {
        this.pendingImportSources = sources;
        this.selectedImportSourceUrls = sources.map((source: BookSource) => source.bookSourceUrl);
        this.openImportSourceSelectionDialog();
        return;
      }

      await this.persistImportedSources(sources);
    } catch (e) {
      console.error('解析书源失败:', e);
      const errMsg = this.importErrorMessage(e as Object);
      HdsFeedback.showToast(`书源格式错误: ${errMsg}`);
    }
  }

  async persistImportedSources(sources: BookSource[]): Promise<void> {
    const db = AppDatabase.getInstance();
    await db.initWithContext(getContext(this));
    // 单事务批量写入：逐条 insert + 逐条读回校验会把导入拖到分钟级。
    const result: BookSourceImportBatchResult = await db.insertBookSourcesBatch(sources);

    // 写后校验：批量读回比对，未通过的不计入成功。
    const storedSources = await db.getBookSourcesByUrls(
      result.importedSources.map((source: BookSource): string => source.bookSourceUrl));
    const storedByUrl = new Map<string, BookSource>();
    for (const stored of storedSources) {
      storedByUrl.set(stored.bookSourceUrl, stored);
    }
    let importCount = 0;
    let failedCount = result.failedCount;
    let lastInsertError = result.lastErrorMessage;
    for (const source of result.importedSources) {
      const actual = storedByUrl.get(source.bookSourceUrl);
      if (actual && this.verifyImportedBookSource(actual, source)) {
        importCount++;
      } else {
        failedCount++;
        lastInsertError = '写入后校验失败，书源内容未完整保存';
      }
    }
    const lockedCount = result.lockedCount;

    if (importCount === 0) {
      if (lockedCount > 0 && failedCount === 0) {
        HdsFeedback.showToast(`未导入：${lockedCount} 个同地址书源已锁定，请先解锁后重试`);
        return;
      }
      throw new Error(lastInsertError || '书源未能写入本地数据库');
    }

    const loginCount = sources.filter((source: BookSource) => this.sourceNeedsLogin(source)).length;
    const loginMessage = loginCount > 0 ? `，其中 ${loginCount} 个需要登录` : '';
    const failedMessage = failedCount > 0 ? `，${failedCount} 个失败` : '';
    const lockedMessage = lockedCount > 0 ? `，${lockedCount} 个已锁定未覆盖` : '';
    HdsFeedback.showToast(`成功导入 ${importCount} 个书源${failedMessage}${lockedMessage}${loginMessage}`);
    await this.loadSources();
  }

  /**
   * 从 URL 导入成功后，把该地址登记为一条书源订阅，
   * 便于后续在「规则订阅」页统一更新。已存在同地址则忽略。
   */
  async recordSubscriptionUrl(url: string): Promise<void> {
    const trimmed = (url || '').trim();
    if (!trimmed || !RuleSubscriptionStore.isValidUrl(trimmed)) return;
    try {
      const subs = await RuleSubscriptionStore.load(getContext(this), true);
      const existing = RuleSubscriptionStore.findByUrl(subs, trimmed, RULE_SUB_TYPE_BOOK_SOURCE);
      if (existing) return;
      const sub = RuleSubscriptionStore.newSubscription(trimmed, RULE_SUB_TYPE_BOOK_SOURCE);
      sub.name = RuleSubscriptionStore.hostOf(trimmed);
      await RuleSubscriptionStore.save(getContext(this), RuleSubscriptionStore.upsert(subs, sub));
    } catch (e) {
      console.warn('登记书源订阅失败:', e);
    }
  }

  isImportSourceSelected(source: BookSource): boolean {
    return this.selectedImportSourceUrls.includes(source.bookSourceUrl);
  }

  setImportSourceSelected(source: BookSource, selected: boolean): void {
    if (selected) {
      if (!this.isImportSourceSelected(source)) {
        this.selectedImportSourceUrls = this.selectedImportSourceUrls.concat([source.bookSourceUrl]);
      }
      return;
    }
    this.selectedImportSourceUrls = this.selectedImportSourceUrls.filter((url: string) => url !== source.bookSourceUrl);
  }

  cancelImportSourceSelection(): void {
    this.showImportSourceSelectionDialog = false;
    this.pendingImportSources = [];
    this.selectedImportSourceUrls = [];
    this.importPreviewKeyword = '';
    this.importPreviewStateByUrl = new Map<string, string>();
    this.importPreviewNewCount = 0;
    this.importPreviewUpdateCount = 0;
    this.importPreviewExistingCount = 0;
    this.importPreviewListDataSource.replace([]);
    // 选择弹窗关闭后推进 URL 导入队列（若还有排队的导入）。
    this.drainImportUrlQueue();
  }

  async confirmImportSourceSelection(): Promise<void> {
    if (this.selectedImportSourceUrls.length === 0 || this.isImporting) return;
    const selectedSet = new Set<string>(this.selectedImportSourceUrls);
    const selected = this.pendingImportSources.filter((source: BookSource) =>
      selectedSet.has(source.bookSourceUrl));
    if (selected.length === 0) return;
    this.isImporting = true;
    try {
      await this.persistImportedSources(selected);
      this.cancelImportSourceSelection();
    } catch (e) {
      console.error('导入所选书源失败:', e);
      HdsFeedback.showToast(`导入失败: ${this.importErrorMessage(e as Object)}`);
    } finally {
      this.isImporting = false;
      if (!this.showImportSourceSelectionDialog) {
        this.drainImportUrlQueue();
      }
    }
  }

  parseBookSource(obj: Record<string, Object>): BookSource {
    const source = new BookSource();
    source.bookSourceUrl = obj['bookSourceUrl'] as string || '';
    source.bookSourceName = obj['bookSourceName'] as string || '';
    source.bookSourceType = Number(obj['bookSourceType'] || 0);
    source.bookSourceGroup = obj['bookSourceGroup'] as string || '';
    source.bookSourceComment = obj['bookSourceComment'] as string || '';
    source.loginUrl = obj['loginUrl'] as string || '';
    source.loginUi = obj['loginUi'] as string || '';
    source.loginCheckJs = obj['loginCheckJs'] as string || '';
    source.loginHeader = obj['loginHeader'] as string || '';
    source.loginInfo = String(obj['loginInfo'] || '');
    source.rawSourceJson = JSON.stringify(obj);
    source.bookUrlPattern = obj['bookUrlPattern'] as string || '';
    source.searchUrl = obj['searchUrl'] as string || '';
    source.exploreUrl = obj['exploreUrl'] as string || '';
    source.jsLib = obj['jsLib'] as string || '';
    source.header = obj['header'] as string || '';
    source.variableComment = obj['variableComment'] as string || '';
    source.variable = obj['variable'] as string || '';
    source.enabledCookieJar = obj['enabledCookieJar'] !== false;
    source.enabled = obj['enabled'] !== false;
    source.enabledExplore = obj['enabledExplore'] !== false;
    source.isPinned = obj['isPinned'] === true;
    source.isLocked = obj['isLocked'] === true || obj['locked'] === true;
    source.weight = (obj['weight'] as number) || 0;
    source.concurrentRate = obj['concurrentRate'] as string || '';
    source.lastUpdateTime = Number(obj['lastUpdateTime'] || Date.now());
    if (!Number.isFinite(source.lastUpdateTime)) source.lastUpdateTime = Date.now();
    source.respondTime = Number(obj['respondTime'] || 180000);
    if (!Number.isFinite(source.respondTime)) source.respondTime = 180000;
    source.customOrder = Math.floor(Number(obj['customOrder'] || 0));
    source.customButton = obj['customButton'] === true;
    source.eventListener = obj['eventListener'] === true;

    // 解析 searchRule (ruleSearch)
    const ruleSearch = obj['ruleSearch'];
    if (ruleSearch && typeof ruleSearch === 'string') {
      const fields = this.parseCompactRule(ruleSearch as string);
      const rule = new SearchRule();
      this.applyRuleToSearchRule(fields, rule);
      source.searchRule = rule;
    } else if (ruleSearch && typeof ruleSearch === 'object') {
      source.searchRule = ruleSearch as SearchRule;
    } else if (obj['searchRule'] && typeof obj['searchRule'] === 'object') {
      source.searchRule = obj['searchRule'] as SearchRule;
    }

    // 解析 exploreRule (ruleExplore)
    const ruleExplore = obj['ruleExplore'];
    if (ruleExplore && typeof ruleExplore === 'string') {
      const fields = this.parseCompactRule(ruleExplore as string);
      const rule = new ExploreRule();
      this.applyRuleToSearchRule(fields, rule);
      source.exploreRule = rule;
    } else if (ruleExplore && typeof ruleExplore === 'object' && !Array.isArray(ruleExplore)) {
      source.exploreRule = ruleExplore as ExploreRule;
    } else if (obj['exploreRule'] && typeof obj['exploreRule'] === 'object') {
      source.exploreRule = obj['exploreRule'] as ExploreRule;
    }

    // 解析 bookInfoRule (ruleBookInfo)
    const ruleBookInfo = obj['ruleBookInfo'];
    if (ruleBookInfo && typeof ruleBookInfo === 'string') {
      const fields = this.parseCompactRule(ruleBookInfo as string);
      const rule = new BookInfoRule();
      this.applyRuleToBookInfoRule(fields, rule);
      source.bookInfoRule = rule;
    } else if (ruleBookInfo && typeof ruleBookInfo === 'object') {
      source.bookInfoRule = ruleBookInfo as BookInfoRule;
    } else if (obj['bookInfoRule'] && typeof obj['bookInfoRule'] === 'object') {
      source.bookInfoRule = obj['bookInfoRule'] as BookInfoRule;
    }

    // 解析 tocRule (ruleToc)
    const ruleToc = obj['ruleToc'];
    if (ruleToc && typeof ruleToc === 'string') {
      const fields = this.parseCompactRule(ruleToc as string);
      const rule = new TocRule();
      this.applyRuleToTocRule(fields, rule);
      source.tocRule = rule;
    } else if (ruleToc && typeof ruleToc === 'object') {
      source.tocRule = ruleToc as TocRule;
    } else if (obj['tocRule'] && typeof obj['tocRule'] === 'object') {
      source.tocRule = obj['tocRule'] as TocRule;
    }

    // 解析 contentRule (ruleContent)
    const ruleContent = obj['ruleContent'];
    if (ruleContent && typeof ruleContent === 'string') {
      const fields = this.parseCompactRule(ruleContent as string);
      const rule = new ContentRule();
      this.applyRuleToContentRule(fields, rule);
      source.contentRule = rule;
    } else if (ruleContent && typeof ruleContent === 'object') {
      source.contentRule = ruleContent as ContentRule;
    } else if (obj['contentRule'] && typeof obj['contentRule'] === 'object') {
      source.contentRule = obj['contentRule'] as ContentRule;
    }

    return source;
  }

  verifyImportedBookSource(actual: BookSource, expected: BookSource): boolean {
    return actual.rawSourceJson === expected.rawSourceJson &&
      actual.jsLib === expected.jsLib &&
      actual.loginUrl === expected.loginUrl &&
      actual.loginUi === expected.loginUi &&
      actual.header === expected.header &&
      actual.searchUrl === expected.searchUrl &&
      actual.exploreUrl === expected.exploreUrl &&
      this.ruleContainsImportedFields(actual.searchRule, expected.searchRule) &&
      this.ruleContainsImportedFields(actual.exploreRule, expected.exploreRule) &&
      this.ruleContainsImportedFields(actual.bookInfoRule, expected.bookInfoRule) &&
      this.ruleContainsImportedFields(actual.tocRule, expected.tocRule) &&
      this.ruleContainsImportedFields(actual.contentRule, expected.contentRule) &&
      actual.respondTime === expected.respondTime &&
      actual.customButton === expected.customButton &&
      actual.eventListener === expected.eventListener;
  }

  ruleContainsImportedFields(actual: Object, expected: Object): boolean {
    const actualRecord = actual as Record<string, Object>;
    const expectedRecord = expected as Record<string, Object>;
    for (const key of Object.keys(expectedRecord)) {
      if (JSON.stringify(actualRecord[key]) !== JSON.stringify(expectedRecord[key])) return false;
    }
    return true;
  }

  parseCompactRule(ruleStr: string): Record<string, string> {
    const result: Record<string, string> = {};

    let content = ruleStr.trim();
    if (content.startsWith('@{')) {
      content = content.substring(2);
    }
    if (content.endsWith('}')) {
      content = content.substring(0, content.length - 1);
    }

    let depth = 0;
    let inString = false;
    let stringChar = '';
    let inJsValue = false; // 是否在 @js: 值内部

    const pairs: string[] = [];
    let current = '';

    for (let i = 0; i < content.length; i++) {
      const ch = content[i];

      if (inString) {
        current += ch;
        if (ch === '\\') {
          i++;
          if (i < content.length) current += content[i];
        } else if (ch === stringChar) {
          inString = false;
        }
        continue;
      }

      if (ch === '"' || ch === "'") {
        inString = true;
        stringChar = ch;
        current += ch;
        continue;
      }

      if (ch === '(' || ch === '[' || ch === '{') {
        depth++;
        current += ch;
        continue;
      }

      if (ch === ')' || ch === ']' || ch === '}') {
        if (depth > 0) depth--;
        current += ch;
        continue;
      }

      // 检测当前是否在 @js: 值中（值以 @js: 开头时禁用分号拆分）
      if (!inJsValue && current.trim().includes('=@js:')) {
        inJsValue = true;
      }

      // 在非 @js: 值中，分号且深度为0时作为分隔符
      if (ch === ';' && depth === 0 && !inJsValue) {
        pairs.push(current.trim());
        current = '';
        continue;
      }

      // 在 @js: 值中，分号+换行可能表示新字段开始
      if (ch === ';' && depth === 0 && inJsValue) {
        // 检查后续是否是新字段: ;\s*keyword=
        const rest = content.substring(i + 1);
        const nextFieldMatch = rest.match(/^\s*(\w+)=/);
        if (nextFieldMatch) {
          // 是新字段开始，结束当前 @js: 值
          pairs.push(current.trim());
          current = '';
          inJsValue = false;
          // 跳过空白
          while (i + 1 < content.length && (content[i + 1] === ' ' || content[i + 1] === '\n' || content[i + 1] === '\r')) {
            i++;
          }
          continue;
        }
      }

      current += ch;
    }

    if (current.trim()) {
      pairs.push(current.trim());
    }

    for (const pair of pairs) {
      const eqIdx = pair.indexOf('=');
      if (eqIdx > 0) {
        const field = pair.substring(0, eqIdx).trim();
        let value = pair.substring(eqIdx + 1).trim();

        if ((value.startsWith('"') && value.endsWith('"')) ||
          (value.startsWith("'") && value.endsWith("'"))) {
          value = value.substring(1, value.length - 1);
        }

        result[field] = value;
      }
    }

    return result;
  }

  applyRuleToSearchRule(fields: Record<string, string>, rule: SearchRule): void {
    rule.bookList = fields['bookList'] || fields['booklist'] || '';
    rule.name = fields['name'] || '';
    rule.author = fields['author'] || '';
    rule.coverUrl = fields['coverUrl'] || '';
    rule.intro = fields['intro'] || fields['desc'] || '';
    rule.kind = fields['kind'] || '';
    rule.status = fields['status'] || '';
    rule.lastChapter = fields['lastChapter'] || fields['lastchapter'] || '';
    rule.bookUrl = fields['bookUrl'] || fields['bookurl'] || '';
    rule.wordCount = fields['wordCount'] || fields['wordcount'] || '';
  }

  applyRuleToTocRule(fields: Record<string, string>, rule: TocRule): void {
    rule.chapterList = fields['chapterList'] || fields['chapterlist'] || '';
    rule.chapterName = fields['chapterName'] || fields['chaptername'] || '';
    rule.chapterUrl = fields['chapterUrl'] || fields['chapterurl'] || '';
    rule.nextTocUrl = fields['nextTocUrl'] || fields['nexttocurl'] || '';
    rule.isVip = fields['isVip'] || fields['isvip'] || '';
    rule.isPay = fields['isPay'] || fields['ispay'] || '';
    rule.updateTime = fields['updateTime'] || fields['updatetime'] || '';
  }

  applyRuleToContentRule(fields: Record<string, string>, rule: ContentRule): void {
    rule.content = fields['content'] || '';
    rule.title = fields['title'] || '';
    rule.images = fields['images'] || '';
    rule.sourceRegex = fields['sourceRegex'] || fields['sourceregex'] || '';
    rule.nextContentUrl = fields['nextContentUrl'] || fields['nextcontenturl'] || '';
    rule.replaceRegex = fields['replaceRegex'] || fields['replaceregex'] || '';
    rule.imageDecode = fields['imageDecode'] || fields['imagedecode'] || '';
    rule.imageStyle = fields['imageStyle'] || fields['imagestyle'] || '';
    rule.payAction = fields['payAction'] || fields['payaction'] || '';
  }

  applyRuleToBookInfoRule(fields: Record<string, string>, rule: BookInfoRule): void {
    rule.init = fields['init'] || '';
    rule.name = fields['name'] || '';
    rule.author = fields['author'] || '';
    rule.coverUrl = fields['coverUrl'] || '';
    rule.intro = fields['intro'] || fields['desc'] || '';
    rule.kind = fields['kind'] || '';
    rule.lastChapter = fields['lastChapter'] || fields['lastchapter'] || '';
    rule.wordCount = fields['wordCount'] || fields['wordcount'] || '';
    rule.updateTime = fields['updateTime'] || fields['updatetime'] || '';
    rule.tocUrl = fields['tocUrl'] || fields['tocurl'] || '';
  }
}

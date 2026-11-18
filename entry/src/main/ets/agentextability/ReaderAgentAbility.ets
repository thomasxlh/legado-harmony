import { hilog } from '@kit.PerformanceAnalysisKit';
import { common, Want, AgentExtensionAbility, bundleManager, wantAgent } from '@kit.AbilityKit';
import {
  createA2AServer,
  Server,
  RequestContext,
  TaskState,
  Role,
  OnDataCallback
} from '@kit.AgentFrameworkKit';
import { util } from '@kit.ArkTS';
import { AppDatabase } from '../model/data/AppDatabase';
import { Book } from '../model/data/Book';
import { BookshelfSortHelper } from '../utils/BookshelfSortHelper';
import { SearchExplorePendingBook } from '../utils/SearchExplorePendingBook';

const TAG = 'ReaderAgent';

/** 感知建议 chips 报文（小艺 PerceptionSuggest 响应格式）。 */
class SuggestionItem {
  text: string = '';
  reply: string = '';

  constructor(text: string) {
    this.text = text;
    this.reply = text;
  }
}

class SuggestionCandidates {
  suggestionCandidates: SuggestionItem[] = [];
}

/** 阅读进度产物（application/json）的单本书信息。 */
class ProgressBookInfo {
  bookUrl: string = '';
  name: string = '';
  author: string = '';
  chapterTitle: string = '';
  chapterIndex: number = 0;
  totalChapters: number = 0;
  started: boolean = false;
}

class ProgressResult {
  books: ProgressBookInfo[] = [];
}

/**
 * 轻观如是端侧智能体（端 A2A Server）。
 * 面向小艺 Client Agent 提供三个 P0 技能：继续阅读、朗读本书、查询阅读进度。
 * 数据全部走本地数据库，不经过网络。
 */
export default class ReaderAgentAbility extends AgentExtensionAbility {
  private server: Server | null = null;

  private agentOnData: OnDataCallback = (method: string, context: RequestContext): void => {
    switch (method) {
      case 'Execute':
        this.handleExecute(context);
        break;
      case 'Cancel':
        hilog.info(0x0000, TAG, 'Cancel task %{public}s', context.getTaskId() ?? '');
        break;
      case 'PerceptionSuggest':
        this.handlePerceptionSuggest(context);
        break;
      case 'GetOpening':
        this.completeWithText(context.getTaskId() ?? '',
          '你好，我是轻观如是的阅读助手，可以帮你继续阅读、朗读或查询阅读进度。');
        break;
      default:
        hilog.info(0x0000, TAG, 'Unsupported A2A method: %{public}s', method);
        break;
    }
  };

  async onCreate(want: Want): Promise<void> {
    try {
      const card = this.context.agentCard;
      this.server = createA2AServer(card, this.agentOnData, want);
    } catch (error) {
      hilog.error(0x0000, TAG, 'createA2AServer failed: %{public}s', JSON.stringify(error));
    }
  }

  onConnect(want: Want, proxy: common.AgentHostProxy): void {
    this.server?.start();
  }

  async onData(proxy: common.AgentHostProxy, data: string): Promise<void> {
    this.server?.onMessage(data, (response: string) => {
      proxy.sendData(response);
    });
  }

  onDisconnect(want: Want, proxy: common.AgentHostProxy): void {
    this.server?.stop();
  }

  onDestroy(): void {
    this.server?.stop();
    this.server = null;
  }

  private handleExecute(context: RequestContext): void {
    const taskId = context.getTaskId() ?? '';
    if (!taskId) {
      hilog.error(0x0000, TAG, 'Execute without task id');
      return;
    }
    const userInput = context.getUserInput() || '';
    const intent = ReaderAgentAbility.detectIntent(userInput);
    hilog.info(0x0000, TAG, 'Execute intent=%{public}s input=%{public}s', intent, userInput);
    if (intent === 'readAloud') {
      this.runOpenBook(taskId, userInput, true);
    } else if (intent === 'progress') {
      this.runGetProgress(taskId, userInput);
    } else {
      this.runOpenBook(taskId, userInput, false);
    }
  }

  private handlePerceptionSuggest(context: RequestContext): void {
    const taskId = context.getTaskId() ?? '';
    if (!taskId) {
      return;
    }
    const candidates = new SuggestionCandidates();
    candidates.suggestionCandidates = [
      new SuggestionItem('继续读上次的书'),
      new SuggestionItem('朗读正在读的书'),
      new SuggestionItem('我的阅读进度')
    ];
    this.server?.addArtifact(taskId, {
      parts: [{
        mediaType: 'application/json',
        data: candidates
      }],
      append: false,
      lastChunk: true
    });
    this.completeWithText(taskId, '已完成感知建议');
  }

  /** 查询阅读进度：优先匹配用户输入中的书名，否则返回最近在读的书，并附最近 3 本列表。 */
  private async runGetProgress(taskId: string, userInput: string): Promise<void> {
    try {
      const sorted = await this.loadRecentBooks();
      if (sorted.length === 0) {
        this.completeWithText(taskId, '书架里还没有书籍，请先在轻观如是中添加书籍。');
        return;
      }
      const target = ReaderAgentAbility.matchBook(sorted, userInput) || sorted[0];
      const recent = BookshelfSortHelper.getRecentReadBooks(sorted, 3);
      const lines: string[] = [ReaderAgentAbility.describeProgress(target)];
      for (const book of recent) {
        if (book.bookUrl !== target.bookUrl) {
          lines.push(ReaderAgentAbility.describeProgress(book));
        }
      }
      const result = new ProgressResult();
      result.books = recent.map((book: Book): ProgressBookInfo => {
        const info = new ProgressBookInfo();
        info.bookUrl = book.bookUrl;
        info.name = book.name;
        info.author = book.author;
        info.chapterTitle = book.durChapterTitle;
        info.chapterIndex = book.durChapterIndex + 1;
        info.totalChapters = book.totalChapterNum;
        info.started = Book.hasStartedReading(book);
        return info;
      });
      this.server?.addArtifact(taskId, {
        artifactId: util.generateRandomUUID(),
        parts: [{
          mediaType: 'application/json',
          data: result
        }],
        lastChunk: true
      });
      this.completeWithText(taskId, lines.join('\n'));
    } catch (error) {
      hilog.error(0x0000, TAG, 'Query progress failed: %{public}s', JSON.stringify(error));
      this.completeWithText(taskId, '查询阅读进度失败，请稍后重试。', TaskState.FAILED);
    }
  }

  /** 打开（并可选自动朗读）目标书籍：复用 EntryAbility 的 open_book 快捷入口链路。 */
  private async runOpenBook(taskId: string, userInput: string, autoReadAloud: boolean): Promise<void> {
    try {
      const sorted = await this.loadRecentBooks();
      if (sorted.length === 0) {
        this.completeWithText(taskId, '书架里还没有书籍，请先在轻观如是中添加书籍。');
        return;
      }
      const target = ReaderAgentAbility.matchBook(sorted, userInput) || sorted[0];
      const launched = await this.launchEntryAbility(target.bookUrl, autoReadAloud);
      if (!launched) {
        this.failWithText(taskId,
          `打开《${target.name}》失败，请打开轻观如是后重试。`);
        return;
      }
      if (autoReadAloud) {
        this.completeWithText(taskId,
          `好的，正在打开《${target.name}》，稍后将从上次阅读的位置开始朗读。`);
      } else {
        this.completeWithText(taskId,
          `好的，已为你打开《${target.name}》，将继续上次的阅读进度。`);
      }
    } catch (error) {
      hilog.error(0x0000, TAG, 'Open book failed: %{public}s', JSON.stringify(error));
      this.failWithText(taskId, '打开书籍失败，请稍后重试。');
    }
  }

  /**
   * AgentExtensionContext 没有 startAbility，这里通过 WantAgent 触发 START_ABILITY
   * 拉起主 UIAbility（EntryAbility 为 singleton，会走 onNewWant 分发快捷入口参数）。
   */
  private async launchEntryAbility(bookUrl: string, autoReadAloud: boolean): Promise<boolean> {
    try {
      const bundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      const bundleName = bundleInfo.name;
      const agent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: bundleName,
          abilityName: 'EntryAbility',
          parameters: {
            shortcutAction: 'open_book',
            bookUrl: bookUrl,
            autoReadAloud: autoReadAloud ? 'true' : 'false'
          }
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0
      });
      wantAgent.trigger(agent, { code: 0 }, (err) => {
        if (err) {
          hilog.error(0x0000, TAG, 'Trigger start ability failed: %{public}s', JSON.stringify(err));
        } else {
          hilog.info(0x0000, TAG, 'Trigger start ability done');
        }
      });
      return true;
    } catch (error) {
      hilog.error(0x0000, TAG, 'Launch EntryAbility failed: %{public}s', JSON.stringify(error));
      return false;
    }
  }

  private async loadRecentBooks(): Promise<Book[]> {
    const db = AppDatabase.getInstance();
    await db.initWithContext(this.context);
    return BookshelfSortHelper.sortByRecentRead(
      SearchExplorePendingBook.filterShelfBooks(await db.getAllBooks()));
  }

  private static matchBook(books: Book[], userInput: string): Book | null {
    const text = userInput.trim();
    if (!text) {
      return null;
    }
    const quoted = /《([^》]{1,64})》/.exec(text);
    if (quoted && quoted[1]) {
      const keyword = quoted[1];
      const byQuoted = books.find((book: Book): boolean =>
        book.name.includes(keyword) || keyword.includes(book.name));
      if (byQuoted) {
        return byQuoted;
      }
    }
    return books.find((book: Book): boolean =>
      book.name.length >= 2 && text.includes(book.name)) || null;
  }

  private static describeProgress(book: Book): string {
    const title = `《${book.name}》`;
    if (!Book.hasStartedReading(book)) {
      return `${title}：还未开始阅读`;
    }
    const chapterTitle = book.durChapterTitle ? `「${book.durChapterTitle}」` : '';
    if (book.totalChapterNum > 0) {
      return `${title}：读到第${book.durChapterIndex + 1}/${book.totalChapterNum}章 ${chapterTitle}`.trim();
    }
    return `${title}：${chapterTitle || '已开始阅读'}`;
  }

  private static detectIntent(userInput: string): string {
    const text = userInput.trim();
    if (/朗读|读给我|念给我|念一念|读一读|听书|听一下|给我读/.test(text)) {
      return 'readAloud';
    }
    if (/进度|看到哪|读到哪|读到哪里|第几章|多少章|看到什么地方/.test(text)) {
      return 'progress';
    }
    return 'continueReading';
  }

  private completeWithText(taskId: string, text: string, state: TaskState = TaskState.COMPLETED): void {
    this.server?.updateStatus(taskId, {
      state: state,
      message: {
        messageId: util.generateRandomUUID(),
        role: Role.AGENT,
        parts: [{
          mediaType: 'text/plain',
          text: text
        }]
      }
    });
  }

  private failWithText(taskId: string, text: string): void {
    this.completeWithText(taskId, text, TaskState.FAILED);
  }
}

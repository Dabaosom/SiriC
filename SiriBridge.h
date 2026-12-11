//
//  SiriBridge.h
//  单进程 SpringBoard 插件：识别 → AI → ACE(AddViews/PreSynthesizeTTS) → 原生管线
//
//  铁律（本轮实测）：本 dylib 内经编译期固化的 ObjC 常量（@"…"、@[]、@{}、
//  [NSXxx class]）在 RootHide 注入后 fixup 不生效，首次 msgSend 即 SIGBUS。
//  因此：类一律 objc_getClass，字符串 SBStr，数组 SBArr1，字典 SBDict2。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

// 1=识别命中(纯C)  2=取文本  3=网络  4=提交AddViews  5=追加TTS
#ifndef SB_STAGE
#define SB_STAGE 2
#endif

// 日志：纯 C，启动期亦可安全调用
void SBLogF(const char *fmt, ...);
#define SBLog(fmt, ...) SBLogF(fmt, ##__VA_ARGS__)
void SBLogSync(const char *fmt, ...);
void SBLogCrit(const char *fmt, ...);

// 运行时常量构造（禁止用编译器字面量）
id SBStr(const char *s);
id SBArr1(id o);
id SBDict2(id v1, id k1, id v2, id k2);
id SBMsgC(id obj, const char *sel);
BOOL SBClassIs(id o, const char *clsName);

BOOL SBHasClassC(const char *name);
BOOL SBHasSelC(id obj, const char *sel);
BOOL SBSetC(id obj, const char *sel, id value);
id SBNewC(const char *clsName);
id SBUUIDStr(void);

typedef void (*SBTextFn)(id text, id conn);
void SBSetTextFunc(SBTextFn fn);
BOOL SBInstallRecognitionHook(Class connectionClass, Class delegateClass);

BOOL SBRouteNative(id text);
BOOL SBRouteNativeQuery(id text);
const char *SBLastRouteWhy(void);
// 1.8.59：统一路由（只判定）。返回 1=快捷指令 2=原生查询 3=原生操作 0=AI
#define SB_ROUTE_AI           0
#define SB_ROUTE_SHORTCUT     1
#define SB_ROUTE_NATIVE_QUERY 2
#define SB_ROUTE_NATIVE       3
int SBRoutePlan(id text, char *why, int whySz, char *scName, int scSz);
unsigned long SBRouteNextSeq(void);
// 1.8.81：本地快速分流白名单。命中返回 1，act 为 open/tap/home/swipe，arg 为参数。
// SBQuickSensitive 判断一句话里是否含支付/发送/删除等必须走云端的词。
int  SBQuickClassify(const char *raw, char *act, int actSz, char *arg, int argSz);
BOOL SBQuickSensitive(const char *s);
BOOL SBInterruptTry(const char *s);
void SBTurnOnScreen(BOOL v);
const char *SBStripWake(const char *s);
BOOL SBOpenAppNamed(const char *name);
// 1.6.69：按 bundleId 打开。名字匹配会 miss（实测「微信」未命中），id 是确定的。
BOOL SBOpenAppID(const char *bundleId);
BOOL SBOpenURLString(const char *url);
// 1.6.70：任意 scheme（weixin://）打开，不校验 http/https
BOOL SBOpenSchemeURL(const char *url);
// 1.8.132：App 内搜索的深链实现（工具 search_in_app 与旧 search 动词共用这一份）
int SBExecDeepLinkSearch(const char *app, const char *kw, char *out, int sz);
void SBSayAsync(const char *text, id conn);
// 1.8.60：带轮次的异步回答，轮次变了就丢弃（防止上一轮的话塞进新窗口）
void SBSayAsyncGen(const char *text, id conn, int gen);
int SBGenNow(void);
void SBAbandonTurn(const char *why);

typedef void (*SBNetFn)(void *ctx, id answer, id err);
void SBNetPost(id prompt, SBNetFn fn, void *ctx);
id SBNetPostSync(id prompt, double timeoutSec, id *errOut);
// 1.6.10 流式：首句成型时由 SBNet 回调，SBCore 只提交 TTS 先开口；
// 收尾时用 SBNetSpokeLen 把已念过的前缀切掉，避免重复朗读。
void SBNetPartial(const char *text, void *ctx);
size_t SBNetSpokeLen(void);
unsigned long long SBNetElapsedMs(void);

id SBAceAddViews(id text);
id SBAceAddViewsSplit(id text, id speak);
id SBAceAddViewsSplitRef(id text, id speak, id ref);
id SBAceAddViewsPhase(id text, id speak, id ref, const char *phase);
id SBAcePreSynthTTS(id text);
id SBMessagesFor(id prompt);

void *SBMakeNoopBlock(void);
BOOL SBSubmitInstall(void);
BOOL SBSubmitAce(id ace, id conn);
BOOL SBSubmitAceNoFlush(id ace, id conn);

void SBProbeDump(void);

void SBSignalGuard(void);

void SBObserveInstall(void);
void SBSelfTestDump(const char *tag);
// 1.6.25：SpringBoard 自己可读写的固定目录（Library 是它的沙盒内路径，Documents 只对外部可见）
#define SB_HOME_DIR "/var/mobile/Library/SiriBridge"

BOOL SBAIPending(void);
void SBAISetPending(BOOL v);
void SBFlushHeldReply(void);
// 1.8.94：入站改写 —— 把扣住的原生 SAUIAddViews 换成我们的答案再放行，
// 走原生渲染 + 原生 TTS，这是唯一能既上屏又出声的通道。
int SBObsRewriteHeld(id text, id speak);
// 1.8.148：扣件还在不在（在=同一轮还有机会改写出声）
int SBObsHeldAlive(void);
// 1.8.148：fresh 播报 —— 另起一轮请求，等原生 AddViews 下发时改写成我们的答案。
// 之所以要另起：Agent 任务动辄几十秒，原来那轮请求在 12 秒兜底时就已放行结束，
// 之后往里面塞 AddViews 只上屏不朗读（1.8.96 实测）。
void SBSpeakFresh(id conn, const char *text);
const char *SBSpeakFreshText(void);
void SBSpeakFreshClear(void);
// 1.8.152：TTS 合成探针（只统计帧数，不播放）
void SBTTSTest(void);
// 1.8.155：本地播报（AVAudioSession Playback + AVSpeechSynthesizer），不依赖 Siri 面板
void SBTTSSpeak(const char *text);
int  SBTTSSpeaking(void);
void SBTTSSpeakStop(void);

// 1.8.207：聆听保活（SBObserve 用它拦 timeout / reqEnd / 面板退场）
void SBListenKeepSet(int sec);
void SBListenKeepClear(void);
int  SBListenKeepActive(void);
// 1.8.157：音色试听（所有中文音色挨个念同一句）
void SBTTSSample(void);

// Phase A：独立进程 sbd 握手（返回 1 = 拿到 pong）
int SBDPing(char *out, int sz);
// Phase C：常驻 executor —— 连上 sbd 注册 hello，之后由 daemon 反向下发 exec 指令，
// 这里转给 SBUiExec 执行并回传结果；断线 3 秒自动重连。
void SBDServeStart(void);
void SBDServeStop(void);
// 0.5.0：通用短连接请求（任务增删改、系统事件上报都走这里）；返回 1 = 有回包
int  SBDReq(const char *json, char *out, int sz, int timeoutMs);
// 0.5.0：系统事件监听 —— 解锁/上锁、连上/断开 Wi-Fi，变化时经 sbd 触发对应任务
void SBDEventsStart(void);
void SBDEventsStop(void);
// 1.6.25：冷却窗 —— AI 答案已提交，但系统自己的回答可能晚几百毫秒才下发，
// 这段时间仍要吞，否则原生那句会叠在 AI 答案上；冷却期吞完立刻回执（不按住）。
void SBCoolStart(double secs);
BOOL SBCooling(void);
void SBCoolClear(void);
void SBNetCancel(void);
int SBNetKeepSiri(void);          // 1.8.64：keep_siri 开关（sb.conf）
int SBNetSpeakFresh(void);        // 1.8.153：speak_fresh 开关（sb.conf，0=关掉另起一轮播报）
int SBTaskStateNow(void);         // 1.8.64：当前任务状态（0=空闲）
// 1.6.26：跨进程探针 —— 向 App 侧端口发一次 ping，结果走日志
void SBAppPingAsync(const char *why);
void SBAppIPCBoot(void);
void SBFsCmdBoot(void);
int  SBDoAct(const char *instruction, char *out, size_t outLen);
void SBAppHelloWatch(void);
// 1.6.31：按文字找控件（App 侧遍历视图树，只回报不点击）
void SBAppFindAsync(const char *kw);
void SBAppTapAsync(const char *kw);
// 1.6.69：一条完整动作命令（支持 seq: 多步）在 App 侧执行，结果只进日志
void SBAppActAsync(const char *cmd);
// 1.6.69：同步版本，返回 0 表示 App 真的应答了（用来判断微信是否已从挂起恢复）
int  SBAppActSync(const char *cmd, char *reply, size_t replyLen);
void SBTapProbe(void);
void SBTapWatchBB(void);
void SBAXCmdBoot(void);
void SBHidProbe(void);
void SBHidTap(double x, double y);
const char *SBHidFront(void);
void SBHidFrontProbe(void);
void SBHidBksTap(double x, double y);
int  SBTapAt(double x, double y);
void SBTapOnce(double x, double y);
int SBShimSwallowCount(void);

void SBShortcutLoad(void);
void *SBShortcutLoadThreadMain(void *p);
id SBShortcutNamesCSV(void);
BOOL SBShortcutRunNamed(const char *name, id conn);
BOOL SBShortcutExists(const char *name);
BOOL SBShortcutTry(id text, id conn);
// 1.8.59：只判定不执行，给统一路由用
const char *SBShortcutMatchName(const char *s);

// ===== 1.7.0 系统级触摸（SpringBoard 内 IOHID 注入，对齐 ZXTouch 参数） =====
// senderID 由真实触摸事件学出，首次开机后需用户碰一下屏幕；未就绪时发包会直接跳过。
void SBTouchBoot(void);
int  SBTouchReady(void);                       // 1=client 与 senderID 都就绪
const char *SBTouchStatus(void);               // "sender=0x.. client=.. learn=.. scr=.."
int  SBTouchTap(double x, double y);           // 参数为点，也可直接传 0..1
int  SBTouchSwipe(double x1, double y1, double x2, double y2, int ms);
int  SBTouchLongPress(double x, double y, int ms);

// ===== 1.7.3 观察层（SBScreen：截图）=====
// 纯 QuartzCore（CARenderServerCaptureDisplay）+ ImageIO，不碰 UIKit/UIScreen，
// 降采样后 1 像素 = 1 点（与 SBTouch 点击坐标同一套）。命令走 screen.cmd：
//   shot / shot W H / shot raw / shotb64 / size W H / state
void SBScreenBoot(void);
const char *SBScreenStatus(void);              // "cap=.. tried=.. pt=430x932 shots=.. fail=.."
int  SBScreenShotNow(int tw, int th, int wantB64);   // 直接出图（0=成功写盘）

// ===== 1.7.5 观察层（SBAxis：AX 语义查询）=====
// 私有三件套：_AXSApplicationAccessibilitySetEnabled / _AXUIElementCreateAppElementWithPid /
// __AXSetRequestingClient + _AXOverrideRequestingClientType；命中走 AXUIElementCopyElementAtPosition。
// 命令走 ax.cmd：state / front / at X Y / tapat X Y，结果落 ax_out.json。
void SBAxisBoot(void);
const char *SBAxisStatus(void);                 // "active=.. client=.. q=.. hit=.. fail=.."
// 1.8.35：进程内同步执行一条 ax 命令（whereami/home2/openapp/findq/tapq/act/flow…）
int SBAxisExec(const char *cmd);
// 1.8.49：名字 → bundle（白名单 + 已装应用反查），舞台/打开共用
int SBAxisBundleForName(const char *name, char *out, int cap);

// ===== 1.8.35 Siri 接入执行层（SBExec.m）=====
// 模型下发 {"action":"ui","verb":"…","text":"…","app":"…","x":..,"y":..,"steps":[..]}，
// 在 SpringBoard 进程内直接执行观察/触摸，结果压成一行简报回灌给模型。
int SBUiExec(const char *json, char *out, int outSz);
// 1.8.37：步骤记忆（同一请求下次直接重放）与「看屏」所需的辅助接口
id  SBRoutineNamesCSV(void);      // 已保存步骤名清单，形如「看无线、发朋友圈」
void SBUiTraceReset(void);        // 新一轮用户话开始时把本轮动作轨迹降级为上一轮
int  SBUiContextText(char *buf, int sz);  // 前台App + 本轮已做 + 上一轮，供回灌使用
void SBNoteActApp(const char *name);       // 1.8.101：记下动作最后落脚的 App，供下一句 prompt
const char *SBActAppName(void);            // 1.8.102：读回来（search 没给 app 时用它）
int  SBSiriVisible(void);         // 1=Siri 面板还在屏幕上（会挡住屏幕，动作前要等它收）
int  SBSiriPVCReady(void);        // 1.8.72：是否已抓到 SiriPresentationViewController
int  SBSiriReopenPanel(void);     // 1.8.74：动作后重新请求 Siri 面板呈现
int  SBSiriPresentVisibleState(void); // 1.8.72：面板可见状态（只读）
long SBSiriPVCStateNow(void);     // 1.8.75：最近一次 pvc setPresentationState: 值（-1=未调过）
int  SBResultPending(void);       // 1.8.76：结果仓里未展示的条数

// ===== 1.8.105 统一中文匹配层（SBMatch.m）=====
// ASR 同音/近音容错、序数与口语外壳剥离；所有「文案 → 匹配」都走这里，别各写一套 strstr。
int  SBFuzzyContains(const char *text, const char *kw);      // 含目标（同音算命中），1=命中
int  SBFuzzyScore(const char *a, const char *b);             // 相似度 0..100
int  SBStripOrdinal(const char *s, char *out, int sz);       // 剥「第一个/第2条」→ 返回序号(-1=无)，out=实体词
void SBStripFill(const char *s, char *out, int sz);          // 去「请/帮我/一下/吧」等口语壳

// ===== 1.8.107 音素级意图对齐（SBMatch.m）=====
// 同音字自动归并：问「有没有动作音 / 方向音」，而不是枚举具体写法。
int SBFindPyPos(const char *text, const char *pyName);       // 该读音的汉字序号，无则 -1
int SBHasPy(const char *text, const char *pyName);           // 1=含该读音的字
int SBHanCount(const char *text);                            // 汉字个数
int SBPySeq(const char *text, char *out, int sz);            // 转成拼音串（日志用）
int SBPyPrefixLen(const char *text, const char *pySeq);      // 句首音素匹配长度（0=不匹配）
int SBPyPrefixStrip(const char *text, const char *pySeq, char *out, int sz); // 剥句首音素前缀

// ===== 1.8.107 识别入口：多候选 + 最近一次识别对象（SBRecog.m）=====
// 系统 ASR 一般给多个候选，以前只取 best 一条；现在 best 不中时可回退到其它候选。
void SBSetLastRecognized(id recognized);
int  SBLastCandidateTexts(char out[][192], int max);         // 返回条数（含 best）
void SBInstallTextRequestHooks(void);                        // 打字输入（Type to Siri）入口
int  SBLocalGestureTry(const char *s);                       // 文本 → 本地手势（命中即执行，返回 1）
int SBForceAIWanted(const char *s);                         // 是否命中「用AI执行」前缀

// ===== Phase 2：Agent 架构 =====
// 分层：SiriBridge（会话）→ SBAgent（循环）→ SBAdapter（模型）→ SBRuntime（执行）→ SBRegistry（工具表）
//                SBTask（任务状态机，和 Siri 会话状态严格分开）

// 任务状态（文档第六章）
#define SB_AG_IDLE                 0
#define SB_AG_RECEIVED             1
#define SB_AG_THINKING             2
#define SB_AG_PLANNING             3
#define SB_AG_WAITING_TOOL         4
#define SB_AG_EXECUTING            5
#define SB_AG_ANALYZING            6
#define SB_AG_WAITING_CONFIRMATION 7
#define SB_AG_COMPLETED            8
#define SB_AG_FAILED               9
#define SB_AG_CANCELLED            10

int  SBAgTaskNew(const char *userText);
void SBAgTaskSet(int id, int st, const char *note);
int  SBAgTaskGet(int id);
int  SBAgBusy(void);
const char *SBAgStateName(int st);

// 1.8.144：token 额度闸。按模型分别记账，模型名一变计数自动归零，
// 因此换模型换额度这件事不用改代码。口径用服务端返回的 usage.total_tokens。
#define SB_QUOTA_LIMIT 500000LL
#define SB_QUOTA_PATH  SB_HOME_DIR "/quota.txt"
long long SBQuotaUsed(void);                  // 当前模型已用 token
long long SBQuotaAdd(const char *respJson);   // 从响应里取 total_tokens 累加，返回累加后总值
int  SBQuotaBlocked(void);                    // 1 = 已到上限，禁止再发请求

// 1.8.145：屏幕控制权令牌。任何时候只允许一个主体操作屏幕。
// 之前的实际状况：SBAgBusy() 定义了但零调用，SBAgentStart 无条件起线程，
// 两个 Agent 能同时跑；触摸队列不记录事件归属，A 的 tap 和 B 的 tap 混在同一队列里
// 按到达顺序执行——日志上每个工具都 dispatched，界面却变了两次。
#define SB_OWNER_NONE   0
#define SB_OWNER_AGENT  1
#define SB_OWNER_NATIVE 2
#define SB_OWNER_USER   3
const char *SBGateOwnerName(int o);
// 1.8.146：加 holderId。1.8.145 只按 owner 类型判重入，导致两个 Agent 任务
// （都是 SB_OWNER_AGENT）互相视为可重入，同时发请求把响应缓冲区冲掉，
// 表现为第二个任务 AD parse fail -> empty turn。现在必须同 owner 且同 holder 才算重入。
int  SBGateAcquire(int owner, int holderId, int timeoutMs);  // 1 = 拿到；超时返回 0
void SBGateRelease(int owner, int holderId);                 // 只有持有者能释放
int  SBGateOwner(void);                                      // 当前持有者类型
int  SBGateHolder(void);                                     // 当前持有的任务 id

int  SBRegAdd(const char *name, const char *desc, const char *schemaJson);
int  SBRegCount(void);
int  SBRegExists(const char *name);
const char *SBRegDesc(const char *name);
int  SBRegToolsJSON(char *out, int sz);
void SBRegBoot(void);

int  SBRunTool(const char *name, const char *argsJson, int taskId, char *out, int sz);

int  SBAdPostRaw(const char *bodyJson, double timeoutSec, char *out, int outSz);
int  SBAdParse(const char *respJson, char *out, int outSz);
const char *SBAdModel(void);
long long SBAdMaxTok(void);
int  SBAdReady(void);

int  SBAgentStart(const char *userText, id conn);
int  SBAgentEnabled(void);
void SBAgentCmdBoot(void);      // 文件触发的 Agent 自测通道（agent.cmd）

// ===== Phase 5：视觉定位（本地 Vision OCR）=====
// 返回 1 = 有结果（json 里是 items，可能为空数组），0 = 失败（json 里带 error 码）。
// 全程不碰 AX、不跨进程、不走主线程；Vision 运行时 dlopen，加载失败只降级本工具。
int  SBAVisionOCR(const char *jpgPath, int ptW, int ptH, int maxItems, char *json, int jsonSz);
int  SBAVisionState(void);

// 12-11：最近一次 OCR 的结构化副本（pt 坐标 + 文字 + 置信度）。
// 统一屏幕模型要用它跟 AX 逐条比，不必回头解析 JSON。
typedef struct { double x, y, w, h; float conf; char text[128]; } AVItem;
int  SBAVisionLastItems(AVItem *out, int cap);

// 12-11：弹窗/浮层显式识别（纯读，不改 OCR 与 AX 的既有逻辑）。
// 返回 1=判定为有面板遮挡；out 参数是 pt 坐标与灰阶亮度。
// 12-11：这一帧的像素指纹（48x104 FNV-1a），用于判断页面有没有变。
unsigned long long SBAVisionSig(const char *jpgPath);

int  SBAVisionPanel(const char *jpgPath, int *ox, int *oy, int *ow, int *oh,
                    int *inLum, int *outLum);

// ===== 1.9.0：页面签名与条件等待（SBPage.m）=====
// 目的是把"usleep 固定时长"换成"等画面真的到了"。
// 指纹 = 4x4 分区，每格 RGB 各 1 位 + 亮度方差档 1 位 = 64 个十六进制字符（1.8.193 起）。
// 截图只能在 sc 线程做，所以采样一律走 screen.cmd("sig") → sig.txt 的文件通道。
// SBPageSig 输出 "<前台bundleId>#<64hex>"；SBPageDiff 只比 # 之后的部分。
int  SBPageSig(char *out, int sz);              // 1=有结果，0=采样失败
int  SBPageSigRaw(char *out, int sz);           // 只有 hex 指纹，不含前台 App
int  SBPageDiff(const char *a, const char *b);  // 0..100，0=一样
const char *SBPageFront(void);                  // 前台 bundleId，拿不到返回 (unknown)
int  SBWaitFront(const char *bid, int timeoutMs);        // 1=前台已变成目标 App
int  SBWaitStable(int tol, int timeoutMs, char *lastSig, int sigSz); // 1=画面稳定
int  SBActChanged(const char *before, const char *after, int tol);   // 1=这一步确实改变了画面

// ===== 1.8.196：Siri 自动唤醒 =====
// 任务跑在后台时 Siri 是挂起的，AI 需要追问却叫不动人。
// 走 SiriActivationService（SpringBoard 内私有单例）的 VoiceTrigger 入口，等同于"嘿 Siri"被触发：
// Siri 起来并直接进入聆听，用户开口就能答。
// 返回 1=已发起激活，0=类或单例拿不到（未发起）。
int  SBSiriActivate(void);
const char *SBSiriState(void);                  // 最近一次激活结果，给人看的短字符串
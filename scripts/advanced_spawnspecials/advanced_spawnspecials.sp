#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <left4dhooks>
#include <datapack>
#include <profiler>

#undef REQUIRE_EXTENSIONS
#include <builtinvotes>
#define REQUIRE_EXTENSIONS

#undef REQUIRE_PLUGIN
#include <l4d2_nativevote>
#define REQUIRE_PLUGIN

// Optional native from readyup plugin
native bool IsInReady();

// ====================================================================================================
// >> PLUGIN INFO & DEFINES
// ====================================================================================================


#define VERSION "5.5.1-test12-burst-fix1r4-diag"
#define T12_DIAG_DEFAULT_ENABLED "0"
#define DEBUG 1

#define NAV_PER_FRAME 32
#define NAV_FRAME_BUDGET 0.0015
#define MAX_CANDIDATES 32
#define MAX_VALIDATIONS_PER_FRAME 4
#define MAX_SLICES_PER_FRAME 2
#define NAV_CALL_LIMIT 20000
#define ENGINE_CALL_LIMIT 60
#define WAVE_NAV_CALL_LIMIT 100000
#define WAVE_ENGINE_CALL_LIMIT 240
#define WAVE_MAX_ATTEMPTS 1200
#define NEAREST_NAV_DIST 300.0
#define BORROW_NAV_DIST 96.0

// 32x32x72 player hull + 2u safety margin to prevent SI-on-SI overlap
#define HULL_CLEAR_XY 34.0
#define HULL_CLEAR_Z  74.0

// Independent rolling prefetch budgets (renewed periodically without clearing valid candidates)
#define PREFETCH_BUDGET_WINDOW 2.0
#define PREFETCH_WINDOW_SLICES 80
#define PREFETCH_WINDOW_NAV    2000
#define PREFETCH_WINDOW_ENGINE 20

// 特感id定义
#define SMOKER  1
#define BOOMER  2
#define HUNTER  3
#define SPITTER 4
#define JOCKEY  5
#define CHARGER 6
#define SI_CLASS_SIZE 7

// Slot states:
// 0 = unprepared, 1 = prepared, 2 = spawned (pending +0.2s verify),
// 3 = verified alive, 4 = killed after spawn, 5 = terminal create failure
#define SLOT_UNPREPARED         0
#define SLOT_PREPARED           1
#define SLOT_PENDING            2
#define SLOT_VERIFIED           3
#define SLOT_KILLED_AFTER_SPAWN 4
#define SLOT_CREATE_FAILED      5

// 导航网格属性
#define	TERROR_NAV_NO_NAME1				(1 << 0)
#define	TERROR_NAV_EMPTY				(1 << 1)
#define	TERROR_NAV_STOP_SCAN			(1 << 2)
#define	TERROR_NAV_NO_NAME2				(1 << 3)
#define	TERROR_NAV_NO_NAME3				(1 << 4)
#define	TERROR_NAV_BATTLESTATION		(1 << 5)
#define	TERROR_NAV_FINALE				(1 << 6)
#define	TERROR_NAV_PLAYER_START			(1 << 7)
#define	TERROR_NAV_BATTLEFIELD			(1 << 8)
#define	TERROR_NAV_IGNORE_VISIBILITY	(1 << 9)
#define	TERROR_NAV_NOT_CLEARABLE		(1 << 10)
#define	TERROR_NAV_CHECKPOINT			(1 << 11)    // 安全区
#define	TERROR_NAV_OBSCURED				(1 << 12)
#define	TERROR_NAV_NO_MOBS				(1 << 13)
#define	TERROR_NAV_THREAT				(1 << 14)
#define	TERROR_NAV_RESCUE_VEHICLE		(1 << 15)    // 救援载具
#define	TERROR_NAV_RESCUE_CLOSET		(1 << 16)    // 救援机关
#define	TERROR_NAV_ESCAPE_ROUTE			(1 << 17)
#define	TERROR_NAV_DOOR					(1 << 18)
#define	TERROR_NAV_NOTHREAT				(1 << 19)
#define	TERROR_NAV_LYINGDOWN			(1 << 20)
#define	TERROR_NAV_COMPASS_NORTH		(1 << 24)
#define	TERROR_NAV_COMPASS_NORTHEAST	(1 << 25)
#define	TERROR_NAV_COMPASS_EAST			(1 << 26)
#define	TERROR_NAV_COMPASS_EASTSOUTH	(1 << 27)
#define	TERROR_NAV_COMPASS_SOUTH		(1 << 28)
#define	TERROR_NAV_COMPASS_SOUTHWEST	(1 << 29)
#define	TERROR_NAV_COMPASS_WEST			(1 << 30)
#define	TERROR_NAV_COMPASS_WESTNORTH	(1 << 31)

public Plugin myinfo = 
{
    name = "L4D2 SI Spawn Control test12 [Fix1+Diag]",
    author = "HoongDou",
    description = "用于导演系统和nav的刷特，保证优先高处刷特和不在视野范围内",
    version = VERSION
};

// ====================================================================================================
// >> GAMEDATA GLOBALS & METHODMAPS
// ====================================================================================================

TheNavAreas g_pTheNavAreas;                     // 指向游戏内 TheNavAreas 对象的指针
Handle g_hSDKFindRandomSpot;                    // 用于调用 TerrorNavArea::FindRandomSpot 的 SDKCall 句柄
int g_iSpawnAttributesOffset;                   // SpawnAttributes 内存偏移量
int g_iFlowDistanceOffset;                      // FlowDistance 内存偏移量
int g_iNavCountOffset;                          // NavCount 内存偏移量

methodmap TheNavAreas
{
    public int Count() {
        return LoadFromAddress(view_as<Address>(this) + view_as<Address>(g_iNavCountOffset), NumberType_Int32);
    }

    public Address Dereference() {
        return LoadFromAddress(view_as<Address>(this), NumberType_Int32);
    }

    public NavArea GetArea(int index) {
        Address areaArray = this.Dereference();
        Address areaAddress = LoadFromAddress(areaArray + view_as<Address>(index * 4), NumberType_Int32);
        return view_as<NavArea>(areaAddress);
    }
};

methodmap NavArea
{
    public bool IsNull() {
        return view_as<Address>(this) == Address_Null;
    }

    public void GetSpawnPos(float fPos[3]) {
        SDKCall(g_hSDKFindRandomSpot, this, fPos);
    }

    property int SpawnAttributes {
        public get() {
            return LoadFromAddress(view_as<Address>(this) + view_as<Address>(g_iSpawnAttributesOffset), NumberType_Int32);
        }
    }

    public float GetFlow() {
        return view_as<float>(LoadFromAddress(view_as<Address>(this) + view_as<Address>(g_iFlowDistanceOffset), NumberType_Int32));
    }
}

// ====================================================================================================
// >> DATA STRUCTURES
// ====================================================================================================

enum struct SpawnCandidate
{
    float pos[3];               // 生成点坐标
    float flow;                 // 生成点所在的流程距离
    NavArea area;               // 所属导航区域地址
    int source;
    int group;
    int zombieClass;
    float cachedAt;
    int associatedSurvivor;     // 与之关联的幸存者
}


// ====================================================================================================
// >> GLOBAL VARIABLES
// ====================================================================================================


ConVar g_cvExpandCeiling, g_cvExpandStep, g_cvExpandWait, g_cvRecoveryFar, g_cvRecoverySeconds, g_cvStuckSeconds, g_cvAllowOverlapFallback;
float g_fEffectiveRange, g_fEffectiveFlow, g_fWaveBaseRange, g_fWaveBaseFlow, g_fNoSafeSince;
int g_iExpansionSteps;
char g_sSearchPhase[48];
int g_iOwnedUserId[MAXPLAYERS+1], g_iOwnedRef[MAXPLAYERS+1];
float g_fProgressPos[MAXPLAYERS+1][3], g_fProgressFlow[MAXPLAYERS+1], g_fAnchorPos[MAXPLAYERS+1][3];
float g_fStationarySince[MAXPLAYERS+1], g_fInvisibleSince[MAXPLAYERS+1], g_fFarSince[MAXPLAYERS+1], g_fFarClosestDist[MAXPLAYERS+1], g_fAbilityUntil[MAXPLAYERS+1];
bool g_bProgressFlow[MAXPLAYERS+1];
ConVar g_cvBurstPrepare, g_cvBurstRelease, g_cvBurstTotal, g_cvBurstFrame, g_cvBurstBudget;

// Wave slot planning & telemetry
SpawnCandidate g_Plan[MAXPLAYERS+1];
int g_iPlanClass[MAXPLAYERS+1], g_iSlotState[MAXPLAYERS+1];
bool g_bSlotHasPoint[MAXPLAYERS+1], g_bSlotCreateFailed[MAXPLAYERS+1];
bool g_bSlotBorrowed[MAXPLAYERS+1], g_bSlotOverlap[MAXPLAYERS+1];
int g_iPendingUserId[MAXPLAYERS+1], g_iPendingRef[MAXPLAYERS+1], g_iPendingClass[MAXPLAYERS+1], g_iPendingGeneration[MAXPLAYERS+1];
bool g_bPendingKilled[MAXPLAYERS+1], g_bCancellingPending;
float g_fValidateAt[MAXPLAYERS+1];
int g_iReadyAtSwitch, g_iReplenished, g_iBorrowedPoints;
int g_iVerified, g_iKilledAfterSpawn, g_iCreateFailCalls;
int g_iSearchClass, g_iPrepareCursor, g_iReleaseCursor, g_iBorrowOffsetSeed;
float g_fReleaseDeadline, g_fTotalDeadline, g_fReleaseStarted, g_fPrepareSeconds, g_fLastNative, g_fBurstPeak;
char g_sFailReason[64];
int g_iStageNavVisited, g_iStageEngineCalls;

// Independent Prefetch state & renewable budgets (never shares one-shot wave quotas)
ArrayList g_hPrefetch;
bool g_bPrefetchActive;
int g_iPrefetchClass, g_iPrefetchSliceFlip;
int g_iPrefetchNavCursor, g_iPrefetchNavCount, g_iPrefetchEngineSurvivor;
int g_iPrefetchWindowSlices, g_iPrefetchWindowNav, g_iPrefetchWindowEngine;
float g_fPrefetchBudgetResetAt, g_fPrefetchRange, g_fPrefetchFlow, g_fPrefetchNoSafeSince;

// ConVar Handles
ConVar g_cvSpecialLimit[SI_CLASS_SIZE];         // 各特感数量限制
ConVar g_cvMaxSILimit;                          // 最大特感总数
ConVar g_cvSpawnTime;                           // 每波生成的时间间隔
ConVar g_cvFirstSpawnTime;                      // 离开安全区后的首次生成延迟
ConVar g_cvKillSITime;                          // 清理不活动特感的超时时间
ConVar g_cvBlockSpawn;                          // 是否拦截非本插件的生成
ConVar g_cvHighGroundPriority;                  // 是否优先在高处生成
ConVar g_cvMinSpawnDist;                        // 最小生成距离
ConVar g_cvMaxSpawnDist;                        // 最大生成距离
ConVar g_cvMaxFlowDiff;                         // 最大流程差
ConVar g_cvNumGroups;                           // 生成点分组数量
ConVar g_h_zMaxPlayerZombies;                   // 游戏原生 cvar "z_max_player_zombies" 的句柄
ConVar g_h_ReadyEnabled;                        // readyup 插件开关句柄 (可选)


// Cached ConVar Values
int g_iSpecialLimit[SI_CLASS_SIZE];             // 各特感数量限制 (缓存值)
int g_iMaxSILimit;                              // 最大特感总数 (缓存值)
float g_fSpawnTime;                             // 每波生成的时间间隔 (缓存值)
float g_fFirstSpawnTime;                        // 首次生成延迟 (缓存值)
float g_fKillSITime;                            // 清理超时时间 (缓存值)
bool g_bHighGroundPriority;                     // 是否优先高处 (缓存值)
bool g_bAllowOverlapFallback;                   // 是否允许最终同坐标重叠兜底 (缓存值)
float g_fMinSpawnDist, g_fMaxSpawnDist;         // 最小/最大生成距离 (缓存值)
float g_fMaxFlowDiff;                           // 最大流程差 (缓存值)
int g_iNumGroups;                               // 分组数量 (缓存值)

// Plugin State & Timers
bool g_bReadyUpExists;                          // readyup插件是否存在
bool g_bIsRoundLive;                            // 标记 readyup 是否已宣布比赛开始
bool g_bSpawnLogicStarted;                      // 标记刷特逻辑是否已启动
bool g_bFinalMap;                               // 当前是否为终局地图
bool g_bCanSpawn;                               // 插件内部生成许可标志，用于区分原生生成
bool g_bBlockSpawn;                             // 是否拦截原生生成的缓存值
bool g_bMark[MAXPLAYERS+1];                     // 标记由本插件生成的特感
float g_fSpecialActionTime[MAXPLAYERS+1];       // 记录特感上次活动时间
ArrayList g_hSpawnCandidateList;                // 存储当前波次有效的生成候选点列表
Handle g_hMasterSpawnTimer;                     // 主生成循环计时器

// Single wave owner: 0=idle/prefetch, 1=prepare, 2=priority release + 3s catchup, 3=verify only.
int g_iWaveState, g_iWaveGeneration, g_iWaveRemaining, g_iWaveTarget;
int g_iNavCursor, g_iNavCount, g_iNavVisited;
int g_iEngineSurvivor, g_iEngineCalls, g_iEngineMisses, g_iNativeCalls;
int g_iRejectFlags, g_iRejectNav, g_iRejectNear, g_iRejectRange, g_iRejectFlow, g_iRejectVisible, g_iRejectHull;
int g_iAcceptedNav, g_iAcceptedEngine, g_iSpawnNav, g_iSpawnEngine, g_iSpreadRelaxed;
float g_fFirstNative, g_fScanPeak, g_fEnginePeak, g_fNativePeak, g_fSpawnGroupPeak;
int g_iSurvivors, g_iSurvivorClient[MAXPLAYERS+1];
float g_fSurvivorPos[MAXPLAYERS+1][3], g_fSurvivorEye[MAXPLAYERS+1][3], g_fSurvivorFlow[MAXPLAYERS+1];
bool g_bSurvivorIncap[MAXPLAYERS+1], g_bUseFlow;
float g_fSurvivorCenter[3];
int g_iActiveSI;
float g_fActiveSIMin[MAXPLAYERS+1][3], g_fActiveSIMax[MAXPLAYERS+1][3];
float g_fPeakFrame, g_fWaveStarted, g_fFrameStarted;
int g_iWaveFailures;
int g_iWaveAttempts, g_iScanPasses;
float g_fWaveDeadline, g_fNextCleanup;
Handle g_hFirstSpawnTimer, g_hMapSyncTimer;

// In-memory runtime overrides (set via !si / !<class>; preserved across map changes, cleared on !si reset, plugin reload, or server restart)
#define MAX_QUICK_SI_LIMIT   28
#define MIN_QUICK_SPAWN_TIME 1.0
#define MAX_QUICK_SPAWN_TIME 180.0
#define SI_VOTE_DURATION     20
#define MAX_CMD_ARG_CHARS    16

#define VOTE_KIND_SI    1
#define VOTE_KIND_CLASS 2
#define VOTE_KIND_RESET 3

#define VOTE_BACKEND_NONE    0
#define VOTE_BACKEND_NATIVE  1
#define VOTE_BACKEND_BUILTIN 2
#define VOTE_BACKEND_SMMENU  3

bool g_bOverrideMaxSI;
int g_iOverrideMaxSI;
bool g_bOverrideSpawnTime;
float g_fOverrideSpawnTime;
bool g_bOverrideClassLimit[SI_CLASS_SIZE];
int g_iOverrideClassLimit[SI_CLASS_SIZE];
int g_iConfigRevision;

enum struct PendingSIVote
{
    bool active;
    bool superseded;
    int generation;
    int baseRevision;
    int backend;
    int kind;
    int targetMaxSI;
    bool changeSpawnTime;
    float targetSpawnTime;
    int targetClass;
    int targetClassLimit;
    char summary[128];
    Handle builtinVote;
    Menu smVote;
}

PendingSIVote g_PendingVote;
int g_iVoteGeneration;
Handle g_hVoteWatchdogTimer;

// Formal Fix 1: Independent Team 3 Dead-SI-Bot Capacity Reconciliation (Duty 1) & Retry/Backoff Control (Duty 2)
// Explicit TrySpawnValidatedSlot outcome codes (avoids using g_sFailReason strings for control flow)
#define SPAWN_TRY_OK           0   // Spawn succeeded (SLOT_PENDING)
#define SPAWN_TRY_SLOT_FAIL    1   // Single-slot failure (Pass 1 continues to healthy slots when Fix1 active)
#define SPAWN_TRY_GLOBAL_PAUSE 2   // Global pause/block (cutoff, MaxClients full, or active bot-kick wait -> Pass 1 breaks)

// Combined defaults validated on c2m1: reclaim=1, backoff=0.15, maxfails=3; all remain independently configurable.
ConVar g_cvReclaimDeadSIBots, g_cvReclaimTimeout, g_cvRetryBackoffSec, g_cvSlotMaxFails;
bool g_bReclaimDeadSIBots;
float g_fReclaimTimeout;
float g_fRetryBackoffSec;
int g_iSlotMaxFails;

// Duty 1 state (per-wave / cleared on Reset & FinishWave)
bool g_bWaitingDeadBotKick;
bool g_bWaveReclaimTimedOut;
int g_iKickWaitCount;
int g_iKickWaitUids[MAXPLAYERS + 1];
float g_fKickWaitStarted;

// Duty 2 per-slot state (per-wave)
int g_iSlotCreateFails[MAXPLAYERS + 1];
float g_fSlotRetryAfter[MAXPLAYERS + 1];
bool g_bSlotRetainedOnFail[MAXPLAYERS + 1];

// Formal Fix 1 telemetry (session-scoped)
int g_iFix1ReclaimPreTriggers, g_iFix1ReclaimFallbackTriggers;
int g_iFix1ReclaimBotsKicked, g_iFix1ReclaimBotsObservedInQ, g_iFix1ReclaimNoEligible;
int g_iFix1ReclaimCleared, g_iFix1ReclaimTimeouts, g_iFix1ReclaimWaitSkips;
float g_fFix1ReclaimWaitMsSum, g_fFix1ReclaimWaitMsMax;
int g_iFix1RetryCooldownSkips, g_iFix1RetrySlotTerminals;
int g_iFix1RetainedPoints, g_iFix1RetainedExpired;

#include "test12_diag_metrics.inc"


// ====================================================================================================
// >> MAIN FUNCTIONS
// ====================================================================================================

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    MarkNativeAsOptional("L4D2Direct_GetFlowDistance");
    MarkNativeAsOptional("L4D2Direct_GetTerrorNavAreaFlow");
    MarkNativeAsOptional("IsInReady");
    MarkNativeAsOptional("CancelBuiltinVote");
    MarkNativeAsOptional("Profiler.Profiler");
    MarkNativeAsOptional("Profiler.Start");
    MarkNativeAsOptional("Profiler.Stop");
    MarkNativeAsOptional("Profiler.Time.get");
    return APLRes_Success;
}

public void OnPluginStart()
{
    CreateConVar("l4d2_si_spawn_control_fusion_version", VERSION, "Version of the Advanced SI Spawn Control plugin.", FCVAR_NOTIFY | FCVAR_DONTRECORD);

    // 创建并绑定 ConVars
    g_cvSpecialLimit[HUNTER]  = CreateConVar("l4d2_si_spawn_control_hunter_limit", "2", "Hunter limit.", _, true, 0.0);
    g_cvSpecialLimit[JOCKEY]  = CreateConVar("l4d2_si_spawn_control_jockey_limit", "2", "Jockey limit.", _, true, 0.0);
    g_cvSpecialLimit[SMOKER]  = CreateConVar("l4d2_si_spawn_control_smoker_limit", "1", "Smoker limit.", _, true, 0.0);
    g_cvSpecialLimit[BOOMER]  = CreateConVar("l4d2_si_spawn_control_boomer_limit", "1", "Boomer limit.", _, true, 0.0);
    g_cvSpecialLimit[SPITTER] = CreateConVar("l4d2_si_spawn_control_spitter_limit", "1", "Spitter limit.", _, true, 0.0);
    g_cvSpecialLimit[CHARGER] = CreateConVar("l4d2_si_spawn_control_charger_limit", "1", "Charger limit.", _, true, 0.0);
    g_cvMaxSILimit            = CreateConVar("l4d2_si_spawn_control_max_specials", "6", "Max SI limit.", _, true, 0.0);
    g_cvSpawnTime             = CreateConVar("l4d2_si_spawn_control_spawn_time", "16.0", "Time between spawn waves.", _, true, 1.0);
    g_cvFirstSpawnTime        = CreateConVar("l4d2_si_spawn_control_first_spawn_time", "0.1", "Delay for the first spawn after leaving the safe area.", _, true, 0.1);
    g_cvKillSITime            = CreateConVar("l4d2_si_spawn_control_kill_si_time", "35.0", "No-progress (<64u pos/flow) threshold in seconds; also requires >=min(recovery_seconds, 5s) recent continuous invisibility; 0 disables all reclaim.", _, true, 0.0);
    g_cvBlockSpawn            = CreateConVar("l4d2_si_spawn_control_block_other_si_spawn", "1", "Block SI spawns not from this plugin.", _, true, 0.0, true, 1.0);
    g_cvHighGroundPriority    = CreateConVar("l4d2_si_spawn_control_high_ground", "1", "1=Enable high-ground priority for spawns, 0=Disable.", _, true, 0.0, true, 1.0);
    g_cvMinSpawnDist          = CreateConVar("l4d2_si_spawn_control_min_dist", "120.0", "Minimum distance from a survivor to spawn.", _, true, 100.0);
    g_cvMaxSpawnDist          = CreateConVar("l4d2_si_spawn_control_max_dist", "650.0", "Initial maximum distance from a survivor to spawn.", _, true, 500.0, true, 10000.0);
    g_cvMaxFlowDiff           = CreateConVar("l4d2_si_spawn_control_max_flow_diff", "800.0", "Maximum flow distance difference from a survivor to spawn.", _, true, 200.0);
    g_cvNumGroups             = CreateConVar("l4d2_si_spawn_control_num_groups", "20", "Number of spawn groups/zones to create around survivors.", _, true, 1.0, true, 100.0);

    // Wave behavior within the 3.0s initiation cutoff:
    // Priority burst release of prepared candidates first, then frame-budgeted catch-up / non-overlapping blind-spot offsets within 3.0s (not strict simultaneous tick spawn; inspect release_span_ms).
    g_cvExpandCeiling        = CreateConVar("l4d2_si_spawn_control_test12_expand_ceiling", "1650", "Derived NAV range ceiling; <= max_dist disables expansion.", _, true, 0.0, true, 10000.0);
    g_cvExpandStep           = CreateConVar("l4d2_si_spawn_control_test12_expand_step", "250", "Range increment per no-safe interval.", _, true, 1.0, true, 10000.0);
    g_cvExpandWait           = CreateConVar("l4d2_si_spawn_control_test12_expand_wait", "0.35", "Continuous seconds without full batch before expanding range.", _, true, 0.1);
    g_cvRecoveryFar          = CreateConVar("l4d2_si_spawn_control_test12_recovery_far", "1200", "Far-straggler suicide reclaim requires farther than this from EVERY alive survivor.", _, true, 500.0);
    g_cvRecoverySeconds      = CreateConVar("l4d2_si_spawn_control_test12_recovery_seconds", "8", "Continuous far and invisible seconds (without closing in) required for far-straggler reclaim.", _, true, 1.0);
    g_cvStuckSeconds         = CreateConVar("l4d2_si_spawn_control_test12_stuck_seconds", "12", "Motionless (<32u) threshold in seconds; also requires >=min(stuck_seconds, 5s) recent continuous invisibility before killing a non-controlling SI for next wave; 0 disables.", _, true, 0.0);
    g_cvAllowOverlapFallback = CreateConVar("l4d2_si_spawn_control_test12_allow_overlap", "0", "0=Require non-overlapping offset & SI hull clearance when borrowing blind-spot; 1=Allow exact overlap as explicit gameplay tradeoff.", _, true, 0.0, true, 1.0);

    g_cvBurstPrepare = CreateConVar("l4d2_si_spawn_control_burst_prepare", "1.4", "Batch preparation seconds before releasing ready slots; shares total deadline.", _, true, 0.1, true, 2.75);
    g_cvBurstRelease = CreateConVar("l4d2_si_spawn_control_burst_release", "1.6", "Priority release and catch-up window after prepare; never extends total deadline.", _, true, 0.1, true, 3.0);
    // All expensive searches, FreshPoint validations, and L4D2_SpawnSpecial calls check the cutoff immediately prior to initiation; an already-started native call is synchronous/non-preemptible.
    g_cvBurstTotal   = CreateConVar("l4d2_si_spawn_control_burst_total", "3.0", "Wave initiation cutoff seconds from tick; never extended by prepare/replace/release (in-flight native cannot be preempted).", _, true, 0.1, true, 3.0);
    g_cvBurstFrame   = CreateConVar("l4d2_si_spawn_control_burst_per_frame", "2", "Maximum native calls per frame (soft budget may reduce this).", _, true, 1.0, true, 2.0);
    g_cvBurstBudget  = CreateConVar("l4d2_si_spawn_control_burst_budget_ms", "4", "Soft release work budget per frame; one native may overrun.", _, true, 1.0, true, 10.0);

    // Formal Fix 1 ConVars: enable the tested combined configuration by default; zero values retain rollback controls.
    g_cvReclaimDeadSIBots = CreateConVar("l4d2_si_spawn_control_reclaim_dead_si_bots", "1", "Duty 1: 1=reconcile Team 3 capacity before/after spawn by kicking whitelisted dead ordinary SI bots (1..6) and waiting disconnect; 0=off.", _, true, 0.0, true, 1.0);
    g_cvReclaimTimeout    = CreateConVar("l4d2_si_spawn_control_reclaim_timeout_sec", "0.5", "Duty 1: max seconds to wait for kicked dead ordinary SI bots to leave Team 3 before latching per-wave timeout guard.", _, true, 0.05, true, 2.0);
    g_cvRetryBackoffSec   = CreateConVar("l4d2_si_spawn_control_retry_backoff_sec", "0.15", "Duty 2: per-slot failure backoff base seconds (e.g. 0.15 -> 0.15s/0.30s); 0.0 disables cooldown.", _, true, 0.0, true, 2.0);
    g_cvSlotMaxFails      = CreateConVar("l4d2_si_spawn_control_slot_max_fails", "3", "Duty 2: max failed create calls per slot per wave before terminal SLOT_CREATE_FAILED (e.g. 3); 0 disables cap.", _, true, 0.0, true, 20.0);

    // 解锁并同步原生 ConVar
    g_h_zMaxPlayerZombies = FindConVar("z_max_player_zombies");
    if (g_h_zMaxPlayerZombies != null)
    {
        g_h_zMaxPlayerZombies.Flags &= ~FCVAR_CHEAT;
        g_h_zMaxPlayerZombies.SetBounds(ConVarBound_Upper, false);
        LogMessage("[AdvSpawn] Successfully unlocked 'z_max_player_zombies'.");
        g_cvMaxSILimit.AddChangeHook(OnMaxSIChange);
    }
    else
    {
        LogError("[AdvSpawn] FATAL ERROR: Could not find ConVar 'z_max_player_zombies'.");
    }

    // 注册 ConVar 变化钩子
    for (int i = 1; i < SI_CLASS_SIZE; i++) g_cvSpecialLimit[i].AddChangeHook(ConVarChanged);
    g_cvMaxSILimit.AddChangeHook(ConVarChanged);
    g_cvSpawnTime.AddChangeHook(ConVarChanged);
    g_cvFirstSpawnTime.AddChangeHook(ConVarChanged);
    g_cvKillSITime.AddChangeHook(ConVarChanged);
    g_cvBlockSpawn.AddChangeHook(ConVarChanged);
    g_cvHighGroundPriority.AddChangeHook(ConVarChanged);
    g_cvAllowOverlapFallback.AddChangeHook(ConVarChanged);
    g_cvMinSpawnDist.AddChangeHook(ConVarChanged);
    g_cvMaxSpawnDist.AddChangeHook(ConVarChanged);
    g_cvMaxFlowDiff.AddChangeHook(ConVarChanged);
    g_cvNumGroups.AddChangeHook(ConVarChanged);
    g_cvReclaimDeadSIBots.AddChangeHook(ConVarChanged);
    g_cvReclaimTimeout.AddChangeHook(ConVarChanged);
    g_cvRetryBackoffSec.AddChangeHook(ConVarChanged);
    g_cvSlotMaxFails.AddChangeHook(ConVarChanged);
    
    // 注册事件钩子
    HookEvent("round_start", Event_OnRoundStart, EventHookMode_PostNoCopy);
    HookEvent("round_end", Event_RoundEnd, EventHookMode_PostNoCopy);
    HookEvent("player_death", Event_PlayerDeath, EventHookMode_Pre);
    HookEvent("player_left_start_area", Event_PlayerLeftSafeArea, EventHookMode_PostNoCopy);
    HookEvent("player_left_safe_area", Event_PlayerLeftSafeArea, EventHookMode_PostNoCopy);
    
    HookEvent("player_spawn", Event_PlayerSpawn);
    HookEvent("ability_use", Event_AbilityUse);
    HookEvent("player_hurt", Event_PlayerHurt);

    // 注册快捷调节指令 (所有人可用: 管理员直接生效，非管理员发起投票；内存级跨图保持，!si reset/重载插件/重启服务器恢复原配置)
    RegConsoleCmd("sm_si",      Cmd_QuickSI,      "快速查看、修改或重置特感配置: !si [总数] [秒数] | !si reset");
    RegConsoleCmd("sm_smoker",  Cmd_QuickSmoker,  "快速查看或修改 Smoker 上限: !smoker [数量]");
    RegConsoleCmd("sm_boomer",  Cmd_QuickBoomer,  "快速查看或修改 Boomer 上限: !boomer [数量]");
    RegConsoleCmd("sm_hunter",  Cmd_QuickHunter,  "快速查看或修改 Hunter 上限: !hunter [数量]");
    RegConsoleCmd("sm_spitter", Cmd_QuickSpitter, "快速查看或修改 Spitter 上限: !spitter [数量]");
    RegConsoleCmd("sm_jockey",  Cmd_QuickJockey,  "快速查看或修改 Jockey 上限: !jockey [数量]");
    RegConsoleCmd("sm_charger", Cmd_QuickCharger, "快速查看或修改 Charger 上限: !charger [数量]");
    RegAdminCmd("sm_t12fix1_status", Cmd_Fix1Status, ADMFLAG_GENERIC, "Show formal Fix 1 (Team 3 capacity reclaim & retry backoff) status and counters.");
    RegAdminCmd("sm_t12fix1_dump",   Cmd_Fix1Dump,   ADMFLAG_GENERIC, "Dump full diag + Fix 1 summary report: sm_t12fix1_dump [tag]");
    RegAdminCmd("sm_t12fix1_reset",  Cmd_Fix1Reset,  ADMFLAG_GENERIC, "Reset formal Fix 1 telemetry counters.");

    // 初始化 Gamedata
    InitGamedata();

    RefreshReadyUpBinding();
    GetCvars();
    SyncMaxSpecialsCvar();
    Diag_Init();
    // Ensure temporary r5 deadbot_exp is never active in formal Fix 1 build
    if (g_cvDiagDeadBotExp != null) g_cvDiagDeadBotExp.SetInt(0);
    g_bDiagDeadBotExp = false;
    ResetFix1Telemetry();
}

public void OnAllPluginsLoaded()
{
    RefreshReadyUpBinding();
    if (g_bReadyUpExists)
    {
        PrintToServer("[AdvSpawn] Detected l4d2_ready_up plugin.");
    }
    else
    {
        PrintToServer("[AdvSpawn] l4d2_ready_up not detected. Using direct 'leave safe area' trigger.");
    }
}

public void OnLibraryAdded(const char[] name)
{
    if (StrEqual(name, "readyup"))
    {
        RefreshReadyUpBinding();
    }
}

public void OnLibraryRemoved(const char[] name)
{
    if (StrEqual(name, "readyup"))
    {
        g_bReadyUpExists = false;
        g_h_ReadyEnabled = null;
    }
    else if (StrEqual(name, "l4d2_nativevote"))
    {
        if (g_PendingVote.active && g_PendingVote.backend == VOTE_BACKEND_NATIVE)
        {
            AbortActiveVoteOnBackendUnload("l4d2_nativevote");
        }
    }
    else if (StrEqual(name, "builtinvotes"))
    {
        if (g_PendingVote.active && g_PendingVote.backend == VOTE_BACKEND_BUILTIN)
        {
            g_PendingVote.builtinVote = null;
            AbortActiveVoteOnBackendUnload("builtinvotes");
        }
    }
}

void RefreshReadyUpBinding()
{
    g_bReadyUpExists = LibraryExists("readyup");
    g_h_ReadyEnabled = g_bReadyUpExists ? FindConVar("l4d_ready_enabled") : null;
}

public void OnConfigsExecuted() 
{ 
    RefreshReadyUpBinding();
    ApplyRuntimeOverrides();
    RequestFrame(Frame_ApplyRuntimeOverrides);
}

public void OnMapStart() 
{ 
    Reset(); 
    Diag_ResetAllStats();
    ResetFix1Telemetry();
    g_bFinalMap = L4D_IsMissionFinalMap();
    g_hMapSyncTimer = CreateTimer(1.0, Timer_SetMaxSpecials, _, TIMER_FLAG_NO_MAPCHANGE);
}

public void OnMapEnd() 
{ 
    g_PendingVote.active = false;
    g_PendingVote.superseded = true;
    g_PendingVote.backend = VOTE_BACKEND_NONE;
    g_PendingVote.builtinVote = null;
    g_PendingVote.smVote = null;
    delete g_hVoteWatchdogTimer;
    g_iVoteGeneration++;
    Reset(); 
    if (g_bDiagEnabled)
    {
        Diag_EmitSessionReport("map_end");
        EmitFix1Summary("map_end");
    }
}

// ====================================================================================================
// >> GAMEDATA INITIALIZATION
// ====================================================================================================

void InitGamedata()
{
    Handle hGameConf = LoadGameConfigFile("l4d2_si_spawn_control"); 
    if (hGameConf == null)
    {
        SetFailState("Gamedata Error: Could not read 'l4d2_si_spawn_control.txt'. Please ensure it exists in addons/sourcemod/gamedata/ and the name is correct in the plugin.");
    }

    g_pTheNavAreas = view_as<TheNavAreas>(GameConfGetAddress(hGameConf, "TheNavAreas"));
    if (view_as<Address>(g_pTheNavAreas) == Address_Null) SetFailState("Gamedata Error: TheNavAreas address is null");

    g_iSpawnAttributesOffset = GameConfGetOffset(hGameConf, "TerrorNavArea::SpawnAttributes");
    if (g_iSpawnAttributesOffset == -1) SetFailState("Gamedata Error: Failed to find offset 'TerrorNavArea::SpawnAttributes'");

    g_iFlowDistanceOffset = GameConfGetOffset(hGameConf, "TerrorNavArea::FlowDistance");
    if (g_iFlowDistanceOffset == -1) SetFailState("Gamedata Error: Failed to find offset 'TerrorNavArea::FlowDistance'");

    g_iNavCountOffset = GameConfGetOffset(hGameConf, "TheNavAreas::Count");
    if (g_iNavCountOffset == -1) SetFailState("Gamedata Error: Failed to find offset 'TheNavAreas::Count'");

    StartPrepSDKCall(SDKCall_Raw);
    if (!PrepSDKCall_SetFromConf(hGameConf, SDKConf_Signature, "TerrorNavArea::FindRandomSpot"))
    {
        SetFailState("Gamedata Error: Failed to find signature 'TerrorNavArea::FindRandomSpot'");
    }
    PrepSDKCall_SetReturnInfo(SDKType_Vector, SDKPass_ByValue);
    g_hSDKFindRandomSpot = EndPrepSDKCall();
    if (g_hSDKFindRandomSpot == null)
    {
        SetFailState("Failed to create SDKCall for 'TerrorNavArea::FindRandomSpot'");
    }
    
    delete hGameConf;
}

// ====================================================================================================
// >> READYUP & START TRIGGER PATHS
// ====================================================================================================

bool IsReadyUpEnabled()
{
    if (!g_bReadyUpExists)
    {
        return false;
    }
    if (g_h_ReadyEnabled == null)
    {
        g_h_ReadyEnabled = FindConVar("l4d_ready_enabled");
    }
    return (g_h_ReadyEnabled == null || g_h_ReadyEnabled.IntValue != 0);
}

void HandleFormalLeaveEvent(const char[] source)
{
    if (g_bSpawnLogicStarted)
    {
        return;
    }

    if (IsReadyUpEnabled())
    {
        // Strict path: reject pre-live / in-ready movement; never latch early state.
        if (!g_bIsRoundLive)
        {
            return;
        }
        if (GetFeatureStatus(FeatureType_Native, "IsInReady") == FeatureStatus_Available && IsInReady())
        {
            return;
        }
    }

    StartSpawnLogic(source);
}

void CheckDisabledReadyCompatStart()
{
    if (g_bSpawnLogicStarted || IsReadyUpEnabled())
    {
        return;
    }

    if (GetFeatureStatus(FeatureType_Native, "L4D_HasAnySurvivorLeftSafeArea") == FeatureStatus_Available
        && L4D_HasAnySurvivorLeftSafeArea() && GetSurvivorCount() > 0)
    {
        StartSpawnLogic("compat: already left safe area (ready disabled)");
    }
}

void StartSpawnLogic(const char[] source)
{
    if (g_bSpawnLogicStarted)
    {
        return;
    }

    g_bSpawnLogicStarted = true;
    SyncMaxSpecialsCvar();
    PrintToServer("[AdvSpawn] Starting spawn logic (%s). First wave in %.2fs.", source, g_fFirstSpawnTime);

    if (g_hMasterSpawnTimer == null && g_hFirstSpawnTimer == null)
    {
        g_hFirstSpawnTimer = CreateTimer(g_fFirstSpawnTime, FirstSpawn_Timer, _, TIMER_FLAG_NO_MAPCHANGE);
    }
}

void SyncMaxSpecialsCvar()
{
    if (g_h_zMaxPlayerZombies != null)
    {
        g_h_zMaxPlayerZombies.Flags &= ~FCVAR_CHEAT;
        g_h_zMaxPlayerZombies.SetBounds(ConVarBound_Upper, false);
        if (g_h_zMaxPlayerZombies.IntValue != g_iMaxSILimit)
        {
            g_h_zMaxPlayerZombies.SetInt(g_iMaxSILimit);
        }
    }
}

bool TryQueueDeadBotKick()
{
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && IsFakeClient(i) && GetClientTeam(i) == 3 && !IsPlayerAlive(i) && IsClientInKickQueue(i))
        {
            return true;
        }
    }

    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && !IsClientInKickQueue(i) && IsFakeClient(i) && GetClientTeam(i) == 3 && !IsPlayerAlive(i))
        {
            KickClient(i, "Queued dead SI bot slot release");
            return true;
        }
    }

    return false;
}

// ====================================================================================================
// >> FORMAL FIX 1: TEAM 3 DEAD-SI-BOT CAPACITY RECONCILIATION (DUTY 1) & RETRY CONTROL (DUTY 2)
// ====================================================================================================

void ResetFix1Telemetry()
{
    g_iFix1ReclaimPreTriggers = 0;
    g_iFix1ReclaimFallbackTriggers = 0;
    g_iFix1ReclaimBotsKicked = 0;
    g_iFix1ReclaimBotsObservedInQ = 0;
    g_iFix1ReclaimNoEligible = 0;
    g_iFix1ReclaimCleared = 0;
    g_iFix1ReclaimTimeouts = 0;
    g_iFix1ReclaimWaitSkips = 0;
    g_fFix1ReclaimWaitMsSum = 0.0;
    g_fFix1ReclaimWaitMsMax = 0.0;
    g_iFix1RetryCooldownSkips = 0;
    g_iFix1RetrySlotTerminals = 0;
    g_iFix1RetainedPoints = 0;
    g_iFix1RetainedExpired = 0;
}

void ResetDeadBotKickWait()
{
    g_bWaitingDeadBotKick = false;
    g_bWaveReclaimTimedOut = false;
    g_iKickWaitCount = 0;
    g_fKickWaitStarted = 0.0;
}

bool IsRetryControlActive()
{
    return (g_fRetryBackoffSec > 0.0 || g_iSlotMaxFails > 0);
}

// Strict 8-point whitelist: refuses to kick if m_isGhost or m_zombieClass is missing.
// Never touches alive SI, Tank(8), Witch(7), Ghost, Humans, Spectators, or Survivor bots.
bool IsWhitelistedDeadOrdinarySIBot(int c, bool &alreadyInKickQ)
{
    alreadyInKickQ = false;
    if (c <= 0 || c > MaxClients) return false;
    if (!IsClientInGame(c) || !IsFakeClient(c)) return false;
    if (GetClientTeam(c) != 3) return false;
    if (IsPlayerAlive(c)) return false;
    if (!IsValidEntity(c)) return false;
    if (!HasEntProp(c, Prop_Send, "m_isGhost") || GetEntProp(c, Prop_Send, "m_isGhost") != 0) return false;
    if (!HasEntProp(c, Prop_Send, "m_zombieClass")) return false;
    int zc = GetEntProp(c, Prop_Send, "m_zombieClass");
    if (zc < 1 || zc >= SI_CLASS_SIZE) return false;
    alreadyInKickQ = IsClientInKickQueue(c);
    return true;
}

// Returns true if still waiting for kicked/observed dead ordinary SI bots to leave Team 3.
bool PollDeadBotKickWait()
{
    if (!g_bWaitingDeadBotKick) return false;

    int remaining = 0;
    for (int i = 0; i < g_iKickWaitCount; i++)
    {
        int c = GetClientOfUserId(g_iKickWaitUids[i]);
        if (c > 0 && IsClientInGame(c) && GetClientTeam(c) == 3)
        {
            remaining++;
        }
    }

    float waitMs = FloatMax(0.0, (GetEngineTime() - g_fKickWaitStarted) * 1000.0);
    if (remaining == 0)
    {
        g_bWaitingDeadBotKick = false;
        g_iKickWaitCount = 0;
        g_iFix1ReclaimCleared++;
        g_fFix1ReclaimWaitMsSum += waitMs;
        if (waitMs > g_fFix1ReclaimWaitMsMax) g_fFix1ReclaimWaitMsMax = waitMs;
        return false;
    }

    if (waitMs >= g_fReclaimTimeout * 1000.0)
    {
        // Per-wave latch prevents repeated 0.5s wait -> timeout -> wait loops consuming the release window.
        // Note: clearing our wait list ends local gating; already-issued engine KickClient calls cannot be undone.
        g_bWaitingDeadBotKick = false;
        g_iKickWaitCount = 0;
        g_bWaveReclaimTimedOut = true;
        g_iFix1ReclaimTimeouts++;
        return false;
    }

    return true;
}

// Duty 1: Active pre-spawn check (isFallback=false) & wrong_team fallback (isFallback=true).
// Trigger threshold t3Total >= zMax is an operational heuristic, not a proven exact engine full-team predicate.
// Returns true if global KICK_WAIT is now active and spawn initiation should pause until disconnect confirmation.
bool TryReconcileTeam3Capacity(bool isFallback)
{
    if (!g_bReclaimDeadSIBots || g_bWaveReclaimTimedOut) return false;

    if (PollDeadBotKickWait())
    {
        g_iFix1ReclaimWaitSkips++;
        return true;
    }

    int zMax = (g_h_zMaxPlayerZombies != null) ? g_h_zMaxPlayerZombies.IntValue : -1;
    if (zMax <= 0) return false;

    int t3Total = 0;
    for (int c = 1; c <= MaxClients; c++)
    {
        if (IsClientInGame(c) && GetClientTeam(c) == 3) t3Total++;
    }
    if (!isFallback && t3Total < zMax) return false;

    // B1: Reclaim all currently whitelisted dead ordinary SI bots; observe already-queued ones without duplicate kicks.
    g_iKickWaitCount = 0;
    int newlyKicked = 0;
    int observedInQ = 0;
    for (int c = 1; c <= MaxClients; c++)
    {
        bool inQ = false;
        if (!IsWhitelistedDeadOrdinarySIBot(c, inQ)) continue;
        if (!inQ)
        {
            KickClient(c, "Team 3 dead ordinary SI bot capacity reclaim");
            newlyKicked++;
        }
        else
        {
            observedInQ++;
        }
        if (g_iKickWaitCount < sizeof(g_iKickWaitUids))
        {
            g_iKickWaitUids[g_iKickWaitCount++] = GetClientUserId(c);
        }
    }

    if (g_iKickWaitCount == 0)
    {
        g_iFix1ReclaimNoEligible++;
        return false;
    }

    g_bWaitingDeadBotKick = true;
    g_fKickWaitStarted = GetEngineTime();
    if (isFallback) g_iFix1ReclaimFallbackTriggers++; else g_iFix1ReclaimPreTriggers++;
    g_iFix1ReclaimBotsKicked += newlyKicked;
    g_iFix1ReclaimBotsObservedInQ += observedInQ;
    return true;
}

int ClassifySpawnFailure(int retEntity, int reqClass)
{
    if (retEntity < 0) return DIAG_SFAIL_RET_NEG;
    if (retEntity == 0) return DIAG_SFAIL_RET_ZERO;
    if (retEntity > MaxClients) return DIAG_SFAIL_RET_OOB;
    if (!IsClientInGame(retEntity)) return DIAG_SFAIL_NOT_INGAME;
    if (GetClientTeam(retEntity) != 3) return DIAG_SFAIL_WRONG_TEAM;
    if (!IsValidEntity(retEntity) || !HasEntProp(retEntity, Prop_Send, "m_zombieClass")
        || GetEntProp(retEntity, Prop_Send, "m_zombieClass") != reqClass)
    {
        return DIAG_SFAIL_WRONG_CLASS;
    }
    return DIAG_SFAIL_WRONG_CLASS;
}

void EmitFix1Summary(const char[] tag)
{
    float avgWait = g_iFix1ReclaimCleared > 0 ? (g_fFix1ReclaimWaitMsSum / float(g_iFix1ReclaimCleared)) : 0.0;
    Diag_WriteLine("[t12fix1-summary] tag=%s cfg=(reclaim=%d,tmo=%.2f,backoff=%.2f,maxfails=%d) reclaim=(pre=%d,fb=%d,kicked=%d,obs_q=%d,no_elig=%d,clr=%d,tmo=%d,wskip=%d,avg_ms=%.1f,max_ms=%.1f) retry=(cskip=%d,term=%d,ret_pts=%d,ret_exp=%d)",
        tag, g_bReclaimDeadSIBots ? 1 : 0, g_fReclaimTimeout, g_fRetryBackoffSec, g_iSlotMaxFails,
        g_iFix1ReclaimPreTriggers, g_iFix1ReclaimFallbackTriggers, g_iFix1ReclaimBotsKicked,
        g_iFix1ReclaimBotsObservedInQ, g_iFix1ReclaimNoEligible, g_iFix1ReclaimCleared,
        g_iFix1ReclaimTimeouts, g_iFix1ReclaimWaitSkips, avgWait, g_fFix1ReclaimWaitMsMax,
        g_iFix1RetryCooldownSkips, g_iFix1RetrySlotTerminals, g_iFix1RetainedPoints, g_iFix1RetainedExpired);
}

public Action Cmd_Fix1Status(int client, int args)
{
    float avgWait = g_iFix1ReclaimCleared > 0 ? (g_fFix1ReclaimWaitMsSum / float(g_iFix1ReclaimCleared)) : 0.0;
    ReplyToCommand(client, "[t12fix1] ver=%s reclaim=%d(tmo=%.2f) backoff=%.2f maxfails=%d waiting=%d wave_tmo=%d | pre=%d fb=%d kicked=%d obs_q=%d no_elig=%d clr=%d tmo=%d wskip=%d avg=%.1fms max=%.1fms | cskip=%d term=%d ret=%d ret_exp=%d",
        VERSION, g_bReclaimDeadSIBots ? 1 : 0, g_fReclaimTimeout, g_fRetryBackoffSec, g_iSlotMaxFails,
        g_bWaitingDeadBotKick ? 1 : 0, g_bWaveReclaimTimedOut ? 1 : 0,
        g_iFix1ReclaimPreTriggers, g_iFix1ReclaimFallbackTriggers, g_iFix1ReclaimBotsKicked,
        g_iFix1ReclaimBotsObservedInQ, g_iFix1ReclaimNoEligible, g_iFix1ReclaimCleared,
        g_iFix1ReclaimTimeouts, g_iFix1ReclaimWaitSkips, avgWait, g_fFix1ReclaimWaitMsMax,
        g_iFix1RetryCooldownSkips, g_iFix1RetrySlotTerminals, g_iFix1RetainedPoints, g_iFix1RetainedExpired);
    return Plugin_Handled;
}

public Action Cmd_Fix1Dump(int client, int args)
{
    char tag[64] = "fix1_manual";
    if (args >= 1) GetCmdArg(1, tag, sizeof(tag));
    bool ok = Diag_EmitSessionReport(tag);
    EmitFix1Summary(tag);
    if (!ok)
    {
        ReplyToCommand(client, "[t12fix1] Wrote [t12fix1-summary] tag='%s', but Profiler diag dump failed (prof_avail=0).", tag);
        return Plugin_Handled;
    }
    ReplyToCommand(client, "[t12fix1] Dumped full diag + [t12fix1-summary] tag='%s' to '%s'.", tag, g_sDiagLogFile[0] != '\0' ? g_sDiagLogFile : "SM log");
    return Plugin_Handled;
}

public Action Cmd_Fix1Reset(int client, int args)
{
    ResetFix1Telemetry();
    ReplyToCommand(client, "[t12fix1] Fix 1 telemetry counters reset.");
    return Plugin_Handled;
}

// ====================================================================================================
// >> CUTOFF & HULL CLEARANCE HELPERS
// ====================================================================================================

float FloatMax(float a, float b) { return a > b ? a : b; }
float FloatMin(float a, float b) { return a < b ? a : b; }

/**
 * @brief Unified initiation-boundary cutoff check: checked immediately before every expensive search,
 * FreshPoint validation, and L4D2_SpawnSpecial call, as well as periodically inside scoring loops.
 */
bool PastCutoff(float localDeadline)
{
    float t = GetEngineTime();
    if (t >= localDeadline) return true;
    if (g_iWaveState != 0 && t >= g_fTotalDeadline) return true;
    if (g_iWaveState == 2 && t >= g_fReleaseDeadline) return true;
    return false;
}

bool BoxesOverlapHull(const float a[3], const float b[3])
{
    return FloatAbs(a[0] - b[0]) < HULL_CLEAR_XY
        && FloatAbs(a[1] - b[1]) < HULL_CLEAR_XY
        && FloatAbs(a[2] - b[2]) < HULL_CLEAR_Z;
}

void RecordActiveInfectedBounds(int client)
{
    if (g_iActiveSI >= MAXPLAYERS + 1) return;
    float origin[3], mins[3], maxs[3];
    GetClientAbsOrigin(client, origin);
    GetClientMins(client, mins);
    GetClientMaxs(client, maxs);
    int idx = g_iActiveSI++;
    g_fActiveSIMin[idx][0] = origin[0] + mins[0] - 1.0;
    g_fActiveSIMin[idx][1] = origin[1] + mins[1] - 1.0;
    g_fActiveSIMin[idx][2] = origin[2] + mins[2] - 1.0;
    g_fActiveSIMax[idx][0] = origin[0] + maxs[0] + 1.0;
    g_fActiveSIMax[idx][1] = origin[1] + maxs[1] + 1.0;
    g_fActiveSIMax[idx][2] = origin[2] + maxs[2] + 1.0;
}

/**
 * @brief Checks 3D AABB clearance of a standing SI spawn hull (32x32x72 + margin) against:
 * 1) Actual world-space mins/maxs AABBs of all alive non-ghost Team-3 infected (including Tank), and
 * 2) Conservative standing-hull spacing against active unspawned/pending slots in this wave.
 */
bool HasInfectedAndSlotClearance(const float pos[3], int ignoreSlot)
{
    float candMinX = pos[0] - 17.0, candMaxX = pos[0] + 17.0;
    float candMinY = pos[1] - 17.0, candMaxY = pos[1] + 17.0;
    float candMinZ = pos[2],        candMaxZ = pos[2] + 73.0;

    for (int i = 0; i < g_iActiveSI; i++)
    {
        if (candMaxX > g_fActiveSIMin[i][0] && candMinX < g_fActiveSIMax[i][0]
            && candMaxY > g_fActiveSIMin[i][1] && candMinY < g_fActiveSIMax[i][1]
            && candMaxZ > g_fActiveSIMin[i][2] && candMinZ < g_fActiveSIMax[i][2])
        {
            return false;
        }
    }

    if (g_iWaveState != 0)
    {
        for (int j = 0; j < g_iWaveTarget; j++)
        {
            if (j == ignoreSlot) continue;
            if (g_iSlotState[j] == SLOT_PREPARED || g_iSlotState[j] == SLOT_PENDING)
            {
                if (BoxesOverlapHull(pos, g_Plan[j].pos))
                {
                    return false;
                }
            }
        }
    }

    return true;
}

// ====================================================================================================
// >> CORE LOGIC OF SPAWNING SI
// ====================================================================================================

bool CanRunWave()
{
    return g_bSpawnLogicStarted && GetSurvivorCount() > 0
        && !(g_bFinalMap && L4D2_GetCurrentFinaleStage() == 1);
}

int CountPreparedSlots()
{
    int count = 0;
    for (int slot = 0; slot < g_iWaveTarget; slot++)
    {
        if (g_iSlotState[slot] == SLOT_PREPARED)
        {
            count++;
        }
    }
    return count;
}

bool HasUnpreparedSlots()
{
    for (int slot = 0; slot < g_iWaveTarget; slot++)
    {
        if (g_iSlotState[slot] == SLOT_UNPREPARED)
        {
            return true;
        }
    }
    return false;
}

public Action MasterSpawnTimer(Handle timer)
{
    Diag_EntryBegin(DIAG_ENTRY_MASTER_TIMER);
    SyncMaxSpecialsCvar();
    // The fixed tick always wins over an unfinished rolling wave.
    ResolvePending();
    if (g_iWaveState != 0) FinishWave("master tick preempt");
    if (!CanRunWave()) { Diag_EntryEnd(DIAG_ENTRY_MASTER_TIMER); return Plugin_Continue; }
    int spare = 0;
    for (int c = 1; c < SI_CLASS_SIZE; c++)
    {
        int room = g_iSpecialLimit[c] - CountClass(c);
        if (room > MaxClients) room = MaxClients;
        if (room > 0) spare += room;
    }
    int deficit = g_iMaxSILimit - GetAllSpecialsTotal();
    g_iWaveTarget = deficit < spare ? deficit : spare;
    if (g_iWaveTarget > MaxClients) g_iWaveTarget = MaxClients;
    if (g_iWaveTarget <= 0) { Diag_EntryEnd(DIAG_ENTRY_MASTER_TIMER); return Plugin_Continue; }

    Diag_ResetWaveBuckets();
    ResetDeadBotKickWait();
    g_iWaveGeneration++;
    g_iWaveRemaining = g_iWaveTarget; // Fixed quota: kills never add slots mid-wave.
    g_iWaveAttempts = g_iScanPasses = g_iNavVisited = g_iWaveFailures = 0;
    g_iEngineCalls = g_iEngineMisses = g_iNativeCalls = 0;
    g_iStageNavVisited = g_iStageEngineCalls = 0;
    g_iRejectFlags = g_iRejectNav = g_iRejectNear = g_iRejectRange = g_iRejectFlow = g_iRejectVisible = g_iRejectHull = 0;
    g_iAcceptedNav = g_iAcceptedEngine = g_iSpawnNav = g_iSpawnEngine = g_iSpreadRelaxed = 0;
    g_fScanPeak = g_fEnginePeak = g_fNativePeak = g_fSpawnGroupPeak = 0.0;
    g_fFirstNative = -1.0;
    g_iReadyAtSwitch = g_iReplenished = g_iBorrowedPoints = 0;
    g_iVerified = g_iKilledAfterSpawn = g_iCreateFailCalls = 0;
    g_iPrepareCursor = g_iReleaseCursor = g_iBorrowOffsetSeed = 0;
    g_fReleaseStarted = g_fLastNative = -1.0;
    g_fPrepareSeconds = g_fBurstPeak = 0.0;
    strcopy(g_sFailReason, sizeof(g_sFailReason), "none");
    g_fPeakFrame = 0.0;
    g_fWaveStarted = GetEngineTime();

    // Single 3.0s initiation cutoff (g_fTotalDeadline): prepare, replacement, and release can NEVER extend it.
    float total = FiniteSetting(g_cvBurstTotal, 3.0, 0.1, 3.0);
    float maxCycle = FloatMax(0.1, g_fSpawnTime - 0.5);
    if (total > maxCycle) total = maxCycle;
    float release = FiniteSetting(g_cvBurstRelease, 1.6, 0.1, 3.0);
    if (release > total) release = total;
    float prepare = FiniteSetting(g_cvBurstPrepare, 1.4, 0.1, 2.75);
    float maxPrepare = FloatMax(0.1, total - FloatMin(release, total * 0.45));
    if (prepare > maxPrepare) prepare = maxPrepare;

    g_fTotalDeadline = g_fWaveStarted + total;
    g_fWaveDeadline = g_fWaveStarted + prepare;
    g_fWaveBaseRange = g_fEffectiveRange = g_fMaxSpawnDist;
    g_fWaveBaseFlow = g_fEffectiveFlow = g_fMaxFlowDiff;
    g_iExpansionSteps = 0;
    g_fNoSafeSince = g_fWaveStarted;
    strcopy(g_sSearchPhase, sizeof(g_sSearchPhase), "initial");
    BeginNavScan();

    int reserved[SI_CLASS_SIZE];
    for (int slot = 0; slot < g_iWaveTarget; slot++)
    {
        g_iSlotState[slot] = SLOT_UNPREPARED;
        g_bSlotHasPoint[slot] = false;
        g_bSlotCreateFailed[slot] = false;
        g_bSlotBorrowed[slot] = false;
        g_bSlotOverlap[slot] = false;
        g_bPendingKilled[slot] = false;
        g_iSlotCreateFails[slot] = 0;
        g_fSlotRetryAfter[slot] = 0.0;
        g_bSlotRetainedOnFail[slot] = false;
        int choices[SI_CLASS_SIZE], count;
        for (int c = 1; c < SI_CLASS_SIZE; c++)
            if (CountClass(c) + reserved[c] < g_iSpecialLimit[c]) choices[count++] = c;
        g_iPlanClass[slot] = count > 0 ? choices[GetRandomInt(0, count - 1)] : 0;
        reserved[g_iPlanClass[slot]]++;
    }
    if (!g_bDiagLowLog)
    {
        LogMessage("[test12-burst] wave=%d phase=planned planned=%d t0=%.3f prepare_deadline=%.3f total_deadline=%.3f",
            g_iWaveGeneration, g_iWaveTarget, g_fWaveStarted, g_fWaveDeadline, g_fTotalDeadline);
    }
    Diag_EntryEnd(DIAG_ENTRY_MASTER_TIMER);
    return Plugin_Continue;
}

void TallyWaveSlots(int &spawnedOk, int &createFailedSlots, int &unreleasedSlots, int &sharedSpawned, int &overlapSpawned)
{
    spawnedOk = g_iVerified + g_iKilledAfterSpawn;
    createFailedSlots = 0;
    unreleasedSlots = 0;
    sharedSpawned = 0;
    overlapSpawned = 0;
    for (int slot = 0; slot < g_iWaveTarget; slot++)
    {
        if (g_iSlotState[slot] == SLOT_VERIFIED || g_iSlotState[slot] == SLOT_KILLED_AFTER_SPAWN)
        {
            if (g_bSlotBorrowed[slot]) sharedSpawned++;
            if (g_bSlotOverlap[slot]) overlapSpawned++;
            continue;
        }
        if (g_iSlotState[slot] == SLOT_CREATE_FAILED || g_bSlotCreateFailed[slot])
        {
            createFailedSlots++;
        }
        else
        {
            unreleasedSlots++;
        }
    }
}

void FinishWave(const char[] reason)
{
    float frameElapsed = g_fFrameStarted > 0.0 ? GetEngineTime() - g_fFrameStarted : 0.0;
    if (frameElapsed > g_fPeakFrame) g_fPeakFrame = frameElapsed;
    if (g_iWaveState != 0)
    {
        ResolvePending();
        int spawnedOk, createFailedSlots, unreleasedSlots, sharedSpawned, overlapSpawned;
        TallyWaveSlots(spawnedOk, createFailedSlots, unreleasedSlots, sharedSpawned, overlapSpawned);

        if (!StrEqual(reason, "complete") && StrEqual(g_sFailReason, "none"))
        {
            strcopy(g_sFailReason, sizeof(g_sFailReason), reason);
        }

        Diag_CaptureWaveFinish(reason, spawnedOk, createFailedSlots, unreleasedSlots, sharedSpawned, overlapSpawned);

        if (!g_bDiagLowLog)
        {
            LogMessage("[AdvSpawn] Wave %d: %s; spawned_ok=%d/%d (verified=%d killed_after_spawn=%d) create_failed=%d(calls=%d) deadline_unreleased=%d replenished=%d borrowed_points=%d shared_spawned=%d overlap_spawned=%d attempts=%d scans=%d nav=%d elapsed=%.3f peak_frame_ms=%.3f",
                g_iWaveGeneration, reason, spawnedOk, g_iWaveTarget, g_iVerified, g_iKilledAfterSpawn,
                createFailedSlots, g_iCreateFailCalls, unreleasedSlots, g_iReplenished, g_iBorrowedPoints, sharedSpawned, overlapSpawned,
                g_iWaveAttempts, g_iScanPasses, g_iNavVisited, GetEngineTime() - g_fWaveStarted, g_fPeakFrame * 1000.0);
            LogMessage("[AdvSpawn] sources nav_ok=%d engine_ok=%d engine_calls=%d engine_miss=%d native=%d nav_spawn=%d engine_spawn=%d first_native_s=%.3f spread_relaxed=%d reject flags=%d nav=%d near=%d range=%d flow=%d visible=%d hull=%d",
                g_iAcceptedNav, g_iAcceptedEngine, g_iEngineCalls, g_iEngineMisses, g_iNativeCalls, g_iSpawnNav, g_iSpawnEngine,
                g_fFirstNative, g_iSpreadRelaxed, g_iRejectFlags, g_iRejectNav, g_iRejectNear, g_iRejectRange, g_iRejectFlow, g_iRejectVisible, g_iRejectHull);
            LogMessage("[AdvSpawn] phase_peak_ms scan=%.3f engine=%.3f native=%.3f spawn_group=%.3f",
                g_fScanPeak * 1000.0, g_fEnginePeak * 1000.0, g_fNativePeak * 1000.0, g_fSpawnGroupPeak * 1000.0);
            LogMessage("[test12] range %.0f->%.0f flow %.0f->%.0f expansions=%d phase=%s end=%s stage_nav=%d stage_engine=%d budgets_stage=%d/%d budgets_wave=%d/%d",
                g_fWaveBaseRange, g_fEffectiveRange, g_fWaveBaseFlow, g_fEffectiveFlow, g_iExpansionSteps, g_sSearchPhase, reason,
                g_iStageNavVisited, g_iStageEngineCalls, NAV_CALL_LIMIT, ENGINE_CALL_LIMIT, WAVE_NAV_CALL_LIMIT, WAVE_ENGINE_CALL_LIMIT);
            LogMessage("[test12-burst] wave=%d phase=end planned=%d ready_at_switch=%d replenished=%d borrowed_points=%d shared_spawned=%d overlap_spawned=%d attempted=%d spawned_ok=%d verified=%d killed_after_spawn=%d create_failed=%d create_fail_calls=%d deadline_unreleased=%d first=%.3f last=%.3f release_span_ms=%.3f prepare_s=%.3f peak_native_ms=%.3f peak_burst_ms=%.3f overrun_ms=%.3f failreason=%s end=%s",
                g_iWaveGeneration, g_iWaveTarget, g_iReadyAtSwitch, g_iReplenished, g_iBorrowedPoints, sharedSpawned, overlapSpawned, g_iNativeCalls,
                spawnedOk, g_iVerified, g_iKilledAfterSpawn, createFailedSlots, g_iCreateFailCalls, unreleasedSlots,
                g_fFirstNative, g_fLastNative,
                g_fFirstNative < 0.0 ? 0.0 : (g_fLastNative - g_fFirstNative) * 1000.0,
                g_fPrepareSeconds, g_fNativePeak * 1000.0, g_fBurstPeak * 1000.0,
                g_fLastNative < 0.0 ? 0.0 : FloatMax(0.0, g_fWaveStarted + g_fLastNative - g_fTotalDeadline) * 1000.0,
                g_sFailReason, reason);
        }
    }

    for (int slot = 0; slot < MaxClients; slot++) CancelPending(slot);
    ResetDeadBotKickWait();
    g_iWaveState = 0;
    g_bPrefetchActive = false;
    delete g_hSpawnCandidateList;
}

void BeginNavScan()
{
    delete g_hSpawnCandidateList;
    g_hSpawnCandidateList = new ArrayList(sizeof(SpawnCandidate));
    g_iNavCount = 0;
    g_iWaveState = 1;
}

void CacheSurvivors()
{
    g_iSurvivors = 0;
    g_iActiveSI = 0;
    g_fSurvivorCenter[0] = g_fSurvivorCenter[1] = g_fSurvivorCenter[2] = 0.0;
    g_bUseFlow = GetFeatureStatus(FeatureType_Native, "L4D2Direct_GetFlowDistance") == FeatureStatus_Available;
    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client) || !IsPlayerAlive(client)) continue;
        int team = GetClientTeam(client);
        if (team == 2)
        {
            int i = g_iSurvivors++;
            g_iSurvivorClient[i] = client;
            GetClientAbsOrigin(client, g_fSurvivorPos[i]);
            GetClientEyePosition(client, g_fSurvivorEye[i]);
            g_bSurvivorIncap[i] = IsPlayerIncapacitated(client);
            g_fSurvivorFlow[i] = g_bUseFlow ? L4D2Direct_GetFlowDistance(client) : 0.0;
            AddVectors(g_fSurvivorCenter, g_fSurvivorPos[i], g_fSurvivorCenter);
        }
        else if (team == 3)
        {
            int zc = GetEntProp(client, Prop_Send, "m_zombieClass");
            if (zc >= 1 && zc <= 8 && GetEntProp(client, Prop_Send, "m_isGhost") == 0)
            {
                RecordActiveInfectedBounds(client);
            }
        }
    }
    if (g_iSurvivors > 0) ScaleVector(g_fSurvivorCenter, 1.0 / float(g_iSurvivors));
}

bool CheckCandidateWithBounds(float pos[3], float flow, int zombieClass, float maxRange, float maxFlow, bool recordWaveStats, int ignoreSlot = -1, bool allowPlayerOverlap = false)
{
    bool inRange = false, inFlow = false;
    if (flow < 0.0 || flow != flow || flow >= 1.0e30)
    {
        if (recordWaveStats) g_iRejectFlow++;
        Diag_RecordCandidateOut(DIAG_OUT_FLOW_INVALID);
        return false;
    }
    for (int i = 0; i < g_iSurvivors; i++)
    {
        float dist = GetVectorDistance(pos, g_fSurvivorPos[i]);
        if (dist < g_fMinSpawnDist)
        {
            if (recordWaveStats) g_iRejectNear++;
            Diag_RecordCandidateOut(DIAG_OUT_NEAR);
            return false;
        }
        if (!g_bSurvivorIncap[i] && dist <= maxRange)
        {
            inRange = true;
            if (!g_bUseFlow || g_fSurvivorFlow[i] <= 0.0 || g_fSurvivorFlow[i] >= 1.0e30
                || FloatAbs(flow - g_fSurvivorFlow[i]) <= maxFlow)
            {
                inFlow = true;
            }
        }
    }
    if (!inRange)
    {
        if (recordWaveStats) g_iRejectRange++;
        Diag_RecordCandidateOut(DIAG_OUT_RANGE);
        return false;
    }
    if (!inFlow)
    {
        if (recordWaveStats) g_iRejectFlow++;
        Diag_RecordCandidateOut(DIAG_OUT_FLOW);
        return false;
    }
    if (!allowPlayerOverlap && !HasInfectedAndSlotClearance(pos, ignoreSlot))
    {
        if (recordWaveStats) g_iRejectHull++;
        Diag_RecordCandidateOut(DIAG_OUT_CLEARANCE);
        return false;
    }
    for (int i = 0; i < g_iSurvivors; i++)
    {
        if (IsPositionVisibleToClient(pos, i))
        {
            if (recordWaveStats) g_iRejectVisible++;
            Diag_RecordCandidateOut(DIAG_OUT_VISIBLE);
            return false;
        }
    }
    if (!IsValidSpawnPosition(pos, zombieClass))
    {
        if (recordWaveStats) g_iRejectHull++;
        Diag_RecordCandidateOut(DIAG_OUT_HULL);
        return false;
    }
    Diag_RecordCandidateOut(DIAG_OUT_ACCEPTED);
    return true;
}

bool CheckCandidate(float pos[3], float flow, int zombieClass, int ignoreSlot = -1, bool allowPlayerOverlap = false)
{
    return CheckCandidateWithBounds(pos, flow, zombieClass, g_fEffectiveRange, g_fEffectiveFlow, true, ignoreSlot, allowPlayerOverlap);
}

void PushCandidateToList(ArrayList list, SpawnCandidate candidate, int searchClass)
{
    Diag_LeafBegin(DIAG_LEAF_SCORE_DEDUP);
    candidate.zombieClass = searchClass;
    candidate.cachedAt = GetEngineTime();
    SpawnCandidate existing;
    for (int i = 0; i < list.Length; i++)
    {
        list.GetArray(i, existing);
        if (GetVectorDistance(candidate.pos, existing.pos) < 48.0)
        {
            Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 1);
            return;
        }
    }
    float angle = ArcTangent2(candidate.pos[1] - g_fSurvivorCenter[1], candidate.pos[0] - g_fSurvivorCenter[0]);
    candidate.group = RoundToFloor((angle + FLOAT_PI) / (2.0 * FLOAT_PI) * float(g_iNumGroups)) % g_iNumGroups;
    if (list.Length < MAX_CANDIDATES) list.PushArray(candidate);
    Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 1);
}

void ScanNavSlice(float sliceDeadline)
{
    if (PastCutoff(sliceDeadline)) return;
    float scanStart = GetEngineTime();
    if (view_as<Address>(g_pTheNavAreas) == Address_Null || g_pTheNavAreas.Dereference() == Address_Null) return;
    int liveCount = g_pTheNavAreas.Count();
    if (liveCount <= 0) return;
    if (g_iNavCount == 0)
    {
        g_iNavCount = liveCount;
        g_iNavCursor = GetRandomInt(0, liveCount - 1);
    }
    else if (liveCount != g_iNavCount)
    {
        if (g_iWaveState != 0) FinishWave("NAV storage changed during search");
        return;
    }
    int prevCtx = Diag_SetCtx(DIAG_CTX_WAVE_SCAN);
    bool finale = g_bFinalMap && L4D2_GetCurrentFinaleStage() > 0;
    for (int work = 0; work < NAV_PER_FRAME && g_iStageNavVisited < NAV_CALL_LIMIT && g_iNavVisited < WAVE_NAV_CALL_LIMIT; work++)
    {
        if (PastCutoff(sliceDeadline) || g_hSpawnCandidateList.Length >= MAX_CANDIDATES) break;
        Diag_LeafBegin(DIAG_LEAF_NAV_META);
        NavArea area = g_pTheNavAreas.GetArea(g_iNavCursor);
        g_iNavCursor = (g_iNavCursor + 1) % g_iNavCount;
        g_iNavVisited++;
        g_iStageNavVisited++;
        if (g_iNavVisited % g_iNavCount == 0) g_iScanPasses++;
        bool flagsOk = (!area.IsNull() && IsValidFlags(area.SpawnAttributes, finale));
        Diag_LeafEnd(DIAG_LEAF_NAV_META, 1);
        if (!flagsOk) { g_iRejectFlags++; continue; }
        if (PastCutoff(sliceDeadline)) break;
        SpawnCandidate candidate;
        Diag_LeafBegin(DIAG_LEAF_NAV_SDK);
        area.GetSpawnPos(candidate.pos);
        candidate.area = area;
        candidate.flow = area.GetFlow();
        float spotMs = Diag_LeafEnd(DIAG_LEAF_NAV_SDK, 1);
        candidate.source = 0;
        if (PastCutoff(sliceDeadline))
        {
            Diag_RecordSpotOutcome(spotMs, DIAG_OUT_CUTOFF_SKIP);
            break;
        }
        bool candOk = CheckCandidate(candidate.pos, candidate.flow, 0);
        Diag_RecordSpotOutcome(spotMs, g_iDiagLastOut);
        if (!candOk) continue;
        g_iAcceptedNav++;
        PushCandidateToList(g_hSpawnCandidateList, candidate, g_iSearchClass);
    }
    Diag_SetCtx(prevCtx);
    float cost = GetEngineTime() - scanStart;
    if (cost > g_fScanPeak) g_fScanPeak = cost;
}

void SearchEnginePoint(int zombieClass, float sliceDeadline)
{
    if (PastCutoff(sliceDeadline)) return;
    if (g_iStageEngineCalls >= ENGINE_CALL_LIMIT || g_iEngineCalls >= WAVE_ENGINE_CALL_LIMIT || g_iSurvivors == 0) return;
    if (GetFeatureStatus(FeatureType_Native, "L4D_GetRandomPZSpawnPosition") != FeatureStatus_Available
        || GetFeatureStatus(FeatureType_Native, "L4D_GetNearestNavArea") != FeatureStatus_Available) return;
    int prevCtx = Diag_SetCtx(DIAG_CTX_WAVE_ENGINE);
    int index = g_iEngineSurvivor++ % g_iSurvivors;
    SpawnCandidate candidate;
    g_iEngineCalls++;
    g_iStageEngineCalls++;
    Diag_LeafBegin(DIAG_LEAF_ENGINE_NAV);
    bool gotPos = L4D_GetRandomPZSpawnPosition(g_iSurvivorClient[index], zombieClass, 2, candidate.pos);
    Diag_LeafEnd(DIAG_LEAF_ENGINE_NAV, 1);
    if (!gotPos) { g_iEngineMisses++; Diag_SetCtx(prevCtx); return; }
    if (PastCutoff(sliceDeadline)) { Diag_SetCtx(prevCtx); return; }
    Diag_LeafBegin(DIAG_LEAF_ENGINE_NAV);
    NavArea area = view_as<NavArea>(L4D_GetNearestNavArea(candidate.pos, NEAREST_NAV_DIST, false, false, false, 3));
    Diag_LeafEnd(DIAG_LEAF_ENGINE_NAV, 1);
    if (area.IsNull()) { g_iRejectNav++; Diag_SetCtx(prevCtx); return; }
    Diag_LeafBegin(DIAG_LEAF_NAV_META);
    bool flagsOk = IsValidFlags(area.SpawnAttributes, g_bFinalMap && L4D2_GetCurrentFinaleStage() > 0);
    if (flagsOk) candidate.flow = area.GetFlow();
    Diag_LeafEnd(DIAG_LEAF_NAV_META, 1);
    if (!flagsOk) { g_iRejectFlags++; Diag_SetCtx(prevCtx); return; }
    candidate.area = area;
    candidate.source = 1;
    if (PastCutoff(sliceDeadline)) { Diag_SetCtx(prevCtx); return; }
    if (!CheckCandidate(candidate.pos, candidate.flow, zombieClass)) { Diag_SetCtx(prevCtx); return; }
    g_iAcceptedEngine++;
    PushCandidateToList(g_hSpawnCandidateList, candidate, zombieClass);
    Diag_SetCtx(prevCtx);
}

// ====================================================================================================
// >> INDEPENDENT RENEWABLE PREFETCH
// ====================================================================================================

void PrefetchScanNav(float sliceDeadline)
{
    if (GetEngineTime() >= sliceDeadline) return;
    if (view_as<Address>(g_pTheNavAreas) == Address_Null || g_pTheNavAreas.Dereference() == Address_Null) return;
    int liveCount = g_pTheNavAreas.Count();
    if (liveCount <= 0) return;
    if (g_iPrefetchNavCount != liveCount)
    {
        g_iPrefetchNavCount = liveCount;
        g_iPrefetchNavCursor = GetRandomInt(0, liveCount - 1);
    }
    int prevCtx = Diag_SetCtx(DIAG_CTX_PREFETCH_SCAN);
    bool finale = g_bFinalMap && L4D2_GetCurrentFinaleStage() > 0;
    for (int work = 0; work < NAV_PER_FRAME && g_iPrefetchWindowNav < PREFETCH_WINDOW_NAV; work++)
    {
        if (GetEngineTime() >= sliceDeadline || g_hPrefetch.Length >= MAX_CANDIDATES) break;
        Diag_LeafBegin(DIAG_LEAF_NAV_META);
        NavArea area = g_pTheNavAreas.GetArea(g_iPrefetchNavCursor);
        g_iPrefetchNavCursor = (g_iPrefetchNavCursor + 1) % g_iPrefetchNavCount;
        g_iPrefetchWindowNav++;
        bool flagsOk = (!area.IsNull() && IsValidFlags(area.SpawnAttributes, finale));
        Diag_LeafEnd(DIAG_LEAF_NAV_META, 1);
        if (!flagsOk) continue;
        if (GetEngineTime() >= sliceDeadline) break;
        SpawnCandidate candidate;
        Diag_LeafBegin(DIAG_LEAF_NAV_SDK);
        area.GetSpawnPos(candidate.pos);
        candidate.area = area;
        candidate.flow = area.GetFlow();
        float spotMs = Diag_LeafEnd(DIAG_LEAF_NAV_SDK, 1);
        candidate.source = 0;
        if (GetEngineTime() >= sliceDeadline)
        {
            Diag_RecordSpotOutcome(spotMs, DIAG_OUT_CUTOFF_SKIP);
            break;
        }
        bool candOk = CheckCandidateWithBounds(candidate.pos, candidate.flow, 0, g_fPrefetchRange, g_fPrefetchFlow, false);
        Diag_RecordSpotOutcome(spotMs, g_iDiagLastOut);
        if (!candOk) continue;
        PushCandidateToList(g_hPrefetch, candidate, 0);
    }
    Diag_SetCtx(prevCtx);
}

void PrefetchSearchEngine(int zombieClass, float sliceDeadline)
{
    if (GetEngineTime() >= sliceDeadline) return;
    if (g_iPrefetchWindowEngine >= PREFETCH_WINDOW_ENGINE || g_iSurvivors == 0) return;
    if (GetFeatureStatus(FeatureType_Native, "L4D_GetRandomPZSpawnPosition") != FeatureStatus_Available
        || GetFeatureStatus(FeatureType_Native, "L4D_GetNearestNavArea") != FeatureStatus_Available) return;
    int prevCtx = Diag_SetCtx(DIAG_CTX_PREFETCH_ENGINE);
    int index = g_iPrefetchEngineSurvivor++ % g_iSurvivors;
    SpawnCandidate candidate;
    g_iPrefetchWindowEngine++;
    Diag_LeafBegin(DIAG_LEAF_ENGINE_NAV);
    bool gotPos = L4D_GetRandomPZSpawnPosition(g_iSurvivorClient[index], zombieClass, 2, candidate.pos);
    Diag_LeafEnd(DIAG_LEAF_ENGINE_NAV, 1);
    if (!gotPos) { Diag_SetCtx(prevCtx); return; }
    if (GetEngineTime() >= sliceDeadline) { Diag_SetCtx(prevCtx); return; }
    Diag_LeafBegin(DIAG_LEAF_ENGINE_NAV);
    NavArea area = view_as<NavArea>(L4D_GetNearestNavArea(candidate.pos, NEAREST_NAV_DIST, false, false, false, 3));
    Diag_LeafEnd(DIAG_LEAF_ENGINE_NAV, 1);
    if (area.IsNull()) { Diag_SetCtx(prevCtx); return; }
    Diag_LeafBegin(DIAG_LEAF_NAV_META);
    bool flagsOk = IsValidFlags(area.SpawnAttributes, g_bFinalMap && L4D2_GetCurrentFinaleStage() > 0);
    if (flagsOk) candidate.flow = area.GetFlow();
    Diag_LeafEnd(DIAG_LEAF_NAV_META, 1);
    if (!flagsOk) { Diag_SetCtx(prevCtx); return; }
    candidate.area = area;
    candidate.source = 1;
    if (GetEngineTime() >= sliceDeadline) { Diag_SetCtx(prevCtx); return; }
    if (!CheckCandidateWithBounds(candidate.pos, candidate.flow, zombieClass, g_fPrefetchRange, g_fPrefetchFlow, false)) { Diag_SetCtx(prevCtx); return; }
    PushCandidateToList(g_hPrefetch, candidate, zombieClass);
    Diag_SetCtx(prevCtx);
}

void MaybeExpandPrefetch(float now)
{
    if (g_iSurvivors == 0)
    {
        g_fPrefetchNoSafeSince = -1.0;
        return;
    }
    float ceiling = FiniteSetting(g_cvExpandCeiling, 1650.0, 0.0, 10000.0);
    if (ceiling <= g_fMaxSpawnDist || g_fPrefetchRange >= ceiling) return;
    if (g_fPrefetchNoSafeSince < 0.0) g_fPrefetchNoSafeSince = now;
    if (now - g_fPrefetchNoSafeSince < FiniteSetting(g_cvExpandWait, 0.35, 0.1, 3600.0)) return;
    g_fPrefetchRange += FiniteSetting(g_cvExpandStep, 250.0, 1.0, 10000.0);
    if (g_fPrefetchRange > ceiling) g_fPrefetchRange = ceiling;
    g_fPrefetchFlow = g_fMaxFlowDiff + (g_fPrefetchRange - g_fMaxSpawnDist);
    g_fPrefetchNoSafeSince = now;
}

void PrefetchFrame()
{
    CheckDisabledReadyCompatStart();
    bool readyAllowed = IsReadyUpEnabled() ? g_bIsRoundLive : true;
    if (!(g_bSpawnLogicStarted || readyAllowed) || GetSurvivorCount() == 0) return;
    if (g_hPrefetch == null) g_hPrefetch = new ArrayList(sizeof(SpawnCandidate));

    float now = GetEngineTime();
    if (!g_bPrefetchActive)
    {
        g_bPrefetchActive = true;
        g_fPrefetchRange = g_fMaxSpawnDist;
        g_fPrefetchFlow = g_fMaxFlowDiff;
        g_fPrefetchNoSafeSince = now;
        g_fPrefetchBudgetResetAt = now + PREFETCH_BUDGET_WINDOW;
        g_iPrefetchWindowSlices = g_iPrefetchWindowNav = g_iPrefetchWindowEngine = 0;
    }
    else if (now >= g_fPrefetchBudgetResetAt)
    {
        // Periodically renew prefetch search budgets WITHOUT clearing still-valid (<3.0s) candidates.
        g_fPrefetchBudgetResetAt = now + PREFETCH_BUDGET_WINDOW;
        g_iPrefetchWindowSlices = 0;
        g_iPrefetchWindowNav = 0;
        g_iPrefetchWindowEngine = 0;
    }

    SpawnCandidate staleCheck;
    for (int i = g_hPrefetch.Length - 1; i >= 0; i--)
    {
        g_hPrefetch.GetArray(i, staleCheck);
        if (now - staleCheck.cachedAt > 3.0)
        {
            g_hPrefetch.Erase(i);
        }
    }

    if (g_hPrefetch.Length >= MAX_CANDIDATES)
    {
        g_fPrefetchRange = g_fMaxSpawnDist;
        g_fPrefetchFlow = g_fMaxFlowDiff;
        g_fPrefetchNoSafeSince = -1.0;
        return;
    }

    if (g_iPrefetchWindowSlices >= PREFETCH_WINDOW_SLICES)
    {
        return;
    }

    float sliceDeadline = g_fFrameStarted + NAV_FRAME_BUDGET;
    if (GetEngineTime() >= sliceDeadline) return;

    CacheSurvivors();
    if (g_hPrefetch.Length < 6)
    {
        MaybeExpandPrefetch(now);
    }
    else
    {
        g_fPrefetchNoSafeSince = now;
    }

    for (int n = 0; n < 6; n++)
    {
        if (GetEngineTime() >= sliceDeadline) break;
        int c = (g_iPrefetchClass++ / 2) % 6 + 1;
        if (CountClass(c) < g_iSpecialLimit[c])
        {
            g_iPrefetchWindowSlices++;
            if (g_iPrefetchSliceFlip++ % 2 == 0)
            {
                PrefetchSearchEngine(c, sliceDeadline);
            }
            else
            {
                PrefetchScanNav(sliceDeadline);
            }
            break;
        }
    }
}

// ====================================================================================================
// >> WAVE FRAME & SLOT EXECUTION
// ====================================================================================================

public void OnGameFrame()
{
    Diag_FrameBegin(g_iWaveState != 0);
    float start = GetEngineTime();
    g_fFrameStarted = start;
    Diag_EntryBegin(DIAG_ENTRY_OWNED_PROTECT);
    ObserveOwnedProtection();
    Diag_EntryEnd(DIAG_ENTRY_OWNED_PROTECT);
    WaveFrame();
    float elapsed = GetEngineTime() - start;
    if (g_iWaveState != 0 && elapsed > g_fPeakFrame) g_fPeakFrame = elapsed;
    g_fFrameStarted = 0.0;
    Diag_FrameEnd(g_iWaveState != 0);
}

bool FreshPoint(SpawnCandidate point, int zombieClass, int ignoreSlot = -1, bool allowPlayerOverlap = false)
{
    NavArea area = point.area;
    if (area.IsNull() && GetFeatureStatus(FeatureType_Native, "L4D_GetNearestNavArea") == FeatureStatus_Available)
    {
        Diag_LeafBegin(DIAG_LEAF_ENGINE_NAV);
        area = view_as<NavArea>(L4D_GetNearestNavArea(point.pos, NEAREST_NAV_DIST, false, false, false, 3));
        Diag_LeafEnd(DIAG_LEAF_ENGINE_NAV, 1);
    }
    if (area.IsNull())
    {
        g_iDiagLastOut = DIAG_OUT_PRECHECK_NAV;
        return false;
    }
    Diag_LeafBegin(DIAG_LEAF_NAV_META);
    bool flagsOk = IsValidFlags(area.SpawnAttributes, g_bFinalMap && L4D2_GetCurrentFinaleStage() > 0);
    float flow = flagsOk ? area.GetFlow() : -1.0;
    Diag_LeafEnd(DIAG_LEAF_NAV_META, 1);
    if (!flagsOk)
    {
        g_iDiagLastOut = DIAG_OUT_PRECHECK_NAV;
        return false;
    }
    return CheckCandidate(point.pos, flow, zombieClass, ignoreSlot, allowPlayerOverlap);
}

int Occupied(int zombieClass = 0)
{
    int count = zombieClass == 0 ? GetAllSpecialsTotal() : CountClass(zombieClass);
    for (int slot = 0; slot < g_iWaveTarget; slot++)
    {
        if (!PendingSame(slot)) continue;
        int client = GetClientOfUserId(g_iPendingUserId[slot]);
        if ((zombieClass == 0 || g_iPendingClass[slot] == zombieClass) && !IsValidSpecialInfected(client)) count++;
    }
    return count;
}

bool CanSpawnSlotNow(int zombieClass)
{
    if (zombieClass <= 0 || zombieClass >= SI_CLASS_SIZE) return false;
    return Occupied() < g_iMaxSILimit && Occupied(zombieClass) < g_iSpecialLimit[zombieClass];
}

int PickFallbackClass(int excludeSlot)
{
    if (Occupied() >= g_iMaxSILimit) return 0;
    int plannedOther[SI_CLASS_SIZE];
    for (int j = 0; j < g_iWaveTarget; j++)
    {
        if (j == excludeSlot || g_iSlotState[j] >= SLOT_PENDING || g_iSlotState[j] == SLOT_CREATE_FAILED) continue;
        int pc = g_iPlanClass[j];
        if (pc > 0 && pc < SI_CLASS_SIZE) plannedOther[pc]++;
    }

    int unreservedChoices[SI_CLASS_SIZE], unreservedCount = 0;
    int anyChoices[SI_CLASS_SIZE], anyCount = 0;
    for (int c = 1; c < SI_CLASS_SIZE; c++)
    {
        int occ = Occupied(c);
        if (occ < g_iSpecialLimit[c])
        {
            anyChoices[anyCount++] = c;
            if (occ + plannedOther[c] < g_iSpecialLimit[c])
            {
                unreservedChoices[unreservedCount++] = c;
            }
        }
    }
    if (unreservedCount > 0) return unreservedChoices[GetRandomInt(0, unreservedCount - 1)];
    return anyCount > 0 ? anyChoices[GetRandomInt(0, anyCount - 1)] : 0;
}

int ResolveSlotClass(int slot)
{
    int c = g_iPlanClass[slot];
    if (CanSpawnSlotNow(c))
    {
        return c;
    }

    int alt = PickFallbackClass(slot);
    if (alt == 0)
    {
        return 0;
    }

    g_iPlanClass[slot] = alt;
    return alt;
}

void SearchSlice(int zombieClass, float sliceDeadline)
{
    if (PastCutoff(sliceDeadline) || g_iWaveAttempts >= WAVE_MAX_ATTEMPTS) return;
    g_iSearchClass = zombieClass;
    if (g_iWaveAttempts++ % 2 == 0)
    {
        float start = GetEngineTime();
        SearchEnginePoint(zombieClass, sliceDeadline);
        float cost = GetEngineTime() - start;
        if (cost > g_fEnginePeak) g_fEnginePeak = cost;
    }
    else ScanNavSlice(sliceDeadline);
}

/**
 * @brief Frame-budgeted independent candidate traversal (>= 48u apart, preferring >= 160u).
 * Includes periodic cutoff checks inside scoring and an immediate cutoff check right before FreshPoint().
 */
bool SelectPointForSlot(int slot, int zombieClass, float frameDeadline, int &validationsUsed)
{
    if (PastCutoff(frameDeadline)) return false;

    SpawnCandidate point;
    float now = GetEngineTime();
    if (g_hPrefetch != null)
    {
        Diag_LeafBegin(DIAG_LEAF_SCORE_DEDUP);
        for (int i = g_hPrefetch.Length - 1; i >= 0 && g_hSpawnCandidateList.Length < MAX_CANDIDATES; i--)
        {
            if ((i & 7) == 0 && PastCutoff(frameDeadline))
            {
                Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 0);
                return false;
            }
            g_hPrefetch.GetArray(i, point);
            g_hPrefetch.Erase(i);
            if (now - point.cachedAt <= 3.0) g_hSpawnCandidateList.PushArray(point);
        }
        Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 0);
    }

    while (g_hSpawnCandidateList != null && g_hSpawnCandidateList.Length > 0)
    {
        if (validationsUsed >= MAX_VALIDATIONS_PER_FRAME || PastCutoff(frameDeadline))
        {
            return false;
        }

        int best = -1;
        float bestDistance = -1.0;
        SpawnCandidate chosen;
        float checkTime = GetEngineTime();
        Diag_LeafBegin(DIAG_LEAF_SCORE_DEDUP);
        for (int i = g_hSpawnCandidateList.Length - 1; i >= 0; i--)
        {
            if ((i & 7) == 0 && PastCutoff(frameDeadline))
            {
                Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 0);
                return false;
            }
            g_hSpawnCandidateList.GetArray(i, point);
            if (checkTime - point.cachedAt > 3.0)
            {
                g_hSpawnCandidateList.Erase(i);
                continue;
            }
            if (!HasInfectedAndSlotClearance(point.pos, slot))
            {
                continue;
            }
            float nearest = 100000.0;
            for (int j = 0; j < g_iWaveTarget; j++)
            {
                if (j == slot || !g_bSlotHasPoint[j]) continue;
                float distance = GetVectorDistance(point.pos, g_Plan[j].pos);
                if (distance < nearest) nearest = distance;
            }
            if (nearest < 48.0) continue;
            if (best < 0 || (nearest >= 160.0 && bestDistance < 160.0)
                || ((nearest >= 160.0) == (bestDistance >= 160.0) && (g_bHighGroundPriority ? point.pos[2] > chosen.pos[2] : nearest > bestDistance)))
            {
                best = i;
                bestDistance = nearest;
                chosen = point;
            }
        }
        Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 1);

        if (best < 0)
        {
            return false;
        }

        // Tight pre-validation cutoff gate right before FreshPoint()
        if (validationsUsed >= MAX_VALIDATIONS_PER_FRAME || PastCutoff(frameDeadline))
        {
            return false;
        }

        g_hSpawnCandidateList.GetArray(best, point);
        g_hSpawnCandidateList.Erase(best);
        validationsUsed++;
        int prevCtx = Diag_SetCtx(g_iWaveState == 2 ? DIAG_CTX_FRESH_RELEASE : DIAG_CTX_FRESH_PREPARE);
        bool freshOk = FreshPoint(point, zombieClass, slot, false);
        Diag_SetCtx(prevCtx);
        if (!freshOk)
        {
            continue;
        }

        if (bestDistance < 160.0) g_iSpreadRelaxed++;
        point.zombieClass = zombieClass;
        point.cachedAt = GetEngineTime();
        g_Plan[slot] = point;
        g_iSlotState[slot] = SLOT_PREPARED;
        g_bSlotHasPoint[slot] = true;
        g_bSlotBorrowed[slot] = false;
        g_bSlotOverlap[slot] = false;
        g_bSlotRetainedOnFail[slot] = false;
        return true;
    }

    return false;
}

bool SnapOffsetToGround(float pos[3])
{
    float start[3], end[3];
    start[0] = end[0] = pos[0];
    start[1] = end[1] = pos[1];
    start[2] = pos[2] + 28.0;
    end[2]   = pos[2] - 48.0;

    Diag_LeafBegin(DIAG_LEAF_HULL_TRACE);
    Handle trace = TR_TraceRayFilterEx(start, end, MASK_PLAYERSOLID_BRUSHONLY, RayType_EndPoint, TraceFilter_IgnorePlayers);
    bool hit = (TR_DidHit(trace) && !TR_StartSolid(trace));
    if (hit)
    {
        TR_GetEndPosition(pos, trace);
        pos[2] += 1.0;
    }
    delete trace;
    Diag_LeafEnd(DIAG_LEAF_HULL_TRACE, 1);
    Diag_RecordHullTraces(1);
    return hit;
}

/**
 * @brief Searches non-overlapping offset positions in the same blind-spot around a donor slot:
 * 1) Samples fresh random spots on donor's NavArea with 3D SI+slot hull clearance;
 * 2) Probes nearby compass offsets (44u / 72u) snapped to ground + nearest NavArea with 3D hull clearance;
 * 3) Only falls back to exact coordinate overlap if l4d2_si_spawn_control_test12_allow_overlap == 1.
 * Every expensive validation is immediately preceded by PastCutoff(frameDeadline).
 */
bool TryFindOffsetNearDonor(int slot, int donorSlot, int zombieClass, float frameDeadline, int &validationsUsed, bool &usedOverlap)
{
    usedOverlap = false;
    int prevCtx = Diag_SetCtx(DIAG_CTX_BORROW);

    // 1. Try fresh random spots on the donor's own NavArea (non-overlapping >= HULL_CLEAR_XY/Z).
    if (!g_Plan[donorSlot].area.IsNull())
    {
        for (int sample = 0; sample < 2; sample++)
        {
            if (validationsUsed >= MAX_VALIDATIONS_PER_FRAME || PastCutoff(frameDeadline)) { Diag_SetCtx(prevCtx); return false; }
            SpawnCandidate navCand;
            Diag_LeafBegin(DIAG_LEAF_NAV_SDK);
            g_Plan[donorSlot].area.GetSpawnPos(navCand.pos);
            float spotMs = Diag_LeafEnd(DIAG_LEAF_NAV_SDK, 1);
            if (!HasInfectedAndSlotClearance(navCand.pos, slot))
            {
                Diag_RecordSpotOutcome(spotMs, DIAG_OUT_BORROW_CLEAR);
                continue;
            }
            navCand.area = g_Plan[donorSlot].area;
            navCand.flow = g_Plan[donorSlot].flow;
            navCand.source = g_Plan[donorSlot].source;

            if (validationsUsed >= MAX_VALIDATIONS_PER_FRAME || PastCutoff(frameDeadline))
            {
                Diag_RecordSpotOutcome(spotMs, DIAG_OUT_CUTOFF_SKIP);
                Diag_SetCtx(prevCtx);
                return false;
            }
            validationsUsed++;
            g_iDiagLastOut = DIAG_OUT_PRECHECK_NAV;
            bool freshOk = FreshPoint(navCand, zombieClass, slot, false);
            Diag_RecordSpotOutcome(spotMs, g_iDiagLastOut);
            if (freshOk)
            {
                g_Plan[slot] = navCand;
                Diag_SetCtx(prevCtx);
                return true;
            }
        }
    }

    // 2. Probe 8-direction ring offsets around donor (44u and 72u) for small NavAreas.
    static const float dirs[8][2] = {
        { 1.0, 0.0 }, { -1.0, 0.0 }, { 0.0, 1.0 }, { 0.0, -1.0 },
        { 0.7071, 0.7071 }, { -0.7071, 0.7071 }, { 0.7071, -0.7071 }, { -0.7071, -0.7071 }
    };
    static const float radii[2] = { 44.0, 72.0 };

    if (GetFeatureStatus(FeatureType_Native, "L4D_GetNearestNavArea") == FeatureStatus_Available)
    {
        int startDir = g_iBorrowOffsetSeed++ & 7;
        for (int r = 0; r < 2; r++)
        {
            for (int d = 0; d < 8; d++)
            {
                if (validationsUsed >= MAX_VALIDATIONS_PER_FRAME || PastCutoff(frameDeadline)) { Diag_SetCtx(prevCtx); return false; }
                int dirIdx = (startDir + d) & 7;
                float probePos[3];
                probePos[0] = g_Plan[donorSlot].pos[0] + dirs[dirIdx][0] * radii[r];
                probePos[1] = g_Plan[donorSlot].pos[1] + dirs[dirIdx][1] * radii[r];
                probePos[2] = g_Plan[donorSlot].pos[2];

                // Cheap pre-filter in memory before running ground trace or FreshPoint
                if (!HasInfectedAndSlotClearance(probePos, slot)) continue;
                bool nearSurv = false;
                for (int s = 0; s < g_iSurvivors; s++)
                {
                    if (GetVectorDistance(probePos, g_fSurvivorPos[s]) < g_fMinSpawnDist)
                    {
                        nearSurv = true;
                        break;
                    }
                }
                if (nearSurv) continue;

                if (PastCutoff(frameDeadline)) { Diag_SetCtx(prevCtx); return false; }
                if (!SnapOffsetToGround(probePos)) continue;
                if (!HasInfectedAndSlotClearance(probePos, slot)) continue;

                if (PastCutoff(frameDeadline)) { Diag_SetCtx(prevCtx); return false; }
                Diag_LeafBegin(DIAG_LEAF_ENGINE_NAV);
                NavArea nearArea = view_as<NavArea>(L4D_GetNearestNavArea(probePos, BORROW_NAV_DIST, false, false, false, 3));
                Diag_LeafEnd(DIAG_LEAF_ENGINE_NAV, 1);
                if (nearArea.IsNull()) continue;

                SpawnCandidate ringCand;
                ringCand.pos = probePos;
                ringCand.area = nearArea;
                ringCand.flow = nearArea.GetFlow();
                ringCand.source = g_Plan[donorSlot].source;

                if (validationsUsed >= MAX_VALIDATIONS_PER_FRAME || PastCutoff(frameDeadline)) { Diag_SetCtx(prevCtx); return false; }
                validationsUsed++;
                if (FreshPoint(ringCand, zombieClass, slot, false))
                {
                    g_Plan[slot] = ringCand;
                    Diag_SetCtx(prevCtx);
                    return true;
                }
            }
        }
    }

    // 3. Exact overlap is ONLY used when explicitly opted in via CVar as a gameplay tradeoff.
    if (g_bAllowOverlapFallback)
    {
        if (validationsUsed >= MAX_VALIDATIONS_PER_FRAME || PastCutoff(frameDeadline)) { Diag_SetCtx(prevCtx); return false; }
        validationsUsed++;
        if (FreshPoint(g_Plan[donorSlot], zombieClass, slot, true))
        {
            g_Plan[slot] = g_Plan[donorSlot];
            usedOverlap = true;
            Diag_SetCtx(prevCtx);
            return true;
        }
    }

    Diag_SetCtx(prevCtx);
    return false;
}

bool TryBorrowPreparedPoint(int slot, int zombieClass, float frameDeadline, int &validationsUsed)
{
    bool tried[MAXPLAYERS+1];
    int iter = 0;
    while (validationsUsed < MAX_VALIDATIONS_PER_FRAME && !PastCutoff(frameDeadline))
    {
        int bestJ = -1;
        int bestShares = 100000;
        bool bestDiffClass = false;
        float bestZ = -1.0e30;

        Diag_LeafBegin(DIAG_LEAF_SCORE_DEDUP);
        for (int j = 0; j < g_iWaveTarget; j++)
        {
            if ((++iter & 7) == 0 && PastCutoff(frameDeadline))
            {
                Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 0);
                return false;
            }
            if (j == slot || tried[j] || !g_bSlotHasPoint[j]) continue;

            bool duplicateTried = false;
            int shares = 0;
            for (int k = 0; k < g_iWaveTarget; k++)
            {
                if (k == slot || !g_bSlotHasPoint[k]) continue;
                if (GetVectorDistance(g_Plan[j].pos, g_Plan[k].pos) < 96.0)
                {
                    shares++;
                    if (tried[k] && GetVectorDistance(g_Plan[j].pos, g_Plan[k].pos) < 16.0) duplicateTried = true;
                }
            }
            if (duplicateTried)
            {
                tried[j] = true;
                continue;
            }

            bool diffClass = (g_iPlanClass[j] != zombieClass);
            float z = g_Plan[j].pos[2];

            bool better = false;
            if (bestJ < 0 || shares < bestShares)
            {
                better = true;
            }
            else if (shares == bestShares)
            {
                if (diffClass && !bestDiffClass)
                {
                    better = true;
                }
                else if (diffClass == bestDiffClass && g_bHighGroundPriority && z > bestZ)
                {
                    better = true;
                }
            }

            if (better)
            {
                bestJ = j;
                bestShares = shares;
                bestDiffClass = diffClass;
                bestZ = z;
            }
        }
        Diag_LeafEnd(DIAG_LEAF_SCORE_DEDUP, 1);

        if (bestJ < 0)
        {
            return false;
        }

        tried[bestJ] = true;
        bool usedOverlap = false;
        if (!TryFindOffsetNearDonor(slot, bestJ, zombieClass, frameDeadline, validationsUsed, usedOverlap))
        {
            continue;
        }

        float angle = ArcTangent2(g_Plan[slot].pos[1] - g_fSurvivorCenter[1], g_Plan[slot].pos[0] - g_fSurvivorCenter[0]);
        g_Plan[slot].group = RoundToFloor((angle + FLOAT_PI) / (2.0 * FLOAT_PI) * float(g_iNumGroups)) % g_iNumGroups;
        g_Plan[slot].zombieClass = zombieClass;
        g_Plan[slot].cachedAt = GetEngineTime();

        g_iSlotState[slot] = SLOT_PREPARED;
        g_bSlotHasPoint[slot] = true;
        g_bSlotBorrowed[slot] = true;
        g_bSlotOverlap[slot] = usedOverlap;
        g_bSlotRetainedOnFail[slot] = false;
        g_iBorrowedPoints++;
        g_iSpreadRelaxed++;
        return true;
    }

    return false;
}

void StartReleasePhase(float now)
{
    g_fPrepareSeconds = now - g_fWaveStarted;
    g_iReadyAtSwitch = CountPreparedSlots();
    g_iWaveState = 2;
    g_fReleaseStarted = now;
    float window = FiniteSetting(g_cvBurstRelease, 1.6, 0.1, 3.0);
    g_fReleaseDeadline = g_fReleaseStarted + window;
    // Initiation cutoff invariant: release NEVER extends g_fTotalDeadline.
    if (g_fReleaseDeadline > g_fTotalDeadline)
    {
        g_fReleaseDeadline = g_fTotalDeadline;
    }
    if (!g_bDiagLowLog)
    {
        LogMessage("[test12-burst] wave=%d phase=ready planned=%d ready=%d prepare_s=%.3f release_deadline=%.3f total_deadline=%.3f",
            g_iWaveGeneration, g_iWaveTarget, g_iReadyAtSwitch, g_fPrepareSeconds, g_fReleaseDeadline, g_fTotalDeadline);
    }
}

/**
 * @brief Executes L4D2_SpawnSpecial for a slot whose final zombieClass was ALREADY validated by FreshPoint this frame.
 * NEVER switches zombieClass internally, and performs a final initiation-cutoff check immediately before L4D2_SpawnSpecial.
 */
bool TrySpawnValidatedSlot(int slot, int zombieClass, float frameDeadline, int &calls, int &tryResult)
{
    tryResult = SPAWN_TRY_SLOT_FAIL;

    if (!CanSpawnSlotNow(zombieClass))
    {
        g_iSlotState[slot] = SLOT_UNPREPARED;
        g_bSlotHasPoint[slot] = false;
        g_bSlotRetainedOnFail[slot] = false;
        strcopy(g_sFailReason, sizeof(g_sFailReason), "live class capacity changed");
        return false;
    }

    if (GetClientCount(false) >= MaxClients)
    {
        tryResult = SPAWN_TRY_GLOBAL_PAUSE;
        if (TryQueueDeadBotKick())
        {
            strcopy(g_sFailReason, sizeof(g_sFailReason), "waiting queued bot kick");
            return false;
        }
        g_iCreateFailCalls++;
        Diag_SpawnProbePreSrvFull();
        if (!g_bSlotCreateFailed[slot])
        {
            g_bSlotCreateFailed[slot] = true;
            g_iWaveFailures++;
        }
        strcopy(g_sFailReason, sizeof(g_sFailReason), "server MaxClients full");
        return false;
    }

    // Initiation cutoff check before capacity reconciliation
    if (PastCutoff(frameDeadline))
    {
        tryResult = SPAWN_TRY_GLOBAL_PAUSE;
        strcopy(g_sFailReason, sizeof(g_sFailReason), "cutoff reached before native");
        return false;
    }

    // Duty 1 (A=1A, B=B1): Active pre-spawn Team 3 dead ordinary SI bot reconciliation.
    // Only runs when a valid, in-budget spawn is about to execute; never runs when reclaim_dead_si_bots == 0.
    if (TryReconcileTeam3Capacity(false))
    {
        tryResult = SPAWN_TRY_GLOBAL_PAUSE;
        strcopy(g_sFailReason, sizeof(g_sFailReason), "waiting dead ordinary SI bot disconnect");
        return false;
    }

    // Re-check cutoff after Team 3 scan/reconciliation before starting diagnostic probe
    if (g_bReclaimDeadSIBots && PastCutoff(frameDeadline))
    {
        tryResult = SPAWN_TRY_GLOBAL_PAUSE;
        strcopy(g_sFailReason, sizeof(g_sFailReason), "cutoff reached before native");
        return false;
    }

    Diag_SpawnProbeBegin(slot, zombieClass);

    // Final tight cutoff gate immediately prior to synchronous L4D2_SpawnSpecial initiation.
    // If expired during diagnostic capacity snapshot, cleanly revert unexecuted probe without fake records.
    if (PastCutoff(frameDeadline))
    {
        if (g_bDiagEnabled)
        {
            g_bDiagInOwnSpawn = false;
            if (g_iDiagSpawnSeq > 0) g_iDiagSpawnSeq--;
            if (slot >= 0 && slot <= MaxClients && g_iDiagSlotTry[slot] > 0) g_iDiagSlotTry[slot]--;
        }
        tryResult = SPAWN_TRY_GLOBAL_PAUSE;
        strcopy(g_sFailReason, sizeof(g_sFailReason), "cutoff reached before native");
        return false;
    }

    float nativeStart = GetEngineTime();
    if (g_fFirstNative < 0.0) g_fFirstNative = nativeStart - g_fWaveStarted;
    g_iNativeCalls++;
    calls++;
    if (g_Plan[slot].source == 0) g_iSpawnNav++; else g_iSpawnEngine++;

    g_bCanSpawn = true;
    Diag_LeafBegin(DIAG_LEAF_SPAWN_NATIVE);
    int entity = L4D2_SpawnSpecial(zombieClass, g_Plan[slot].pos, NULL_VECTOR);
    Diag_LeafEnd(DIAG_LEAF_SPAWN_NATIVE, 1);
    g_bCanSpawn = false;

    float cost = GetEngineTime() - nativeStart;
    g_fLastNative = GetEngineTime() - g_fWaveStarted;
    if (cost > g_fNativePeak) g_fNativePeak = cost;

    if (entity > 0 && entity <= MaxClients && IsClientInGame(entity)
        && GetClientTeam(entity) == 3 && GetEntProp(entity, Prop_Send, "m_zombieClass") == zombieClass)
    {
        Diag_SpawnProbeEnd(slot, zombieClass, entity, true, false);
        RecordActiveInfectedBounds(entity);
        Diag_RecordActualSpawn(slot, entity, g_Plan[slot].pos);
        g_iPendingUserId[slot] = GetClientUserId(entity);
        g_iPendingRef[slot] = EntIndexToEntRef(entity);
        g_iPendingClass[slot] = zombieClass;
        g_iPendingGeneration[slot] = g_iWaveGeneration;
        g_bPendingKilled[slot] = !IsPlayerAlive(entity);
        g_fValidateAt[slot] = GetEngineTime() + 0.2;
        g_iSlotState[slot] = SLOT_PENDING;
        g_iWaveRemaining--;
        tryResult = SPAWN_TRY_OK;
        return true;
    }

    int failCat = ClassifySpawnFailure(entity, zombieClass);
    bool willSuicide = (entity > 0 && entity <= MaxClients && IsClientInGame(entity) && GetClientTeam(entity) == 3 && IsPlayerAlive(entity));
    Diag_SpawnProbeEnd(slot, zombieClass, entity, false, willSuicide);

    if (willSuicide)
    {
        g_bCancellingPending = true;
        ForcePlayerSuicide(entity);
        g_bCancellingPending = false;
    }

    g_iCreateFailCalls++;
    if (!g_bSlotCreateFailed[slot])
    {
        g_bSlotCreateFailed[slot] = true;
        g_iWaveFailures++;
    }

    // Duty 1 fallback: if wrong_team still occurred (e.g. boundary threshold), attempt dead ordinary SI bot reclaim.
    if (failCat == DIAG_SFAIL_WRONG_TEAM && TryReconcileTeam3Capacity(true))
    {
        tryResult = SPAWN_TRY_GLOBAL_PAUSE;
    }

    // Rollback equivalence: when BOTH retry_backoff_sec==0 and slot_max_fails==0, execute exact original failure path.
    if (!IsRetryControlActive())
    {
        g_iSlotState[slot] = SLOT_UNPREPARED;
        g_bSlotHasPoint[slot] = false;
        g_bSlotBorrowed[slot] = false;
        g_bSlotOverlap[slot] = false;
        g_bSlotRetainedOnFail[slot] = false;
        strcopy(g_sFailReason, sizeof(g_sFailReason), "native return failed");
        return false;
    }

    // Duty 2 (C + D): Independent per-slot failure cap, backoff schedule, and conditional point retention.
    g_iSlotCreateFails[slot]++;
    if (g_iSlotMaxFails > 0 && g_iSlotCreateFails[slot] >= g_iSlotMaxFails)
    {
        g_iSlotState[slot] = SLOT_CREATE_FAILED;
        g_bSlotHasPoint[slot] = false;
        g_bSlotBorrowed[slot] = false;
        g_bSlotOverlap[slot] = false;
        g_bSlotRetainedOnFail[slot] = false;
        g_fSlotRetryAfter[slot] = 0.0;
        if (g_iWaveRemaining > 0) g_iWaveRemaining--;
        g_iFix1RetrySlotTerminals++;
        strcopy(g_sFailReason, sizeof(g_sFailReason), "slot max create fails reached");
        return false;
    }

    if (g_fRetryBackoffSec > 0.0)
    {
        int shift = g_iSlotCreateFails[slot] - 1;
        if (shift < 0) shift = 0;
        if (shift > 2) shift = 2;
        g_fSlotRetryAfter[slot] = GetEngineTime() + g_fRetryBackoffSec * float(1 << shift);
    }

    // D: Conditionally retain prepared point ONLY for wrong_team or ret<=0; clear for class/ingame/oob failures.
    // Retained points undergo explicit 3.0s age check + ResolveSlotClass + FreshPoint before next spawn attempt.
    bool canRetain = (g_bSlotHasPoint[slot]
        && (failCat == DIAG_SFAIL_WRONG_TEAM || failCat == DIAG_SFAIL_RET_ZERO || failCat == DIAG_SFAIL_RET_NEG));
    if (canRetain)
    {
        g_iSlotState[slot] = SLOT_PREPARED;
        g_bSlotRetainedOnFail[slot] = true;
        g_iFix1RetainedPoints++;
    }
    else
    {
        g_iSlotState[slot] = SLOT_UNPREPARED;
        g_bSlotHasPoint[slot] = false;
        g_bSlotBorrowed[slot] = false;
        g_bSlotOverlap[slot] = false;
        g_bSlotRetainedOnFail[slot] = false;
    }
    strcopy(g_sFailReason, sizeof(g_sFailReason), "native return failed");
    return false;
}

void WaveFrame()
{
    if (g_bWaitingDeadBotKick) PollDeadBotKickWait();
    float now = GetEngineTime();
    if (g_iWaveState == 0)
    {
        if (now >= g_fNextCleanup)
        {
            g_fNextCleanup = now + 1.0;
            Diag_EntryBegin(DIAG_ENTRY_KILLSI_CHECK);
            KillSICheck_Timer(null);
            Diag_EntryEnd(DIAG_ENTRY_KILLSI_CHECK);
        }
        Diag_EntryBegin(DIAG_ENTRY_PREFETCH);
        PrefetchFrame();
        Diag_EntryEnd(DIAG_ENTRY_PREFETCH);
        return;
    }

    ResolvePending();
    if (!CanRunWave()) { FinishWave("conditions ended"); return; }

    // 3.0s initiation cutoff: stop starting any new prepare, replacement validation, or native spawn once reached.
    if ((g_iWaveState == 1 || g_iWaveState == 2) && (now >= g_fTotalDeadline || g_iWaveAttempts >= WAVE_MAX_ATTEMPTS))
    {
        if (g_iWaveState == 1) g_fPrepareSeconds = now - g_fWaveStarted;
        g_iWaveState = 3;
        if (g_iWaveRemaining > 0 && StrEqual(g_sFailReason, "none"))
        {
            strcopy(g_sFailReason, sizeof(g_sFailReason), now >= g_fTotalDeadline ? "total 3s deadline" : "wave attempt budget");
        }
    }

    if (g_iWaveState == 1)
    {
        Diag_EntryBegin(DIAG_ENTRY_WAVE_PREPARE);
        if (now < g_fWaveDeadline && HasUnpreparedSlots())
        {
            if (Occupied() >= g_iMaxSILimit)
            {
                g_fNoSafeSince = -1.0;
                Diag_EntryEnd(DIAG_ENTRY_WAVE_PREPARE);
                return;
            }
            CacheSurvivors();
            float frameDeadline = FloatMin(g_fFrameStarted + NAV_FRAME_BUDGET, FloatMin(g_fWaveDeadline, g_fTotalDeadline));
            int validationsUsed = 0;
            int slicesUsed = 0;

            for (int step = 0; step < g_iWaveTarget && HasUnpreparedSlots(); step++)
            {
                if (PastCutoff(frameDeadline) || validationsUsed >= MAX_VALIDATIONS_PER_FRAME) break;
                int slot = (g_iPrepareCursor + step) % g_iWaveTarget;
                if (g_iSlotState[slot] != SLOT_UNPREPARED) continue;
                g_iPrepareCursor = (slot + 1) % g_iWaveTarget;

                int targetClass = ResolveSlotClass(slot);
                if (targetClass == 0) break;

                if (SelectPointForSlot(slot, targetClass, frameDeadline, validationsUsed))
                {
                    continue;
                }

                MaybeExpand(GetEngineTime());
                while (slicesUsed < MAX_SLICES_PER_FRAME
                    && !PastCutoff(frameDeadline)
                    && g_hSpawnCandidateList.Length < MAX_CANDIDATES
                    && g_iWaveAttempts < WAVE_MAX_ATTEMPTS)
                {
                    SearchSlice(targetClass, frameDeadline);
                    slicesUsed++;
                }

                if (!PastCutoff(frameDeadline) && validationsUsed < MAX_VALIDATIONS_PER_FRAME)
                {
                    SelectPointForSlot(slot, targetClass, frameDeadline, validationsUsed);
                }
                break;
            }

            if (HasUnpreparedSlots() && GetEngineTime() < g_fWaveDeadline && GetEngineTime() < g_fTotalDeadline)
            {
                Diag_EntryEnd(DIAG_ENTRY_WAVE_PREPARE);
                return;
            }
        }

        if (GetEngineTime() >= g_fTotalDeadline || g_iWaveAttempts >= WAVE_MAX_ATTEMPTS)
        {
            g_fPrepareSeconds = GetEngineTime() - g_fWaveStarted;
            g_iWaveState = 3;
            if (g_iWaveRemaining > 0 && StrEqual(g_sFailReason, "none"))
            {
                strcopy(g_sFailReason, sizeof(g_sFailReason), "prepare reached total deadline");
            }
        }
        else
        {
            StartReleasePhase(GetEngineTime());
        }
        Diag_EntryEnd(DIAG_ENTRY_WAVE_PREPARE);
    }

    if (g_iWaveState == 2)
    {
        Diag_EntryBegin(DIAG_ENTRY_WAVE_RELEASE);
        float burstStart = GetEngineTime();
        float releaseHardStop = FloatMin(g_fReleaseDeadline, g_fTotalDeadline);
        if (burstStart < releaseHardStop && g_iWaveRemaining > 0)
        {
            CacheSurvivors();
            int cap = RoundToFloor(FiniteSetting(g_cvBurstFrame, 2.0, 1.0, 2.0));
            float budget = FiniteSetting(g_cvBurstBudget, 4.0, 1.0, 10.0) / 1000.0;
            float burstDeadline = FloatMin(burstStart + budget, releaseHardStop);
            float searchDeadline = FloatMin(burstStart + FloatMin(budget * 0.5, NAV_FRAME_BUDGET), burstDeadline);
            int calls = 0;
            int validationsUsed = 0;

            // Pass 1: Priority release of prepared slots (resolve final class -> cutoff check -> FreshPoint -> cutoff check -> native).
            for (int slot = 0; slot < g_iWaveTarget && g_iWaveRemaining > 0; slot++)
            {
                if (g_iSlotState[slot] != SLOT_PREPARED) continue;
                if (g_fSlotRetryAfter[slot] > 0.0 && GetEngineTime() < g_fSlotRetryAfter[slot])
                {
                    g_iFix1RetryCooldownSkips++;
                    continue; // Per-slot backoff: skip ONLY this slot, never block healthy slots.
                }
                if (g_bSlotRetainedOnFail[slot] && (GetEngineTime() - g_Plan[slot].cachedAt) > 3.0)
                {
                    // Explicit 3.0s age check for retained points (FreshPoint itself does not check cachedAt).
                    g_iFix1RetainedExpired++;
                    g_iSlotState[slot] = SLOT_UNPREPARED;
                    g_bSlotHasPoint[slot] = false;
                    g_bSlotBorrowed[slot] = false;
                    g_bSlotOverlap[slot] = false;
                    g_bSlotRetainedOnFail[slot] = false;
                    continue;
                }
                if (calls >= cap || PastCutoff(burstDeadline) || validationsUsed >= MAX_VALIDATIONS_PER_FRAME) break;

                int zombieClass = ResolveSlotClass(slot);
                if (zombieClass == 0)
                {
                    strcopy(g_sFailReason, sizeof(g_sFailReason), "live capacity full");
                    break;
                }

                if (PastCutoff(burstDeadline)) break;
                validationsUsed++;
                int prevCtx = Diag_SetCtx(DIAG_CTX_FRESH_RELEASE);
                bool freshOk = FreshPoint(g_Plan[slot], zombieClass, slot, g_bSlotOverlap[slot]);
                Diag_SetCtx(prevCtx);
                if (!freshOk)
                {
                    g_iSlotState[slot] = SLOT_UNPREPARED;
                    g_bSlotHasPoint[slot] = false;
                    g_bSlotBorrowed[slot] = false;
                    g_bSlotOverlap[slot] = false;
                    g_bSlotRetainedOnFail[slot] = false;
                    strcopy(g_sFailReason, sizeof(g_sFailReason), "live safety/class invalidated");
                    continue;
                }

                g_bSlotRetainedOnFail[slot] = false;
                g_Plan[slot].zombieClass = zombieClass;
                int tryResult = SPAWN_TRY_SLOT_FAIL;
                if (!TrySpawnValidatedSlot(slot, zombieClass, releaseHardStop, calls, tryResult))
                {
                    if (!g_bReclaimDeadSIBots && !IsRetryControlActive())
                    {
                        // Exact legacy control flow when both Duty 1 and Duty 2 are OFF.
                        if (g_iSlotState[slot] == SLOT_PREPARED) break;
                    }
                    else if (tryResult == SPAWN_TRY_GLOBAL_PAUSE)
                    {
                        // Explicit global pause/block (cutoff, MaxClients full, or active bot-kick wait); single-slot failures continue.
                        break;
                    }
                }
            }

            // Pass 2: Catch-up for AT MOST ONE unprepared slot per frame within tight budgets:
            // 1) Independent dispersed point (>=48u) + bounded search slice
            // 2) Non-overlapping offset in another slot's blind-spot (verified with SI hull clearance + FreshPoint)
            if (calls < cap && g_iWaveRemaining > 0
                && !g_bWaitingDeadBotKick
                && !PastCutoff(searchDeadline)
                && validationsUsed < MAX_VALIDATIONS_PER_FRAME
                && Occupied() < g_iMaxSILimit)
            {
                for (int step = 0; step < g_iWaveTarget; step++)
                {
                    if ((step & 7) == 7 && PastCutoff(searchDeadline)) break;
                    int slot = (g_iReleaseCursor + step) % g_iWaveTarget;
                    if (g_iSlotState[slot] != SLOT_UNPREPARED) continue;
                    if (g_fSlotRetryAfter[slot] > 0.0 && GetEngineTime() < g_fSlotRetryAfter[slot])
                    {
                        g_iFix1RetryCooldownSkips++;
                        continue;
                    }
                    g_iReleaseCursor = (slot + 1) % g_iWaveTarget;

                    int zombieClass = ResolveSlotClass(slot);
                    if (zombieClass == 0)
                    {
                        strcopy(g_sFailReason, sizeof(g_sFailReason), "live capacity full");
                        break;
                    }

                    bool ready = SelectPointForSlot(slot, zombieClass, searchDeadline, validationsUsed);
                    if (!ready && !PastCutoff(searchDeadline) && g_iWaveAttempts < WAVE_MAX_ATTEMPTS)
                    {
                        MaybeExpand(GetEngineTime());
                        for (int s = 0; s < MAX_SLICES_PER_FRAME && !PastCutoff(searchDeadline) && g_hSpawnCandidateList.Length < MAX_CANDIDATES; s++)
                        {
                            SearchSlice(zombieClass, searchDeadline);
                        }
                        if (!PastCutoff(searchDeadline) && validationsUsed < MAX_VALIDATIONS_PER_FRAME)
                        {
                            ready = SelectPointForSlot(slot, zombieClass, searchDeadline, validationsUsed);
                        }
                    }

                    if (!ready && !PastCutoff(burstDeadline) && validationsUsed < MAX_VALIDATIONS_PER_FRAME)
                    {
                        ready = TryBorrowPreparedPoint(slot, zombieClass, burstDeadline, validationsUsed);
                    }

                    if (ready)
                    {
                        g_iReplenished++;
                        if (!PastCutoff(burstDeadline))
                        {
                            int catchupTryResult = SPAWN_TRY_SLOT_FAIL;
                            TrySpawnValidatedSlot(slot, zombieClass, burstDeadline, calls, catchupTryResult);
                        }
                    }
                    break; // Strictly one catch-up slot attempt per frame so zero-spawn frames stay cheap.
                }
            }

            float cost = GetEngineTime() - burstStart;
            if (calls > 0 && !g_bDiagLowLog)
            {
                LogMessage("[test12-burst] wave=%d phase=attempted calls_frame=%d attempted=%d first=%.3f last=%.3f",
                    g_iWaveGeneration, calls, g_iNativeCalls, g_fFirstNative, g_fLastNative);
            }
            if (cost > g_fBurstPeak) g_fBurstPeak = cost;
        }

        if (g_iWaveRemaining == 0 || GetEngineTime() >= releaseHardStop || g_iWaveAttempts >= WAVE_MAX_ATTEMPTS)
        {
            g_iWaveState = 3;
            if (g_iWaveRemaining > 0 && StrEqual(g_sFailReason, "none"))
            {
                strcopy(g_sFailReason, sizeof(g_sFailReason), "release deadline/budget");
            }
        }
        Diag_EntryEnd(DIAG_ENTRY_WAVE_RELEASE);
    }

    if (g_iWaveState == 3)
    {
        Diag_EntryBegin(DIAG_ENTRY_WAVE_VERIFY);
        for (int slot = 0; slot < g_iWaveTarget; slot++)
        {
            if (g_iPendingUserId[slot] != 0)
            {
                Diag_EntryEnd(DIAG_ENTRY_WAVE_VERIFY);
                return;
            }
        }
        int spawnedOk, createFailedSlots, unreleasedSlots, sharedSpawned, overlapSpawned;
        TallyWaveSlots(spawnedOk, createFailedSlots, unreleasedSlots, sharedSpawned, overlapSpawned);
        if (spawnedOk == g_iWaveTarget)
        {
            FinishWave("complete");
        }
        else if (createFailedSlots > 0 && unreleasedSlots > 0)
        {
            FinishWave("partial: create_failed+deadline_unreleased");
        }
        else if (createFailedSlots > 0)
        {
            FinishWave("partial: create_failed");
        }
        else
        {
            FinishWave("partial: deadline_unreleased");
        }
        Diag_EntryEnd(DIAG_ENTRY_WAVE_VERIFY);
        return;
    }

    if (now >= g_fNextCleanup)
    {
        g_fNextCleanup = now + 1.0;
        Diag_EntryBegin(DIAG_ENTRY_KILLSI_CHECK);
        KillSICheck_Timer(null);
        Diag_EntryEnd(DIAG_ENTRY_KILLSI_CHECK);
    }
}


// ====================================================================================================
// >> EVENT HANDLERS & FORWARD CALLBACKS
// ====================================================================================================


public void Event_OnRoundStart(Event event, const char[] name, bool dontBroadcast)
{
    Reset(); 
    g_hMapSyncTimer = CreateTimer(1.0, Timer_SetMaxSpecials, _, TIMER_FLAG_NO_MAPCHANGE);
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast) 
{
    Reset();
    if (g_bDiagEnabled)
    {
        Diag_EmitSessionReport("round_end");
        EmitFix1Summary("round_end");
    }
}

public void Event_PlayerLeftSafeArea(Event event, const char[] name, bool dontBroadcast)
{
    HandleFormalLeaveEvent(name);
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    int userid = event.GetInt("userid");
    int client = GetClientOfUserId(userid);

    if (!g_bCancellingPending && userid != 0 && g_iWaveState != 0)
    {
        for (int slot = 0; slot < g_iWaveTarget; slot++)
        {
            if (g_iPendingUserId[slot] == userid && g_iPendingGeneration[slot] == g_iWaveGeneration)
            {
                g_bPendingKilled[slot] = true;
                break;
            }
        }
    }

    if (client > 0 && GetClientTeam(client) == 3 && g_bMark[client])
    {
        ClearOwned(client);
    }
}

public void OnClientPutInServer(int client)
{
    ClearOwned(client);
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client > 0) ClearOwned(client);
}

public void Event_AbilityUse(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client > 0 && OwnedValid(client))
    {
        float now = GetEngineTime();
        g_fAbilityUntil[client] = now + 3.0;
        RefreshProgress(client, now);
    }
}

public void Event_PlayerHurt(Event event, const char[] name, bool dontBroadcast)
{
    int attacker = GetClientOfUserId(event.GetInt("attacker"));
    if (attacker > 0 && attacker <= MaxClients && OwnedValid(attacker))
    {
        float now = GetEngineTime();
        g_fAbilityUntil[attacker] = now + 3.0;
        RefreshProgress(attacker, now);
    }
}

public Action L4D_OnFirstSurvivorLeftSafeArea(int client)
{
    HandleFormalLeaveEvent("L4D_OnFirstSurvivorLeftSafeArea");
    return Plugin_Continue;
}


public Action L4D_OnSpawnSpecial(int &zombieClass, const float vecPos[3], const float vecAng[3])
{
    Diag_OnSpawnSpecialPreHook(zombieClass);
    if (!g_bCanSpawn && g_bBlockSpawn)
    {
        #if DEBUG
        if (!g_bDiagLowLog)
        {
            char sClassName[32];
            GetZombieClassName(zombieClass, sClassName, sizeof(sClassName));
            PrintToServer("[AdvSpawn] Blocked a native %s spawn.", sClassName);
        }
        #endif
        return Plugin_Handled;
    }
    return Plugin_Continue;
}

public void L4D_OnSpawnSpecial_Post(int client, int zombieClass, const float vecPos[3], const float vecAng[3])
{
    Diag_OnSpawnSpecialPostHook(client, zombieClass);
}

public void L4D_OnSpawnSpecial_PostHandled(int client, int zombieClass, const float vecPos[3], const float vecAng[3])
{
    Diag_OnSpawnSpecialPostHandledHook(client, zombieClass);
}

public void ConVarChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{ 
    float prevSpawnTime = g_fSpawnTime;
    GetCvars();
    if (convar == g_cvSpawnTime && !g_bOverrideSpawnTime && g_hMasterSpawnTimer != null && FloatAbs(prevSpawnTime - g_fSpawnTime) > 0.001)
    {
        delete g_hMasterSpawnTimer;
        g_hMasterSpawnTimer = CreateTimer(g_fSpawnTime, MasterSpawnTimer, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
    }
}

public void OnMaxSIChange(ConVar convar, const char[] oldValue, const char[] newValue)
{
    g_iMaxSILimit = g_bOverrideMaxSI ? g_iOverrideMaxSI : convar.IntValue;
    SyncMaxSpecialsCvar();
}

// ====================================================================================================
// >> TIMER CALLBACKS
// ====================================================================================================

public Action FirstSpawn_Timer(Handle timer)
{
    if (timer != g_hFirstSpawnTimer) return Plugin_Stop;
    g_hFirstSpawnTimer = null;
    if (!g_bSpawnLogicStarted) return Plugin_Stop;
    MasterSpawnTimer(null);
    if (g_hMasterSpawnTimer == null)
    {
        g_hMasterSpawnTimer = CreateTimer(g_fSpawnTime, MasterSpawnTimer, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
    }
    return Plugin_Continue;
}

/**
 * @brief 1-second maintenance: separates suicide-reclaim paths (killed SI is replaced on the next fixed wave, never teleported):
 * 1) Stuck / No-Progress Reclaim (any distance): not controlling/attacking/using ability, either motionless (<32u)
 *    for >= stuck_seconds with >= min(stuck_seconds, 5s) recent continuous invisibility, OR <64u pos/flow progress
 *    for >= kill_si_time with >= min(recovery_seconds, 5s) recent continuous invisibility.
 * 2) Far Straggler Reclaim (>recovery_far from ALL alive survivors): continuously far + invisible (without closing in) for >= recovery_seconds.
 * When no alive survivors exist (or reclaim is disabled), timers are cleared and re-anchored so unobserved downtime never accumulates as stuck evidence.
 */
public Action KillSICheck_Timer(Handle timer)
{
    int prevCtx = Diag_SetCtx(DIAG_CTX_KILLSI);
    CacheSurvivors();
    float now = GetEngineTime();

    if (g_fKillSITime <= 0.0 || g_iSurvivors == 0)
    {
        for (int i = 1; i <= MaxClients; i++)
        {
            if (!g_bMark[i]) continue;
            if (!OwnedValid(i)) { ClearOwned(i); continue; }
            RefreshProgress(i, now);
            g_fInvisibleSince[i] = -1.0;
            g_fFarSince[i] = -1.0;
        }
        Diag_SetCtx(prevCtx);
        return Plugin_Continue;
    }
    float farThreshold   = FiniteSetting(g_cvRecoveryFar, 1200.0, 500.0, 100000.0);
    float farWait        = FiniteSetting(g_cvRecoverySeconds, 8.0, 1.0, 3600.0);
    float stuckWait      = FiniteSetting(g_cvStuckSeconds, 12.0, 0.0, 3600.0);
    float minInvisStuck  = stuckWait > 0.0 ? FloatMin(stuckWait, 5.0) : 5.0;

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!g_bMark[i]) continue;
        if (!OwnedValid(i)) { ClearOwned(i); continue; }

        float pos[3];
        GetClientAbsOrigin(i, pos);

        // Active control / ability / melee combat refreshes activity and protects immediately.
        if (IsBusy(i) || now < g_fAbilityUntil[i])
        {
            RefreshProgress(i, now);
            g_fInvisibleSince[i] = -1.0;
            g_fFarSince[i] = -1.0;
            continue;
        }

        // Update pure movement & flow progress (never refreshed merely by survivor proximity).
        if (GetVectorDistance(pos, g_fAnchorPos[i]) >= 32.0)
        {
            g_fAnchorPos[i] = pos;
            g_fStationarySince[i] = now;
        }

        bool flowValid = GetFeatureStatus(FeatureType_Native, "L4D2Direct_GetFlowDistance") == FeatureStatus_Available;
        float flow = flowValid ? L4D2Direct_GetFlowDistance(i) : -1.0;
        flowValid = flowValid && flow >= 0.0 && flow == flow && flow < 1.0e30;
        if (GetVectorDistance(pos, g_fProgressPos[i]) >= 64.0
            || (flowValid && g_bProgressFlow[i] && FloatAbs(flow - g_fProgressFlow[i]) >= 64.0))
        {
            RefreshProgressMacroOnly(i, pos, flowValid, flow, now);
        }

        // Check visibility & minimum distance across all alive survivors.
        bool anyVisible = false;
        float minDist = 1.0e30;
        for (int j = 0; j < g_iSurvivors; j++)
        {
            float distance = GetVectorDistance(pos, g_fSurvivorPos[j]);
            if (distance < minDist) minDist = distance;
            if (!anyVisible && IsPositionVisibleToClient(pos, j))
            {
                anyVisible = true;
            }
        }

        // Never suicide an SI while any survivor has line of sight to it.
        if (anyVisible)
        {
            g_fInvisibleSince[i] = -1.0;
            g_fFarSince[i] = -1.0;
            continue;
        }

        if (g_fInvisibleSince[i] < 0.0) g_fInvisibleSince[i] = now;
        float invisibleSecs  = now - g_fInvisibleSince[i];
        float stationarySecs = now - g_fStationarySince[i];
        float noProgressSecs = now - g_fSpecialActionTime[i];

        // Track continuous far-invisible straggler state (> farThreshold from EVERY survivor, not actively closing in).
        if (minDist > farThreshold)
        {
            if (g_fFarSince[i] < 0.0)
            {
                g_fFarSince[i] = now;
                g_fFarClosestDist[i] = minDist;
            }
            else if (minDist < g_fFarClosestDist[i] - 96.0)
            {
                // SI is actively closing distance toward survivors; slide the straggler timer forward.
                g_fFarClosestDist[i] = minDist;
                g_fFarSince[i] = now;
            }
        }
        else
        {
            g_fFarSince[i] = -1.0;
        }

        bool reclaimMotionless = (stuckWait > 0.0 && stationarySecs >= stuckWait && invisibleSecs >= minInvisStuck);
        bool reclaimNoProgress = (noProgressSecs >= g_fKillSITime && invisibleSecs >= FloatMin(farWait, 5.0));
        bool reclaimFarBehind  = (g_fFarSince[i] >= 0.0 && (now - g_fFarSince[i]) >= farWait);

        if (reclaimMotionless || reclaimNoProgress || reclaimFarBehind)
        {
            char sClass[24], reason[24];
            GetZombieClassName(GetSafeZombieClass(i), sClass, sizeof(sClass));
            strcopy(reason, sizeof(reason), reclaimMotionless ? "stuck_motionless" : (reclaimNoProgress ? "stuck_no_progress" : "far_straggler"));
            if (!g_bDiagLowLog)
            {
                LogMessage("[test12] reclaim reason=%s userid=%d class=%s min_dist=%.0f stationary=%.1f no_progress=%.1f invisible=%.1f far=%.1f; suicide for next wave",
                    reason, g_iOwnedUserId[i], sClass, minDist, stationarySecs, noProgressSecs, invisibleSecs,
                    g_fFarSince[i] >= 0.0 ? (now - g_fFarSince[i]) : 0.0);
            }
            ClearOwned(i);
            ForcePlayerSuicide(i);
        }
    }
    Diag_SetCtx(prevCtx);
    return Plugin_Continue;
}

public Action Timer_SetMaxSpecials(Handle timer)
{
    if (timer != g_hMapSyncTimer) return Plugin_Stop;
    g_hMapSyncTimer = null;
    ApplyRuntimeOverrides();
    PrintToServer("[AdvSpawn] Special infected limit synchronized to %d (spawn_time=%.1fs) via map start timer.", g_iMaxSILimit, g_fSpawnTime);
    return Plugin_Continue;
}

// ====================================================================================================
// >> SORTING FUNCTIONS
// ====================================================================================================

public int Sort_ByHeightDesc(int index1, int index2, Handle array, Handle hndl)
{
    ArrayList al = view_as<ArrayList>(array);
    SpawnCandidate cand1, cand2;
    al.GetArray(index1, cand1);
    al.GetArray(index2, cand2);

    float z1 = cand1.pos[2];
    float z2 = cand2.pos[2];

    if (z1 > z2) return -1;
    if (z1 < z2) return 1;
    return 0;
}

public int Sort_RandomInt(int index1, int index2, Handle array, Handle hndl)
{
    return GetRandomInt(-1, 1);
}


// ====================================================================================================
// >> HELPER & UTILITY FUNCTIONS
// ====================================================================================================

void GetCvars()
{
    for (int i = 1; i < SI_CLASS_SIZE; i++) 
    {
        g_iSpecialLimit[i] = g_bOverrideClassLimit[i] ? g_iOverrideClassLimit[i] : g_cvSpecialLimit[i].IntValue;
    }
    g_iMaxSILimit = g_bOverrideMaxSI ? g_iOverrideMaxSI : g_cvMaxSILimit.IntValue;
    g_fSpawnTime = g_bOverrideSpawnTime ? g_fOverrideSpawnTime : FiniteSetting(g_cvSpawnTime, 15.0, 1.0, 3600.0);
    g_fFirstSpawnTime = FiniteSetting(g_cvFirstSpawnTime, 0.1, 0.1, 3600.0);
    g_fKillSITime = FiniteSetting(g_cvKillSITime, 35.0, 0.0, 3600.0);
    g_bBlockSpawn = g_cvBlockSpawn.BoolValue;
    g_bHighGroundPriority = g_cvHighGroundPriority.BoolValue;
    g_bAllowOverlapFallback = g_cvAllowOverlapFallback.BoolValue;
    g_fMinSpawnDist = FiniteSetting(g_cvMinSpawnDist, 120.0, 100.0, 10000.0);
    g_fMaxSpawnDist = FiniteSetting(g_cvMaxSpawnDist, 650.0, 500.0, 10000.0);
    g_fMaxFlowDiff = FiniteSetting(g_cvMaxFlowDiff, 800.0, 200.0, 10000.0);
    g_iNumGroups = g_cvNumGroups.IntValue;
    if (g_iNumGroups < 1) g_iNumGroups = 1;
    if (g_iNumGroups > 100) g_iNumGroups = 100;

    if (g_cvReclaimDeadSIBots != null) g_bReclaimDeadSIBots = g_cvReclaimDeadSIBots.BoolValue;
    if (g_cvReclaimTimeout != null) g_fReclaimTimeout = FiniteSetting(g_cvReclaimTimeout, 0.5, 0.05, 2.0);
    if (g_cvRetryBackoffSec != null) g_fRetryBackoffSec = FiniteSetting(g_cvRetryBackoffSec, 0.0, 0.0, 2.0);
    if (g_cvSlotMaxFails != null) g_iSlotMaxFails = g_cvSlotMaxFails.IntValue;
    if (g_iSlotMaxFails < 0) g_iSlotMaxFails = 0;
    if (!g_bReclaimDeadSIBots) ResetDeadBotKickWait();
    g_bDiagDeadBotExp = false;
}

void Reset()
{
    FinishWave("cancelled by Reset");
    ResetDeadBotKickWait();
    g_iWaveGeneration++;
    delete g_hPrefetch;
    g_bPrefetchActive = false;
    g_iPrefetchNavCount = 0;
    delete g_hFirstSpawnTimer;
    delete g_hMapSyncTimer;
    g_fNextCleanup = 0.0;
    g_bIsRoundLive = false;
    g_bSpawnLogicStarted = false;
    g_bCanSpawn = false;
    delete g_hMasterSpawnTimer;
    g_hMasterSpawnTimer = null;
    delete g_hSpawnCandidateList;
    g_hSpawnCandidateList = null;

    for (int i = 1; i <= MaxClients; i++)
    {
        ClearOwned(i);
    }
    PrintToServer("[AdvSpawn] Plugin state has been reset for the new round.");
}

public void OnRoundIsLive()
{
    if (!g_bReadyUpExists)
    {
        return;
    }
    
    PrintToServer("[AdvSpawn] Signal 'OnRoundIsLive' received from Ready-Up. Waiting for formal safe-area leave event.");
    g_bIsRoundLive = true;
    ApplyRuntimeOverrides();
}

int GetSurvivorCount()
{
    int iCount = 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) && !IsPlayerIncapacitated(i))
        {
            iCount++;
        }
    }
    return iCount;
}

int GetAllSpecialsTotal()
{
    int iCount = 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsValidSpecialInfected(i))
        {
            iCount++;
        }
    }
    return iCount;
}

int GetSafeZombieClass(int entity)
{
    if (!IsValidSpecialInfected(entity)) return 0;
    
    return GetEntProp(entity, Prop_Send, "m_zombieClass");
}

bool IsValidSpawnPosition(float pos[3], int zombieClass)
{
    if (IsVectorZero(pos)) return false;

    Diag_LeafBegin(DIAG_LEAF_HULL_TRACE);
    int traces = 1;
    if (WillStuck(pos))
    {
        Diag_LeafEnd(DIAG_LEAF_HULL_TRACE, traces);
        Diag_RecordHullTraces(traces);
        return false;
    }
    
    switch (zombieClass)
    {
        case HUNTER, JOCKEY:
        {
            float checkPos[3];
            checkPos[0] = pos[0];
            checkPos[1] = pos[1];
            checkPos[2] = pos[2] + 50.0;
            traces++;
            if (WillStuck(checkPos))
            {
                Diag_LeafEnd(DIAG_LEAF_HULL_TRACE, traces);
                Diag_RecordHullTraces(traces);
                return false;
            }
        }
        case SPITTER:
        {
            float checkPos[3];
            checkPos[0] = pos[0];
            checkPos[1] = pos[1];
            checkPos[2] = pos[2] - 18.0;
            traces++;
            Handle trace = TR_TraceRayFilterEx(pos, checkPos, MASK_SOLID, RayType_EndPoint, TraceFilter_IgnorePlayers);
            bool hasGround = TR_DidHit(trace);
            delete trace;
            if (!hasGround)
            {
                Diag_LeafEnd(DIAG_LEAF_HULL_TRACE, traces);
                Diag_RecordHullTraces(traces);
                return false;
            }
        }
    }
    
    Diag_LeafEnd(DIAG_LEAF_HULL_TRACE, traces);
    Diag_RecordHullTraces(traces);
    return true;
}

bool IsValidSpecialInfected(int entity)
{
    if (entity <= 0 || entity > MaxClients) return false;
    if (!IsValidEntity(entity)) return false;
    if (!IsClientInGame(entity) || GetClientTeam(entity) != 3) return false;
    if (!IsPlayerAlive(entity)) return false;
    
    int zombieClass = GetEntProp(entity, Prop_Send, "m_zombieClass");
    return (zombieClass >= 1 && zombieClass < SI_CLASS_SIZE
        && GetEntProp(entity, Prop_Send, "m_isGhost") == 0);
}

bool IsValidFlags(int flags, bool bFinaleArea)
{
    if (flags & (TERROR_NAV_CHECKPOINT | TERROR_NAV_RESCUE_CLOSET | TERROR_NAV_RESCUE_VEHICLE))
    {
        return false;
    }

    if (bFinaleArea && (flags & TERROR_NAV_FINALE) == 0)
    {
        return false;
    }

    return true;
}

bool WillStuck(float pos[3])
{
    float mins[3] = {-16.0, -16.0, 0.0};
    float maxs[3] = {16.0, 16.0, 72.0};

    Handle trace = TR_TraceHullFilterEx(pos, pos, mins, maxs, MASK_PLAYERSOLID, TraceFilter_IgnorePlayers);
    bool stuck = TR_DidHit(trace);
    delete trace;
    return stuck;
}

bool IsPositionVisibleToClient(const float targetPos[3], int client)
{
    Diag_LeafBegin(DIAG_LEAF_VIS_TRACE);
    float clientEyePos[3];
    clientEyePos = g_fSurvivorEye[client];

    float z_offsets[3] = { 72.0, 60.0, 10.0 };
    int rays = 0;

    for (int i = 0; i < 3; i++)
    {
        float compensatedTargetPos[3];
        compensatedTargetPos = targetPos;
        compensatedTargetPos[2] += z_offsets[i];

        rays++;
        Handle trace = TR_TraceRayFilterEx(clientEyePos, compensatedTargetPos, MASK_SOLID_BRUSHONLY, RayType_EndPoint, TraceFilter_IgnorePlayers);

        if (!TR_DidHit(trace))
        {
            delete trace;
            Diag_LeafEnd(DIAG_LEAF_VIS_TRACE, rays);
            Diag_RecordVisRays(rays, true);
            return true; 
        }

        delete trace;
    }

    Diag_LeafEnd(DIAG_LEAF_VIS_TRACE, rays);
    Diag_RecordVisRays(rays, false);
    return false;
}

void GetZombieClassName(int zombieClass, char[] buffer, int maxlen) {
    switch(zombieClass) {
        case 1: {strcopy(buffer, maxlen, "Smoker");}
        case 2: {strcopy(buffer, maxlen, "Boomer");}
        case 3: {strcopy(buffer, maxlen, "Hunter");}
        case 4: {strcopy(buffer, maxlen, "Spitter");}
        case 5: {strcopy(buffer, maxlen, "Jockey");}
        case 6: {strcopy(buffer, maxlen, "Charger");}
        case 7: {strcopy(buffer, maxlen, "Witch");}
        case 8: {strcopy(buffer, maxlen, "Tank");}
        default: {strcopy(buffer, maxlen, "Unknown");}
    }
}

stock int GetAliveSurvivors(int survivors[MAXPLAYERS+1])
{
    int count = 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && GetClientTeam(i) == 2 && IsPlayerAlive(i) && !IsPlayerIncapacitated(i))
        {
            survivors[count++] = i;
        }
    }
    return count;
}

stock bool IsPlayerIncapacitated(int client)
{
    return GetEntProp(client, Prop_Send, "m_isIncapacitated") != 0
        || GetEntProp(client, Prop_Send, "m_isHangingFromLedge") != 0;
}

stock bool IsVectorZero(const float vec[3])
{
    return vec[0] == 0.0 && vec[1] == 0.0 && vec[2] == 0.0;
}

public bool TraceFilter_IgnorePlayers(int entity, int contentsMask)
{
    return !(entity > 0 && entity <= MaxClients); 
}

int CountClass(int zombieClass)
{
    int count = 0;
    for (int i = 1; i <= MaxClients; i++)
        if (IsValidSpecialInfected(i) && GetSafeZombieClass(i) == zombieClass) count++;
    return count;
}

public void OnClientDisconnect(int client)
{
    ClearOwned(client);
}

public void OnPluginEnd()
{
    Reset();
    if (g_bDiagEnabled)
    {
        Diag_EmitSessionReport("plugin_end");
        EmitFix1Summary("plugin_end");
    }
    Diag_Shutdown();
    delete g_hSDKFindRandomSpot;
}

// test12: derived per-wave strategy; never writes shared director range CVars.
void MaybeExpand(float now)
{
    if (g_iSurvivors == 0 || GetSurvivorCount() == 0)
    { g_fNoSafeSince = -1.0; return; }
    float ceiling = FiniteSetting(g_cvExpandCeiling, 1650.0, 0.0, 10000.0);
    if (ceiling <= g_fWaveBaseRange || g_fEffectiveRange >= ceiling)
    { strcopy(g_sSearchPhase, sizeof(g_sSearchPhase), "ceiling/disabled"); return; }
    if (g_fNoSafeSince < 0.0) g_fNoSafeSince = now;
    if (now - g_fNoSafeSince < FiniteSetting(g_cvExpandWait, 0.35, 0.1, 3600.0)) return;
    g_fEffectiveRange += FiniteSetting(g_cvExpandStep, 250.0, 1.0, 10000.0);
    if (g_fEffectiveRange > ceiling) g_fEffectiveRange = ceiling;
    g_fEffectiveFlow = g_fWaveBaseFlow + g_fEffectiveRange - g_fWaveBaseRange;
    g_iExpansionSteps++;
    g_fNoSafeSince = now;
    strcopy(g_sSearchPhase, sizeof(g_sSearchPhase), "no safe candidate");
    g_iStageNavVisited = 0;
    g_iStageEngineCalls = 0;
    if (!g_bDiagLowLog)
    {
        LogMessage("[test12] expand=%d range=%.0f flow=%.0f reason=%s", g_iExpansionSteps,
            g_fEffectiveRange, g_fEffectiveFlow, g_sSearchPhase);
    }
}

bool PendingSame(int slot)
{
    if (g_iPendingUserId[slot] == 0 || g_iPendingGeneration[slot] != g_iWaveGeneration) return false;
    int client = GetClientOfUserId(g_iPendingUserId[slot]);
    return client > 0 && IsClientInGame(client) && EntRefToEntIndex(g_iPendingRef[slot]) == client
        && GetClientTeam(client) == 3 && GetEntProp(client, Prop_Send, "m_zombieClass") == g_iPendingClass[slot];
}

void CancelPending(int slot)
{
    if (PendingSame(slot))
    {
        int client = GetClientOfUserId(g_iPendingUserId[slot]);
        if (IsPlayerAlive(client))
        {
            g_bCancellingPending = true;
            ForcePlayerSuicide(client);
            g_bCancellingPending = false;
        }
    }
    g_iPendingUserId[slot] = 0;
    g_iPendingRef[slot] = INVALID_ENT_REFERENCE;
    g_bPendingKilled[slot] = false;
}

void ResolvePending()
{
    float now = GetEngineTime();
    for (int slot = 0; slot < g_iWaveTarget; slot++)
    {
        if (g_iPendingUserId[slot] == 0) continue;
        int client = GetClientOfUserId(g_iPendingUserId[slot]);
        bool killedInCombat = g_bPendingKilled[slot] || (PendingSame(slot) && !IsPlayerAlive(client));

        if (!killedInCombat && now < g_fValidateAt[slot])
        {
            continue;
        }

        if (killedInCombat)
        {
            g_iKilledAfterSpawn++;
            g_iSlotState[slot] = SLOT_KILLED_AFTER_SPAWN;
            if (!g_bDiagLowLog)
            {
                LogMessage("[test12-burst] wave=%d phase=killed_after_spawn slot=%d class=%d killed_after_spawn=%d verified=%d/%d",
                    g_iWaveGeneration, slot, g_iPendingClass[slot], g_iKilledAfterSpawn, g_iVerified, g_iWaveTarget);
            }
            g_iPendingUserId[slot] = 0;
            g_iPendingRef[slot] = INVALID_ENT_REFERENCE;
            g_bPendingKilled[slot] = false;
            continue;
        }

        if (PendingSame(slot) && IsValidSpecialInfected(client)
            && Occupied() <= g_iMaxSILimit && Occupied(g_iPendingClass[slot]) <= g_iSpecialLimit[g_iPendingClass[slot]])
        {
            g_bMark[client] = true;
            g_iOwnedUserId[client] = g_iPendingUserId[slot];
            g_iOwnedRef[client] = g_iPendingRef[slot];
            RefreshProgress(client, now);
            g_fFarSince[client] = -1.0;
            g_iVerified++;
            if (!g_bDiagLowLog)
            {
                LogMessage("[test12-burst] wave=%d phase=verified slot=%d class=%d verified=%d/%d",
                    g_iWaveGeneration, slot, g_iPendingClass[slot], g_iVerified, g_iWaveTarget);
            }
            g_iSlotState[slot] = SLOT_VERIFIED;
            g_iPendingUserId[slot] = 0;
            g_iPendingRef[slot] = INVALID_ENT_REFERENCE;
            g_bPendingKilled[slot] = false;
        }
        else
        {
            g_iCreateFailCalls++;
            Diag_SpawnProbePostVerifyFail();
            if (!g_bSlotCreateFailed[slot])
            {
                g_bSlotCreateFailed[slot] = true;
                g_iWaveFailures++;
            }
            strcopy(g_sFailReason, sizeof(g_sFailReason), "pending entity/ghost/cap verification failed");
            Diag_ClearSlotActual(slot);
            CancelPending(slot);
            if (IsRetryControlActive())
            {
                g_iSlotCreateFails[slot]++;
            }
            bool hitMaxFails = (IsRetryControlActive() && g_iSlotMaxFails > 0 && g_iSlotCreateFails[slot] >= g_iSlotMaxFails);
            if (!hitMaxFails && g_iWaveState == 2 && now < g_fReleaseDeadline && now < g_fTotalDeadline)
            {
                g_iWaveRemaining++;
                g_iSlotState[slot] = SLOT_UNPREPARED;
                g_bSlotHasPoint[slot] = false;
                g_bSlotBorrowed[slot] = false;
                g_bSlotOverlap[slot] = false;
                g_bSlotRetainedOnFail[slot] = false;
                if (IsRetryControlActive() && g_fRetryBackoffSec > 0.0)
                {
                    int shift = g_iSlotCreateFails[slot] - 1;
                    if (shift < 0) shift = 0;
                    if (shift > 2) shift = 2;
                    g_fSlotRetryAfter[slot] = now + g_fRetryBackoffSec * float(1 << shift);
                }
            }
            else
            {
                g_iSlotState[slot] = SLOT_CREATE_FAILED;
                g_bSlotHasPoint[slot] = false;
                g_bSlotBorrowed[slot] = false;
                g_bSlotOverlap[slot] = false;
                g_bSlotRetainedOnFail[slot] = false;
                g_fSlotRetryAfter[slot] = 0.0;
                if (hitMaxFails) g_iFix1RetrySlotTerminals++;
            }
        }
    }
}


void ClearOwned(int client)
{
    g_bMark[client] = false;
    g_iOwnedUserId[client] = 0;
    g_iOwnedRef[client] = INVALID_ENT_REFERENCE;
    g_fSpecialActionTime[client] = 0.0;
    g_fStationarySince[client] = 0.0;
    g_fInvisibleSince[client] = -1.0;
    g_fFarSince[client] = -1.0;
    g_fFarClosestDist[client] = 0.0;
    g_fAbilityUntil[client] = 0.0;
    g_bProgressFlow[client] = false;
    g_fProgressFlow[client] = 0.0;
    g_fProgressPos[client][0] = g_fProgressPos[client][1] = g_fProgressPos[client][2] = 0.0;
    g_fAnchorPos[client][0] = g_fAnchorPos[client][1] = g_fAnchorPos[client][2] = 0.0;
}

bool OwnedValid(int client)
{
    return g_bMark[client] && IsValidSpecialInfected(client)
        && GetClientUserId(client) == g_iOwnedUserId[client]
        && EntRefToEntIndex(g_iOwnedRef[client]) == client;
}

void RefreshProgressMacroOnly(int client, const float pos[3], bool flowValid, float flow, float now)
{
    g_fSpecialActionTime[client] = now;
    g_fProgressPos[client] = pos;
    g_bProgressFlow[client] = flowValid;
    g_fProgressFlow[client] = flowValid ? flow : 0.0;
}

void RefreshProgress(int client, float now)
{
    float pos[3];
    GetClientAbsOrigin(client, pos);
    g_fAnchorPos[client] = pos;
    g_fStationarySince[client] = now;
    bool flowValid = GetFeatureStatus(FeatureType_Native, "L4D2Direct_GetFlowDistance") == FeatureStatus_Available;
    float flow = flowValid ? L4D2Direct_GetFlowDistance(client) : -1.0;
    flowValid = flowValid && flow >= 0.0 && flow == flow && flow < 1.0e30;
    RefreshProgressMacroOnly(client, pos, flowValid, flow, now);
}

bool BoolProp(int entity, const char[] prop)
{
    return HasEntProp(entity, Prop_Send, prop) && GetEntProp(entity, Prop_Send, prop) != 0;
}

bool IsBusy(int client)
{
    static const char victims[][] = {"m_tongueVictim", "m_pounceVictim", "m_jockeyVictim", "m_carryVictim", "m_pummelVictim"};
    for (int i = 0; i < sizeof(victims); i++)
        if (HasEntProp(client, Prop_Send, victims[i]) && GetEntPropEnt(client, Prop_Send, victims[i]) > 0) return true;
    if (BoolProp(client, "m_isAttemptingToPounce") || BoolProp(client, "m_isLunging")) return true;
    int ability = HasEntProp(client, Prop_Send, "m_customAbility") ? GetEntPropEnt(client, Prop_Send, "m_customAbility") : -1;
    if (ability > MaxClients && IsValidEntity(ability))
        if (BoolProp(ability, "m_isCharging") || BoolProp(ability, "m_isLunging")
            || BoolProp(ability, "m_isSpraying")) return true;
    return false;
}

void ObserveOwnedProtection()
{
    float now = GetEngineTime();
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!g_bMark[i] || !OwnedValid(i) || !IsBusy(i)) continue;
        g_fAbilityUntil[i] = now + 3.0;
        g_fSpecialActionTime[i] = now;
        g_fStationarySince[i] = now;
        g_fInvisibleSince[i] = -1.0;
        g_fFarSince[i] = -1.0;
    }
}

float FiniteSetting(ConVar cv, float fallback, float minimum, float maximum)
{
    float value = cv.FloatValue;
    if (value != value || FloatAbs(value) >= 1.0e30) return fallback;
    if (value < minimum) return minimum;
    if (value > maximum) return maximum;
    return value;
}

// ====================================================================================================
// >> QUICK ADJUSTMENT COMMANDS, MULTI-BACKEND VOTING & IN-MEMORY OVERRIDES
// ====================================================================================================

public void Frame_ApplyRuntimeOverrides(any data)
{
    ApplyRuntimeOverrides();
}

/**
 * @brief Syncs cached effective settings and native z_max_player_zombies without mutating
 * the plugin's own ConVars, preserving raw CFG/CVar values for inspection and !si reset.
 * Overrides live in plugin memory: preserved across map changes, cleared on !si reset, plugin reload, or server restart.
 */
void ApplyRuntimeOverrides()
{
    GetCvars();
    SyncMaxSpecialsCvar();
}

bool HasAnyRuntimeOverride()
{
    if (g_bOverrideMaxSI || g_bOverrideSpawnTime) return true;
    for (int c = 1; c < SI_CLASS_SIZE; c++)
    {
        if (g_bOverrideClassLimit[c]) return true;
    }
    return false;
}

int GetClassLimitSum()
{
    int sum = 0;
    for (int c = 1; c < SI_CLASS_SIZE; c++)
    {
        if (g_iSpecialLimit[c] > 0) sum += g_iSpecialLimit[c];
    }
    return sum;
}

void FormatSpawnSeconds(float seconds, char[] buffer, int maxlen)
{
    int rounded = RoundToNearest(seconds);
    if (FloatAbs(seconds - float(rounded)) < 0.05)
    {
        FormatEx(buffer, maxlen, "%d", rounded);
    }
    else
    {
        FormatEx(buffer, maxlen, "%.1f", seconds);
    }
}

void FormatClassLimitsSummary(char[] buffer, int maxlen)
{
    FormatEx(buffer, maxlen, "Smoker:%d Boomer:%d Hunter:%d Spitter:%d Jockey:%d Charger:%d",
        g_iSpecialLimit[SMOKER], g_iSpecialLimit[BOOMER], g_iSpecialLimit[HUNTER],
        g_iSpecialLimit[SPITTER], g_iSpecialLimit[JOCKEY], g_iSpecialLimit[CHARGER]);
}

void FormatRawCvarSummary(char[] buffer, int maxlen)
{
    char sRawTime[16];
    float rawSpawnTime = FiniteSetting(g_cvSpawnTime, 15.0, 1.0, 3600.0);
    FormatSpawnSeconds(rawSpawnTime, sRawTime, sizeof(sRawTime));
    FormatEx(buffer, maxlen, "%d特 %s秒 (S:%d B:%d H:%d Sp:%d J:%d C:%d)",
        g_cvMaxSILimit.IntValue, sRawTime,
        g_cvSpecialLimit[SMOKER].IntValue, g_cvSpecialLimit[BOOMER].IntValue,
        g_cvSpecialLimit[HUNTER].IntValue, g_cvSpecialLimit[SPITTER].IntValue,
        g_cvSpecialLimit[JOCKEY].IntValue, g_cvSpecialLimit[CHARGER].IntValue);
}

bool IsClientQuickAdmin(int client)
{
    if (client == 0) return true;
    if (client < 1 || client > MaxClients || !IsClientInGame(client)) return false;
    return CheckCommandAccess(client, "sm_admin", ADMFLAG_GENERIC);
}

void ReplyQuickMsg(int client, const char[] plainMsg, const char[] chatMsg)
{
    if (client == 0)
    {
        PrintToServer("%s", plainMsg);
        return;
    }
    if (IsClientInGame(client))
    {
        PrintToChat(client, "%s", chatMsg);
        if (GetCmdReplySource() == SM_REPLY_TO_CONSOLE)
        {
            PrintToConsole(client, "%s", plainMsg);
        }
    }
}

bool ParseBoundedNonNegInt(const char[] str, int maxAllowed, int &outVal)
{
    int len = strlen(str);
    if (len == 0 || len > MAX_CMD_ARG_CHARS || maxAllowed < 0) return false;
    int i = 0;
    if (str[0] == '+')
    {
        if (len == 1) return false;
        i = 1;
    }
    else if (str[0] == '-')
    {
        return false;
    }

    int val = 0;
    for (; i < len; i++)
    {
        if (str[i] < '0' || str[i] > '9') return false;
        int digit = str[i] - '0';
        if (digit > maxAllowed || val > (maxAllowed - digit) / 10) return false;
        val = val * 10 + digit;
    }
    outVal = val;
    return true;
}

bool ParseBoundedSpawnTime(const char[] str, float minAllowed, float maxAllowed, float &outVal)
{
    int len = strlen(str);
    if (len == 0 || len > MAX_CMD_ARG_CHARS) return false;
    int i = 0, digits = 0, fracDigits = 0, dots = 0, intPart = 0;
    const int kMaxIntBeforeDot = 1000;
    if (str[0] == '+')
    {
        if (len == 1) return false;
        i = 1;
    }
    else if (str[0] == '-')
    {
        return false;
    }

    for (; i < len; i++)
    {
        if (str[i] == '.')
        {
            if (++dots > 1) return false;
        }
        else if (str[i] >= '0' && str[i] <= '9')
        {
            int digit = str[i] - '0';
            digits++;
            if (dots == 0)
            {
                if (intPart > (kMaxIntBeforeDot - digit) / 10) return false;
                intPart = intPart * 10 + digit;
            }
            else if (++fracDigits > 4)
            {
                return false;
            }
        }
        else
        {
            return false;
        }
    }
    if (digits == 0) return false;
    float parsed = StringToFloat(str);
    if (parsed != parsed || parsed < minAllowed || parsed > maxAllowed) return false;
    outVal = parsed;
    return true;
}

void PrintCurrentSIConfig(int client)
{
    char sTime[16], sClasses[128], sRaw[128];
    char plain1[256], chat1[256], plain2[256], chat2[256], plain3[256], chat3[256];
    FormatSpawnSeconds(g_fSpawnTime, sTime, sizeof(sTime));
    FormatClassLimitsSummary(sClasses, sizeof(sClasses));
    FormatRawCvarSummary(sRaw, sizeof(sRaw));
    bool overridden = HasAnyRuntimeOverride();

    FormatEx(plain1, sizeof(plain1), "[SI] 实际生效: %d特 %s秒 | 运行时覆盖: %s",
        g_iMaxSILimit, sTime,
        overridden ? "开启 (换图保持; 插件重载/重启或 !si reset 恢复)" : "关闭 (跟随CVar配置)");
    FormatEx(chat1, sizeof(chat1), "\x04[SI]\x01 实际生效: \x05%d特 %s秒\x01 | 运行时覆盖: %s",
        g_iMaxSILimit, sTime,
        overridden ? "\x03开启\x01 (换图保持; 重载/重启或 \x05!si reset\x01 恢复)" : "\x03关闭\x01 (跟随CVar配置)");

    FormatEx(plain2, sizeof(plain2), "[SI] 生效职业: %s | 原始CVar: %s", sClasses, sRaw);
    FormatEx(chat2, sizeof(chat2), "\x04[SI]\x01 生效职业: %s | 原始CVar: \x05%s", sClasses, sRaw);

    FormatEx(plain3, sizeof(plain3), "[SI] 用法: !si <总数> [秒数] | !si reset | !smoker !boomer !hunter !spitter !jockey !charger <上限>");
    FormatEx(chat3, sizeof(chat3), "\x04[SI]\x01 用法: \x05!si <总数> [秒数]\x01 | \x05!si reset\x01 | \x05!smoker !boomer !hunter !spitter !jockey !charger <上限>");

    ReplyQuickMsg(client, plain1, chat1);
    ReplyQuickMsg(client, plain2, chat2);
    ReplyQuickMsg(client, plain3, chat3);
}

public Action Cmd_QuickSI(int client, int args)
{
    if (args == 0)
    {
        PrintCurrentSIConfig(client);
        return Plugin_Handled;
    }

    if (args > 2)
    {
        ReplyQuickMsg(client,
            "[SI] 参数过多: 用法为 !si [总数] [秒数] 或 !si reset（最多 2 个参数）。",
            "\x04[SI]\x01 参数过多: 用法为 \x05!si [总数] [秒数]\x01 或 \x05!si reset\x01（最多 2 个参数）。");
        return Plugin_Handled;
    }

    char sArg1[64];
    GetCmdArg(1, sArg1, sizeof(sArg1));

    if (StrEqual(sArg1, "reset", false))
    {
        if (args > 1)
        {
            ReplyQuickMsg(client,
                "[SI] 参数过多: 用法为 !si reset（无需附加参数）。",
                "\x04[SI]\x01 参数过多: 用法为 \x05!si reset\x01（无需附加参数）。");
            return Plugin_Handled;
        }

        if (IsClientQuickAdmin(client))
        {
            char actor[64];
            if (client == 0) strcopy(actor, sizeof(actor), "控制台");
            else FormatEx(actor, sizeof(actor), "管理员 %N", client);
            CommitResetOverrides(actor, false, 0, 0);
            return Plugin_Handled;
        }

        if (!HasAnyRuntimeOverride())
        {
            ReplyQuickMsg(client,
                "[SI] 当前未启用运行时覆盖（已跟随原始 CVar 配置），无需发起重置投票。",
                "\x04[SI]\x01 当前未启用运行时覆盖（已跟随原始 CVar 配置），无需发起重置投票。");
            return Plugin_Handled;
        }

        StartQuickVote_Reset(client);
        return Plugin_Handled;
    }

    int targetMaxSI = 0;
    if (!ParseBoundedNonNegInt(sArg1, MAX_QUICK_SI_LIMIT, targetMaxSI))
    {
        char plain[192], chat[192];
        FormatEx(plain, sizeof(plain), "[SI] 参数无效: 特感总上限需为 0 ~ %d 的整数，或使用 !si reset。示例: !si 6 15", MAX_QUICK_SI_LIMIT);
        FormatEx(chat, sizeof(chat), "\x04[SI]\x01 参数无效: 特感总上限需为 \x050 ~ %d\x01 的整数，或使用 \x05!si reset\x01。示例: \x05!si 6 15", MAX_QUICK_SI_LIMIT);
        ReplyQuickMsg(client, plain, chat);
        return Plugin_Handled;
    }

    bool changeTime = false;
    float targetTime = g_fSpawnTime;
    if (args == 2)
    {
        char sArg2[64];
        GetCmdArg(2, sArg2, sizeof(sArg2));
        if (!ParseBoundedSpawnTime(sArg2, MIN_QUICK_SPAWN_TIME, MAX_QUICK_SPAWN_TIME, targetTime))
        {
            char plain[192], chat[192];
            FormatEx(plain, sizeof(plain), "[SI] 参数无效: 刷新间隔需在 %.0f ~ %.0f 秒之间。示例: !si 6 15", MIN_QUICK_SPAWN_TIME, MAX_QUICK_SPAWN_TIME);
            FormatEx(chat, sizeof(chat), "\x04[SI]\x01 参数无效: 刷新间隔需在 \x05%.0f ~ %.0f\x01 秒之间。示例: \x05!si 6 15", MIN_QUICK_SPAWN_TIME, MAX_QUICK_SPAWN_TIME);
            ReplyQuickMsg(client, plain, chat);
            return Plugin_Handled;
        }
        changeTime = true;
    }

    if (IsClientQuickAdmin(client))
    {
        char actor[64];
        if (client == 0) strcopy(actor, sizeof(actor), "控制台");
        else FormatEx(actor, sizeof(actor), "管理员 %N", client);
        CommitSISettings(targetMaxSI, changeTime, targetTime, actor, false, 0, 0);
        return Plugin_Handled;
    }

    if (targetMaxSI == g_iMaxSILimit && (!changeTime || FloatAbs(targetTime - g_fSpawnTime) < 0.05) && GetClassLimitSum() >= targetMaxSI)
    {
        ReplyQuickMsg(client, "[SI] 当前实际生效配置已是该数值，无需发起投票。", "\x04[SI]\x01 当前实际生效配置已是该数值，无需发起投票。");
        return Plugin_Handled;
    }

    StartQuickVote_SI(client, targetMaxSI, changeTime, targetTime);
    return Plugin_Handled;
}

public Action Cmd_QuickSmoker(int client, int args)  { return HandleQuickClassCommand(client, args, SMOKER,  "!smoker"); }
public Action Cmd_QuickBoomer(int client, int args)  { return HandleQuickClassCommand(client, args, BOOMER,  "!boomer"); }
public Action Cmd_QuickHunter(int client, int args)  { return HandleQuickClassCommand(client, args, HUNTER,  "!hunter"); }
public Action Cmd_QuickSpitter(int client, int args) { return HandleQuickClassCommand(client, args, SPITTER, "!spitter"); }
public Action Cmd_QuickJockey(int client, int args)  { return HandleQuickClassCommand(client, args, JOCKEY,  "!jockey"); }
public Action Cmd_QuickCharger(int client, int args) { return HandleQuickClassCommand(client, args, CHARGER, "!charger"); }

Action HandleQuickClassCommand(int client, int args, int zombieClass, const char[] cmdName)
{
    char sClass[24];
    GetZombieClassName(zombieClass, sClass, sizeof(sClass));

    if (args == 0)
    {
        char sTime[16], plain[224], chat[224];
        FormatSpawnSeconds(g_fSpawnTime, sTime, sizeof(sTime));
        int rawVal = g_cvSpecialLimit[zombieClass].IntValue;
        bool classOverridden = g_bOverrideClassLimit[zombieClass];
        FormatEx(plain, sizeof(plain), "[SI] %s 生效上限: %d | 原始CVar: %d | 运行时覆盖: %s (全局生效: %d特 %s秒 | 用法: %s <数量>)",
            sClass, g_iSpecialLimit[zombieClass], rawVal, classOverridden ? "是" : "否", g_iMaxSILimit, sTime, cmdName);
        FormatEx(chat, sizeof(chat), "\x04[SI]\x01 \x05%s\x01 生效上限: \x05%d\x01 | 原始CVar: \x05%d\x01 | 运行时覆盖: \x03%s\x01 (全局: %d特 %s秒 | 用法: \x05%s <数量>\x01)",
            sClass, g_iSpecialLimit[zombieClass], rawVal, classOverridden ? "是" : "否", g_iMaxSILimit, sTime, cmdName);
        ReplyQuickMsg(client, plain, chat);
        return Plugin_Handled;
    }

    if (args > 1)
    {
        char plain[160], chat[160];
        FormatEx(plain, sizeof(plain), "[SI] 参数过多: 用法为 %s <数量>（最多 1 个参数）。", cmdName);
        FormatEx(chat, sizeof(chat), "\x04[SI]\x01 参数过多: 用法为 \x05%s <数量>\x01（最多 1 个参数）。", cmdName);
        ReplyQuickMsg(client, plain, chat);
        return Plugin_Handled;
    }

    char sArg1[64];
    GetCmdArg(1, sArg1, sizeof(sArg1));
    int targetLimit = 0;
    if (!ParseBoundedNonNegInt(sArg1, MAX_QUICK_SI_LIMIT, targetLimit))
    {
        char plain[160], chat[160];
        FormatEx(plain, sizeof(plain), "[SI] 参数无效: %s 上限需为 0 ~ %d 的整数。示例: %s 2", sClass, MAX_QUICK_SI_LIMIT, cmdName);
        FormatEx(chat, sizeof(chat), "\x04[SI]\x01 参数无效: \x05%s\x01 上限需为 \x050 ~ %d\x01 的整数。示例: \x05%s 2", sClass, MAX_QUICK_SI_LIMIT, cmdName);
        ReplyQuickMsg(client, plain, chat);
        return Plugin_Handled;
    }

    if (IsClientQuickAdmin(client))
    {
        char actor[64];
        if (client == 0) strcopy(actor, sizeof(actor), "控制台");
        else FormatEx(actor, sizeof(actor), "管理员 %N", client);
        CommitClassLimit(zombieClass, targetLimit, actor, false, 0, 0);
        return Plugin_Handled;
    }

    if (targetLimit == g_iSpecialLimit[zombieClass])
    {
        char plain[128], chat[128];
        FormatEx(plain, sizeof(plain), "[SI] 当前 %s 生效上限已是 %d，无需发起投票。", sClass, targetLimit);
        FormatEx(chat, sizeof(chat), "\x04[SI]\x01 当前 \x05%s\x01 生效上限已是 \x05%d\x01，无需发起投票。", sClass, targetLimit);
        ReplyQuickMsg(client, plain, chat);
        return Plugin_Handled;
    }

    StartQuickVote_Class(client, zombieClass, targetLimit);
    return Plugin_Handled;
}

void InvalidateActiveVoteByAdmin(const char[] actor)
{
    if (!g_PendingVote.active)
    {
        return;
    }

    int oldBackend = g_PendingVote.backend;
    char oldSummary[128];
    strcopy(oldSummary, sizeof(oldSummary), g_PendingVote.summary);

    g_PendingVote.superseded = true;
    g_PendingVote.active = false;
    g_PendingVote.backend = VOTE_BACKEND_NONE;
    delete g_hVoteWatchdogTimer;

    LogMessage("[AdvSpawn] Pending vote (%s) invalidated due to direct config update by %s.", oldSummary, actor);
    PrintToChatAll("\x04[SI]\x01 因 \x03%s\x01 直接更新了配置，先前进行中的投票已作废: %s", actor, oldSummary);

    if (oldBackend == VOTE_BACKEND_BUILTIN
        && GetFeatureStatus(FeatureType_Native, "IsBuiltinVoteInProgress") == FeatureStatus_Available
        && IsBuiltinVoteInProgress()
        && GetFeatureStatus(FeatureType_Native, "CancelBuiltinVote") == FeatureStatus_Available)
    {
        CancelBuiltinVote();
    }
    else if (oldBackend == VOTE_BACKEND_SMMENU && IsVoteInProgress())
    {
        CancelVote();
    }
}

void AbortActiveVoteOnBackendUnload(const char[] backendName)
{
    char oldSummary[128];
    strcopy(oldSummary, sizeof(oldSummary), g_PendingVote.summary);

    g_PendingVote.superseded = true;
    g_PendingVote.active = false;
    g_PendingVote.backend = VOTE_BACKEND_NONE;
    g_PendingVote.smVote = null;
    delete g_hVoteWatchdogTimer;
    g_iVoteGeneration++;

    LogMessage("[AdvSpawn] Vote backend '%s' unloaded mid-vote; invalidated pending proposal (%s).", backendName, oldSummary);
    PrintToChatAll("\x04[SI]\x01 投票组件 (%s) 已卸载，当前投票已作废: %s", backendName, oldSummary);
}

public Action Timer_VoteWatchdog(Handle timer, any gen)
{
    if (timer == g_hVoteWatchdogTimer)
    {
        g_hVoteWatchdogTimer = null;
    }
    if (!g_PendingVote.active || g_PendingVote.generation != view_as<int>(gen))
    {
        return Plugin_Stop;
    }

    char staleSummary[128];
    strcopy(staleSummary, sizeof(staleSummary), g_PendingVote.summary);
    g_PendingVote.superseded = true;
    g_PendingVote.active = false;
    g_PendingVote.backend = VOTE_BACKEND_NONE;
    g_PendingVote.builtinVote = null;
    g_PendingVote.smVote = null;
    g_iVoteGeneration++;

    LogMessage("[AdvSpawn] Vote watchdog expired for generation %d (%s); resetting active vote lock.", view_as<int>(gen), staleSummary);
    PrintToChatAll("\x04[SI]\x01 投票超时未收到结束回调，已自动重置投票状态: %s", staleSummary);
    return Plugin_Stop;
}

void CommitSISettings(int targetMaxSI, bool changeSpawnTime, float targetSpawnTime, const char[] actor, bool fromVote, int yesVotes, int noVotes)
{
    g_iConfigRevision++;
    if (!fromVote)
    {
        InvalidateActiveVoteByAdmin(actor);
    }

    float prevSpawnTime = g_fSpawnTime;
    g_bOverrideMaxSI = true;
    g_iOverrideMaxSI = targetMaxSI;
    if (changeSpawnTime)
    {
        g_bOverrideSpawnTime = true;
        g_fOverrideSpawnTime = targetSpawnTime;
    }

    // If sum of per-class limits is below targetMaxSI, auto-raise enabled classes (or all 6 if all were 0)
    // so the requested total SI count can actually spawn without requiring 6 extra class commands.
    GetCvars();
    int oldSum = GetClassLimitSum();
    bool autoRaisedClasses = false;
    if (oldSum < targetMaxSI)
    {
        static const int kRaiseOrder[6] = { HUNTER, JOCKEY, CHARGER, SMOKER, BOOMER, SPITTER };
        bool anyPositive = (oldSum > 0);
        int curSum = oldSum;
        int safety = 0;
        while (curSum < targetMaxSI && safety++ < 200)
        {
            bool progressed = false;
            for (int idx = 0; idx < 6 && curSum < targetMaxSI; idx++)
            {
                int c = kRaiseOrder[idx];
                if (anyPositive && g_iSpecialLimit[c] <= 0) continue;
                if (g_iSpecialLimit[c] >= MAX_QUICK_SI_LIMIT) continue;
                g_iSpecialLimit[c]++;
                g_bOverrideClassLimit[c] = true;
                g_iOverrideClassLimit[c] = g_iSpecialLimit[c];
                curSum++;
                progressed = true;
                autoRaisedClasses = true;
            }
            if (!progressed) break;
        }
    }

    ApplyRuntimeOverrides();
    bool timerRebuilt = false;
    if (changeSpawnTime && g_hMasterSpawnTimer != null && FloatAbs(prevSpawnTime - g_fSpawnTime) > 0.001)
    {
        delete g_hMasterSpawnTimer;
        g_hMasterSpawnTimer = CreateTimer(g_fSpawnTime, MasterSpawnTimer, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
        timerRebuilt = true;
    }

    char sTime[16], sClasses[128];
    FormatSpawnSeconds(g_fSpawnTime, sTime, sizeof(sTime));
    FormatClassLimitsSummary(sClasses, sizeof(sClasses));

    if (fromVote)
    {
        PrintToChatAll("\x04[SI]\x01 投票通过 (\x05赞成 %d\x01 / \x05反对 %d\x01)! 已更新目标为 \x05%d特 %s秒\x01 \x03(换图保持)",
            yesVotes, noVotes, g_iMaxSILimit, sTime);
    }
    else
    {
        PrintToChatAll("\x04[SI]\x01 \x03%s\x01 已更新特感目标为 \x05%d特 %s秒\x01 \x03(换图保持)",
            actor, g_iMaxSILimit, sTime);
    }

    if (autoRaisedClasses)
    {
        PrintToChatAll("\x04[SI]\x01 已同步上调启用职业上限以匹配 %d 特: %s", g_iMaxSILimit, sClasses);
    }
    else
    {
        PrintToChatAll("\x04[SI]\x01 当前职业上限: %s", sClasses);
    }

    if (timerRebuilt)
    {
        PrintToChatAll("\x04[SI]\x01 说明: 现有特感不强制清除；数量调整于后续波次生效，刷新间隔已重新计时。");
    }
    else
    {
        PrintToChatAll("\x04[SI]\x01 说明: 现有特感不强制清除；数量调整于后续波次按容量生效。");
    }

    PrintToServer("[AdvSpawn] Quick SI config applied (rev=%d, by=%s): max_specials=%d, spawn_time=%ss | %s",
        g_iConfigRevision, fromVote ? "vote" : actor, g_iMaxSILimit, sTime, sClasses);
}

void CommitClassLimit(int zombieClass, int targetLimit, const char[] actor, bool fromVote, int yesVotes, int noVotes)
{
    g_iConfigRevision++;
    if (!fromVote)
    {
        InvalidateActiveVoteByAdmin(actor);
    }

    g_bOverrideClassLimit[zombieClass] = true;
    g_iOverrideClassLimit[zombieClass] = targetLimit;
    ApplyRuntimeOverrides();

    char sClass[24], sTime[16], sClasses[128];
    GetZombieClassName(zombieClass, sClass, sizeof(sClass));
    FormatSpawnSeconds(g_fSpawnTime, sTime, sizeof(sTime));
    FormatClassLimitsSummary(sClasses, sizeof(sClasses));

    if (fromVote)
    {
        PrintToChatAll("\x04[SI]\x01 投票通过 (\x05赞成 %d\x01 / \x05反对 %d\x01)! \x05%s\x01 上限已更新为 \x05%d\x01 \x03(换图保持)",
            yesVotes, noVotes, sClass, targetLimit);
    }
    else
    {
        PrintToChatAll("\x04[SI]\x01 \x03%s\x01 已将 \x05%s\x01 上限更新为 \x05%d\x01 \x03(换图保持)",
            actor, sClass, targetLimit);
    }

    PrintToChatAll("\x04[SI]\x01 当前生效: \x05%d特 %s秒\x01 | %s", g_iMaxSILimit, sTime, sClasses);
    PrintToChatAll("\x04[SI]\x01 说明: 现有特感不强制清除；职业上限调整于后续生成生效。");

    int classSum = GetClassLimitSum();
    if (classSum < g_iMaxSILimit)
    {
        PrintToChatAll("\x04[SI]\x01 提示: 当前各职业上限总和为 \x05%d\x01，低于总上限 \x05%d\x01（同屏实际最多刷出 %d 特）。",
            classSum, g_iMaxSILimit, classSum);
    }

    PrintToServer("[AdvSpawn] Quick class limit applied (rev=%d, by=%s): %s=%d (max_specials=%d, spawn_time=%ss)",
        g_iConfigRevision, fromVote ? "vote" : actor, sClass, targetLimit, g_iMaxSILimit, sTime);
}

void CommitResetOverrides(const char[] actor, bool fromVote, int yesVotes, int noVotes)
{
    g_iConfigRevision++;
    if (!fromVote)
    {
        InvalidateActiveVoteByAdmin(actor);
    }

    float prevSpawnTime = g_fSpawnTime;
    g_bOverrideMaxSI = false;
    g_iOverrideMaxSI = 0;
    g_bOverrideSpawnTime = false;
    g_fOverrideSpawnTime = 0.0;
    for (int c = 1; c < SI_CLASS_SIZE; c++)
    {
        g_bOverrideClassLimit[c] = false;
        g_iOverrideClassLimit[c] = 0;
    }

    ApplyRuntimeOverrides();
    bool timerRebuilt = false;
    if (g_hMasterSpawnTimer != null && FloatAbs(prevSpawnTime - g_fSpawnTime) > 0.001)
    {
        delete g_hMasterSpawnTimer;
        g_hMasterSpawnTimer = CreateTimer(g_fSpawnTime, MasterSpawnTimer, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
        timerRebuilt = true;
    }

    char sTime[16], sClasses[128];
    FormatSpawnSeconds(g_fSpawnTime, sTime, sizeof(sTime));
    FormatClassLimitsSummary(sClasses, sizeof(sClasses));

    if (fromVote)
    {
        PrintToChatAll("\x04[SI]\x01 投票通过 (\x05赞成 %d\x01 / \x05反对 %d\x01)! 已清除运行时覆盖，恢复 CVar 配置: \x05%d特 %s秒",
            yesVotes, noVotes, g_iMaxSILimit, sTime);
    }
    else
    {
        PrintToChatAll("\x04[SI]\x01 \x03%s\x01 已清除运行时覆盖，恢复 CVar 配置: \x05%d特 %s秒",
            actor, g_iMaxSILimit, sTime);
    }

    PrintToChatAll("\x04[SI]\x01 当前职业上限: %s", sClasses);
    if (timerRebuilt)
    {
        PrintToChatAll("\x04[SI]\x01 说明: 现有特感不强制清除；后续波次按原配置生效，刷新间隔已重新计时。");
    }
    else
    {
        PrintToChatAll("\x04[SI]\x01 说明: 现有特感不强制清除；后续波次按原配置生效。");
    }

    PrintToServer("[AdvSpawn] Runtime overrides cleared (rev=%d, by=%s): restored max_specials=%d, spawn_time=%ss | %s",
        g_iConfigRevision, fromVote ? "vote" : actor, g_iMaxSILimit, sTime, sClasses);
}

void ApplyPendingVoteProposal(int yesVotes, int noVotes)
{
    if (g_PendingVote.baseRevision != g_iConfigRevision || g_PendingVote.superseded)
    {
        PrintToChatAll("\x04[SI]\x01 投票期间配置已发生变更，旧投票结果不再生效: %s", g_PendingVote.summary);
        return;
    }

    if (g_PendingVote.kind == VOTE_KIND_SI)
    {
        CommitSISettings(g_PendingVote.targetMaxSI, g_PendingVote.changeSpawnTime, g_PendingVote.targetSpawnTime, "投票", true, yesVotes, noVotes);
    }
    else if (g_PendingVote.kind == VOTE_KIND_CLASS)
    {
        CommitClassLimit(g_PendingVote.targetClass, g_PendingVote.targetClassLimit, "投票", true, yesVotes, noVotes);
    }
    else if (g_PendingVote.kind == VOTE_KIND_RESET)
    {
        CommitResetOverrides("投票", true, yesVotes, noVotes);
    }
}

int CollectHumanVoters(int voters[MAXPLAYERS+1])
{
    int count = 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && !IsFakeClient(i) && GetClientTeam(i) >= 1)
        {
            voters[count++] = i;
        }
    }
    if (count == 0)
    {
        for (int i = 1; i <= MaxClients; i++)
        {
            if (IsClientInGame(i) && !IsFakeClient(i))
            {
                voters[count++] = i;
            }
        }
    }
    return count;
}

void StartQuickVote_SI(int client, int targetMaxSI, bool changeSpawnTime, float targetSpawnTime)
{
    char sTime[16], summary[128];
    FormatSpawnSeconds(changeSpawnTime ? targetSpawnTime : g_fSpawnTime, sTime, sizeof(sTime));
    if (changeSpawnTime)
    {
        FormatEx(summary, sizeof(summary), "修改特感配置为 %d特 %s秒", targetMaxSI, sTime);
    }
    else
    {
        FormatEx(summary, sizeof(summary), "修改特感总上限为 %d特 (保持%s秒)", targetMaxSI, sTime);
    }

    PendingSIVote prop;
    prop.kind = VOTE_KIND_SI;
    prop.targetMaxSI = targetMaxSI;
    prop.changeSpawnTime = changeSpawnTime;
    prop.targetSpawnTime = targetSpawnTime;
    strcopy(prop.summary, sizeof(prop.summary), summary);
    DispatchQuickVote(client, prop);
}

void StartQuickVote_Class(int client, int zombieClass, int targetLimit)
{
    char sClass[24], summary[128];
    GetZombieClassName(zombieClass, sClass, sizeof(sClass));
    FormatEx(summary, sizeof(summary), "修改 %s 上限为 %d", sClass, targetLimit);

    PendingSIVote prop;
    prop.kind = VOTE_KIND_CLASS;
    prop.targetClass = zombieClass;
    prop.targetClassLimit = targetLimit;
    strcopy(prop.summary, sizeof(prop.summary), summary);
    DispatchQuickVote(client, prop);
}

void StartQuickVote_Reset(int client)
{
    char sRawTime[16], summary[128];
    FormatSpawnSeconds(FiniteSetting(g_cvSpawnTime, 15.0, 1.0, 3600.0), sRawTime, sizeof(sRawTime));
    FormatEx(summary, sizeof(summary), "恢复CVar默认配置 (%d特 %s秒)", g_cvMaxSILimit.IntValue, sRawTime);

    PendingSIVote prop;
    prop.kind = VOTE_KIND_RESET;
    strcopy(prop.summary, sizeof(prop.summary), summary);
    DispatchQuickVote(client, prop);
}

void ArmVoteWatchdog(int generation)
{
    delete g_hVoteWatchdogTimer;
    g_hVoteWatchdogTimer = CreateTimer(float(SI_VOTE_DURATION) + 5.0, Timer_VoteWatchdog, generation, TIMER_FLAG_NO_MAPCHANGE);
}

void DispatchQuickVote(int client, const PendingSIVote proposal)
{
    if (client < 1 || !IsClientInGame(client) || IsFakeClient(client))
    {
        return;
    }
    if (g_PendingVote.active)
    {
        ReplyQuickMsg(client, "[SI] 当前已有特感配置投票正在进行，请稍后再试。", "\x04[SI]\x01 当前已有特感配置投票正在进行，请稍后再试。");
        return;
    }

    int voters[MAXPLAYERS+1];
    int voterCount = CollectHumanVoters(voters);
    if (voterCount < 1)
    {
        ReplyQuickMsg(client, "[SI] 当前没有可参与投票的玩家。", "\x04[SI]\x01 当前没有可参与投票的玩家。");
        return;
    }

    // 1) Prefer l4d2_nativevote if loaded
    if (LibraryExists("l4d2_nativevote")
        && GetFeatureStatus(FeatureType_Native, "L4D2NativeVote_IsAllowNewVote") == FeatureStatus_Available)
    {
        if (!L4D2NativeVote_IsAllowNewVote())
        {
            ReplyQuickMsg(client, "[SI] 当前已有其他投票进行中或处于冷却时间，请稍后再试。", "\x04[SI]\x01 当前已有其他投票进行中或处于冷却时间，请稍后再试。");
            return;
        }

        g_PendingVote = proposal;
        g_PendingVote.active = true;
        g_PendingVote.superseded = false;
        g_PendingVote.generation = ++g_iVoteGeneration;
        g_PendingVote.baseRevision = g_iConfigRevision;
        g_PendingVote.backend = VOTE_BACKEND_NATIVE;
        g_PendingVote.builtinVote = null;
        g_PendingVote.smVote = null;

        L4D2NativeVote vote = L4D2NativeVote(NativeVote_Handler);
        vote.SetDisplayText("%s", g_PendingVote.summary);
        vote.Initiator = client;
        vote.Value = g_PendingVote.generation;

        if (!vote.DisplayVote(voters, voterCount, SI_VOTE_DURATION))
        {
            g_PendingVote.active = false;
            g_PendingVote.backend = VOTE_BACKEND_NONE;
            ReplyQuickMsg(client, "[SI] 发起投票失败，请稍后再试。", "\x04[SI]\x01 发起投票失败，请稍后再试。");
            return;
        }

        ArmVoteWatchdog(g_PendingVote.generation);
        return;
    }

    // 2) Else prefer BuiltinVotes extension if available
    if (GetFeatureStatus(FeatureType_Native, "CreateBuiltinVote") == FeatureStatus_Available)
    {
        if (IsBuiltinVoteInProgress())
        {
            ReplyQuickMsg(client, "[SI] 当前已有其他投票正在进行，请稍后再试。", "\x04[SI]\x01 当前已有其他投票正在进行，请稍后再试。");
            return;
        }
        int delay = CheckBuiltinVoteDelay();
        if (delay > 0)
        {
            char plain[128], chat[128];
            FormatEx(plain, sizeof(plain), "[SI] 投票冷却中，请等待 %d 秒后再试。", delay);
            FormatEx(chat, sizeof(chat), "\x04[SI]\x01 投票冷却中，请等待 \x05%d\x01 秒后再试。", delay);
            ReplyQuickMsg(client, plain, chat);
            return;
        }

        Handle hVote = CreateBuiltinVote(BuiltinVote_ActionHandler, BuiltinVoteType_Custom_YesNo, BUILTINVOTE_ACTIONS_DEFAULT);
        SetBuiltinVoteArgument(hVote, proposal.summary);
        SetBuiltinVoteInitiator(hVote, client);
        SetBuiltinVoteResultCallback(hVote, BuiltinVote_ResultHandler);

        g_PendingVote = proposal;
        g_PendingVote.active = true;
        g_PendingVote.superseded = false;
        g_PendingVote.generation = ++g_iVoteGeneration;
        g_PendingVote.baseRevision = g_iConfigRevision;
        g_PendingVote.backend = VOTE_BACKEND_BUILTIN;
        g_PendingVote.builtinVote = hVote;
        g_PendingVote.smVote = null;

        if (!DisplayBuiltinVote(hVote, voters, voterCount, SI_VOTE_DURATION))
        {
            g_PendingVote.active = false;
            g_PendingVote.backend = VOTE_BACKEND_NONE;
            g_PendingVote.builtinVote = null;
            delete hVote;
            ReplyQuickMsg(client, "[SI] 发起投票失败，请稍后再试。", "\x04[SI]\x01 发起投票失败，请稍后再试。");
            return;
        }

        ArmVoteWatchdog(g_PendingVote.generation);
        PrintToChatAll("\x04[SI]\x01 \x03%N\x01 发起了投票: \x05%s", client, g_PendingVote.summary);
        return;
    }

    // 3) Fallback to standard SourceMod Menu Vote (zero external dependencies)
    if (IsVoteInProgress())
    {
        ReplyQuickMsg(client, "[SI] 当前已有其他投票正在进行，请稍后再试。", "\x04[SI]\x01 当前已有其他投票正在进行，请稍后再试。");
        return;
    }
    int smDelay = CheckVoteDelay();
    if (smDelay > 0)
    {
        char plain[128], chat[128];
        FormatEx(plain, sizeof(plain), "[SI] 投票冷却中，请等待 %d 秒后再试。", smDelay);
        FormatEx(chat, sizeof(chat), "\x04[SI]\x01 投票冷却中，请等待 \x05%d\x01 秒后再试。", smDelay);
        ReplyQuickMsg(client, plain, chat);
        return;
    }

    Menu menu = new Menu(SMVote_MenuHandler);
    menu.SetTitle("%s?", proposal.summary);
    menu.AddItem("yes", "赞成 (Yes)");
    menu.AddItem("no", "反对 (No)");
    menu.ExitButton = false;
    menu.VoteResultCallback = SMVote_ResultHandler;

    g_PendingVote = proposal;
    g_PendingVote.active = true;
    g_PendingVote.superseded = false;
    g_PendingVote.generation = ++g_iVoteGeneration;
    g_PendingVote.baseRevision = g_iConfigRevision;
    g_PendingVote.backend = VOTE_BACKEND_SMMENU;
    g_PendingVote.builtinVote = null;
    g_PendingVote.smVote = menu;

    if (!menu.DisplayVote(voters, voterCount, SI_VOTE_DURATION))
    {
        g_PendingVote.active = false;
        g_PendingVote.backend = VOTE_BACKEND_NONE;
        g_PendingVote.smVote = null;
        delete menu;
        ReplyQuickMsg(client, "[SI] 发起投票失败，请稍后再试。", "\x04[SI]\x01 发起投票失败，请稍后再试。");
        return;
    }

    ArmVoteWatchdog(g_PendingVote.generation);
    PrintToChatAll("\x04[SI]\x01 \x03%N\x01 发起了投票: \x05%s", client, g_PendingVote.summary);
}

public void NativeVote_Handler(L4D2NativeVote vote, VoteAction action, int param1, int param2)
{
    switch (action)
    {
        case VoteAction_Start:
        {
            if (vote.Value == g_PendingVote.generation && g_PendingVote.active
                && param1 > 0 && param1 <= MaxClients && IsClientInGame(param1))
            {
                PrintToChatAll("\x04[SI]\x01 \x03%N\x01 发起了投票: \x05%s", param1, g_PendingVote.summary);
            }
        }
        case VoteAction_End:
        {
            if (vote.Value == g_PendingVote.generation)
            {
                delete g_hVoteWatchdogTimer;
            }

            if (!g_PendingVote.active || vote.Value != g_PendingVote.generation
                || g_PendingVote.superseded || g_PendingVote.baseRevision != g_iConfigRevision)
            {
                if (vote.Value == g_PendingVote.generation)
                {
                    g_PendingVote.active = false;
                    g_PendingVote.backend = VOTE_BACKEND_NONE;
                }
                vote.SetFail();
                return;
            }

            int yesVotes = vote.YesCount;
            int noVotes = vote.NoCount;
            g_PendingVote.active = false;
            g_PendingVote.backend = VOTE_BACKEND_NONE;

            if (yesVotes > noVotes)
            {
                vote.SetPass("%s", g_PendingVote.summary);
                ApplyPendingVoteProposal(yesVotes, noVotes);
            }
            else
            {
                vote.SetFail();
                PrintToChatAll("\x04[SI]\x01 投票未通过 (\x05赞成 %d\x01 / \x05反对 %d\x01): %s",
                    yesVotes, noVotes, g_PendingVote.summary);
            }
        }
    }
}

public void BuiltinVote_ActionHandler(Handle vote, BuiltinVoteAction action, int param1, int param2)
{
    switch (action)
    {
        case BuiltinVoteAction_Cancel:
        {
            DisplayBuiltinVoteFail(vote, BuiltinVoteFail_Generic);
            if (g_PendingVote.builtinVote == vote)
            {
                delete g_hVoteWatchdogTimer;
                g_PendingVote.active = false;
                g_PendingVote.backend = VOTE_BACKEND_NONE;
                g_PendingVote.builtinVote = null;
            }
        }
        case BuiltinVoteAction_End:
        {
            if (g_PendingVote.builtinVote == vote)
            {
                delete g_hVoteWatchdogTimer;
                g_PendingVote.active = false;
                g_PendingVote.backend = VOTE_BACKEND_NONE;
                g_PendingVote.builtinVote = null;
            }
            delete vote;
        }
    }
}

public void BuiltinVote_ResultHandler(Handle vote, int num_votes, int num_clients, const int[][] client_info, int num_items, const int[][] item_info)
{
    if (g_PendingVote.builtinVote == vote)
    {
        delete g_hVoteWatchdogTimer;
    }

    if (!g_PendingVote.active || g_PendingVote.builtinVote != vote
        || g_PendingVote.superseded || g_PendingVote.baseRevision != g_iConfigRevision)
    {
        if (g_PendingVote.builtinVote == vote)
        {
            g_PendingVote.active = false;
            g_PendingVote.backend = VOTE_BACKEND_NONE;
        }
        DisplayBuiltinVoteFail(vote, BuiltinVoteFail_Generic);
        return;
    }

    int yesVotes = 0, noVotes = 0;
    for (int i = 0; i < num_items; i++)
    {
        if (item_info[i][BUILTINVOTEINFO_ITEM_INDEX] == BUILTINVOTES_VOTE_YES)
            yesVotes = item_info[i][BUILTINVOTEINFO_ITEM_VOTES];
        else if (item_info[i][BUILTINVOTEINFO_ITEM_INDEX] == BUILTINVOTES_VOTE_NO)
            noVotes = item_info[i][BUILTINVOTEINFO_ITEM_VOTES];
    }

    g_PendingVote.active = false;
    g_PendingVote.backend = VOTE_BACKEND_NONE;
    if (yesVotes > noVotes)
    {
        char passMsg[128];
        strcopy(passMsg, sizeof(passMsg), g_PendingVote.summary);
        DisplayBuiltinVotePass(vote, passMsg);
        ApplyPendingVoteProposal(yesVotes, noVotes);
    }
    else
    {
        DisplayBuiltinVoteFail(vote, BuiltinVoteFail_Loses);
        PrintToChatAll("\x04[SI]\x01 投票未通过 (\x05赞成 %d\x01 / \x05反对 %d\x01): %s",
            yesVotes, noVotes, g_PendingVote.summary);
    }
}

public int SMVote_MenuHandler(Menu menu, MenuAction action, int param1, int param2)
{
    switch (action)
    {
        case MenuAction_VoteCancel:
        {
            if (g_PendingVote.smVote == menu)
            {
                delete g_hVoteWatchdogTimer;
                bool wasActiveUnsuperseded = (g_PendingVote.active && !g_PendingVote.superseded);
                g_PendingVote.active = false;
                g_PendingVote.backend = VOTE_BACKEND_NONE;
                g_PendingVote.smVote = null;
                if (wasActiveUnsuperseded)
                {
                    PrintToChatAll("\x04[SI]\x01 投票无有效票数，已取消: %s", g_PendingVote.summary);
                }
            }
        }
        case MenuAction_End:
        {
            if (g_PendingVote.smVote == menu)
            {
                delete g_hVoteWatchdogTimer;
                g_PendingVote.active = false;
                g_PendingVote.backend = VOTE_BACKEND_NONE;
                g_PendingVote.smVote = null;
            }
            delete menu;
        }
    }
    return 0;
}

public void SMVote_ResultHandler(Menu menu, int num_votes, int num_clients, const int[][] client_info, int num_items, const int[][] item_info)
{
    if (g_PendingVote.smVote == menu)
    {
        delete g_hVoteWatchdogTimer;
    }

    if (!g_PendingVote.active || g_PendingVote.smVote != menu
        || g_PendingVote.superseded || g_PendingVote.baseRevision != g_iConfigRevision)
    {
        if (g_PendingVote.smVote == menu)
        {
            g_PendingVote.active = false;
            g_PendingVote.backend = VOTE_BACKEND_NONE;
        }
        return;
    }

    int yesVotes = 0, noVotes = 0;
    char info[8];
    for (int i = 0; i < num_items; i++)
    {
        menu.GetItem(item_info[i][VOTEINFO_ITEM_INDEX], info, sizeof(info));
        if (StrEqual(info, "yes"))
            yesVotes = item_info[i][VOTEINFO_ITEM_VOTES];
        else if (StrEqual(info, "no"))
            noVotes = item_info[i][VOTEINFO_ITEM_VOTES];
    }

    g_PendingVote.active = false;
    g_PendingVote.backend = VOTE_BACKEND_NONE;
    if (yesVotes > noVotes)
    {
        ApplyPendingVoteProposal(yesVotes, noVotes);
    }
    else
    {
        PrintToChatAll("\x04[SI]\x01 投票未通过 (\x05赞成 %d\x01 / \x05反对 %d\x01): %s",
            yesVotes, noVotes, g_PendingVote.summary);
    }
}

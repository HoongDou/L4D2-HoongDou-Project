#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

#define WALL_DETECT_DIST          16.0
#define WALL_MAINTAIN_TRACE_DIST  6.0
#define WALL_MAINTAIN_ACCEPT_DIST 3.0
#define WALL_LAUNCH_SUPPRESS_TIME 0.15
#define WALL_MAX_ABS_NORMAL_Z     0.3

#define FLIGHT_MIN_SPEED          1.0
#define FLIGHT_ANGLE_EPS          0.01
#define FLIGHT_WISH_CROSS_EPS     0.001
#define FLIGHT_WRITE_DIFF_SQ_EPS  0.0001

enum WallProbeResult
{
    WallProbe_Clear = 0,
    WallProbe_HitWall = 1,
    WallProbe_Indeterminate = 2
};

public Plugin myinfo =
{
    name = "L4D2 Special Hunter",
    author = "HoongDou",
    description = "Per-life and per-lunge randomized AI Hunter lunge power, pitch, upward boost, and inertial arc air acceleration",
    version = "1.5.1",
    url = ""
};

ConVar
    g_Chance,
    g_RerollOnLunge,
    g_RerollOnWall,
    g_WallCooldown,
    g_WallDetachTime,
    g_AAMin,
    g_AAMax,
    g_PowerMin,
    g_PowerMax,
    g_MinPitchMin,
    g_MinPitchMax,
    g_LungeUpMin,
    g_LungeUpMax,
    g_TurnAngleMin,
    g_TurnAngleMax,
    g_TurnRateMin,
    g_TurnRateMax,
    g_MomentumKeep,
    g_BlockReverse,
    g_NativeAA;

bool
    g_Special[MAXPLAYERS + 1],
    g_Pending[MAXPLAYERS + 1],
    g_TouchHooked[MAXPLAYERS + 1],
    g_OnWall[MAXPLAYERS + 1],
    g_FlightActive[MAXPLAYERS + 1];

float
    g_LifeAA[MAXPLAYERS + 1],
    g_LifePower[MAXPLAYERS + 1],
    g_LifeMinPitch[MAXPLAYERS + 1],
    g_LifeLungeUp[MAXPLAYERS + 1],
    g_LifeTurnAngle[MAXPLAYERS + 1],
    g_LifeTurnRate[MAXPLAYERS + 1],
    g_FlightBaseDir[MAXPLAYERS + 1][2],
    g_FlightStartSpeed[MAXPLAYERS + 1],
    g_FlightDecelBudget[MAXPLAYERS + 1],
    g_PendingExpire[MAXPLAYERS + 1],
    g_NextWallReroll[MAXPLAYERS + 1],
    g_WallSuppressUntil[MAXPLAYERS + 1],
    g_WallDetachStart[MAXPLAYERS + 1],
    g_PreMoveVel[MAXPLAYERS + 1][3],
    g_WallNormal[MAXPLAYERS + 1][3];

int
    g_LaunchCount[MAXPLAYERS + 1],
    g_AATicks[MAXPLAYERS + 1],
    g_WallRerolls[MAXPLAYERS + 1],
    g_FlightId[MAXPLAYERS + 1];

bool g_CheckedSurfaceFriction, g_HasSurfaceFriction;

// Optional timed single-Hunter trace sampling (disabled by default).
float g_TraceEndTime = 0.0;
int g_TraceTargetSerial = 0;
int g_TraceViewerSerial = 0;
bool g_TraceTickArmed[MAXPLAYERS + 1];
bool g_TraceTickWrote[MAXPLAYERS + 1];
float g_TraceWishYaw[MAXPLAYERS + 1];
float g_TracePreXY[MAXPLAYERS + 1][2];
float g_TraceWriteXY[MAXPLAYERS + 1][2];
float g_TraceWriteZ[MAXPLAYERS + 1];

public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_Left4Dead2)
        SetFailState("This plugin requires Left 4 Dead 2.");

    g_Chance = CreateConVar("sm_hunter_special_chance", "35.0", "Chance per AI Hunter spawn, percent (0=none, 100=all). Future spawns only.", FCVAR_NONE, true, 0.0, true, 100.0);
    g_RerollOnLunge = CreateConVar("sm_hunter_special_reroll_on_lunge", "1", "Reroll power/AA/min_pitch/lunge_up/turn params on each lunge or wall-kick (0=spawn once, 1=every lunge).", FCVAR_NONE, true, 0.0, true, 1.0);
    g_RerollOnWall = CreateConVar("sm_hunter_special_reroll_on_wall", "1", "Reroll AA once per continuous contact with a near-vertical map brush wall in mid-air (0=off, 1=on).", FCVAR_NONE, true, 0.0, true, 1.0);
    g_WallCooldown = CreateConVar("sm_hunter_special_wall_cooldown", "0.25", "Extra minimum seconds guard between separate passive wall-contact AA rerolls.", FCVAR_NONE, true, 0.0, true, 5.0);
    g_WallDetachTime = CreateConVar("sm_hunter_special_wall_detach_time", "0.08", "Seconds cleanly separated from a wall before wall-contact state resets.", FCVAR_NONE, true, 0.0, true, 1.0);

    g_AAMin = CreateConVar("sm_hunter_special_aa_min", "1000.0", "Minimum target air acceleration for special AI Hunters.", FCVAR_NONE, true, 0.0, true, 10000.0);
    g_AAMax = CreateConVar("sm_hunter_special_aa_max", "2000.0", "Maximum target air acceleration for special AI Hunters.", FCVAR_NONE, true, 0.0, true, 10000.0);

    g_PowerMin = CreateConVar("sm_hunter_special_power_min", "750.0", "Minimum launch vector magnitude, units/sec.", FCVAR_NONE, true, 1.0, true, 5000.0);
    g_PowerMax = CreateConVar("sm_hunter_special_power_max", "850.0", "Maximum launch vector magnitude, units/sec.", FCVAR_NONE, true, 1.0, true, 5000.0);

    g_MinPitchMin = CreateConVar("sm_hunter_special_min_pitch_min", "18.0", "Minimum upward launch pitch lower bound in degrees (0=off).", FCVAR_NONE, true, 0.0, true, 75.0);
    g_MinPitchMax = CreateConVar("sm_hunter_special_min_pitch_max", "32.0", "Minimum upward launch pitch upper bound in degrees (0=off).", FCVAR_NONE, true, 0.0, true, 75.0);

    g_LungeUpMin = CreateConVar("sm_hunter_special_lunge_up_min", "120.0", "Minimum extra upward Z velocity on launch, units/sec (0=off).", FCVAR_NONE, true, 0.0, true, 2000.0);
    g_LungeUpMax = CreateConVar("sm_hunter_special_lunge_up_max", "220.0", "Maximum extra upward Z velocity on launch, units/sec (0=off).", FCVAR_NONE, true, 0.0, true, 2000.0);

    g_TurnAngleMin = CreateConVar("sm_hunter_special_turn_angle_min", "0.0", "Minimum shared left/right turn half-angle in degrees per lunge (0..90).", FCVAR_NONE, true, 0.0, true, 90.0);
    g_TurnAngleMax = CreateConVar("sm_hunter_special_turn_angle_max", "90.0", "Maximum shared left/right turn half-angle in degrees per lunge (0..90).", FCVAR_NONE, true, 0.0, true, 90.0);

    g_TurnRateMin = CreateConVar("sm_hunter_special_turn_rate_min", "100.0", "Minimum max horizontal turn rate in degrees/sec.", FCVAR_NONE, true, 0.0);
    g_TurnRateMax = CreateConVar("sm_hunter_special_turn_rate_max", "160.0", "Maximum max horizontal turn rate in degrees/sec.", FCVAR_NONE, true, 0.0);

    g_MomentumKeep = CreateConVar("sm_hunter_special_momentum_keep", "0.80", "Fraction of starting horizontal lunge speed preserved against plugin deceleration (0..1).", FCVAR_NONE, true, 0.0, true, 1.0);
    g_BlockReverse = CreateConVar("sm_hunter_special_block_reverse", "1", "Block plugin reverse braking along current horizontal velocity (1=block, 0=allow within budget/angle/rate).", FCVAR_NONE, true, 0.0, true, 1.0);

    g_NativeAA = FindConVar("sv_airaccelerate");
    if (g_NativeAA == null)
        SetFailState("Missing sv_airaccelerate.");

    HookEvent("player_spawn", Event_Spawn);
    HookEvent("player_death", Event_Clear);
    HookEvent("player_team", Event_Clear);
    HookEvent("player_bot_replace", Event_BotReplace);
    HookEvent("bot_player_replace", Event_BotReplace);
    HookEvent("ability_use", Event_Ability);
    HookEvent("round_start", Event_Reset);
    HookEvent("round_end", Event_Reset);
    RegAdminCmd("sm_hunter_special_status", Command_Status, ADMFLAG_GENERIC, "List living AI Hunters and their current randomized parameters.");
    RegAdminCmd("sm_hunter_special_trace", Command_Trace, ADMFLAG_GENERIC, "Timed single-Hunter telemetry sampling: sm_hunter_special_trace <seconds> [userid] (0=stop).");
}

void UnhookTouch(int client)
{
    if (g_TouchHooked[client])
    {
        if (client > 0 && client <= MaxClients && IsClientInGame(client))
            SDKUnhook(client, SDKHook_TouchPost, Hook_OnTouchPost);
        g_TouchHooked[client] = false;
    }
}

void ResetWallState(int client)
{
    g_OnWall[client] = false;
    g_WallDetachStart[client] = 0.0;
    g_WallNormal[client][0] = 0.0;
    g_WallNormal[client][1] = 0.0;
    g_WallNormal[client][2] = 0.0;
}

void ResetFlightState(int client)
{
    g_FlightActive[client] = false;
    g_FlightBaseDir[client][0] = 0.0;
    g_FlightBaseDir[client][1] = 0.0;
    g_FlightStartSpeed[client] = 0.0;
    g_FlightDecelBudget[client] = 0.0;
    g_TraceTickArmed[client] = false;
}

void Clear(int client)
{
    UnhookTouch(client);
    ResetWallState(client);
    ResetFlightState(client);
    g_Special[client] = false;
    g_Pending[client] = false;
    g_LifeAA[client] = 0.0;
    g_LifePower[client] = 0.0;
    g_LifeMinPitch[client] = 0.0;
    g_LifeLungeUp[client] = 0.0;
    g_LifeTurnAngle[client] = 0.0;
    g_LifeTurnRate[client] = 0.0;
    g_PendingExpire[client] = 0.0;
    g_NextWallReroll[client] = 0.0;
    g_WallSuppressUntil[client] = 0.0;
    g_PreMoveVel[client][0] = 0.0;
    g_PreMoveVel[client][1] = 0.0;
    g_PreMoveVel[client][2] = 0.0;
    g_LaunchCount[client] = 0;
    g_AATicks[client] = 0;
    g_WallRerolls[client] = 0;
    g_FlightId[client] = 0;
}

public void OnClientPutInServer(int client) { Clear(client); }
public void OnClientDisconnect(int client)
{
    g_TouchHooked[client] = false;
    Clear(client);
}
public void OnMapStart()
{
    g_TraceEndTime = 0.0;
    g_TraceTargetSerial = 0;
    g_TraceViewerSerial = 0;
    ResetAll();
}

void ResetAll()
{
    for (int i = 1; i <= MaxClients; i++) Clear(i);
}

public void Event_Reset(Event event, const char[] name, bool dontBroadcast) { ResetAll(); }

float RollRange(ConVar cMin, ConVar cMax)
{
    float lo = cMin.FloatValue;
    float hi = cMax.FloatValue;
    if (lo > hi)
    {
        float tmp = lo;
        lo = hi;
        hi = tmp;
    }
    if (hi - lo <= 0.0001) return lo;
    return GetRandomFloat(lo, hi);
}

void RollAllStats(int client)
{
    g_LifeAA[client] = RollRange(g_AAMin, g_AAMax);
    g_LifePower[client] = RollRange(g_PowerMin, g_PowerMax);
    g_LifeMinPitch[client] = RollRange(g_MinPitchMin, g_MinPitchMax);
    g_LifeLungeUp[client] = RollRange(g_LungeUpMin, g_LungeUpMax);
    g_LifeTurnAngle[client] = RollRange(g_TurnAngleMin, g_TurnAngleMax);
    g_LifeTurnRate[client] = RollRange(g_TurnRateMin, g_TurnRateMax);
}

void RollAAOnly(int client)
{
    g_LifeAA[client] = RollRange(g_AAMin, g_AAMax);
}

bool IsAIHunter(int client)
{
    return client > 0 && client <= MaxClients && IsClientInGame(client)
        && IsFakeClient(client)
        && GetClientTeam(client) == 3 && IsPlayerAlive(client)
        && GetEntProp(client, Prop_Send, "m_zombieClass") == 3;
}

bool IsTraceActiveFor(int client)
{
    if (g_TraceEndTime <= 0.0) return false;
    if (GetGameTime() > g_TraceEndTime)
    {
        g_TraceEndTime = 0.0;
        g_TraceTargetSerial = 0;
        return false;
    }
    if (g_TraceTargetSerial != 0)
    {
        int target = GetClientFromSerial(g_TraceTargetSerial);
        if (target == 0 || !IsAIHunter(target) || !g_Special[target])
        {
            g_TraceTargetSerial = 0;
        }
        else
        {
            return target == client;
        }
    }
    // Auto-lock to the first active special AI Hunter during the sampling window.
    g_TraceTargetSerial = GetClientSerial(client);
    return true;
}

void EmitTraceLine(const char[] fmt, any ...)
{
    char buf[256];
    VFormat(buf, sizeof(buf), fmt, 2);
    PrintToServer("%s", buf);
    if (g_TraceViewerSerial != 0)
    {
        int viewer = GetClientFromSerial(g_TraceViewerSerial);
        if (viewer > 0 && IsClientInGame(viewer))
            PrintToConsole(viewer, "%s", buf);
    }
}

public void Event_Clear(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client > 0) Clear(client);
}

public void Event_BotReplace(Event event, const char[] name, bool dontBroadcast)
{
    int player = GetClientOfUserId(event.GetInt("player"));
    int bot = GetClientOfUserId(event.GetInt("bot"));
    if (player > 0) Clear(player);
    if (bot > 0) Clear(bot);
}

public void Event_Spawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client == 0) return;
    Clear(client);
    if (!IsAIHunter(client)) return;

    if (!g_CheckedSurfaceFriction)
    {
        g_HasSurfaceFriction = HasEntProp(client, Prop_Data, "m_surfaceFriction");
        g_CheckedSurfaceFriction = true;
    }

    float chance = g_Chance.FloatValue;
    // Explicit endpoints: 0 never wins, 100 always wins.
    g_Special[client] = chance >= 100.0 || (chance > 0.0 && GetRandomFloat(0.0, 100.0) < chance);
    if (g_Special[client])
    {
        RollAllStats(client);
        SDKHook(client, SDKHook_TouchPost, Hook_OnTouchPost);
        g_TouchHooked[client] = true;
    }
}

bool CanMove(int client)
{
    return IsAIHunter(client) && g_Special[client]
        && GetEntProp(client, Prop_Send, "m_isGhost") == 0
        && GetEntPropEnt(client, Prop_Send, "m_pounceVictim") <= 0
        && GetEntityMoveType(client) == MOVETYPE_WALK
        && GetEntProp(client, Prop_Data, "m_nWaterLevel") < 2
        && GetEntPropFloat(client, Prop_Send, "m_staggerTimer", 1) <= GetGameTime();
}

bool HasQueuedLunge(int client)
{
    int ability = GetEntPropEnt(client, Prop_Send, "m_customAbility");
    if (ability <= 0 || !IsValidEdict(ability)) return false;
    float queued[3];
    GetEntPropVector(ability, Prop_Send, "m_queuedLunge", queued);
    return GetVectorLength(queued) > 1.0;
}

bool IsMapBrushWallEntity(int entity)
{
    if (entity == 0) return true; // worldspawn (map brush geometry)
    if (entity <= MaxClients || !IsValidEntity(entity)) return false;
    if (!HasEntProp(entity, Prop_Send, "m_nSolidType")) return false;
    if (GetEntProp(entity, Prop_Send, "m_nSolidType") == 0) return false;
    if (HasEntProp(entity, Prop_Send, "m_usSolidFlags"))
    {
        // Skip FSOLID_NOT_SOLID (0x0004) and FSOLID_TRIGGER (0x0008).
        if (GetEntProp(entity, Prop_Send, "m_usSolidFlags") & 0x000C) return false;
    }
    char cls[32];
    GetEntityClassname(entity, cls, sizeof(cls));
    // Default to map brush structures only (exclude props, NPCs, etc.).
    return strncmp(cls, "func_", 5) == 0;
}

public bool TraceFilter_BrushOnly(int entity, int contentsMask, any data)
{
    if (entity == data || (entity > 0 && entity <= MaxClients))
        return false;
    return IsMapBrushWallEntity(entity);
}

WallProbeResult ProbeWallHull(int client, const float dirXY[3], float traceDist, float maxAcceptDist, int expectedEntity, float outNormal[3])
{
    float horizDir[3];
    horizDir[0] = dirXY[0];
    horizDir[1] = dirXY[1];
    horizDir[2] = 0.0;
    float len = GetVectorLength(horizDir);
    if (len < 0.001) return WallProbe_Clear;
    horizDir[0] /= len;
    horizDir[1] /= len;

    float origin[3], mins[3], maxs[3], endPos[3];
    GetClientAbsOrigin(client, origin);
    GetClientMins(client, mins);
    GetClientMaxs(client, maxs);

    // Shrink hull vertically slightly so floor/ceiling brushes at feet/head don't snag horizontal traces.
    if (maxs[2] - mins[2] > 12.0)
    {
        mins[2] += 4.0;
        maxs[2] -= 4.0;
    }

    endPos[0] = origin[0] + horizDir[0] * traceDist;
    endPos[1] = origin[1] + horizDir[1] * traceDist;
    endPos[2] = origin[2];

    Handle tr = TR_TraceHullFilterEx(origin, endPos, mins, maxs, MASK_PLAYERSOLID_BRUSHONLY, TraceFilter_BrushOnly, client);
    if (tr == null) return WallProbe_Clear;

    WallProbeResult result = WallProbe_Clear;
    if (TR_StartSolid(tr) || TR_AllSolid(tr))
    {
        result = WallProbe_Indeterminate;
    }
    else if (TR_DidHit(tr))
    {
        float normal[3];
        TR_GetPlaneNormal(tr, normal);
        if (GetVectorLength(normal) < 0.5)
        {
            result = WallProbe_Indeterminate;
        }
        else if (FloatAbs(normal[2]) <= WALL_MAX_ABS_NORMAL_Z)
        {
            int hitEnt = TR_GetEntityIndex(tr);
            float hitDist = TR_GetFraction(tr) * traceDist;
            if (hitDist <= maxAcceptDist && (expectedEntity < 0 || hitEnt == expectedEntity))
            {
                outNormal[0] = normal[0];
                outNormal[1] = normal[1];
                outNormal[2] = normal[2];
                result = WallProbe_HitWall;
            }
        }
    }
    delete tr;
    return result;
}

void MaintainWallState(int client)
{
    if (!g_OnWall[client]) return;

    if (!g_RerollOnWall.BoolValue || !CanMove(client) || (GetEntityFlags(client) & FL_ONGROUND))
    {
        ResetWallState(client);
        return;
    }

    float intoWall[3];
    intoWall[0] = -g_WallNormal[client][0];
    intoWall[1] = -g_WallNormal[client][1];
    intoWall[2] = 0.0;

    float normal[3];
    WallProbeResult res = ProbeWallHull(client, intoWall, WALL_MAINTAIN_TRACE_DIST, WALL_MAINTAIN_ACCEPT_DIST, -1, normal);
    if (res == WallProbe_HitWall)
    {
        // Confirmed contact: update normal and clear continuous-detach timer.
        g_WallNormal[client] = normal;
        g_WallDetachStart[client] = 0.0;
        return;
    }
    if (res == WallProbe_Indeterminate)
    {
        // Overlapping/invalid trace: interrupt continuous-clear detach timer without faking a valid hit.
        g_WallDetachStart[client] = 0.0;
        return;
    }

    // Confirmed clear separation (> WALL_MAINTAIN_ACCEPT_DIST): start or advance detach timer.
    float now = GetGameTime();
    if (g_WallDetachStart[client] <= 0.0)
    {
        g_WallDetachStart[client] = now;
        if (g_WallDetachTime.FloatValue <= 0.0)
            ResetWallState(client);
        return;
    }

    if (now - g_WallDetachStart[client] >= g_WallDetachTime.FloatValue)
        ResetWallState(client);
}

public void Hook_OnTouchPost(int client, int other)
{
    if (!g_RerollOnWall.BoolValue) return;
    if (!CanMove(client) || g_Pending[client]) return;
    if (GetEntityFlags(client) & FL_ONGROUND) return;
    if (!IsMapBrushWallEntity(other)) return;

    float normal[3];
    WallProbeResult res = ProbeWallHull(client, g_PreMoveVel[client], WALL_DETECT_DIST, WALL_DETECT_DIST, other, normal);

    // Already in continuous wall contact: update normal on valid hits and interrupt detach timer
    // on indeterminate probes, without rerolling again.
    if (g_OnWall[client])
    {
        if (res == WallProbe_HitWall)
        {
            g_WallNormal[client] = normal;
            g_WallDetachStart[client] = 0.0;
        }
        else if (res == WallProbe_Indeterminate)
        {
            g_WallDetachStart[client] = 0.0;
        }
        return;
    }

    // Rising edge: only absorb wall-contact state on clean, valid near-vertical wall evidence.
    if (res != WallProbe_HitWall) return;

    // Always absorb valid contact into g_OnWall even during launch suppression or safety cooldown,
    // so staying on the wall past the suppression window cannot later trigger a passive reroll.
    g_OnWall[client] = true;
    g_WallNormal[client] = normal;
    g_WallDetachStart[client] = 0.0;

    float now = GetGameTime();
    if (now < g_WallSuppressUntil[client] || now < g_NextWallReroll[client])
    {
        if (IsTraceActiveFor(client))
            EmitTraceLine("[SpecialHunterTrace] WALL_ABSORB tick=%d #%d flight=%d AA=%.0f", GetGameTickCount(), GetClientUserId(client), g_FlightId[client], g_LifeAA[client]);
        return;
    }

    // Passive wall touch rerolls AA only; never resets flight baseline, turn angle/rate, or decel budget.
    RollAAOnly(client);
    g_NextWallReroll[client] = now + g_WallCooldown.FloatValue;
    g_WallRerolls[client]++;

    if (IsTraceActiveFor(client))
        EmitTraceLine("[SpecialHunterTrace] WALL_REROLL tick=%d #%d flight=%d newAA=%.0f wallRerolls=%d", GetGameTickCount(), GetClientUserId(client), g_FlightId[client], g_LifeAA[client], g_WallRerolls[client]);
}

public void Event_Ability(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (!IsAIHunter(client) || !g_Special[client]) return;
    char ability[32];
    event.GetString("ability", ability, sizeof(ability));
    if (!StrEqual(ability, "ability_lunge")) return;

    // Wait until the engine actually consumes m_queuedLunge (read-only check)
    // so both ground lunges and mid-air wall-kicks are scaled on the exact launch tick.
    g_Pending[client] = true;
    g_PendingExpire[client] = GetGameTime() + 0.25;
}

float ComputeSignedOffsetDeg(const float baseDir[2], float vx, float vy)
{
    float speed = SquareRoot(vx * vx + vy * vy);
    if (speed < FLIGHT_MIN_SPEED) return 0.0;
    float ux = vx / speed;
    float uy = vy / speed;
    float dot = baseDir[0] * ux + baseDir[1] * uy;
    float cross = baseDir[0] * uy - baseDir[1] * ux;
    return RadToDeg(ArcTangent2(cross, dot));
}

// Compute inertial arc XY velocity for an active special lunge.
// Longitudinal speed change is strictly gated by Source AA accelSpeed (0 when addSpeed <= 0),
// while lateral arc steering is decoupled from addSpeed <= 0 so forward-oblique inputs (e.g. 30..85 deg)
// can curve smoothly without creating phantom horizontal speed. Never alters Z.
bool ComputeInertialArcXY(
    float vx, float vy,
    float wishX, float wishY, float accelSpeed, float aaCapacity,
    const float baseDir[2],
    float maxAngleDeg, float maxRateDeg, float dt,
    bool blockReverse,
    float &decelBudget,
    float &outVx, float &outVy)
{
    float curSpeed = SquareRoot(vx * vx + vy * vy);
    if (curSpeed < FLIGHT_MIN_SPEED) return false;

    float ux = vx / curSpeed;
    float uy = vy / curSpeed;

    // Signed shortest angle delta in (-180, 180] relative to launch baseline (handles +-180 seam).
    float dotCur = baseDir[0] * ux + baseDir[1] * uy;
    float crossCur = baseDir[0] * uy - baseDir[1] * ux;
    float delta = RadToDeg(ArcTangent2(crossCur, dotCur));

    // Rule 6 (External force priority): if already outside [-theta, +theta], skip correction.
    if (FloatAbs(delta) > maxAngleDeg + FLIGHT_ANGLE_EPS)
        return false;

    float deltaClamped = delta;
    if (deltaClamped < -maxAngleDeg) deltaClamped = -maxAngleDeg;
    else if (deltaClamped > maxAngleDeg) deltaClamped = maxAngleDeg;

    // Relative wish direction in current velocity frame.
    float wishDot = ux * wishX + uy * wishY;
    float wishCross = ux * wishY - uy * wishX; // positive = CCW (left), matching crossCur

    // Rule 2 & Rule 5: longitudinal speed change strictly uses Source AA accelSpeed (0 when addSpeed <= 0).
    float effDvParallel = wishDot * accelSpeed;
    if (effDvParallel < 0.0)
    {
        if (blockReverse)
        {
            effDvParallel = 0.0;
        }
        else
        {
            float wantDecel = -effDvParallel;
            float maxDecel = decelBudget;
            if (maxDecel > curSpeed) maxDecel = curSpeed;
            if (maxDecel < 0.0) maxDecel = 0.0;
            if (wantDecel > maxDecel) wantDecel = maxDecel;
            effDvParallel = -wantDecel;
        }
    }

    // Rule 4: preserve legitimate forward accel; lateral turning never creates extra speed.
    float targetSpeed = curSpeed + effDvParallel;
    if (targetSpeed < 0.0) targetSpeed = 0.0;

    // Rule 2 & Rule 3: lateral arc steering decoupled from addSpeed <= 0.
    // Pure forward (0 deg) and pure reverse (180 deg) have |wishCross| < eps => zero turn (no random side).
    // Capped by |alphaDeg| so steering never overshoots the input direction, and scaled by aaCapacity.
    float turnDeltaDeg = 0.0;
    float absCross = FloatAbs(wishCross);
    if (absCross >= FLIGHT_WISH_CROSS_EPS && targetSpeed >= FLIGHT_MIN_SPEED && aaCapacity > 0.0)
    {
        float alphaDeg = RadToDeg(ArcTangent2(wishCross, wishDot));
        float desiredMag = FloatAbs(alphaDeg);
        float maxTurnFromAA = RadToDeg(ArcTangent2(aaCapacity * absCross, targetSpeed));
        if (maxTurnFromAA < desiredMag)
            desiredMag = maxTurnFromAA;
        turnDeltaDeg = (wishCross > 0.0) ? desiredMag : -desiredMag;
    }

    float maxStepDeg = maxRateDeg * dt;
    if (maxStepDeg < 0.0) maxStepDeg = 0.0;

    float minAllowed = -maxAngleDeg;
    if (deltaClamped - maxStepDeg > minAllowed)
        minAllowed = deltaClamped - maxStepDeg;

    float maxAllowed = maxAngleDeg;
    if (deltaClamped + maxStepDeg < maxAllowed)
        maxAllowed = deltaClamped + maxStepDeg;

    float targetDelta = deltaClamped + turnDeltaDeg;
    if (targetDelta < minAllowed) targetDelta = minAllowed;
    if (targetDelta > maxAllowed) targetDelta = maxAllowed;

    float targetRad = DegToRad(targetDelta);
    float cosA = Cosine(targetRad);
    float sinA = Sine(targetRad);
    float newUx = baseDir[0] * cosA - baseDir[1] * sinA;
    float newUy = baseDir[0] * sinA + baseDir[1] * cosA;

    outVx = newUx * targetSpeed;
    outVy = newUy * targetSpeed;

    float diffX = outVx - vx;
    float diffY = outVy - vy;
    if (diffX * diffX + diffY * diffY < FLIGHT_WRITE_DIFF_SQ_EPS)
        return false;

    float actualLoss = curSpeed - targetSpeed;
    if (actualLoss > 0.0)
    {
        decelBudget -= actualLoss;
        if (decelBudget < 0.0) decelBudget = 0.0;
    }
    return true;
}

bool ApplyLaunch(int client)
{
    if (!CanMove(client) || (GetEntityFlags(client) & FL_ONGROUND)) return false;
    float velocity[3];
    GetEntPropVector(client, Prop_Data, "m_vecVelocity", velocity);
    float speed = GetVectorLength(velocity);
    if (speed < 1.0) return false;

    bool wasActiveOrWall = g_FlightActive[client] || g_OnWall[client];

    // Suppress passive AA rerolls right after launch while preserving existing wall contact
    // (if the Hunter actually kicks off the wall, MaintainWallState clears g_OnWall after detach;
    // if it stays glued to the wall past suppression, g_OnWall remains true so no passive reroll stacks).
    g_WallDetachStart[client] = 0.0;
    g_WallSuppressUntil[client] = GetGameTime() + WALL_LAUNCH_SUPPRESS_TIME;

    // Reroll per-lunge stats (for both normal lunges and active wall-kicks).
    if (g_RerollOnLunge.BoolValue)
        RollAllStats(client);

    float power = g_LifePower[client];
    float minPitch = g_LifeMinPitch[client];
    float lungeUp = g_LifeLungeUp[client];
    float horiz = SquareRoot(velocity[0] * velocity[0] + velocity[1] * velocity[1]);
    float curSin = velocity[2] / speed;
    // Preserve steep downward dives from high ground (< -25 deg).
    bool isSteepDive = (curSin <= -0.4226);

    // 1) Preserve horizontal yaw; apply power and optional minimum upward pitch.
    if (!isSteepDive && minPitch > 0.0 && horiz >= 0.001)
    {
        float minRad = DegToRad(minPitch);
        float minSin = Sine(minRad);
        if (curSin < minSin)
        {
            float minCos = Cosine(minRad);
            float scaleXY = (power * minCos) / horiz;
            velocity[0] *= scaleXY;
            velocity[1] *= scaleXY;
            velocity[2] = power * minSin;
        }
        else
        {
            NormalizeVector(velocity, velocity);
            ScaleVector(velocity, power);
        }
    }
    else
    {
        NormalizeVector(velocity, velocity);
        ScaleVector(velocity, power);
    }

    // 2) Apply optional per-Hunter upward boost (analogous to z_lunge_up).
    if (!isSteepDive && lungeUp > 0.0)
    {
        if (velocity[2] < 0.0) velocity[2] = 0.0;
        velocity[2] += lungeUp;
    }

    TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velocity);
    g_PreMoveVel[client] = velocity;
    g_LaunchCount[client]++;

    // Record new flight baseline and deceleration budget from final launch XY.
    float launchHoriz = SquareRoot(velocity[0] * velocity[0] + velocity[1] * velocity[1]);
    if (launchHoriz >= FLIGHT_MIN_SPEED)
    {
        g_FlightActive[client] = true;
        g_FlightBaseDir[client][0] = velocity[0] / launchHoriz;
        g_FlightBaseDir[client][1] = velocity[1] / launchHoriz;
        g_FlightStartSpeed[client] = launchHoriz;
        float keep = g_MomentumKeep.FloatValue;
        float budget = launchHoriz * (1.0 - keep);
        if (budget < 0.0) budget = 0.0;
        g_FlightDecelBudget[client] = budget;
        g_FlightId[client]++;
    }
    else
    {
        ResetFlightState(client);
    }

    if (IsTraceActiveFor(client))
    {
        float baseYaw = launchHoriz >= FLIGHT_MIN_SPEED ? RadToDeg(ArcTangent2(velocity[1], velocity[0])) : 0.0;
        EmitTraceLine(
            "[SpecialHunterTrace] LAUNCH tick=%d #%d flight=%d wallKick=%d baseYaw=%.1f S0=%.1f vel=(%.1f,%.1f,%.1f) AA=%.0f power=%.0f theta=%.1f omega=%.1f budget=%.1f",
            GetGameTickCount(), GetClientUserId(client), g_FlightId[client], wasActiveOrWall,
            baseYaw, launchHoriz, velocity[0], velocity[1], velocity[2],
            g_LifeAA[client], power, g_LifeTurnAngle[client], g_LifeTurnRate[client], g_FlightDecelBudget[client]);
    }
    return true;
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon, int &subtype, int &cmdnum, int &tickcount, int &seed, int mouse[2])
{
    g_TraceTickArmed[client] = false;

    if (!CanMove(client))
    {
        if (g_OnWall[client]) ResetWallState(client);
        if (g_FlightActive[client]) ResetFlightState(client);
        return Plugin_Continue;
    }

    // Best-effort cache of velocity before movement (other plugins or engine movement may still alter it).
    float velocity[3];
    GetEntPropVector(client, Prop_Data, "m_vecVelocity", velocity);
    g_PreMoveVel[client] = velocity;

    // Landing clears current flight state without cancelling a queued lunge.
    bool onGround = (GetEntityFlags(client) & FL_ONGROUND) != 0;
    if (onGround && g_FlightActive[client])
        ResetFlightState(client);

    // Do not touch velocity while a lunge is pending execution.
    if (g_Pending[client])
    {
        if (GetGameTime() > g_PendingExpire[client])
            g_Pending[client] = false;
        else
            return Plugin_Continue;
    }

    if (onGround) return Plugin_Continue;

    // Pre-movement Source-style horizontal AirAccelerate supplement.
    float extra = g_LifeAA[client] - g_NativeAA.FloatValue;
    if (extra <= 0.0) return Plugin_Continue;

    float fwdMove = vel[0];
    float sideMove = vel[1];
    if (fwdMove == 0.0 && sideMove == 0.0) return Plugin_Continue;

    if (GetEntProp(client, Prop_Send, "m_bDucked") != 0)
    {
        fwdMove *= 0.33333333;
        sideMove *= 0.33333333;
    }

    float flatAngles[3], fwd[3], right[3], wish[3];
    flatAngles[1] = angles[1];
    GetAngleVectors(flatAngles, fwd, right, NULL_VECTOR);
    wish[0] = fwd[0] * fwdMove + right[0] * sideMove;
    wish[1] = fwd[1] * fwdMove + right[1] * sideMove;

    float wishSpeed = GetVectorLength(wish);
    if (wishSpeed < 0.001) return Plugin_Continue;
    NormalizeVector(wish, wish);

    float maxSpeed = GetEntPropFloat(client, Prop_Data, "m_flMaxspeed");
    if (maxSpeed <= 0.0) return Plugin_Continue;
    if (wishSpeed > maxSpeed) wishSpeed = maxSpeed;

    float capped = wishSpeed < 30.0 ? wishSpeed : 30.0;
    float addSpeed = capped - (velocity[0] * wish[0] + velocity[1] * wish[1]);

    float friction = 1.0;
    if (g_HasSurfaceFriction)
    {
        float sf = GetEntPropFloat(client, Prop_Data, "m_surfaceFriction");
        if (sf > 0.0) friction = sf;
    }

    float dt = GetTickInterval();
    float aaCapacity = extra * wishSpeed * dt * friction;

    float preVx = velocity[0];
    float preVy = velocity[1];

    if (g_FlightActive[client])
    {
        // Decouple lateral arc steering from addSpeed <= 0; only longitudinal speed change uses accelSpeed.
        float accelSpeed = 0.0;
        if (addSpeed > 0.0)
        {
            accelSpeed = aaCapacity;
            if (accelSpeed > addSpeed) accelSpeed = addSpeed;
        }

        float newVx, newVy;
        bool wrote = false;
        if (ComputeInertialArcXY(
            preVx, preVy,
            wish[0], wish[1], accelSpeed, aaCapacity,
            g_FlightBaseDir[client],
            g_LifeTurnAngle[client], g_LifeTurnRate[client], dt,
            g_BlockReverse.BoolValue,
            g_FlightDecelBudget[client],
            newVx, newVy))
        {
            velocity[0] = newVx;
            velocity[1] = newVy;
            TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velocity);
            g_PreMoveVel[client] = velocity;
            g_AATicks[client]++;
            wrote = true;
        }

        if (IsTraceActiveFor(client))
        {
            g_TraceTickArmed[client] = true;
            g_TraceTickWrote[client] = wrote;
            g_TraceWishYaw[client] = RadToDeg(ArcTangent2(wish[1], wish[0]));
            g_TracePreXY[client][0] = preVx;
            g_TracePreXY[client][1] = preVy;
            g_TraceWriteXY[client][0] = velocity[0];
            g_TraceWriteXY[client][1] = velocity[1];
            g_TraceWriteZ[client] = velocity[2];
        }
    }
    else
    {
        // Non-pounce airborne state: keep original Source AA condition without inheriting prior lunge sector.
        if (addSpeed <= 0.0) return Plugin_Continue;
        float accelSpeed = aaCapacity;
        if (accelSpeed > addSpeed) accelSpeed = addSpeed;
        velocity[0] += wish[0] * accelSpeed;
        velocity[1] += wish[1] * accelSpeed;
        TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velocity);
        g_PreMoveVel[client] = velocity;
        g_AATicks[client]++;
    }

    return Plugin_Continue;
}

public void OnPlayerRunCmdPost(int client, int buttons, int impulse, const float vel[3], const float angles[3], int weapon, int subtype, int cmdnum, int tickcount, int seed, const int mouse[2])
{
    if (!g_Special[client]) return;

    if (g_TraceTickArmed[client])
    {
        g_TraceTickArmed[client] = false;
        if (IsTraceActiveFor(client))
        {
            float postVel[3];
            GetEntPropVector(client, Prop_Data, "m_vecVelocity", postVel);
            float delta = g_FlightActive[client] ? ComputeSignedOffsetDeg(g_FlightBaseDir[client], postVel[0], postVel[1]) : 0.0;
            EmitTraceLine(
                "[SpecialHunterTrace] TICK tick=%d #%d flight=%d wishYaw=%.1f pre=(%.1f,%.1f) write=(%.1f,%.1f) post=(%.1f,%.1f) z=%.1f wrote=%d delta=%.1f budget=%.1f",
                GetGameTickCount(), GetClientUserId(client), g_FlightId[client], g_TraceWishYaw[client],
                g_TracePreXY[client][0], g_TracePreXY[client][1],
                g_TraceWriteXY[client][0], g_TraceWriteXY[client][1],
                postVel[0], postVel[1], g_TraceWriteZ[client],
                g_TraceTickWrote[client], delta, g_FlightDecelBudget[client]);
        }
    }

    // 1) Maintain/clear wall-contact and flight states on every tick (never blocked by !g_Pending).
    MaintainWallState(client);
    if (g_FlightActive[client] && (!CanMove(client) || (GetEntityFlags(client) & FL_ONGROUND)))
        ResetFlightState(client);

    // 2) Handle pending lunge / active wall-kick launch.
    if (!g_Pending[client]) return;
    if (!CanMove(client) || GetGameTime() > g_PendingExpire[client])
    {
        g_Pending[client] = false;
        return;
    }

    // Read-only check: wait until the engine consumes m_queuedLunge into m_vecVelocity.
    if (HasQueuedLunge(client)) return;

    if (ApplyLaunch(client))
        g_Pending[client] = false;
}

public Action Command_Status(int client, int args)
{
    ReplyToCommand(client,
        "[SpecialHunter] v1.5.1 chance=%.1f%% rerollLunge=%d rerollWall=%d(cd=%.2fs detach=%.2fs) AA=[%.0f..%.0f] power=[%.0f..%.0f] minPitch=[%.1f..%.1f] lungeUp=[%.0f..%.0f] turnAngle=[%.1f..%.1f] turnRate=[%.1f..%.1f] keep=%.2f blockRev=%d (nativeAA=%.1f)",
        g_Chance.FloatValue, g_RerollOnLunge.IntValue, g_RerollOnWall.IntValue, g_WallCooldown.FloatValue, g_WallDetachTime.FloatValue,
        g_AAMin.FloatValue, g_AAMax.FloatValue, g_PowerMin.FloatValue, g_PowerMax.FloatValue,
        g_MinPitchMin.FloatValue, g_MinPitchMax.FloatValue, g_LungeUpMin.FloatValue, g_LungeUpMax.FloatValue,
        g_TurnAngleMin.FloatValue, g_TurnAngleMax.FloatValue, g_TurnRateMin.FloatValue, g_TurnRateMax.FloatValue,
        g_MomentumKeep.FloatValue, g_BlockReverse.IntValue, g_NativeAA.FloatValue);

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsAIHunter(i)) continue;
        float curDelta = 0.0;
        if (g_FlightActive[i])
        {
            float velocity[3];
            GetEntPropVector(i, Prop_Data, "m_vecVelocity", velocity);
            curDelta = ComputeSignedOffsetDeg(g_FlightBaseDir[i], velocity[0], velocity[1]);
        }
        ReplyToCommand(client,
            "[SpecialHunter] #%d %N special=%d onWall=%d flight=%d(%d) AA=%.0f power=%.0f minPitch=%.1f lungeUp=%.0f theta=%.1f omega=%.1f delta=%.1f budget=%.1f launches=%d wallRerolls=%d aaTicks=%d",
            GetClientUserId(i), i, g_Special[i], g_OnWall[i], g_FlightActive[i], g_FlightId[i],
            g_LifeAA[i], g_LifePower[i], g_LifeMinPitch[i], g_LifeLungeUp[i],
            g_LifeTurnAngle[i], g_LifeTurnRate[i], curDelta, g_FlightDecelBudget[i],
            g_LaunchCount[i], g_WallRerolls[i], g_AATicks[i]);
    }
    return Plugin_Handled;
}

public Action Command_Trace(int client, int args)
{
    if (args < 1)
    {
        float rem = g_TraceEndTime > GetGameTime() ? (g_TraceEndTime - GetGameTime()) : 0.0;
        ReplyToCommand(client, "[SpecialHunter] Usage: sm_hunter_special_trace <seconds> [userid] (0=stop). Active remaining=%.1fs", rem);
        return Plugin_Handled;
    }

    char arg1[16];
    GetCmdArg(1, arg1, sizeof(arg1));
    float duration = StringToFloat(arg1);
    if (duration <= 0.0)
    {
        g_TraceEndTime = 0.0;
        g_TraceTargetSerial = 0;
        g_TraceViewerSerial = 0;
        ReplyToCommand(client, "[SpecialHunter] Trace stopped.");
        return Plugin_Handled;
    }

    if (duration > 60.0) duration = 60.0;

    int targetSerial = 0;
    if (args >= 2)
    {
        char arg2[16];
        GetCmdArg(2, arg2, sizeof(arg2));
        int userid = StringToInt(arg2);
        int target = GetClientOfUserId(userid);
        if (target <= 0 || !IsAIHunter(target) || !g_Special[target])
        {
            ReplyToCommand(client, "[SpecialHunter] Userid #%d is not a living special AI Hunter.", userid);
            return Plugin_Handled;
        }
        targetSerial = GetClientSerial(target);
    }

    g_TraceEndTime = GetGameTime() + duration;
    g_TraceTargetSerial = targetSerial;
    g_TraceViewerSerial = client > 0 ? GetClientSerial(client) : 0;
    ReplyToCommand(client, "[SpecialHunter] Trace armed for %.1fs (targetSerial=%d; 0=auto-lock first special AI Hunter).", duration, targetSerial);
    return Plugin_Handled;
}

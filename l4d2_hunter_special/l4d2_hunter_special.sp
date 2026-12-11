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
    description = "Per-life and per-lunge randomized AI Hunter lunge power, pitch, upward boost, and pre-movement air acceleration",
    version = "1.4.1",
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
    g_NativeAA;

bool
    g_Special[MAXPLAYERS + 1],
    g_Pending[MAXPLAYERS + 1],
    g_TouchHooked[MAXPLAYERS + 1],
    g_OnWall[MAXPLAYERS + 1];

float
    g_LifeAA[MAXPLAYERS + 1],
    g_LifePower[MAXPLAYERS + 1],
    g_LifeMinPitch[MAXPLAYERS + 1],
    g_LifeLungeUp[MAXPLAYERS + 1],
    g_PendingExpire[MAXPLAYERS + 1],
    g_NextWallReroll[MAXPLAYERS + 1],
    g_WallSuppressUntil[MAXPLAYERS + 1],
    g_WallDetachStart[MAXPLAYERS + 1],
    g_PreMoveVel[MAXPLAYERS + 1][3],
    g_WallNormal[MAXPLAYERS + 1][3];

int
    g_LaunchCount[MAXPLAYERS + 1],
    g_AATicks[MAXPLAYERS + 1],
    g_WallRerolls[MAXPLAYERS + 1];

bool g_CheckedSurfaceFriction, g_HasSurfaceFriction;

public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_Left4Dead2)
        SetFailState("This plugin requires Left 4 Dead 2.");

    g_Chance = CreateConVar("sm_hunter_special_chance", "35.0", "Chance per AI Hunter spawn, percent (0=none, 100=all). Future spawns only.", FCVAR_NONE, true, 0.0, true, 100.0);
    g_RerollOnLunge = CreateConVar("sm_hunter_special_reroll_on_lunge", "1", "Reroll power/AA/min_pitch/lunge_up on each lunge or wall-kick (0=spawn once, 1=every lunge).", FCVAR_NONE, true, 0.0, true, 1.0);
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
    g_LungeUpMax = CreateConVar("sm_hunter_special_lunge_up_max", "260.0", "Maximum extra upward Z velocity on launch, units/sec (0=off).", FCVAR_NONE, true, 0.0, true, 2000.0);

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

void Clear(int client)
{
    UnhookTouch(client);
    ResetWallState(client);
    g_Special[client] = false;
    g_Pending[client] = false;
    g_LifeAA[client] = 0.0;
    g_LifePower[client] = 0.0;
    g_LifeMinPitch[client] = 0.0;
    g_LifeLungeUp[client] = 0.0;
    g_PendingExpire[client] = 0.0;
    g_NextWallReroll[client] = 0.0;
    g_WallSuppressUntil[client] = 0.0;
    g_PreMoveVel[client][0] = 0.0;
    g_PreMoveVel[client][1] = 0.0;
    g_PreMoveVel[client][2] = 0.0;
    g_LaunchCount[client] = 0;
    g_AATicks[client] = 0;
    g_WallRerolls[client] = 0;
}

public void OnClientPutInServer(int client) { Clear(client); }
public void OnClientDisconnect(int client)
{
    g_TouchHooked[client] = false;
    Clear(client);
}
public void OnMapStart() { ResetAll(); }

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
    if (now < g_WallSuppressUntil[client] || now < g_NextWallReroll[client]) return;

    RollAAOnly(client);
    g_NextWallReroll[client] = now + g_WallCooldown.FloatValue;
    g_WallRerolls[client]++;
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

bool ApplyLaunch(int client)
{
    if (!CanMove(client) || (GetEntityFlags(client) & FL_ONGROUND)) return false;
    float velocity[3];
    GetEntPropVector(client, Prop_Data, "m_vecVelocity", velocity);
    float speed = GetVectorLength(velocity);
    if (speed < 1.0) return false;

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
    return true;
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon, int &subtype, int &cmdnum, int &tickcount, int &seed, int mouse[2])
{
    if (!CanMove(client))
    {
        if (g_OnWall[client]) ResetWallState(client);
        return Plugin_Continue;
    }

    // Best-effort cache of velocity before movement (other plugins or engine movement may still alter it).
    float velocity[3];
    GetEntPropVector(client, Prop_Data, "m_vecVelocity", velocity);
    g_PreMoveVel[client] = velocity;

    // Do not touch velocity while a lunge is pending execution.
    if (g_Pending[client])
    {
        if (GetGameTime() > g_PendingExpire[client])
            g_Pending[client] = false;
        else
            return Plugin_Continue;
    }

    if (GetEntityFlags(client) & FL_ONGROUND) return Plugin_Continue;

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
    if (addSpeed <= 0.0) return Plugin_Continue;

    float friction = 1.0;
    if (g_HasSurfaceFriction)
    {
        float sf = GetEntPropFloat(client, Prop_Data, "m_surfaceFriction");
        if (sf > 0.0) friction = sf;
    }

    float accelSpeed = extra * wishSpeed * GetTickInterval() * friction;
    if (accelSpeed > addSpeed) accelSpeed = addSpeed;

    velocity[0] += wish[0] * accelSpeed;
    velocity[1] += wish[1] * accelSpeed;
    TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velocity);
    // Keep best-effort velocity cache synced with this plugin's AA adjustment.
    g_PreMoveVel[client] = velocity;
    g_AATicks[client]++;
    return Plugin_Continue;
}

public void OnPlayerRunCmdPost(int client, int buttons, int impulse, const float vel[3], const float angles[3], int weapon, int subtype, int cmdnum, int tickcount, int seed, const int mouse[2])
{
    if (!g_Special[client]) return;

    // 1) Maintain/clear wall-contact state on every tick (never blocked by !g_Pending).
    MaintainWallState(client);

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
        "[SpecialHunter] chance=%.1f%% rerollLunge=%d rerollWall=%d(cd=%.2fs detach=%.2fs) AA=[%.0f..%.0f] power=[%.0f..%.0f] minPitch=[%.1f..%.1f] lungeUp=[%.0f..%.0f] (nativeAA=%.1f)",
        g_Chance.FloatValue, g_RerollOnLunge.IntValue, g_RerollOnWall.IntValue, g_WallCooldown.FloatValue, g_WallDetachTime.FloatValue,
        g_AAMin.FloatValue, g_AAMax.FloatValue, g_PowerMin.FloatValue, g_PowerMax.FloatValue,
        g_MinPitchMin.FloatValue, g_MinPitchMax.FloatValue, g_LungeUpMin.FloatValue, g_LungeUpMax.FloatValue,
        g_NativeAA.FloatValue);

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsAIHunter(i)) continue;
        ReplyToCommand(client,
            "[SpecialHunter] #%d %N special=%d onWall=%d AA=%.0f power=%.0f minPitch=%.1f lungeUp=%.0f launches=%d wallRerolls=%d aaTicks=%d",
            GetClientUserId(i), i, g_Special[i], g_OnWall[i], g_LifeAA[i], g_LifePower[i], g_LifeMinPitch[i], g_LifeLungeUp[i],
            g_LaunchCount[i], g_WallRerolls[i], g_AATicks[i]);
    }
    return Plugin_Handled;
}

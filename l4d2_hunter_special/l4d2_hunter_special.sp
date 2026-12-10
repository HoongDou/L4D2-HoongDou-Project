#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>

public Plugin myinfo =
{
    name = "L4D2 Special Hunter",
    author = "HoongDou",
    description = "Per-life random AI Hunter lunge power and pre-movement air acceleration",
    version = "1.2.0",
    url = ""
};

ConVar g_Chance, g_AA, g_Power, g_MinPitch, g_NativeAA;
bool g_Special[MAXPLAYERS + 1], g_Pending[MAXPLAYERS + 1];
float g_LifeAA[MAXPLAYERS + 1], g_LifePower[MAXPLAYERS + 1], g_LifeMinPitch[MAXPLAYERS + 1], g_PendingExpire[MAXPLAYERS + 1];
int g_LaunchCount[MAXPLAYERS + 1], g_AATicks[MAXPLAYERS + 1];
bool g_CheckedSurfaceFriction, g_HasSurfaceFriction;

public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_Left4Dead2)
        SetFailState("This plugin requires Left 4 Dead 2.");

    g_Chance = CreateConVar("sm_hunter_special_chance", "35.0", "Chance per AI Hunter spawn, percent (0=none, 100=all). Changes affect future spawns.", FCVAR_NONE, true, 0.0, true, 100.0);
    g_AA = CreateConVar("sm_hunter_special_airaccelerate", "2000.0", "Target air acceleration for special AI Hunters (pre-movement supplement). Future spawns only.", FCVAR_NONE, true, 0.0, true, 10000.0);
    g_Power = CreateConVar("sm_hunter_special_lunge_power", "800.0", "Special AI Hunter launch vector magnitude, units/sec. Future spawns only.", FCVAR_NONE, true, 1.0, true, 5000.0);
    g_MinPitch = CreateConVar("sm_hunter_special_min_pitch", "32.0", "Minimum upward launch pitch in degrees for special AI Hunters (0=preserve original pitch). Future spawns only.", FCVAR_NONE, true, 0.0, true, 75.0);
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
    RegAdminCmd("sm_hunter_special_status", Command_Status, ADMFLAG_GENERIC, "List living AI Hunters and their per-life ability values.");
}

void Clear(int client)
{
    g_Special[client] = false;
    g_Pending[client] = false;
    g_LifeAA[client] = 0.0;
    g_LifePower[client] = 0.0;
    g_LifeMinPitch[client] = 0.0;
    g_PendingExpire[client] = 0.0;
    g_LaunchCount[client] = 0;
    g_AATicks[client] = 0;
}

public void OnClientPutInServer(int client) { Clear(client); }
public void OnClientDisconnect(int client) { Clear(client); }
public void OnMapStart() { ResetAll(); }

void ResetAll()
{
    for (int i = 1; i <= MaxClients; i++) Clear(i);
}

public void Event_Reset(Event event, const char[] name, bool dontBroadcast) { ResetAll(); }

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
        g_LifeAA[client] = g_AA.FloatValue;
        g_LifePower[client] = g_Power.FloatValue;
        g_LifeMinPitch[client] = g_MinPitch.FloatValue;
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

    float power = g_LifePower[client];
    float minPitch = g_LifeMinPitch[client];
    float horiz = SquareRoot(velocity[0] * velocity[0] + velocity[1] * velocity[1]);

    // Preserve the horizontal yaw chosen by the engine/AI. Only lift flat/shallow launches
    // up to minPitch (skip steep downward dives from high ground, < -25 deg).
    if (minPitch > 0.0 && horiz >= 0.001)
    {
        float curSin = velocity[2] / speed;
        float minRad = DegToRad(minPitch);
        float minSin = Sine(minRad);
        if (curSin < minSin && curSin > -0.4226)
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

    TeleportEntity(client, NULL_VECTOR, NULL_VECTOR, velocity);
    g_LaunchCount[client]++;
    return true;
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon, int &subtype, int &cmdnum, int &tickcount, int &seed, int mouse[2])
{
    if (!CanMove(client)) return Plugin_Continue;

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
    // Running before ProcessMovement lets native AirAccelerate add the remaining native share
    // and lets TryPlayerMove integrate & clip against walls/ceilings on the same tick.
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

    float velocity[3];
    GetEntPropVector(client, Prop_Data, "m_vecVelocity", velocity);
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
    g_AATicks[client]++;
    return Plugin_Continue;
}

public void OnPlayerRunCmdPost(int client, int buttons, int impulse, const float vel[3], const float angles[3], int weapon, int subtype, int cmdnum, int tickcount, int seed, const int mouse[2])
{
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
    ReplyToCommand(client, "[SpecialHunter] Future AI hunter spawns: chance=%.2f%% AA=%.1f power=%.1f minPitch=%.1f (native AA=%.1f)", g_Chance.FloatValue, g_AA.FloatValue, g_Power.FloatValue, g_MinPitch.FloatValue, g_NativeAA.FloatValue);
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsAIHunter(i)) continue;
        ReplyToCommand(client, "[SpecialHunter] #%d %N special=%d AA=%.1f power=%.1f minPitch=%.1f launches=%d aaTicks=%d", GetClientUserId(i), i, g_Special[i], g_LifeAA[i], g_LifePower[i], g_LifeMinPitch[i], g_LaunchCount[i], g_AATicks[i]);
    }
    return Plugin_Handled;
}

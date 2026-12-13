/*
 * Derived from CompetitiveWithAnne optional/AnneHappy/1vai.sp (东, v1.2).
 * Upstream commit f3061828cc2c6e120aabe938da727b19dbb731b5.
 * GPL-3.0-or-later, SourceMod linking exception as permitted by upstream.
 * Keeps Anne's animation-cycle mechanism, with round/team/replacement lifetime guards.
 */
#pragma semicolon 1
#pragma newdecls required
#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <left4dhooks>

bool g_Active;
bool g_Hooked[MAXPLAYERS + 1];
public Plugin myinfo = {
    name = "Single quick Standup",
    author = "HoongDou",
    description = "1vai instant getup for the single preset",
    version = "1.0.3",
    url = ""
};
public void OnPluginStart()
{
    HookEvent("player_hurt", AuditSlam);
    for (int i = 1; i <= MaxClients; i++)
        if (IsClientInGame(i)) OnClientPutInServer(i);
    HookEvent("tongue_release", Released);
    HookEvent("charger_pummel_end", Released);
    HookEvent("pounce_end", Released);
    HookEvent("jockey_ride_end", Released);
    HookEvent("player_left_start_area", LeftStart);
    RequestFrame(CheckStart);
    HookEvent("round_start", Event_Reset, EventHookMode_PostNoCopy);
    HookEvent("round_end", Event_Reset, EventHookMode_PostNoCopy);
    HookEvent("player_spawn", Event_Player);
    HookEvent("player_team", Event_Player);
    HookEvent("player_bot_replace", Event_Replace);
    HookEvent("bot_player_replace", Event_Replace);
}
public void OnClientPutInServer(int client)
{
    g_Hooked[client] = false;
    SDKHook(client, SDKHook_OnTakeDamage, AdjustSlam);
}
public void OnClientDisconnect(int client) { g_Hooked[client] = false; }
public void OnMapEnd() { ResetHooks(); }
public void OnPluginEnd() { ResetHooks(); }
void Event_Reset(Event event, const char[] name, bool dontBroadcast) { ResetHooks(); }
void ResetHooks()
{
    g_Active = false;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (g_Hooked[i] && IsClientInGame(i)) SDKUnhook(i, SDKHook_PostThinkPost, CancelGetup);
        g_Hooked[i] = false;
    }
}
void Attach(int client)
{
    if (!g_Active || client < 1 || !IsClientInGame(client) || GetClientTeam(client) != 2) return;
    if (!g_Hooked[client])
    {
        SDKHook(client, SDKHook_PostThinkPost, CancelGetup);
        g_Hooked[client] = true;
    }
}
void CheckStart(any unused = 0)
{
    if (!g_Active && L4D_HasAnySurvivorLeftSafeArea()) Activate();
}
void LeftStart(Event event, const char[] name, bool silent) { Activate(); }
void Released(Event event, const char[] name, bool silent)
{
    int userid = event.GetInt("victim");
    int client = GetClientOfUserId(userid);
    if (client < 1 || !IsClientInGame(client) || GetClientTeam(client) != 2 || !IsPlayerAlive(client)) return;
    bool wasActive = g_Active;
    if (!g_Active) Activate();
    Attach(client);
    RequestFrame(Frame_Attach, userid);
    LogMessage("[SingleGetup] %s active_before=%d hooked=%d", name, wasActive, g_Hooked[client]);
}
public Action L4D_OnFirstSurvivorLeftSafeArea(int client)
{
    Activate();
    return Plugin_Continue;
}
void Activate()
{
    g_Active = true;
    for (int i = 1; i <= MaxClients; i++) Attach(i);
}
void Event_Player(Event event, const char[] name, bool dontBroadcast)
{
    RequestFrame(Frame_Attach, event.GetInt("userid"));
}
void Frame_Attach(any userid) { Attach(GetClientOfUserId(userid)); }
void Event_Replace(Event event, const char[] name, bool dontBroadcast)
{
    RequestFrame(Frame_Attach, event.GetInt("bot"));
    RequestFrame(Frame_Attach, event.GetInt("player"));
}
void CancelGetup(int client)
{
    if (g_Active && IsPlayerAlive(client) && GetClientTeam(client) == 2)
        SetEntPropFloat(client, Prop_Send, "m_flCycle", 1000.0);
}

int g_SlamAttacker[MAXPLAYERS + 1];

public Action L4D2_OnSlammedSurvivor(int victim, int attacker, bool &wall, bool &deadly)
{
    if (victim < 1 || victim > MaxClients || attacker < 1 || attacker > MaxClients)
        return Plugin_Continue;
    if (!deadly && IsClientInGame(victim) && IsClientInGame(attacker)
        && GetClientTeam(victim) == 2 && GetClientTeam(attacker) == 3
        && GetEntProp(attacker, Prop_Send, "m_zombieClass") == 6
        && IsPlayerAlive(victim) && !GetEntProp(victim, Prop_Send, "m_isIncapacitated"))
        g_SlamAttacker[victim] = attacker;
    return Plugin_Continue;
}

public void L4D2_OnSlammedSurvivor_Post(int victim, int attacker, bool wall, bool deadly)
{
    if (victim > 0 && victim <= MaxClients) g_SlamAttacker[victim] = 0;
}

public void L4D2_OnSlammedSurvivor_PostHandled(int victim, int attacker, bool wall, bool deadly)
{
    if (victim > 0 && victim <= MaxClients) g_SlamAttacker[victim] = 0;
}

Action AdjustSlam(int victim, int &attacker, int &inflictor, float &damage, int &type)
{
    if (attacker <= 0 || g_SlamAttacker[victim] != attacker || type != DMG_CLUB || damage != 10.0)
        return Plugin_Continue;
    g_SlamAttacker[victim] = 0;
    damage = 24.0;
    LogMessage("[SingleGetup] primary slam 10 -> 24");
    return Plugin_Changed;
}

void AuditSlam(Event event, const char[] name, bool silent)
{
    int attacker = GetClientOfUserId(event.GetInt("attacker"));
    if (attacker && IsClientInGame(attacker) && GetClientTeam(attacker) == 3
        && GetEntProp(attacker, Prop_Send, "m_zombieClass") == 6)
        LogMessage("[SingleGetup] Charger dmg_health=%d", event.GetInt("dmg_health"));
}

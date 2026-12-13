#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>

// Required native dependency: never award healing without the ready-up gate.
#if !defined REQUIRE_PLUGIN
    #define REQUIRE_PLUGIN
#endif
#include <readyup>

public Plugin myinfo =
{
    name = "HoongDou Kill Heal",
    author = "HoongDou",
    description = "Permanent health for the survivor who kills a non-Tank special infected.",
    version = "1.1.0",
    url = ""
};

ConVar g_Amount;
ConVar g_DecayRate;
bool g_DeathConsumed[MAXPLAYERS + 1];

public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_Left4Dead2)
    {
        SetFailState("This plugin supports Left 4 Dead 2 only.");
    }

    g_DecayRate = FindConVar("pain_pills_decay_rate");
    if (g_DecayRate == null)
    {
        SetFailState("Missing pain_pills_decay_rate.");
    }

    g_Amount = CreateConVar("hoongdou_killheal_amount", "0",
        "Permanent HP per non-Tank special infected kill; 0 disables.",
        0, true, 0.0, true, 100.0);
    // ConVars can survive plugin unload/reload. A fresh mode always starts off.
    g_Amount.RestoreDefault();
    g_Amount.IntValue = 0;
    RegAdminCmd("sm_hoongdou_killheal", Command_KillHeal, ADMFLAG_ROOT,
        "sm_hoongdou_killheal <0..100> - 0 disables kill healing");

    HookEvent("player_death", Event_PlayerDeath, EventHookMode_Post);
    HookEvent("player_spawn", Event_PlayerSpawn, EventHookMode_Post);
    HookEvent("round_start", Event_ResetDeaths, EventHookMode_PostNoCopy);
    HookEvent("round_end", Event_ResetDeaths, EventHookMode_PostNoCopy);
}

public void OnPluginEnd()
{
    if (g_Amount != null)
    {
        g_Amount.IntValue = 0;
    }
}

public void OnMapStart()
{
    ResetDeaths();
}

public void OnMapEnd()
{
    ResetDeaths();
}

public void OnClientPutInServer(int client)
{
    g_DeathConsumed[client] = false;
}

public void OnClientDisconnect(int client)
{
    g_DeathConsumed[client] = false;
}

public void Event_ResetDeaths(Event event, const char[] name, bool dontBroadcast)
{
    ResetDeaths();
}

void ResetDeaths()
{
    for (int client = 1; client <= MaxClients; client++)
    {
        g_DeathConsumed[client] = false;
    }
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client > 0)
    {
        g_DeathConsumed[client] = false;
    }
}

public Action Command_KillHeal(int client, int args)
{
    // Raw text rejects quotes, signs, fractions, suffixes, extra arguments and
    // truncated/overflowing input, instead of accepting StringToInt's prefix.
    char argument[64];
    int length = GetCmdArgString(argument, sizeof(argument));
    TrimString(argument);
    int amount;
    if (args != 1 || length >= sizeof(argument) - 1 || !ParseAmount(argument, amount))
    {
        ReplyToCommand(client, "[!] 用法: sm_hoongdou_killheal <0..100>");
        return Plugin_Handled;
    }

    int previous = g_Amount.IntValue;
    g_Amount.IntValue = amount;
    LogAction(client, -1, "\"%L\" set hoongdou_killheal_amount: %d -> %d", client, previous, amount);
    if (amount == 0)
    {
        PrintToChatAll(" \x04[!]\x01 杀特回血: \x05关闭");
    }
    else
    {
        PrintToChatAll(" \x04[!]\x01 杀特回血: \x05+%d HP", amount);
    }
    if (client == 0)
    {
        PrintToServer("[!] hoongdou_killheal_amount = %d", amount);
    }
    return Plugin_Handled;
}

bool ParseAmount(const char[] argument, int &amount)
{
    int length = strlen(argument);
    if (length < 1 || length > 3)
    {
        return false;
    }
    amount = 0;
    for (int i = 0; i < length; i++)
    {
        if (argument[i] < '0' || argument[i] > '9')
        {
            return false;
        }
        amount = amount * 10 + argument[i] - '0';
    }
    return amount <= 100;
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    int victim = GetClientOfUserId(event.GetInt("userid"));
    if (victim < 1 || !IsClientInGame(victim) || GetClientTeam(victim) != 3
        || IsPlayerAlive(victim) || g_DeathConsumed[victim])
    {
        return;
    }
    // Consume even when disabled/in ready/incapped: replaying a death must not
    // become eligible just because settings or the killer's state changed.
    g_DeathConsumed[victim] = true;
    int zombieClass = GetEntProp(victim, Prop_Send, "m_zombieClass");
    if (zombieClass < 1 || zombieClass > 6 || GetEntProp(victim, Prop_Send, "m_isGhost") != 0)
    {
        return;
    }

    int killer = GetClientOfUserId(event.GetInt("attacker"));
    int amount = g_Amount.IntValue;
    if (amount <= 0 || IsInReady() || killer < 1 || killer == victim
        || !IsClientInGame(killer) || GetClientTeam(killer) != 2 || !IsPlayerAlive(killer)
        || GetEntProp(killer, Prop_Send, "m_isIncapacitated") != 0)
    {
        return;
    }

    int health = GetClientHealth(killer);
    int maximum = 100;
    if (HasEntProp(killer, Prop_Data, "m_iMaxHealth"))
    {
        maximum = GetEntProp(killer, Prop_Data, "m_iMaxHealth");
    }
    else if (HasEntProp(killer, Prop_Send, "m_iMaxHealth"))
    {
        maximum = GetEntProp(killer, Prop_Send, "m_iMaxHealth");
    }
    if (maximum < 1 || maximum > 10000)
    {
        maximum = 100;
    }
    // Do not revive or lower pre-existing over-max permanent health.
    if (health < 1 || health >= maximum)
    {
        return;
    }
    int healed = health + amount;
    if (healed > maximum)
    {
        healed = maximum;
    }

    float now = GetGameTime();
    float elapsed = now - GetEntPropFloat(killer, Prop_Send, "m_healthBufferTime");
    if (elapsed < 0.0)
    {
        elapsed = 0.0;
    }
    float decay = g_DecayRate.FloatValue;
    if (decay < 0.0)
    {
        decay = 0.0;
    }
    float temporary = GetEntPropFloat(killer, Prop_Send, "m_healthBuffer") - elapsed * decay;
    if (temporary < 0.0)
    {
        temporary = 0.0;
    }
    float room = float(maximum - healed);
    if (temporary > room)
    {
        temporary = room;
    }
    SetEntityHealth(killer, healed);
    SetEntPropFloat(killer, Prop_Send, "m_healthBuffer", temporary);
    SetEntPropFloat(killer, Prop_Send, "m_healthBufferTime", now);
}

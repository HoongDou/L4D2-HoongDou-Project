#pragma semicolon 1
#pragma newdecls required
#include <sourcemod>

#define GUARD_COUNT 8
static const char GuardNames[][] = {
    "z_jockey_ride_damage",
    "z_pounce_damage",
    "z_witch_damage_per_kill_hit",
    "tongue_hit_delay",
    "sv_infected_ceda_vomitjar_probability",
    "versus_boss_flow_team_variation",
    "hunter_pz_claw_dmg",
    "jockey_pz_claw_dmg"
};
static const char GuardValues[][] = {"24", "24", "100", "13", "0", "0", "0", "0"};
ConVar g_Guards[GUARD_COUNT];
bool g_Writing;

public Plugin myinfo = {
    name = "HoongDou Single CVar Guard",
    author = "HoongDou",
    description = "Restores HoongDou Single values after mode/VScript/config writes",
    version = "1.0.0"
};

public void OnPluginStart()
{
    for (int i = 0; i < GUARD_COUNT; i++)
    {
        g_Guards[i] = FindConVar(GuardNames[i]);
        if (g_Guards[i] == null)
        {
            LogError("[single-cvar-guard] Missing ConVar %s", GuardNames[i]);
            continue;
        }
        g_Guards[i].AddChangeHook(OnGuardChanged);
    }
    CreateTimer(0.2, Timer_Enforce, _, TIMER_REPEAT);
    RequestFrame(Frame_Enforce);
}

public void OnPluginEnd()
{
    for (int i = 0; i < GUARD_COUNT; i++)
        if (g_Guards[i] != null) g_Guards[i].RemoveChangeHook(OnGuardChanged);
}

void OnGuardChanged(ConVar cvar, const char[] oldValue, const char[] newValue)
{
    if (g_Writing || StrEqual(oldValue, newValue)) return;
    int index = FindGuard(cvar);
    if (index < 0 || StrEqual(newValue, GuardValues[index])) return;
    LogMessage("[single-cvar-guard] Restoring %s: %s -> %s", GuardNames[index], newValue, GuardValues[index]);
    SetGuard(index);
}

int FindGuard(ConVar cvar)
{
    for (int i = 0; i < GUARD_COUNT; i++) if (g_Guards[i] == cvar) return i;
    return -1;
}

void SetGuard(int index)
{
    if (g_Guards[index] == null) return;
    char current[64];
    g_Guards[index].GetString(current, sizeof(current));
    if (StrEqual(current, GuardValues[index])) return;
    g_Writing = true;
    g_Guards[index].SetString(GuardValues[index], false, false);
    g_Writing = false;
}

void EnforceAll()
{
    for (int i = 0; i < GUARD_COUNT; i++) SetGuard(i);
}

void Frame_Enforce(any unused) { EnforceAll(); }
Action Timer_Enforce(Handle timer) { EnforceAll(); return Plugin_Continue; }

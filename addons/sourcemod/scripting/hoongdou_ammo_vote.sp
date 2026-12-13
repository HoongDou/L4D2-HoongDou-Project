#pragma semicolon 1
#pragma newdecls required
#include <sourcemod>
#include <sdktools>
#include <readyup>

public Plugin myinfo = {
    name = "HoongDou Ammo Vote Control",
    author = "HoongDou",
    description = "Normal / infinite reserve / no primary ammo consumption",
    version = "1.0.0"
};
ConVar g_Primary;
int g_Mode;

public void OnPluginStart()
{
    g_Primary = FindConVar("sv_infinite_primary_ammo");
    if (g_Primary == null) SetFailState("Missing sv_infinite_primary_ammo");
    RegAdminCmd("sm_hoongdou_ammo", Command_Ammo, ADMFLAG_ROOT, "0=normal, 1=infinite reserve, 2=no primary consumption");
    CreateConVar("hoongdou_ammo_vote_version", "1.0.0", "Version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
    g_Primary.AddChangeHook(PrimaryChanged);
    CreateTimer(0.1, Timer_Ammo, _, TIMER_REPEAT);
}

public void OnPluginEnd()
{
    g_Primary.RemoveChangeHook(PrimaryChanged);
    // Preserve ReadyUp's own unlimited primary while waiting for ready.
    g_Primary.SetBool(IsInReady());
}

public void OnRoundIsLive() { ApplyMode(); }
public void OnReadyUpInitiate() { ApplyMode(); }

void ApplyMode()
{
    bool desired = IsInReady() || g_Mode == 2;
    if (g_Primary.BoolValue != desired) g_Primary.SetBool(desired, false);
}

void PrimaryChanged(ConVar cvar, const char[] oldValue, const char[] newValue)
{
    // ReadyUp sets false before OnRoundIsLive: that forward reapplies the vote.
    // During live, retain no-consumption after any external primary reset.
    if (!IsInReady() && g_Mode == 2 && !cvar.BoolValue) cvar.SetBool(true, false);
}

Action Command_Ammo(int client, int args)
{
    char value[16];
    GetCmdArgString(value, sizeof(value));
    TrimString(value);
    if (args != 1 || strlen(value) != 1 || value[0] < '0' || value[0] > '2')
    {
        ReplyToCommand(client, "[红豆] 用法：sm_hoongdou_ammo <0|1|2>；0正常，1无限后备，2主武器子弹不消耗。");
        return Plugin_Handled;
    }
    g_Mode = value[0] - '0';
    ApplyMode();
    static const char labels[][] = {"关闭无限子弹", "无限子弹（仅后备弹药，仍需换弹）", "无限子弹（主武器子弹不消耗）"};
    PrintToChatAll("\x04[红豆]\x01 已设置：%s。", labels[g_Mode]);
    ReplyToCommand(client, "[红豆] ammo_mode=%d", g_Mode);
    LogAction(client, -1, "\"%L\" set ammo_mode=%d", client, g_Mode);
    return Plugin_Handled;
}

// Use the server's configured reserve capacity, rather than raising global
// ammo limits or giving enormous reserve values that remain after disabling.
ConVar ReserveCapacity(const char[] weapon)
{
    if (StrEqual(weapon, "weapon_smg") || StrEqual(weapon, "weapon_smg_silenced") || StrEqual(weapon, "weapon_smg_mp5"))
        return FindConVar("ammo_smg_max");
    if (StrEqual(weapon, "weapon_pumpshotgun") || StrEqual(weapon, "weapon_shotgun_chrome"))
        return FindConVar("ammo_shotgun_max");
    if (StrEqual(weapon, "weapon_autoshotgun") || StrEqual(weapon, "weapon_shotgun_spas"))
        return FindConVar("ammo_autoshotgun_max");
    if (StrEqual(weapon, "weapon_hunting_rifle")) return FindConVar("ammo_huntingrifle_max");
    if (StrContains(weapon, "weapon_sniper_") == 0) return FindConVar("ammo_sniperrifle_max");
    if (StrEqual(weapon, "weapon_grenade_launcher")) return FindConVar("ammo_grenadelauncher_max");
    if (StrEqual(weapon, "weapon_rifle_m60")) return null; // M60 has no reloadable reserve.
    if (StrContains(weapon, "weapon_rifle") == 0) return FindConVar("ammo_assaultrifle_max");
    return null;
}

Action Timer_Ammo(Handle timer)
{
    if (g_Mode != 1 || IsInReady()) return Plugin_Continue;
    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client) || GetClientTeam(client) != 2 || !IsPlayerAlive(client)) continue;
        int weapon = GetPlayerWeaponSlot(client, 0);
        if (weapon <= MaxClients || !IsValidEntity(weapon) || !HasEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType")) continue;
        int type = GetEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType");
        if (type < 0 || type >= GetEntPropArraySize(client, Prop_Send, "m_iAmmo")) continue;
        char classname[64];
        GetEntityClassname(weapon, classname, sizeof(classname));
        ConVar capacity = ReserveCapacity(classname);
        if (capacity == null || capacity.IntValue <= 0) continue;
        if (GetEntProp(client, Prop_Send, "m_iAmmo", _, type) < capacity.IntValue)
            SetEntProp(client, Prop_Send, "m_iAmmo", capacity.IntValue, _, type);
    }
    return Plugin_Continue;
}

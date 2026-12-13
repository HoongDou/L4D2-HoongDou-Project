#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <readyup>

static const char Weapons[][] = {
    "weapon_smg",
    "weapon_smg_silenced",
    "weapon_shotgun_chrome",
    "weapon_pumpshotgun",
    "weapon_smg_mp5"
};
static const char GiveNames[][] = {
    "smg",
    "smg_silenced",
    "shotgun_chrome",
    "pumpshotgun",
    "smg_mp5"
};
static const char Names[][] = {
    "SMG",
    "Silenced SMG",
    "Chrome Shotgun",
    "Pump Shotgun",
    "MP5"
};

int g_Choice[MAXPLAYERS + 1];
bool g_Hinted[MAXPLAYERS + 1];
bool g_RestorePanel[MAXPLAYERS + 1];
bool g_Live;
int g_Round;

public Plugin myinfo = {
    name = "HoongDou Single Ready Loadout",
    author = "HoongDou",
    description = "Personal ready-up primary weapon selection, delivered once when round goes live",
    version = "1.1.1"
};

public void OnPluginStart()
{
    RegConsoleCmd("sm_give", Command_Loadout);
    HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
    HookEvent("player_spawn", Event_Spawn);
    HookEvent("player_team", Event_Spawn);
    HookEvent("player_bot_replace", Event_Replace);
    HookEvent("bot_player_replace", Event_Replace);
    ResetRound();
}

public void OnClientPutInServer(int client)
{
    g_Choice[client] = -1;
    g_Hinted[client] = false;
    g_RestorePanel[client] = false;
}

public void OnClientDisconnect(int client)
{
    g_Choice[client] = -1;
    g_Hinted[client] = false;
    g_RestorePanel[client] = false;
}

public void OnMapStart()
{
    ResetRound();
}

public void OnMapEnd()
{
    g_Live = true;
    g_Round++;
}

void ResetRound()
{
    g_Live = false;
    g_Round++;
    for (int i = 1; i <= MaxClients; i++)
    {
        g_Choice[i] = -1;
        g_Hinted[i] = false;
        g_RestorePanel[i] = false;
    }
}

void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    ResetRound();
}

public void OnReadyUpInitiate()
{
    g_Live = false;
    CreateTimer(1.0, Timer_HintAll, _, TIMER_FLAG_NO_MAPCHANGE);
}

Action Timer_HintAll(Handle timer)
{
    if (g_Live || !IsInReady())
    {
        return Plugin_Stop;
    }
    for (int i = 1; i <= MaxClients; i++)
    {
        TrySendHint(i);
    }
    return Plugin_Stop;
}

void Event_Spawn(Event event, const char[] name, bool dontBroadcast)
{
    CreateTimer(1.0, Timer_HintClient, event.GetInt("userid"), TIMER_FLAG_NO_MAPCHANGE);
}

Action Timer_HintClient(Handle timer, any userid)
{
    TrySendHint(GetClientOfUserId(userid));
    return Plugin_Stop;
}

void TrySendHint(int client)
{
    if (!CanSelect(client) || g_Hinted[client])
    {
        return;
    }
    g_Hinted[client] = true;
    PrintToChat(client, " \x04[!]\x01 输入 \x05!give\x01 选择开局主武器");
}

bool CanSelect(int client)
{
    return client > 0 && IsClientInGame(client) && !IsFakeClient(client)
        && GetClientTeam(client) == 2 && !g_Live && IsInReady();
}

Action Command_Loadout(int client, int args)
{
    if (!CanSelect(client))
    {
        if (client > 0 && IsClientInGame(client))
        {
            PrintToChat(client, " \x04[!]\x01 仅可在准备阶段选枪");
        }
        return Plugin_Handled;
    }

    Menu menu = new Menu(Menu_Loadout);
    menu.SetTitle("开局主武器");
    char key[8], label[64];
    for (int i = 0; i < sizeof(Weapons); i++)
    {
        IntToString(i, key, sizeof(key));
        Format(label, sizeof(label), "%s%s", Names[i], g_Choice[client] == i ? " [已选]" : "");
        menu.AddItem(key, label);
    }
    menu.AddItem("keep", "保留原装备");

    g_RestorePanel[client] = !ToggleReadyPanel(false, client);
    menu.Display(client, 30);
    return Plugin_Handled;
}

int Menu_Loadout(Menu menu, MenuAction action, int client, int item)
{
    if (action == MenuAction_End)
    {
        delete menu;
    }
    else if (action == MenuAction_Select)
    {
        if (CanSelect(client))
        {
            char key[8];
            menu.GetItem(item, key, sizeof(key));
            int choice = StrEqual(key, "keep") ? -1 : StringToInt(key);
            if (choice >= -1 && choice < sizeof(Weapons))
            {
                g_Choice[client] = choice;
                if (choice < 0)
                {
                    PrintToChat(client, " \x04[!]\x01 已取消选枪");
                }
                else
                {
                    PrintToChat(client, " \x04[!]\x01 已选 \x05%s\x01，开局发放", Names[choice]);
                }
            }
        }
        else if (client > 0 && IsClientInGame(client))
        {
            PrintToChat(client, " \x04[!]\x01 回合已开始");
        }
        RestoreReadyPanelIfNeeded(client);
    }
    else if (action == MenuAction_Cancel)
    {
        RestoreReadyPanelIfNeeded(client);
    }
    return 0;
}

void RestoreReadyPanelIfNeeded(int client)
{
    if (client > 0 && client <= MaxClients && g_RestorePanel[client])
    {
        g_RestorePanel[client] = false;
        if (IsClientInGame(client) && IsInReady())
        {
            ToggleReadyPanel(true, client);
        }
    }
}

void Event_Replace(Event event, const char[] name, bool dontBroadcast)
{
    int player = GetClientOfUserId(event.GetInt("player"));
    int bot = GetClientOfUserId(event.GetInt("bot"));
    if (!player || !bot)
    {
        return;
    }
    int from = StrEqual(name, "player_bot_replace") ? player : bot;
    int to = from == player ? bot : player;
    if (g_Choice[from] != -1)
    {
        g_Choice[to] = g_Choice[from];
        g_Choice[from] = -1;
    }
}

public void OnRoundIsLive()
{
    if (g_Live)
    {
        return;
    }
    g_Live = true;
    // Run on the next frame after all OnRoundIsLive callbacks finish.
    RequestFrame(Frame_GiveLoadout, g_Round);
}

void Frame_GiveLoadout(any round)
{
    if (round != g_Round || !g_Live || IsInReady())
    {
        return;
    }
    for (int client = 1; client <= MaxClients; client++)
    {
        int choice = g_Choice[client];
        g_Choice[client] = -1;
        if (choice < 0 || choice >= sizeof(Weapons) || !IsClientInGame(client)
            || GetClientTeam(client) != 2 || !IsPlayerAlive(client))
        {
            continue;
        }
        if (GivePrimaryWeapon(client, choice))
        {
            if (!IsFakeClient(client))
            {
                PrintToChat(client, " \x04[!]\x01 已发放 \x05%s", Names[choice]);
            }
            LogMessage("Loadout delivered: userid=%d weapon=%s", GetClientUserId(client), Weapons[choice]);
        }
        else
        {
            if (!IsFakeClient(client))
            {
                PrintToChat(client, " \x04[!]\x01 发放 \x05%s\x01 失败", Names[choice]);
            }
            LogError("Loadout delivery failed: userid=%d weapon=%s", GetClientUserId(client), Weapons[choice]);
        }
    }
}

bool GivePrimaryWeapon(int client, int choice)
{
    // Remove current primary first so L4D2 never rejects the new weapon or drops the old one.
    int old = GetPlayerWeaponSlot(client, 0);
    if (old > MaxClients && IsValidEntity(old))
    {
        RemovePlayerItem(client, old);
        RemoveEntity(old);
    }

    int flags = GetCommandFlags("give");
    if (flags != INVALID_FCVAR_FLAGS)
    {
        SetCommandFlags("give", flags & ~FCVAR_CHEAT);
        FakeClientCommand(client, "give %s", GiveNames[choice]);
        SetCommandFlags("give", flags);
    }

    int weapon = GetPlayerWeaponSlot(client, 0);
    if (weapon <= MaxClients || !IsValidEntity(weapon))
    {
        weapon = GivePlayerItem(client, Weapons[choice]);
        if (weapon > MaxClients && IsValidEntity(weapon) && GetPlayerWeaponSlot(client, 0) != weapon)
        {
            EquipPlayerWeapon(client, weapon);
        }
        weapon = GetPlayerWeaponSlot(client, 0);
    }

    return weapon > MaxClients && IsValidEntity(weapon);
}

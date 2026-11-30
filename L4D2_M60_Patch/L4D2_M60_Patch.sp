#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

#define PLUGIN_VERSION "2.7.1"
#define GAMEDATA_FILE "M60_GrenadeLauncher_patches"
#define MAX_EDICTS 2049

enum M60State
{
    M60State_New = 0,       // 首次初始化的新枪
    M60State_Dropped,       // 有待恢复的掉落记录
    M60State_Initialized    // 已完成恢复/初始化，无需再次操作
};

// ConVars
ConVar g_cvReserveAmmo;
ConVar g_cvNativeM60Max;
int g_iOrigNativeM60Max = 0;
int g_iLastSetM60Max = -1;
bool g_bModifiedNativeM60Max = false;

// 内存补丁变量
Address g_addrM60Drop = Address_Null;
int g_iM60DropRestore;
int g_iM60DropPatched;
Address g_addrAmmoUse = Address_Null;
int g_iAmmoUseRestore;
int g_iAmmoUsePatched;

// 实体弹药持久化与恢复状态（仅内存保存，地面武器的掉落记录不跨重载保留）
M60State g_eWeaponState[MAX_EDICTS];
int g_iDroppedReserve[MAX_EDICTS];
int g_iDroppedClip[MAX_EDICTS];
bool g_bRestorePending[MAX_EDICTS];
int g_iRestoreToken[MAX_EDICTS];

// 掉落前置快照（后置确认实际掉落后再提交）
int g_iDropSnapRef[MAXPLAYERS + 1];
M60State g_eDropSnapState[MAXPLAYERS + 1];
int g_iDropSnapClip[MAXPLAYERS + 1];
int g_iDropSnapReserve[MAXPLAYERS + 1];
int g_iDropSnapAmmoType[MAXPLAYERS + 1];

public Plugin myinfo =
{
    name = "[L4D2] Modern M60",
    author = "Lux & MasterMind420 & HoongDou",
    description = "Fixes M60 drop, native reloading, and ammo persistence.",
    version = PLUGIN_VERSION,
    url = ""
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    if (GetEngineVersion() != Engine_Left4Dead2)
    {
        strcopy(error, err_max, "Plugin only supports Left 4 Dead 2");
        return APLRes_SilentFailure;
    }
    return APLRes_Success;
}

public void OnPluginStart()
{
    g_cvNativeM60Max = FindConVar("ammo_m60_max");
    if (g_cvNativeM60Max == null)
        SetFailState("Failed to find required ConVar \"ammo_m60_max\".");

    g_iOrigNativeM60Max = g_cvNativeM60Max.IntValue;

    Handle hGamedata = LoadGameConfigFile(GAMEDATA_FILE);
    if (hGamedata == null)
        SetFailState("Failed to load \"%s.txt\".", GAMEDATA_FILE);

    if (!Patch_M60_Drop(hGamedata) || !Patch_M60_Ammo(hGamedata))
    {
        delete hGamedata;
        RestorePatches();
        SetFailState("Failed to apply required M60 memory patches. Check gamedata \"%s.txt\".", GAMEDATA_FILE);
    }
    delete hGamedata;

    g_cvReserveAmmo = CreateConVar("l4d2_m60_reserve", "300", "M60 Reserve Ammo (synced to ammo_m60_max)", FCVAR_NOTIFY, true, 0.0);
    g_cvReserveAmmo.AddChangeHook(OnReserveAmmoChanged);

    SyncNativeReserveAmmo();

    //AutoExecConfig(true, "l4d2_m60_modern_fix");

    ResetAllStates();

    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i))
        {
            OnClientPutInServer(i);
            MarkExistingHeldM60(i);
        }
    }
}

void MarkExistingHeldM60(int client)
{
    if (!IsPlayerAlive(client))
        return;

    int primary = GetPlayerWeaponSlot(client, 0);
    if (primary <= MaxClients || primary >= MAX_EDICTS || !IsValidEntity(primary))
        return;

    char classname[32];
    GetEntityClassname(primary, classname, sizeof(classname));
    if (StrEqual(classname, "weapon_rifle_m60"))
    {
        g_eWeaponState[primary] = M60State_Initialized;
    }
}

public void OnConfigsExecuted()
{
    SyncNativeReserveAmmo();
}

void OnReserveAmmoChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
    SyncNativeReserveAmmo();
}

void SyncNativeReserveAmmo()
{
    if (g_cvNativeM60Max != null)
    {
        int target = g_cvReserveAmmo.IntValue;
        g_cvNativeM60Max.IntValue = target;
        g_iLastSetM60Max = target;
        g_bModifiedNativeM60Max = true;
    }
}

public void OnMapStart()
{
    ResetAllStates();

    // 晚加载时 SourceMod 会在 OnPluginStart 后补发 OnMapStart，需重新标记现有持枪玩家
    for (int client = 1; client <= MaxClients; client++)
    {
        if (IsClientInGame(client))
            MarkExistingHeldM60(client);
    }
}

void ResetAllStates()
{
    for (int i = 0; i < MAX_EDICTS; i++)
    {
        ResetEntityState(i);
    }
    for (int i = 1; i <= MaxClients; i++)
    {
        ResetClientDropSnapshot(i);
    }
}

void ResetEntityState(int entity)
{
    g_eWeaponState[entity] = M60State_New;
    g_iDroppedReserve[entity] = -1;
    g_iDroppedClip[entity] = -1;
    g_bRestorePending[entity] = false;
    g_iRestoreToken[entity]++;
}

void ResetClientDropSnapshot(int client)
{
    g_iDropSnapRef[client] = INVALID_ENT_REFERENCE;
    g_eDropSnapState[client] = M60State_New;
    g_iDropSnapClip[client] = -1;
    g_iDropSnapReserve[client] = -1;
    g_iDropSnapAmmoType[client] = -1;
}

public void OnClientPutInServer(int client)
{
    ResetClientDropSnapshot(client);
    SDKHook(client, SDKHook_WeaponEquip, OnWeaponEquip);
    SDKHook(client, SDKHook_WeaponDrop, OnWeaponDrop);
    SDKHook(client, SDKHook_WeaponDropPost, OnWeaponDropPost);
}

public void OnClientDisconnect(int client)
{
    ResetClientDropSnapshot(client);
}

// ==================================================================================================
// 实体生命周期
// ==================================================================================================

public void OnEntityCreated(int entity, const char[] classname)
{
    if (entity > 0 && entity < MAX_EDICTS)
        ResetEntityState(entity);
}

public void OnEntityDestroyed(int entity)
{
    if (entity > 0 && entity < MAX_EDICTS)
        ResetEntityState(entity);
}

// ==================================================================================================
// 武器丢弃：前置快照，后置确认实际掉落后再提交
// ==================================================================================================

public Action OnWeaponDrop(int client, int weapon)
{
    ResetClientDropSnapshot(client);

    if (weapon <= MaxClients || weapon >= MAX_EDICTS || !IsValidEntity(weapon))
        return Plugin_Continue;

    char classname[32];
    GetEntityClassname(weapon, classname, sizeof(classname));
    if (!StrEqual(classname, "weapon_rifle_m60"))
        return Plugin_Continue;

    M60State state = g_eWeaponState[weapon];
    g_iDropSnapRef[client] = EntIndexToEntRef(weapon);
    g_eDropSnapState[client] = state;

    // 仅已完成初始化的武器，才从玩家和武器上读取当前真实弹药
    // Dropped / New 在恢复或初始化完成前，原状态与原记录仍为权威数据
    if (state == M60State_Initialized)
    {
        int ammoType = GetEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType");
        g_iDropSnapClip[client] = GetEntProp(weapon, Prop_Send, "m_iClip1");
        g_iDropSnapAmmoType[client] = ammoType;
        g_iDropSnapReserve[client] = (ammoType != -1) ? GetEntProp(client, Prop_Send, "m_iAmmo", _, ammoType) : -1;
    }

    return Plugin_Continue;
}

public void OnWeaponDropPost(int client, int weapon)
{
    int snapRef = g_iDropSnapRef[client];
    M60State snapState = g_eDropSnapState[client];
    int snapClip = g_iDropSnapClip[client];
    int snapReserve = g_iDropSnapReserve[client];
    int snapAmmoType = g_iDropSnapAmmoType[client];
    ResetClientDropSnapshot(client);

    if (snapRef == INVALID_ENT_REFERENCE)
        return;
    if (weapon <= MaxClients || weapon >= MAX_EDICTS || !IsValidEntity(weapon))
        return;
    if (EntIndexToEntRef(weapon) != snapRef)
        return;

    // 确认武器确实已脱离该玩家（未被其他插件阻止丢弃）
    if (GetEntPropEnt(weapon, Prop_Send, "m_hOwnerEntity") == client)
        return;
    if (IsClientInGame(client) && GetPlayerWeaponSlot(client, 0) == weapon)
        return;

    // 无论哪种状态，确认离手后都使尚未执行的旧恢复回调失效
    g_bRestorePending[weapon] = false;
    g_iRestoreToken[weapon]++;

    if (snapState == M60State_Initialized)
    {
        g_iDroppedClip[weapon] = snapClip;
        g_iDroppedReserve[weapon] = snapReserve;
        g_eWeaponState[weapon] = M60State_Dropped;

        // 确认玩家主武器槽未在 Drop 期间换上另一把 M60，再清空对应备弹
        if (snapAmmoType != -1 && IsClientInGame(client) && !HasOtherM60InPrimarySlot(client, weapon))
        {
            SetEntProp(client, Prop_Send, "m_iAmmo", 0, _, snapAmmoType);
        }

        // 防消失：如果弹匣为 0，设置为 1 防止被游戏清理
        if (snapClip <= 0)
        {
            SetEntProp(weapon, Prop_Send, "m_iClip1", 1);
        }
    }
    else if (snapState == M60State_Dropped)
    {
        // 恢复尚未执行就再次掉落：保留原有 Dropped 记录不变，仅确保地面防消失
        if (GetEntProp(weapon, Prop_Send, "m_iClip1") <= 0)
        {
            SetEntProp(weapon, Prop_Send, "m_iClip1", 1);
        }
    }
    // snapState == M60State_New：保持 M60State_New，下次拾取按新枪初始化
}

bool HasOtherM60InPrimarySlot(int client, int droppedWeapon)
{
    int primary = GetPlayerWeaponSlot(client, 0);
    if (primary <= MaxClients || primary == droppedWeapon || !IsValidEntity(primary))
        return false;

    char classname[32];
    GetEntityClassname(primary, classname, sizeof(classname));
    return StrEqual(classname, "weapon_rifle_m60");
}

// ==================================================================================================
// 武器装备：幂等延迟恢复弹药数据
// ==================================================================================================

public Action OnWeaponEquip(int client, int weapon)
{
    if (weapon <= MaxClients || weapon >= MAX_EDICTS || !IsValidEntity(weapon))
        return Plugin_Continue;

    char classname[32];
    GetEntityClassname(weapon, classname, sizeof(classname));
    if (!StrEqual(classname, "weapon_rifle_m60"))
        return Plugin_Continue;

    // 已初始化或已有待执行恢复，直接跳过，保证幂等
    if (g_eWeaponState[weapon] == M60State_Initialized || g_bRestorePending[weapon])
        return Plugin_Continue;

    g_bRestorePending[weapon] = true;
    int token = ++g_iRestoreToken[weapon];

    DataPack pack = new DataPack();
    pack.WriteCell(GetClientUserId(client));
    pack.WriteCell(EntIndexToEntRef(weapon));
    pack.WriteCell(token);
    RequestFrame(Frame_RestoreAmmo, pack);

    return Plugin_Continue;
}

void Frame_RestoreAmmo(DataPack pack)
{
    pack.Reset();
    int userid = pack.ReadCell();
    int weaponRef = pack.ReadCell();
    int token = pack.ReadCell();
    delete pack;

    int weapon = EntRefToEntIndex(weaponRef);
    if (weapon == INVALID_ENT_REFERENCE || weapon <= MaxClients || weapon >= MAX_EDICTS || !IsValidEntity(weapon))
        return;

    // 校验操作序号，过滤已被掉落/重建作废的陈旧回调
    if (g_iRestoreToken[weapon] != token)
        return;

    g_bRestorePending[weapon] = false;

    int client = GetClientOfUserId(userid);
    if (!client || !IsClientInGame(client) || !IsPlayerAlive(client))
        return;
    if (GetEntPropEnt(weapon, Prop_Send, "m_hOwnerEntity") != client)
        return;
    if (g_eWeaponState[weapon] == M60State_Initialized)
        return;

    int primaryAmmoType = GetEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType");
    if (primaryAmmoType == -1)
        return;

    if (g_eWeaponState[weapon] == M60State_Dropped)
    {
        if (g_iDroppedClip[weapon] >= 0)
            SetEntProp(weapon, Prop_Send, "m_iClip1", g_iDroppedClip[weapon]);

        SetEntProp(client, Prop_Send, "m_iAmmo", 0, _, primaryAmmoType);
        if (g_iDroppedReserve[weapon] >= 0)
            SetEntProp(client, Prop_Send, "m_iAmmo", g_iDroppedReserve[weapon], _, primaryAmmoType);
    }
    else if (g_eWeaponState[weapon] == M60State_New)
    {
        SetEntProp(client, Prop_Send, "m_iAmmo", g_cvReserveAmmo.IntValue, _, primaryAmmoType);
    }

    // 标记为已完成，后续重复装备回调不再改写弹药
    g_eWeaponState[weapon] = M60State_Initialized;
    g_iDroppedReserve[weapon] = -1;
    g_iDroppedClip[weapon] = -1;
}

// ==================================================================================================
// 内存补丁
// ==================================================================================================

bool Patch_M60_Drop(Handle hGamedata)
{
    Address patch = GameConfGetAddress(hGamedata, "CRifle_M60::PrimaryAttack");
    if (!patch)
    {
        LogError("[M60 Fix] Failed to get address: CRifle_M60::PrimaryAttack");
        return false;
    }

    int offset = GameConfGetOffset(hGamedata, "CRifle_M60::PrimaryAttack");
    if (offset == -1)
    {
        LogError("[M60 Fix] Failed to get offset: CRifle_M60::PrimaryAttack");
        return false;
    }

    Address targetAddr = patch + view_as<Address>(offset);
    int byte = LoadFromAddress(targetAddr, NumberType_Int8);

    // Windows: 0x75 (JNZ) -> 0xEB (JMP)
    // Linux: 0x85 (TEST) -> 0x8D (LEA, 作为NOP使用)
    if (byte == 0x75)
    {
        g_addrM60Drop = targetAddr;
        g_iM60DropRestore = byte;
        g_iM60DropPatched = 0xEB;
        StoreToAddress(g_addrM60Drop, g_iM60DropPatched, NumberType_Int8);
        PrintToServer("[M60 Fix] Windows patch applied: Prevent Drop (0x75->0xEB)");
        return true;
    }
    if (byte == 0x85)
    {
        g_addrM60Drop = targetAddr;
        g_iM60DropRestore = byte;
        g_iM60DropPatched = 0x8D;
        StoreToAddress(g_addrM60Drop, g_iM60DropPatched, NumberType_Int8);
        PrintToServer("[M60 Fix] Linux patch applied: Prevent Drop (0x85->0x8D)");
        return true;
    }

    LogError("[M60 Fix] Unexpected byte at drop patch location: 0x%02X", byte);
    return false;
}

bool Patch_M60_Ammo(Handle hGamedata)
{
    Address patch = GameConfGetAddress(hGamedata, "CWeaponAmmoSpawn::Use");
    if (!patch)
    {
        LogError("[M60 Fix] Failed to get address: CWeaponAmmoSpawn::Use");
        return false;
    }

    int offset = GameConfGetOffset(hGamedata, "CWeaponAmmoSpawn::Use_M60_Patch");
    if (offset == -1)
    {
        LogError("[M60 Fix] Failed to get offset: CWeaponAmmoSpawn::Use_M60_Patch");
        return false;
    }

    Address targetAddr = patch + view_as<Address>(offset);
    int byte = LoadFromAddress(targetAddr, NumberType_Int8);

    if (byte == 0x25)
    {
        g_addrAmmoUse = targetAddr;
        g_iAmmoUseRestore = byte;
        g_iAmmoUsePatched = 0xFF;
        StoreToAddress(g_addrAmmoUse, g_iAmmoUsePatched, NumberType_Int8);
        PrintToServer("[M60 Fix] Patch applied: Allow Ammo Pickup (0x25->0xFF)");
        return true;
    }

    LogError("[M60 Fix] Unexpected byte at ammo patch location: 0x%02X", byte);
    return false;
}

void RestorePatches()
{
    if (g_addrM60Drop != Address_Null)
    {
        int cur = LoadFromAddress(g_addrM60Drop, NumberType_Int8);
        if (cur == g_iM60DropPatched)
        {
            StoreToAddress(g_addrM60Drop, g_iM60DropRestore, NumberType_Int8);
            PrintToServer("[M60 Fix] Restored drop patch");
        }
        else
        {
            LogError("[M60 Fix] Skipped restoring drop patch: expected 0x%02X, found 0x%02X", g_iM60DropPatched, cur);
        }
        g_addrM60Drop = Address_Null;
    }

    if (g_addrAmmoUse != Address_Null)
    {
        int cur = LoadFromAddress(g_addrAmmoUse, NumberType_Int8);
        if (cur == g_iAmmoUsePatched)
        {
            StoreToAddress(g_addrAmmoUse, g_iAmmoUseRestore, NumberType_Int8);
            PrintToServer("[M60 Fix] Restored ammo patch");
        }
        else
        {
            LogError("[M60 Fix] Skipped restoring ammo patch: expected 0x%02X, found 0x%02X", g_iAmmoUsePatched, cur);
        }
        g_addrAmmoUse = Address_Null;
    }
}

public void OnPluginEnd()
{
    RestorePatches();

    if (g_bModifiedNativeM60Max && g_cvNativeM60Max != null && g_cvNativeM60Max.IntValue == g_iLastSetM60Max)
    {
        g_cvNativeM60Max.IntValue = g_iOrigNativeM60Max;
        PrintToServer("[M60 Fix] Restored ammo_m60_max to %d", g_iOrigNativeM60Max);
    }
}

#pragma semicolon 1
#pragma newdecls required
#include <sourcemod>
#define MAX_TARGETS 48
ConVar g_Cvars[MAX_TARGETS];
char g_Values[MAX_TARGETS][64];
int g_Count;
ConVar g_Mode;
Handle g_Timer;
int g_Ticks;
bool g_Writing, g_Queued;
char g_Profile[32];
public Plugin myinfo={name="HoongDou Transition CVar Restore",author="HoongDou",version="2.0.0"};
public void OnPluginStart()
{
 g_Mode=FindConVar("mp_gamemode");g_Mode.AddChangeHook(ModeChanged);
 RegServerCmd("sm_hdrestore_profile",SetProfile);
 RegAdminCmd("sm_hdrestore_status",Status,ADMFLAG_ROOT);
 HookEvent("round_start",RoundStart,EventHookMode_PostNoCopy);
}
public void OnPluginEnd(){CloseWindow();}
public void OnMapEnd(){CloseWindow();}
public void OnConfigsExecuted(){if(g_Count>0)OpenWindow();}
void RoundStart(Event e,const char[] n,bool silent){if(g_Count>0)OpenWindow();}
void ModeChanged(ConVar c,const char[] old,const char[] val){if(g_Count>0)OpenWindow();}
Action SetProfile(int args)
{
 char profile[32];GetCmdArg(1,profile,sizeof(profile));
 if(!StrEqual(profile,"hoongdou")&&!StrEqual(profile,"hoongdou_single")&&!StrEqual(profile,"hoongdou_double")&&!StrEqual(profile,"hoongdou_triple"))return Plugin_Handled;
 CloseWindow();g_Count=0;strcopy(g_Profile,sizeof(g_Profile),profile);
 char path[PLATFORM_MAX_PATH];BuildPath(Path_SM,path,sizeof(path),"configs/hoongdou_cvar_restore.cfg");
 KeyValues kv=new KeyValues("HoongDouRestore");
 if(!kv.ImportFromFile(path)||!kv.JumpToKey(profile)||!kv.GotoFirstSubKey(false)){delete kv;LogError("Missing restore profile %s",profile);return Plugin_Handled;}
 do{
 char name[128];kv.GetSectionName(name,sizeof(name));ConVar c=FindConVar(name);
 if(c==null||StrEqual(name,"mp_gamemode"))continue;
 if(g_Count>=MAX_TARGETS)break;
 g_Cvars[g_Count]=c;kv.GetString(NULL_STRING,g_Values[g_Count],64);g_Count++;
 }while(kv.GotoNextKey(false));delete kv;
 LogMessage("[HDRestore] profile=%s targets=%d",g_Profile,g_Count);OpenWindow();return Plugin_Handled;
}
void OpenWindow()
{
 if(g_Timer!=null){delete g_Timer;g_Timer=null;}else for(int i=0;i<g_Count;i++)g_Cvars[i].AddChangeHook(TargetChanged);
 g_Ticks=0;g_Timer=CreateTimer(1.0,Tick,_,TIMER_REPEAT|TIMER_FLAG_NO_MAPCHANGE);QueueApply();
}
void CloseWindow()
{
 if(g_Timer!=null){delete g_Timer;g_Timer=null;for(int i=0;i<g_Count;i++)g_Cvars[i].RemoveChangeHook(TargetChanged);}
 g_Ticks=0;
}
void TargetChanged(ConVar c,const char[] old,const char[] val){if(!g_Writing)QueueApply();}
void QueueApply(){if(!g_Queued){g_Queued=true;RequestFrame(ApplyFrame);}}
void ApplyFrame(any unused){g_Queued=false;if(g_Timer!=null)Apply();}
bool IsVersus(){char mode[32];g_Mode.GetString(mode,sizeof(mode));return StrEqual(mode,"versus");}
void Apply()
{
 if(!IsVersus())return;
 g_Writing=true;
 for(int i=0;i<g_Count;i++){
 char val[64];g_Cvars[i].GetString(val,sizeof(val));
 if(StringToFloat(val)==StringToFloat(g_Values[i]))continue;
 char name[128];g_Cvars[i].GetName(name,sizeof(name));
 LogMessage("[HDRestore] %s %s -> %s",name,val,g_Values[i]);g_Cvars[i].SetString(g_Values[i],false,false);
 }g_Writing=false;
}
Action Tick(Handle timer)
{
 Apply();g_Ticks++;
 if(g_Ticks>=8){g_Timer=null;for(int i=0;i<g_Count;i++)g_Cvars[i].RemoveChangeHook(TargetChanged);LogMessage("[HDRestore] window closed profile=%s; idle (no timer/target hooks)",g_Profile);return Plugin_Stop;}
 return Plugin_Continue;
}
Action Status(int client,int args){ReplyToCommand(client,"HDRestore profile=%s targets=%d window=%d ticks=%d permanent_poll=0",g_Profile,g_Count,g_Timer!=null,g_Ticks);return Plugin_Handled;}
